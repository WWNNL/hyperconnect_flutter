import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:pointycastle/export.dart';

import 'bytes.dart';
import 'native_gcm.dart';

final ECDomainParameters p256 = ECCurve_prime256v1();

Uint8List sha256Bytes(List<int> data) =>
    Uint8List.fromList(crypto.sha256.convert(data).bytes);
Uint8List sha1Bytes(List<int> data) =>
    Uint8List.fromList(crypto.sha1.convert(data).bytes);

Uint8List hmacSha256(List<int> key, List<int> data) =>
    Uint8List.fromList(crypto.Hmac(crypto.sha256, key).convert(data).bytes);

/// RFC 5869 HKDF-SHA256.
Uint8List hkdfSha256({
  required List<int> ikm,
  List<int>? salt,
  List<int>? info,
  required int length,
}) {
  final actualSalt = (salt == null || salt.isEmpty) ? Uint8List(32) : salt;
  final prk = hmacSha256(actualSalt, ikm);
  final out = <int>[];
  var previous = <int>[];
  var counter = 1;
  while (out.length < length) {
    final input = <int>[...previous, ...?info, counter & 0xff];
    final block = hmacSha256(prk, input);
    out.addAll(block);
    previous = block;
    counter++;
    if (counter > 255 && out.length < length) {
      throw StateError('HKDF output too long');
    }
  }
  return Uint8List.fromList(out.sublist(0, length));
}

const int _gcmR = -0x1F00000000000000; // 0xE100000000000000 as signed 64-bit

class _GcmSchedule {
  final AESEngine engine;
  final Int64List table; // 16 byte positions * 256 values * 2 (hi, lo)

  factory _GcmSchedule(Uint8List key) {
    final engine = AESEngine()..init(true, KeyParameter(key));
    final zero = Uint8List(16);
    final h = Uint8List(16);
    engine.processBlock(zero, 0, h, 0);
    final uHi = Int64List(128);
    final uLo = Int64List(128);
    var hi = _readU64be(h, 0);
    var lo = _readU64be(h, 8);
    for (var k = 0; k < 128; k++) {
      uHi[k] = hi;
      uLo[k] = lo;
      final lsb = lo & 1;
      lo = (lo >>> 1) | ((hi & 1) << 63);
      hi = hi >>> 1;
      if (lsb != 0) hi ^= _gcmR;
    }
    final table = Int64List(16 * 256 * 2);
    for (var j = 0; j < 16; j++) {
      final base = j * 512;
      for (var v = 1; v < 256; v++) {
        final lowBit = v & -v;
        final b = 7 - (lowBit.bitLength - 1);
        final prev = v ^ lowBit;
        final idx = base + (v << 1);
        final pidx = base + (prev << 1);
        final k = j * 8 + b;
        table[idx] = table[pidx] ^ uHi[k];
        table[idx + 1] = table[pidx + 1] ^ uLo[k];
      }
    }
    return _GcmSchedule._(engine, table);
  }

  _GcmSchedule._(this.engine, this.table);
}

int _readU64be(Uint8List b, int off) {
  return (b[off] << 56) |
      (b[off + 1] << 48) |
      (b[off + 2] << 40) |
      (b[off + 3] << 32) |
      (b[off + 4] << 24) |
      (b[off + 5] << 16) |
      (b[off + 6] << 8) |
      b[off + 7];
}

void _writeU64be(Uint8List b, int off, int v) {
  b[off] = (v >>> 56) & 0xff;
  b[off + 1] = (v >>> 48) & 0xff;
  b[off + 2] = (v >>> 40) & 0xff;
  b[off + 3] = (v >>> 32) & 0xff;
  b[off + 4] = (v >>> 24) & 0xff;
  b[off + 5] = (v >>> 16) & 0xff;
  b[off + 6] = (v >>> 8) & 0xff;
  b[off + 7] = v & 0xff;
}

final Map<String, _GcmSchedule> _gcmScheduleCache = {};

_GcmSchedule _gcmScheduleFor(List<int> key) {
  final cacheKey = String.fromCharCodes(key);
  final cached = _gcmScheduleCache[cacheKey];
  if (cached != null) return cached;
  if (_gcmScheduleCache.length >= 32) _gcmScheduleCache.clear();
  final schedule = _GcmSchedule(Uint8List.fromList(key));
  _gcmScheduleCache[cacheKey] = schedule;
  return schedule;
}

