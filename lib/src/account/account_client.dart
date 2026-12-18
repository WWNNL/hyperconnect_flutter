import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import '../core/bytes.dart';
import '../core/device_types.dart';
import '../core/crypto.dart';
import '../core/der.dart';
import '../core/http_client.dart';
import '../core/private_store.dart';

import 'package:path/path.dart' as p;

class AccountSession {
  final String sid;
  final String userId;
  final String cUserId;
  final String ssecurity;
  final String serviceToken;

  const AccountSession({
    this.sid = 'miconnect',
    required this.userId,
    required this.cUserId,
    required this.ssecurity,
    required this.serviceToken,
  });

  Map<String, dynamic> toJson() => {
    'sid': sid,
    'userId': userId,
    'cUserId': cUserId,
    'ssecurity': ssecurity,
    'serviceToken': serviceToken,
  };

  factory AccountSession.fromJson(Map<String, dynamic> json) => AccountSession(
    sid: json['sid'] as String? ?? '',
    userId: json['userId'] as String? ?? '',
    cUserId: json['cUserId'] as String? ?? '',
    ssecurity: json['ssecurity'] as String? ?? '',
    serviceToken: json['serviceToken'] as String? ?? '',
  );

  AccountSession copyWith({
    String? sid,
    String? userId,
    String? cUserId,
    String? ssecurity,
    String? serviceToken,
  }) => AccountSession(
    sid: sid ?? this.sid,
    userId: userId ?? this.userId,
    cUserId: cUserId ?? this.cUserId,
    ssecurity: ssecurity ?? this.ssecurity,
    serviceToken: serviceToken ?? this.serviceToken,
  );
}

class DeviceIdentity {
  final String privateKey;
  final String did;

  const DeviceIdentity({required this.privateKey, required this.did});

  Map<String, dynamic> toJson() => {'privateKey': privateKey, 'did': did};

  factory DeviceIdentity.fromJson(Map<String, dynamic> json) => DeviceIdentity(
    privateKey: json['privateKey'] as String? ?? '',
    did: json['did'] as String? ?? '',
  );
}

class SignedRequest {
  final List<int> body;
  final Uint8List key;

  const SignedRequest(this.body, this.key);
}

class QrLoginStart {
  final String qrUrl;
  final String loginUrl;
  final String lpUrl;
  final Uint8List qrImagePng;
  final int timeoutSeconds;
  final String? tips;

  const QrLoginStart({
    required this.qrUrl,
    required this.loginUrl,
    required this.lpUrl,
    required this.qrImagePng,
    required this.timeoutSeconds,
    this.tips,
  });
}

class QrPollResult {
  final Map<String, dynamic> data;
  final String raw;

  const QrPollResult(this.data, this.raw);
}

class QrLoginCompletion {
  final AccountSession session;
  final String passToken;

  const QrLoginCompletion(this.session, this.passToken);
}

class AccountClient {
  final HttpTransport http;

  AccountClient(this.http);

  static const String _ua = 'Mozilla/5.0 (X11; Linux x86_64) HyperConnect/2.0';
  static const String _serviceLoginUrl =
      'https://account.xiaomi.com/pass/serviceLogin?_locale=zh_CN&_snsNone=true&sid=miconnect&_json=true';
  static const String _apiBase = 'https://idm.api.io.mi.com/app';
  static const String _lv2Path =
      '/appgateway/miot/miconnect_server/MiconnectService/common/lv2Cert';
  static const String _deviceCertPath =
      '/appgateway/miot/miconnect_server/MiconnectService/common/lyra/getCert';

