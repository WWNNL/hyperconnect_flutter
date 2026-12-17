import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:pointycastle/export.dart';

import 'bytes.dart';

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

Uint8List aesGcmEncrypt(List<int> key, List<int> iv, List<int> plaintext) {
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

Uint8List aesGcmDecrypt(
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