void _gcmMulH(_GcmSchedule schedule, Uint8List x) {
  final table = schedule.table;
  var hi = 0;
  var lo = 0;
  for (var j = 0; j < 16; j++) {
    final idx = ((j << 8) + x[j]) << 1;
    hi ^= table[idx];
    lo ^= table[idx + 1];
  }
  _writeU64be(x, 0, hi);
  _writeU64be(x, 8, lo);
}

void _gcmXorBlock(Uint8List acc, List<int> data, int offset, int length) {
  for (var i = 0; i < length; i++) {
    acc[i] ^= data[offset + i];
  }
}

Uint8List _gcmGhashTag(
  _GcmSchedule schedule,
  List<int> ciphertext,
  int length,
  Uint8List e0,
) {
  final x = Uint8List(16);
  var off = 0;
  while (off + 16 <= length) {
    _gcmXorBlock(x, ciphertext, off, 16);
    _gcmMulH(schedule, x);
    off += 16;
  }
  if (off < length) {
    _gcmXorBlock(x, ciphertext, off, length - off);
    _gcmMulH(schedule, x);
  }
  final lenBlock = Uint8List(16);
  _writeU64be(lenBlock, 8, length * 8);
  _gcmXorBlock(x, lenBlock, 0, 16);
  _gcmMulH(schedule, x);
  for (var i = 0; i < 16; i++) {
    x[i] ^= e0[i];
  }
  return x;
}

void _gcmCtrCrypt(
  AESEngine engine,
  List<int> iv,
  List<int> input,
  int inputOffset,
  Uint8List output,
  int length,
) {
  final counter = Uint8List(16);
  for (var i = 0; i < 12; i++) {
    counter[i] = iv[i];
  }
  counter[15] = 1;
  final keystream = Uint8List(16);
  var word = 1;
  var off = 0;
  while (off < length) {
    word = (word + 1) & 0xffffffff;
    counter[12] = (word >>> 24) & 0xff;
    counter[13] = (word >>> 16) & 0xff;
    counter[14] = (word >>> 8) & 0xff;
    counter[15] = word & 0xff;
    engine.processBlock(counter, 0, keystream, 0);
    final take = length - off < 16 ? length - off : 16;
    for (var i = 0; i < take; i++) {
      output[off + i] = input[inputOffset + off + i] ^ keystream[i];
    }
    off += take;
  }
}

NativeGcm? _nativeGcm;
bool _nativeGcmProbed = false;

NativeGcm? _nativeGcmInstance() {
  if (!_nativeGcmProbed) {
    _nativeGcmProbed = true;
    _nativeGcm = NativeGcm.tryCreate();
  }
  return _nativeGcm;
}

Uint8List aesGcmEncrypt(List<int> key, List<int> iv, List<int> plaintext) {
  if (iv.length != 12 ||
      (key.length != 16 && key.length != 24 && key.length != 32)) {
    return _aesGcmEncryptReference(key, iv, plaintext);
  }
  final native = _nativeGcmInstance();
  if (native != null) return native.encrypt(key, iv, plaintext);
  final schedule = _gcmScheduleFor(key);
  final n = plaintext.length;
  final out = Uint8List(n + 16);
  final j0 = Uint8List(16);
  for (var i = 0; i < 12; i++) {
    j0[i] = iv[i];
  }
  j0[15] = 1;
  final e0 = Uint8List(16);
  schedule.engine.processBlock(j0, 0, e0, 0);
  _gcmCtrCrypt(schedule.engine, iv, plaintext, 0, out, n);
  final tag = _gcmGhashTag(schedule, out, n, e0);
  out.setRange(n, n + 16, tag);
  return out;
}

