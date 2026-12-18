import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../core/der.dart';
import '../core/device_types.dart';
import '../core/http_client.dart';
import '../core/private_store.dart';
import 'account_client.dart';

class AccountManager {
  final String dataDir;
  final AccountClient client;
  final _events = StreamController<Map<String, dynamic>>.broadcast();

  bool privacyAgreed = true;
  bool loggedIn = false;
  String? userId;
  String? cUserId;
  String? passToken;
  String? nickName;
  int deviceType = xiaomiDeviceTypePc;
  AccountSession? session;
  bool certsReady = false;
  String? certsError;
  bool needsCertificateReissue = false;
  bool _enrolling = false;

  AccountManager({
    required this.dataDir,
    HttpTransport? http,
    AccountClient? client,
  }) : client = client ?? AccountClient(http ?? IoHttpTransport());

  Stream<Map<String, dynamic>> get statusChanges => _events.stream;

  String? get displayName => nickName ?? userId;

  bool get isReady =>
      privacyAgreed && loggedIn && certsReady && session != null;

  Map<String, dynamic> statusJson() => {
    'loggedIn': loggedIn,
    'userId': userId,
    'cUserId': cUserId,
    'displayName': displayName,
    'tokenAvailable': certsReady,
    'certsReady': certsReady,
    'certsError': certsError,
    'nickName': nickName,
    'hasPassToken': passToken != null && passToken!.isNotEmpty,
    'deviceType': deviceType,
  };

  void _emit() {
    if (!_events.isClosed) _events.add(statusJson());
  }

  String get _sessionPath => p.join(dataDir, 'session.json');
  String get _passTokenPath => p.join(dataDir, 'pass-token.txt');
  String get _deviceTypePath => p.join(dataDir, 'device-type.txt');

  Future<void> _persistPassToken() async {
    final token = passToken;
    if (token == null || token.isEmpty) return;
    try {
      await privateSaveString(_passTokenPath, token);
    } catch (_) {}
  }

