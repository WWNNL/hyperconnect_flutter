import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../core/bytes.dart';

class RpcError implements Exception {
  final int code;
  final String message;
  const RpcError(this.code, this.message);
  @override
  String toString() => '$code: $message';
}

typedef RpcHandler = Future<dynamic> Function(
  String method,
  Map<String, dynamic> params,
);

class _RpcClientConn {
  final Socket socket;
  Uint8List _buffer = Uint8List(0);

  _RpcClientConn(this.socket);

  void addBytes(List<int> data) {
    final merged = Uint8List(_buffer.length + data.length);
    merged.setAll(0, _buffer);
    merged.setAll(_buffer.length, data);
    _buffer = merged;
  }
}

const int rpcMaxFrame = 16 * 1024 * 1024;

/// JSON-RPC 2.0 server over a Unix domain socket using 4-byte big-endian length framing.
class RpcServer {
  String socketPath;
  final RpcHandler handler;
  ServerSocket? _server;
  final Set<_RpcClientConn> _clients = {};

  RpcServer({required this.socketPath, required this.handler});

  bool get isRunning => _server != null;

  Future<void> start() async {
    if (Platform.isWindows) {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      _server = server;
      socketPath = '127.0.0.1:${server.port}';
      server.listen(_accept);
      return;
    }
    final file = File(socketPath);
    if (await file.exists()) {
      try {
        await file.delete();
      } catch (_) {}
    }
    final addr = InternetAddress(socketPath, type: InternetAddressType.unix);
    _server = await ServerSocket.bind(addr, 0);
    try {
      await Process.run('chmod', ['600', socketPath]);
    } catch (_) {}
    _server!.listen(_accept);
  }

  void _accept(Socket socket) {
    final conn = _RpcClientConn(socket);
    _clients.add(conn);
    socket.listen(
      (data) {
        conn.addBytes(data);
        _drain(conn);
      },
      onDone: () {
        _clients.remove(conn);
        socket.destroy();
      },
      onError: (_) {
        _clients.remove(conn);
        socket.destroy();
      },
      cancelOnError: true,
    );
  }

  void _drain(_RpcClientConn conn) {
    while (conn._buffer.length >= 4) {
      final len = readU32be(conn._buffer, 0);
      if (len <= 0 || len > rpcMaxFrame) {
        _clients.remove(conn);
        conn.socket.destroy();
        return;
      }
      if (conn._buffer.length < 4 + len) return;
      final body = conn._buffer.sublist(4, 4 + len);
      conn._buffer = conn._buffer.sublist(4 + len);
      _handleFrame(conn, body);
    }
  }

  Future<void> _handleFrame(_RpcClientConn conn, Uint8List body) async {
    Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(body));
    } catch (_) {
      return;
    }
    if (decoded is! Map<String, dynamic>) return;
    final id = decoded['id'];
    final method = decoded['method'];
    if (id == null || method is! String) return;
    final rawParams = decoded['params'];
    final params = rawParams is Map<String, dynamic>
        ? rawParams
        : <String, dynamic>{};
    Map<String, dynamic> response;
    try {
      final result = await handler(method, params);
      response = {
        'jsonrpc': '2.0',
        'id': id,
        'result': result ?? <String, dynamic>{},
      };
    } on RpcError catch (e) {
      response = {
        'jsonrpc': '2.0',
        'id': id,
        'error': {'code': e.code, 'message': e.message},
      };
    } catch (e) {
      response = {
        'jsonrpc': '2.0',
        'id': id,
        'error': {'code': -32000, 'message': e.toString()},
      };
    }
    _send(conn, response);
  }

  void _send(_RpcClientConn conn, Map<String, dynamic> payload) {
    final bytes = Uint8List.fromList(utf8.encode(jsonEncode(payload)));
    final frame = Uint8List(4 + bytes.length);
    frame.setAll(0, u32be(bytes.length));
    frame.setAll(4, bytes);
    try {
      conn.socket.add(frame);
    } catch (_) {
      _clients.remove(conn);
      conn.socket.destroy();
    }
  }

  void emit(String method, Map<String, dynamic> params) {
    final payload = {
      'jsonrpc': '2.0',
      'method': method,
      'params': params,
    };
    for (final conn in List<_RpcClientConn>.of(_clients)) {
      _send(conn, payload);
    }
  }

  Future<void> stop() async {
    for (final conn in List<_RpcClientConn>.of(_clients)) {
      try {
        conn.socket.destroy();
      } catch (_) {}
    }
    _clients.clear();
    await _server?.close();
    _server = null;
    if (Platform.isWindows) return;
    final file = File(socketPath);
    if (await file.exists()) {
      try {
        await file.delete();
      } catch (_) {}
    }
  }
}