Uint8List aesGcmDecrypt(
  List<int> key,
  List<int> iv,
  List<int> ciphertextWithTag,
) {
  if (iv.length != 12 ||
      (key.length != 16 && key.length != 24 && key.length != 32)) {
    return _aesGcmDecryptReference(key, iv, ciphertextWithTag);
  }
  final native = _nativeGcmInstance();
  if (native != null) return native.decrypt(key, iv, ciphertextWithTag);
  if (ciphertextWithTag.length < 16) {
    throw const FormatException('Invalid AES-GCM ciphertext');
  }
  final schedule = _gcmScheduleFor(key);
  final n = ciphertextWithTag.length - 16;
  final j0 = Uint8List(16);
  for (var i = 0; i < 12; i++) {
    j0[i] = iv[i];
  }
  j0[15] = 1;
  final e0 = Uint8List(16);
  schedule.engine.processBlock(j0, 0, e0, 0);
  final expectedTag = _gcmGhashTag(schedule, ciphertextWithTag, n, e0);
  final providedTag = ciphertextWithTag.sublist(n, n + 16);
  if (!constantTimeEquals(expectedTag, providedTag)) {
    throw const FormatException('AES-GCM authentication failed');
  }
  final plain = Uint8List(n);
  _gcmCtrCrypt(schedule.engine, iv, ciphertextWithTag, 0, plain, n);
  return plain;
}

Uint8List _aesGcmEncryptReference(
  List<int> key,
  List<int> iv,
  List<int> plaintext,
) {
  final cipher = GCMBlockCipher(AESEngine())
    ..init(
      true,
      AEADParameters(
        KeyParameter(Uint8List.fromList(key)),
        128,
        Uint8List.fromList(iv),
        Uint8List(0),
      ),
    );
  return cipher.process(Uint8List.fromList(plaintext));
}

Uint8List _aesGcmDecryptReference(
  List<int> key,
  List<int> iv,
  List<int> ciphertextWithTag,
) {
  final cipher = GCMBlockCipher(AESEngine())
    ..init(
      false,
      AEADParameters(
        KeyParameter(Uint8List.fromList(key)),
        128,
        Uint8List.fromList(iv),
        Uint8List(0),
      ),
    );
  return cipher.process(Uint8List.fromList(ciphertextWithTag));
}

BigInt randomScalar() {
  final params = p256;
  while (true) {
    final d = bytesToBigInt(randomBytes(32));
    if (d > BigInt.zero && d < params.n) return d;
  }
}

/// Generate a P-256 private scalar (32-byte big endian) and its public point.
({Uint8List privateKey, ECPoint publicPoint}) generateP256KeyPair() {
  final d = randomScalar();
  final q = p256.G * d;
  if (q == null || q.isInfinity) {
    throw StateError('P-256 key generation failed');
  }
  return (privateKey: bigIntToBytes(d, 32), publicPoint: q);
}

ECPoint decodeP256Point(List<int> encodedPoint) {
  final point = p256.curve.decodePoint(encodedPoint);
  if (point == null || point.isInfinity) {
    throw const FormatException('invalid P-256 public key');
  }
  return point;
}

ECPublicKey publicKeyFromBytes(List<int> encodedPoint) =>
    ECPublicKey(decodeP256Point(encodedPoint), p256);

ECPublicKey publicKeyFromPoint(ECPoint point) => ECPublicKey(point, p256);

Uint8List encodePublicPoint(ECPoint point) =>
    Uint8List.fromList(point.getEncoded(false));

/// ECDH raw shared secret = 32-byte big-endian x-coordinate.
Uint8List ecdhSharedSecret(BigInt privateScalar, ECPoint peerPoint) {
  final agreement = ECDHBasicAgreement()
    ..init(ECPrivateKey(privateScalar, p256));
  final shared = agreement.calculateAgreement(ECPublicKey(peerPoint, p256));
  return bigIntToBytes(shared, 32);
}

ECSignature ecdsaSign(BigInt privateScalar, List<int> message) {
  final random = FortunaRandom()..seed(KeyParameter(randomBytes(32)));
  final signer = ECDSASigner(SHA256Digest())
    ..init(
      true,
      ParametersWithRandom<PrivateKeyParameter<ECPrivateKey>>(
        PrivateKeyParameter<ECPrivateKey>(ECPrivateKey(privateScalar, p256)),
        random,
      ),
    );
  return signer.generateSignature(Uint8List.fromList(message)) as ECSignature;
}

bool ecdsaVerify(
  ECPoint publicPoint,
  List<int> message,
  ECSignature signature,
) {
  try {
    final signer = ECDSASigner(SHA256Digest())
      ..init(
        false,
        PublicKeyParameter<ECPublicKey>(ECPublicKey(publicPoint, p256)),
      );
    return signer.verifySignature(Uint8List.fromList(message), signature);
  } catch (_) {
    return false;
  }
}
