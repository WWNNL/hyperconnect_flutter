import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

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
  AccountSession? session;
  bool certsReady = false;
  String? certsError;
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
  };

  void _emit() {
    if (!_events.isClosed) _events.add(statusJson());
  }

  String get _sessionPath => p.join(dataDir, 'session.json');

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
      certsReady = true;
      certsError = null;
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
    await _enroll(prebuiltSession: session, force: true);
  }

  Future<void> refreshCertificates() async {
    if (!loggedIn || userId == null || passToken == null) {
      throw StateError('Not logged in');
    }
    await _enroll(force: true);
  }

  Future<void> _enroll({
    bool force = false,
    AccountSession? prebuiltSession,
  }) async {
    if (_enrolling) return;
    _enrolling = true;
    try {
      certsError = null;
      AccountSession? cached;
      if (!force) {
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
      }
      if (cached != null) {
        session = cached;
        certsReady = true;
        certsError = null;
        _emit();
        return;
      }
      final fresh =
          prebuiltSession ??
          await client.loginWithPassToken(
            userId: userId!,
            cUserId: cUserId,
            passToken: passToken!,
          );
      await client.accountCertificate(fresh, p.join(dataDir, 'lv2-cert.pem'));
      await client.deviceCertificate(fresh, dataDir);
      await privateSaveString(_sessionPath, jsonEncode(fresh.toJson()));
      session = fresh;
      certsReady = true;
      certsError = null;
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
