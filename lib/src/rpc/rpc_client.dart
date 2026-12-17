import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../core/bytes.dart';

class RpcRemoteError implements Exception {
  final int code;
  final String message;
  const RpcRemoteError(this.code, this.message);
  @override
  String toString() => 'RPC error $code: $message';
}

class RpcClient {
  final Socket _socket;
  final Map<int, Completer<dynamic>> _pending = {};
  final _events = StreamController<Map<String, dynamic>>.broadcast();
  final List<int> _buffer = [];
  int _nextId = 1;
  bool _closed = false;

  RpcClient._(this._socket) {
    _socket.listen(
      (data) {
        _buffer.addAll(data);
        _drain();
      },
      onDone: () {
        _closed = true;
        for (final c in _pending.values) {
          if (!c.isCompleted) {
            c.completeError(const RpcRemoteError(-32000, 'connection closed'));
          }
        }
        _pending.clear();
        if (!_events.isClosed) _events.close();
      },
      onError: (_) {
        _closed = true;
      },
      cancelOnError: false,
    );
  }

  static Future<RpcClient> connect(String socketPath) async {
    if (socketPath.startsWith('127.0.0.1:') ||
        socketPath.startsWith('localhost:') ||
        Platform.isWindows) {
      final idx = socketPath.lastIndexOf(':');
      final host = idx > 0 ? socketPath.substring(0, idx) : '127.0.0.1';
      final port = idx > 0 ? int.parse(socketPath.substring(idx + 1)) : 0;
      final socket = await Socket.connect(host, port);
      return RpcClient._(socket);
    }
    final address = InternetAddress(socketPath, type: InternetAddressType.unix);
    final socket = await Socket.connect(address, 0);
    return RpcClient._(socket);
  }

  Stream<Map<String, dynamic>> get events => _events.stream;

  bool get isClosed => _closed;

  void _drain() {
    while (_buffer.length >= 4) {
      final len = readU32be(_buffer, 0);
      if (len <= 0 || len > 16 * 1024 * 1024) {
        _socket.destroy();
        return;
      }
      if (_buffer.length < 4 + len) return;
      final body = Uint8List.fromList(_buffer.sublist(4, 4 + len));
      _buffer.removeRange(0, 4 + len);
      Map<String, dynamic> decoded;
      try {
        decoded = jsonDecode(utf8.decode(body)) as Map<String, dynamic>;
      } catch (_) {
        continue;
      }
      final id = decoded['id'];
      if (id is int && _pending.containsKey(id)) {
        final completer = _pending.remove(id)!;
        if (decoded.containsKey('error') && decoded['error'] is Map) {
          final err = decoded['error'] as Map;
          completer.completeError(
            RpcRemoteError(
              (err['code'] as num?)?.toInt() ?? -32000,
              err['message']?.toString() ?? 'error',
            ),
          );
        } else {
          completer.complete(decoded['result']);
        }
      } else if (decoded['method'] is String) {
        if (!_events.isClosed) {
          _events.add({
            'method': decoded['method'],
            'params': decoded['params'],
          });
        }
      }
    }
  }

  Future<dynamic> call(
    String method, [
    Map<String, dynamic> params = const {},
  ]) {
    if (_closed) {
      return Future.error(const RpcRemoteError(-32000, 'connection closed'));
    }
    final id = _nextId++;
    final completer = Completer<dynamic>();
    _pending[id] = completer;
    final payload = utf8.encode(
      jsonEncode({
        'jsonrpc': '2.0',
        'id': id,
        'method': method,
        'params': params,
      }),
    );
    final frame = Uint8List(4 + payload.length);
    frame.setAll(0, u32be(payload.length));
    frame.setAll(4, payload);
    try {
      _socket.add(frame);
    } catch (e) {
      _pending.remove(id);
      return Future.error(RpcRemoteError(-32000, e.toString()));
    }
    return completer.future;
  }

  Future<void> close() async {
    _closed = true;
    try {
      await _socket.close();
    } catch (_) {}
    try {
      if (!_events.isClosed) await _events.close();
    } catch (_) {}
    _socket.destroy();
  }
}