  static Map<String, dynamic> jsonResponse(List<int> bytes) {
    var data = bytes;
    const prefix = '&&&START&&&';
    final text = utf8.decode(bytes, allowMalformed: true);
    if (text.startsWith(prefix)) {
      data = utf8.encode(text.substring(prefix.length));
    }
    final decoded = jsonDecode(utf8.decode(data));
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException('Invalid account JSON response');
    }
    return decoded;
  }

  static void _checkCode(Map<String, dynamic> value) {
    final code = value['code'];
    if (code is! int) {
      throw const FormatException('Account response has no code');
    }
    if (code != 0) {
      throw FormatException(
        'Account service response code $code; details omitted',
      );
    }
  }

  static String _requireString(Map<String, dynamic> value, String key) {
    final v = value[key];
    if (v is String && v.isNotEmpty) return v;
    throw FormatException('Account response missing required field $key');
  }

  static String _decimal(Object? value) {
    if (value is int) return value.toString();
    if (value is String &&
        value.isNotEmpty &&
        value.codeUnits.every((c) => c >= 48 && c <= 57)) {
      return value;
    }
    throw const FormatException('Invalid account integer');
  }

  Future<AccountSession> loginWithPassToken({
    required String userId,
    String? cUserId,
    required String passToken,
  }) async {
    final r = await http.request(
      method: 'GET',
      url: Uri.parse(_serviceLoginUrl),
      headers: {
        'Cookie': 'userId=$userId; passToken=$passToken',
        'User-Agent': _ua,
      },
      timeout: const Duration(seconds: 15),
    );
    if (r.status != 200) {
      throw FormatException('serviceLogin HTTP status ${r.status}');
    }
    final grant = jsonResponse(r.body);
    _checkCode(grant);

    var resolvedCUid =
        grant['cUserId'] is String && (grant['cUserId'] as String).isNotEmpty
        ? grant['cUserId'] as String
        : cUserId;
    for (final (k, v) in r.cookies()) {
      if (k == 'cUserId' && v.isNotEmpty) resolvedCUid = v;
    }

    final location = _requireString(grant, 'location');
    final security = _requireString(grant, 'ssecurity');
    final nonceStr = _extractNonceRaw(r.body, grant);

    var stsUri = Uri.parse(location);
    final sign = b64Std(sha1Bytes(utf8.encode('nonce=$nonceStr&$security')));
    final query = <String, String>{
      ...stsUri.queryParameters,
      'clientSign': sign,
    };
    stsUri = stsUri.replace(queryParameters: query);

    final r2 = await http.request(
      method: 'GET',
      url: stsUri,
      headers: {'User-Agent': _ua},
      timeout: const Duration(seconds: 15),
    );
    if (r2.status != 200) {
      throw FormatException('STS HTTP status ${r2.status}');
    }
    String? serviceToken;
    for (final (k, v) in r2.cookies()) {
      if (k == 'serviceToken' && v.isNotEmpty) {
        serviceToken = v;
      } else if (k == 'cUserId' && v.isNotEmpty && resolvedCUid == null) {
        resolvedCUid = v;
      }
    }
    if (serviceToken == null) {
      throw const FormatException(
        'STS response did not set serviceToken cookie',
      );
    }
    if (resolvedCUid == null || resolvedCUid.isEmpty) {
      throw const FormatException('Missing cUserId');
    }
    final uid = grant['userId'] != null ? _decimal(grant['userId']) : userId;
    return AccountSession(
      userId: uid,
      cUserId: resolvedCUid,
      ssecurity: security,
      serviceToken: serviceToken,
    );
  }

  String _extractNonceRaw(List<int> body, Map<String, dynamic> grant) =>
      _extractNonceRawFromText(utf8.decode(body, allowMalformed: true), grant);

  String _extractNonceRawFromText(String bodyStr, Map<String, dynamic> grant) {
    final pos = bodyStr.indexOf('"nonce"');
    if (pos >= 0) {
      final rest = bodyStr.substring(pos + 7);
      final start = rest.codeUnits.indexWhere((c) => c >= 48 && c <= 57);
      if (start >= 0) {
        final end = rest.codeUnits.indexWhere((c) => c < 48 || c > 57, start);
        final digits = end < 0
            ? rest.substring(start)
            : rest.substring(start, end);
        if (digits.isNotEmpty) return digits;
      }
    }
    return _decimal(grant['nonce']);
  }

  static String _percentEncode(String value) {
    final out = StringBuffer();
    for (final b in utf8.encode(value)) {
      final unreserved =
          (b >= 48 && b <= 57) ||
          (b >= 65 && b <= 90) ||
          (b >= 97 && b <= 122) ||
          b == 45 ||
          b == 46 ||
          b == 95 ||
          b == 126;
      if (unreserved) {
        out.writeCharCode(b);
      } else {
        out.write('%${b.toRadixString(16).padLeft(2, '0').toUpperCase()}');
      }
    }
    return out.toString();
  }

  SignedRequest signedQuery({
    required String path,
    required List<int> plaintext,
    required Uint8List security,
    required Uint8List nonce,
    required String salt,
    required Uint8List iv,
  }) {
    if (nonce.length != 12 || iv.length != 12) {
      throw const FormatException('nonce and iv must be 12 bytes');
    }
    final key = sha256Bytes([...security, ...nonce]);
    final encrypted = <int>[...iv, ...aesGcmEncrypt(key, iv, plaintext)];
    final data = b64Std(encrypted);
    final input = 'POST&$path&data=$data&rc4_hash__=$salt&${b64Std(key)}';
    final signature = b64Std(sha256Bytes(utf8.encode(input)));
    final fields = <String, String>{
      '_nonce': b64Std(nonce),
      'data': data,
      'rc4_hash__': salt,
      'signature': signature,
    };
    final keys = fields.keys.toList()..sort();
    final body = keys.map((k) => '$k=${_percentEncode(fields[k]!)}').join('&');
    return SignedRequest(utf8.encode(body), key);
  }

  Future<Map<String, dynamic>> api(
    AccountSession session,
    String path,
    List<int> plaintext,
  ) async {
    final nonce = Uint8List(12);
    nonce.setAll(0, randomBytes(8));
    final minutes = DateTime.now().millisecondsSinceEpoch ~/ 60000;
    nonce.setAll(8, u32be(minutes));
    final salt = b64UrlNoPad(randomBytes(8));
    final security = b64StdDecode(session.ssecurity);
    final signed = signedQuery(
      path: path,
      plaintext: plaintext,
      security: security,
      nonce: nonce,
      salt: salt,
      iv: randomBytes(12),
    );
    final r = await http.request(
      method: 'POST',
      url: Uri.parse('$_apiBase$path'),
      headers: {
        'User-Agent': 'IDM',
        'Content-Type': 'application/x-www-form-urlencoded',
        'X-XIAOMI-PROTOCAL-FLAG': 'PROTOCAL-HTTPS',
        'MIOT-ENCRYPT-ALGORITHM': 'ENCRYPT-AES',
        'SHA-ALGORITHM': 'HASH-SHA256',
        'Cookie':
            'serviceToken=${session.serviceToken}; cUserId=${session.cUserId}',
      },
      body: signed.body,
      timeout: const Duration(seconds: 20),
    );
    if (r.status != 200) {
      throw FormatException('Certificate HTTP status ${r.status}');
    }
    List<int> plain;
    try {
      final decoded = base64.decode(ascii.decode(r.body).trim());
      if (decoded.length >= 28) {
        final iv = decoded.sublist(0, 12);
        final ct = decoded.sublist(12);
        plain = aesGcmDecrypt(signed.key, iv, ct);
      } else {
        plain = r.body;
      }
    } catch (_) {
      plain = r.body;
    }
    final result = jsonResponse(plain);
    _checkCode(result);
    return result;
  }

  static const String _qrLoginUrl =
      'https://account.xiaomi.com/longPolling/loginUrl';

  /// Starts Xiaomi account QR login for the miconnect service (no callback param).
  Future<QrLoginStart> startQrLogin() async {
    final params = <String, String>{
      '_qrsize': '480',
      'qs': '?sid=miconnect&_json=true',
      '_hasLogo': 'false',
      'sid': 'miconnect',
      'serviceParam': '',
      '_locale': 'zh_CN',
      '_dc': DateTime.now().millisecondsSinceEpoch.toString(),
    };
    final url = Uri.parse(_qrLoginUrl).replace(queryParameters: params);
    final r = await http.request(
      method: 'GET',
      url: url,
      headers: {'User-Agent': _ua, 'Referer': 'https://account.xiaomi.com/'},
      timeout: const Duration(seconds: 15),
    );
    if (r.status != 200) {
      throw FormatException('QR loginUrl HTTP status ${r.status}');
    }
    final grant = jsonResponse(r.body);
    _checkCode(grant);
    final qrUrl = _requireString(grant, 'qr');
    final lpUrl = _requireString(grant, 'lp');
    String? loginUrl;
    final rawLoginUrl = grant['loginUrl'];
    if (rawLoginUrl is String && rawLoginUrl.isNotEmpty) {
      loginUrl = rawLoginUrl;
    }
    final timeoutRaw = grant['timeout'];
    final timeoutSeconds = timeoutRaw is int
        ? timeoutRaw
        : int.tryParse(timeoutRaw?.toString() ?? '') ?? 300;
    final imgResp = await http.request(
      method: 'GET',
      url: Uri.parse(qrUrl),
      headers: {'User-Agent': _ua},
      timeout: const Duration(seconds: 15),
    );
    if (imgResp.status != 200 || imgResp.body.isEmpty) {
      throw FormatException('QR image HTTP status ${imgResp.status}');
    }
    return QrLoginStart(
      qrUrl: qrUrl,
      loginUrl: loginUrl ?? '',
      lpUrl: lpUrl,
      qrImagePng: imgResp.body,
      timeoutSeconds: timeoutSeconds,
      tips: grant['qrTips'] is String ? grant['qrTips'] as String : null,
    );
  }

  /// Performs one long-poll request. Returns null on timeout or non-200 (still pending).
  Future<QrPollResult?> pollQrLogin(
    QrLoginStart start, {
    Duration requestTimeout = const Duration(seconds: 10),
  }) async {
    try {
      final r = await http.request(
        method: 'GET',
        url: Uri.parse(start.lpUrl),
        headers: {'User-Agent': _ua, 'Referer': 'https://account.xiaomi.com/'},
        timeout: requestTimeout,
      );
      if (r.status != 200) return null;
      final raw = utf8.decode(r.body, allowMalformed: true);
      final data = jsonResponse(r.body);
      return QrPollResult(data, raw);
    } on TimeoutException {
      return null;
    }
  }

  /// Exchanges a confirmed QR long-poll payload for an authenticated session.
  Future<QrLoginCompletion> completeQrLogin(QrPollResult result) async {
    final data = result.data;
    final code = data['code'];
    if (code is int && code != 0) {
      throw FormatException('QR login rejected with code $code');
    }
    final userId = _decimal(data['userId']);
    final ssecurity = _requireString(data, 'ssecurity');
    final passToken = _requireString(data, 'passToken');
    final location = _requireString(data, 'location');
    var cUserId = data['cUserId'] is String ? data['cUserId'] as String : null;
    final nonceStr = _extractNonceRawFromText(result.raw, data);
    final sign = b64Std(sha1Bytes(utf8.encode('nonce=$nonceStr&$ssecurity')));
    var stsUri = Uri.parse(location);
    stsUri = stsUri.replace(
      queryParameters: {...stsUri.queryParameters, 'clientSign': sign},
    );
    final r2 = await http.request(
      method: 'GET',
      url: stsUri,
      headers: {'User-Agent': _ua},
      timeout: const Duration(seconds: 15),
    );
    if (r2.status != 200) {
      throw FormatException('STS HTTP status ${r2.status}');
    }
    String? serviceToken;
    for (final (k, v) in r2.cookies()) {
      if (k == 'serviceToken' && v.isNotEmpty) {
        serviceToken = v;
      } else if (k == 'cUserId' &&
          v.isNotEmpty &&
          (cUserId == null || cUserId.isEmpty)) {
        cUserId = v;
      }
    }
    if (serviceToken == null) {
      throw const FormatException(
        'STS response did not set serviceToken cookie',
      );
    }
    if (cUserId == null || cUserId.isEmpty) {
      throw const FormatException('Missing cUserId');
    }
    return QrLoginCompletion(
      AccountSession(
        userId: userId,
        cUserId: cUserId,
        ssecurity: ssecurity,
        serviceToken: serviceToken,
      ),
      passToken,
    );
  }

  Future<void> accountCertificate(
    AccountSession session,
    String outputPath,
  ) async {
    final result = await api(session, _lv2Path, utf8.encode('{}\n'));
    final cert = _requireString(
      result['result'] as Map<String, dynamic>,
      'cert',
    );
    await privateSaveString(outputPath, cert);
  }

  Future<String> deviceCsr(
    DeviceIdentity identity,
    String userId, {
    int deviceType = xiaomiDeviceTypePc,
  }) async {
    final keyBytes = b64StdDecode(identity.privateKey);
    return deviceCsrPem(keyBytes, identity.did, userId, deviceType: deviceType);
  }

  Future<DeviceIdentity> loadOrCreateDeviceIdentity(String dataDir) async {
    final path = p.join(dataDir, 'device.json');
    final existing = await readFileStringIfExists(path);
    if (existing != null) {
      final decoded = jsonDecode(existing);
      if (decoded is Map<String, dynamic>) {
        return DeviceIdentity.fromJson(decoded);
      }
      throw const FormatException('Invalid device.json');
    }
    final kp = generateP256KeyPair();
    final identity = DeviceIdentity(
      privateKey: b64Std(kp.privateKey),
      did: b64UrlNoPad(randomBytes(4)),
    );
    await privateSaveString(path, jsonEncode(identity.toJson()));
    return identity;
  }

  Future<void> deviceCertificate(
    AccountSession session,
    String directory, {
    int deviceType = xiaomiDeviceTypePc,
  }) async {
    final identity = await loadOrCreateDeviceIdentity(directory);
    final csr = await deviceCsr(
      identity,
      session.userId,
      deviceType: deviceType,
    );
    await privateSaveString(p.join(directory, 'device.csr'), csr);
    final body = utf8.encode(
      '${jsonEncode({'did': identity.did, 'deviceType': deviceType, 'csr': csr, 'uniDid': '', 'preDid': '', 'preUid': 0})}\n',
    );
    final result = await api(session, _deviceCertPath, body);
    final cert = _requireString(
      result['result'] as Map<String, dynamic>,
      'cert',
    );
    await privateSaveString(p.join(directory, 'device-cert.pem'), cert);
  }

  Future<AccountSession?> readSession(String path) async {
    final raw = await readFileStringIfExists(path);
    if (raw == null) return null;
    final decoded = jsonDecode(raw);
    if (decoded is! Map<String, dynamic>) return null;
    final session = AccountSession.fromJson(decoded);
    if (session.sid != 'miconnect' || session.userId.isEmpty) return null;
    return session;
  }
}