  /// Restores a previously enrolled session from disk (no network calls).
  Future<bool> restoreCachedSession() async {
    try {
      final cached = await client.readSession(_sessionPath);
      if (cached == null || cached.userId.isEmpty) return false;
      final hasCerts =
          await File(p.join(dataDir, 'lv2-cert.pem')).exists() &&
          await File(p.join(dataDir, 'device-cert.pem')).exists();
      if (!hasCerts) return false;
      loggedIn = true;
      userId = cached.userId;
      cUserId = cached.cUserId;
      session = cached;
      try {
        final savedToken = await readFileStringIfExists(_passTokenPath);
        if (savedToken != null && savedToken.trim().isNotEmpty) {
          passToken = savedToken.trim();
        }
      } catch (_) {}
      int? savedType;
      try {
        final saved = await readFileStringIfExists(_deviceTypePath);
        savedType = saved == null ? null : int.tryParse(saved.trim());
      } catch (_) {}
      int? certType;
      var certTypeParsed = false;
      try {
        final certPem = await readFileStringIfExists(
          p.join(dataDir, 'device-cert.pem'),
        );
        if (certPem != null) {
          final cert = parseX509Pem(certPem);
          if (cert.commonNames.length == 1) {
            final parts = cert.commonNames.single.split('.');
            if (parts.length == 4) {
              final parsed = int.tryParse(parts[3]);
              if (parsed != null) {
                certType = parsed;
                certTypeParsed = true;
              }
            }
          }
        }
      } catch (_) {}
      final savedSupported =
          savedType != null && supportedXiaomiDeviceTypes.contains(savedType);
      final certSupported =
          certType != null && supportedXiaomiDeviceTypes.contains(certType);
      var needsReissue = false;
      var typeChanged = false;
      if (savedSupported) {
        deviceType = savedType;
      } else if (certSupported) {
        deviceType = certType;
        typeChanged = true;
      } else {
        deviceType = xiaomiDeviceTypePc;
        if (savedType != null || certType != null) {
          typeChanged = true;
          needsReissue = true;
        }
      }
      if (certTypeParsed && (!certSupported || certType != deviceType)) {
        needsReissue = true;
      }
      if (typeChanged) {
        try {
          await privateSaveString(_deviceTypePath, '$deviceType');
        } catch (_) {}
      }
      needsCertificateReissue = needsReissue;
      certsReady = !needsReissue;
      certsError = needsReissue ? '设备类型已更新，正在重新签发证书' : null;
      _emit();
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<void> syncAccount({
    required bool loggedIn,
    String? userId,
    String? cUserId,
    String? passToken,
    String? nickName,
  }) async {
    if (!loggedIn) {
      await logout();
      return;
    }
    final uid = userId ?? this.userId;
    final token = passToken ?? this.passToken;
    if (uid == null || uid.isEmpty || token == null || token.isEmpty) {
      certsError = 'Missing userId or passToken';
      certsReady = false;
      _emit();
      return;
    }
    final credentialsChanged =
        uid != this.userId ||
        token != this.passToken ||
        cUserId != this.cUserId;
    this.loggedIn = true;
    this.userId = uid;
    this.cUserId = cUserId ?? this.cUserId;
    this.passToken = token;
    if (nickName != null) this.nickName = nickName;
    await _persistPassToken();
    if (!credentialsChanged && certsReady && session != null) {
      _emit();
      return;
    }
    await _enroll();
  }

  Future<void> logout() async {
    loggedIn = false;
    userId = null;
    cUserId = null;
    passToken = null;
    nickName = null;
    session = null;
    certsReady = false;
    certsError = null;
    try {
      final tokenFile = File(_passTokenPath);
      if (await tokenFile.exists()) await tokenFile.delete();
    } catch (_) {}
    _emit();
  }

  /// Completes login from a scanned QR code using the STS session directly.
  Future<void> completeQrLogin({
    required AccountSession session,
    String? passToken,
    String? nickName,
  }) async {
    loggedIn = true;
    userId = session.userId;
    cUserId = session.cUserId;
    if (passToken != null && passToken.isNotEmpty) this.passToken = passToken;
    if (nickName != null && nickName.isNotEmpty) this.nickName = nickName;
    await _persistPassToken();
    await _enroll(prebuiltSession: session, force: true);
  }

  Future<void> refreshCertificates() async {
    if (!loggedIn || userId == null) {
      throw StateError('尚未登录，无法刷新证书');
    }
    await _enroll(force: true);
    if (!certsReady) {
      throw StateError(certsError ?? '刷新证书失败');
    }
  }

  /// Re-issues certificates when a legacy/unsupported device type was
  /// previously persisted (for example type 3/5) so peers can discover us.
  Future<void> reissueCertificatesIfNeeded() async {
    if (!needsCertificateReissue || !loggedIn) return;
    await _enroll(force: true);
  }

  Future<void> setDeviceType(int type) async {
    if (!supportedXiaomiDeviceTypes.contains(type)) {
      throw const FormatException('不支持的设备类型');
    }
    if (type == deviceType) return;
    final previous = deviceType;
    deviceType = type;
    await privateSaveString(_deviceTypePath, '$type');
    _emit();
    if (!loggedIn) return;
    await _enroll(force: true);
    if (!certsReady) {
      final error = certsError ?? '重新签发证书失败';
      deviceType = previous;
      try {
        await privateSaveString(_deviceTypePath, '$previous');
      } catch (_) {}
      await _enroll(force: true);
      throw StateError(error);
    }
  }

  Future<void> _enroll({
    bool force = false,
    AccountSession? prebuiltSession,
  }) async {
    if (_enrolling) return;
    _enrolling = true;
    try {
      certsError = null;
      if (!force) {
        AccountSession? cached;
        try {
          cached = await client.readSession(_sessionPath);
        } catch (_) {
          cached = null;
        }
        if (cached != null && cached.userId == userId) {
          final hasCerts =
              await File(p.join(dataDir, 'lv2-cert.pem')).exists() &&
              await File(p.join(dataDir, 'device-cert.pem')).exists();
          if (!hasCerts) cached = null;
        }
        if (cached != null) {
          session = cached;
          certsReady = true;
          certsError = null;
          _emit();
          return;
        }
      }
      AccountSession credential;
      if (prebuiltSession != null) {
        credential = prebuiltSession;
      } else if (passToken != null && passToken!.isNotEmpty) {
        credential = await client.loginWithPassToken(
          userId: userId!,
          cUserId: cUserId,
          passToken: passToken!,
        );
      } else {
        // QR login sessions do not always keep a passToken across restarts.
        // Refresh can reuse the cached serviceToken/ssecurity to re-issue certs.
        AccountSession? cached = session;
        if (cached == null) {
          try {
            cached = await client.readSession(_sessionPath);
          } catch (_) {
            cached = null;
          }
        }
        if (cached == null || cached.userId != userId) {
          throw StateError('登录凭证不可用，请重新扫码登录');
        }
        credential = cached;
      }
      await client.accountCertificate(
        credential,
        p.join(dataDir, 'lv2-cert.pem'),
      );
      await client.deviceCertificate(
        credential,
        dataDir,
        deviceType: deviceType,
      );
      await privateSaveString(_sessionPath, jsonEncode(credential.toJson()));
      session = credential;
      certsReady = true;
      certsError = null;
      needsCertificateReissue = false;
      _emit();
    } catch (e) {
      certsReady = false;
      certsError = e.toString();
      _emit();
    } finally {
      _enrolling = false;
    }
  }

  Future<void> dispose() async {
    await _events.close();
  }
}
