import 'dart:async';

import '../core/bytes.dart';
import 'account_client.dart';
import 'account_manager.dart';

class _ActiveQr {
  final QrLoginStart start;
  final DateTime expiresAt;
  bool cancelled = false;
  _ActiveQr(this.start, this.expiresAt);
}

/// Drives the multi-step Xiaomi QR login flow for RPC/UI clients.
class QrLoginCoordinator {
  final AccountClient client;
  final AccountManager account;
  final DateTime Function() _now;
  final Map<String, _ActiveQr> _active = {};

  QrLoginCoordinator({
    required this.client,
    required this.account,
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now;

  int get activeCount => _active.length;

  Future<Map<String, dynamic>> start() async {
    final start = await client.startQrLogin();
    final id = hexLower(randomBytes(8));
    _active[id] = _ActiveQr(
      start,
      _now().add(Duration(seconds: start.timeoutSeconds)),
    );
    return {
      'sessionId': id,
      'qrImageBase64': b64Std(start.qrImagePng),
      'mime': 'image/png',
      'loginUrl': start.loginUrl,
      'timeoutSeconds': start.timeoutSeconds,
      'tips': start.tips,
    };
  }

  Future<Map<String, dynamic>> poll(
    String sessionId, {
    Duration requestTimeout = const Duration(seconds: 10),
  }) async {
    final active = _active[sessionId];
    if (active == null) return {'status': 'expired'};
    if (active.cancelled) {
      _active.remove(sessionId);
      return {'status': 'cancelled'};
    }
    final remaining = active.expiresAt.difference(_now());
    if (remaining <= Duration.zero) {
      _active.remove(sessionId);
      return {'status': 'expired'};
    }
    final timeout = remaining < requestTimeout ? remaining : requestTimeout;
    final result = await client.pollQrLogin(
      active.start,
      requestTimeout: timeout,
    );
    if (active.cancelled) {
      _active.remove(sessionId);
      return {'status': 'cancelled'};
    }
    if (result == null) {
      if (_now().isAfter(active.expiresAt)) {
        _active.remove(sessionId);
        return {'status': 'expired'};
      }
      return {'status': 'pending'};
    }
    final code = result.data['code'];
    if (code is int && code != 0) {
      _active.remove(sessionId);
      return {
        'status': 'error',
        'message':
            result.data['desc']?.toString() ?? 'QR login failed (code $code)',
      };
    }
    if (!result.data.containsKey('location')) {
      return {'status': 'pending'};
    }
    try {
      final completion = await client.completeQrLogin(result);
      await account.completeQrLogin(
        session: completion.session,
        passToken: completion.passToken,
      );
      _active.remove(sessionId);
      return {'status': 'confirmed', 'account': account.statusJson()};
    } catch (e) {
      _active.remove(sessionId);
      return {'status': 'error', 'message': e.toString()};
    }
  }

  void cancel(String sessionId) {
    final active = _active[sessionId];
    if (active != null) {
      active.cancelled = true;
    }
  }

  void dispose() {
    for (final active in _active.values) {
      active.cancelled = true;
    }
    _active.clear();
  }
}
