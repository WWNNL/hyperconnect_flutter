import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../core/bytes.dart';
import '../core/crypto.dart';

const int clipboardPeerPort = 45654;
const String clipboardPeerMulticast = '239.255.77.88';
const int clipboardPeerMaxImageBytes = 32 * 1024 * 1024;

/// LAN clipboard relay between HyperConnect Flutter instances on the same
/// Xiaomi account. Text is encrypted with a key derived from the shared
/// account certificate (lv2-cert.pem), so peers must be logged into the same
/// account to decrypt it.
class _PeerImageOffer {
  final String fileName;
  final String mime;
  final Uint8List bytes;
  _PeerImageOffer(this.fileName, this.mime, this.bytes);
}

class ClipboardPeerService {
  final List<int> _key;
  String deviceName;
  final void Function(String text) onRemoteText;
  final void Function(String fileName, String mime, Uint8List bytes)?
  onRemoteImage;
  final int port;
  RawDatagramSocket? _socket;
  StreamSubscription<RawSocketEvent>? _sub;
  Timer? _announceTimer;
  bool _started = false;
  bool _disposed = false;
  final String peerId = hexLower(randomBytes(8));
  final Set<String> _seen = {};
  final List<String> _seenOrder = [];
  String? _lastSourceAddress;

  ServerSocket? _tcpServer;
  int? _tcpPort;
  final Map<String, _PeerImageOffer> _imageOffers = {};
  final List<String> _imageOfferOrder = [];

  ClipboardPeerService({
    required List<int> key,
    required this.deviceName,
    required this.onRemoteText,
    this.onRemoteImage,
    this.port = clipboardPeerPort,
  }) : _key = Uint8List.fromList(key);

  String get id => peerId;

  void updateDeviceName(String name) {
    if (name.isEmpty || name == deviceName) return;
    deviceName = name;
    _sendHello();
  }

  Future<void> start() async {
    if (_started || _disposed) return;
    _started = true;
    try {
      RawDatagramSocket socket;
      try {
        socket = await RawDatagramSocket.bind(
          InternetAddress.anyIPv4,
          port,
          reuseAddress: true,
          reusePort: !Platform.isWindows,
        );
      } catch (_) {
        socket = await RawDatagramSocket.bind(
          InternetAddress.anyIPv4,
          port,
          reuseAddress: true,
          reusePort: false,
        );
      }
      socket.broadcastEnabled = true;
      _socket = socket;
      // Join multicast group on every IPv4 interface (best effort).
      try {
        final interfaces = await NetworkInterface.list(
          type: InternetAddressType.IPv4,
          includeLoopback: false,
        );
        final group = InternetAddress(clipboardPeerMulticast);
        for (final iface in interfaces) {
          try {
            socket.joinMulticast(group, iface);
          } catch (_) {}
        }
      } catch (_) {}
      _sub = socket.listen((event) {
        if (event == RawSocketEvent.read) {
          while (true) {
            final d = socket.receive();
            if (d == null) break;
            _lastSourceAddress = d.address.address;
            _onDatagram(d.data);
          }
        }
      });
      try {
        final tcp = await ServerSocket.bind(InternetAddress.anyIPv4, 0);
        _tcpServer = tcp;
        _tcpPort = tcp.port;
        tcp.listen(_handleTcpClient);
      } catch (_) {}
      // Periodic hello helps peers know we exist, but clipboard packets are
      // broadcast directly without requiring discovery first.
      _announceTimer = Timer.periodic(
        const Duration(seconds: 15),
        (_) => _sendHello(),
      );
      _sendHello();
    } catch (_) {
      _socket = null;
    }
  }

  void _sendPacket(Map<String, dynamic> payload) {
    final socket = _socket;
    if (socket == null || _disposed) return;
    final data = Uint8List.fromList(utf8.encode(jsonEncode(payload)));
    try {
      socket.send(data, InternetAddress('255.255.255.255'), port);
    } catch (_) {}
    try {
      socket.send(data, InternetAddress(clipboardPeerMulticast), port);
    } catch (_) {}
  }

  void _sendHello() {
    _sendPacket({'hc': 1, 't': 'hello', 'from': peerId, 'name': deviceName});
  }

  void broadcastText(String text) {
    if (text.isEmpty || utf8.encode(text).length > 3072) return;
    final iv = randomBytes(12);
    final plain = utf8.encode(jsonEncode({'text': text}));
    final sealed = aesGcmEncrypt(_key, iv, plain);
    final data = base64.encode([...iv, ...sealed]);
    final msgId = hexLower(randomBytes(12));
    final packet = {
      'hc': 1,
      't': 'clip',
      'from': peerId,
      'name': deviceName,
      'msg': msgId,
      'data': data,
    };
    _sendPacket(packet);
    // Duplicate once as cheap loss protection; receivers dedup by msg id.
    Timer(const Duration(milliseconds: 120), () {
      if (!_disposed) _sendPacket(packet);
    });
  }

  void _remember(String msgId) {
    if (!_seen.add(msgId)) return;
    _seenOrder.add(msgId);
    if (_seenOrder.length > 512) {
      final oldest = _seenOrder.removeAt(0);
      _seen.remove(oldest);
    }
  }

  void _onDatagram(Uint8List data) {
    if (data.isEmpty || data.length > 8192) return;
    Map<String, dynamic> msg;
    try {
      final decoded = jsonDecode(utf8.decode(data));
      if (decoded is! Map<String, dynamic>) return;
      msg = decoded;
    } catch (_) {
      return;
    }
    if (msg['hc'] != 1) return;
    final from = msg['from'];
    if (from is! String || from == peerId) return;
    final type = msg['t'];
    if (type == 'hello') return;
    if (type == 'img') {
      final msgId = msg['msg'];
      final port = msg['port'];
      if (msgId is! String || port is! int) return;
      if (_seen.contains(msgId)) return;
      _remember(msgId);
      final host = _lastSourceAddress;
      if (host != null) {
        stderr.writeln(
          '[hyperconnect] clipboard image offer ${msg['fileName']} from $host:$port',
        );
        unawaited(_fetchImage(host, port, msgId));
      }
      return;
    }
    if (type != 'clip') return;
    final msgId = msg['msg'];
    final dataB64 = msg['data'];
    if (msgId is! String || dataB64 is! String) return;
    if (_seen.contains(msgId)) return;
    _remember(msgId);
    try {
      final raw = base64.decode(dataB64);
      if (raw.length < 28) return;
      final plain = aesGcmDecrypt(_key, raw.sublist(0, 12), raw.sublist(12));
      final decoded = jsonDecode(utf8.decode(plain));
      if (decoded is! Map<String, dynamic>) return;
      final text = decoded['text'];
      if (text is! String || text.isEmpty) return;
      if (utf8.encode(text).length > 3072) return;
      onRemoteText(text);
    } catch (_) {
      // Wrong account key or malformed packet: ignore.
    }
  }

  Uint8List _sealJson(Map<String, dynamic> payload) {
    final iv = randomBytes(12);
    final plain = utf8.encode(jsonEncode(payload));
    final sealed = aesGcmEncrypt(_key, iv, plain);
    final frame = Uint8List(4 + 12 + sealed.length);
    frame.setAll(0, u32be(12 + sealed.length));
    frame.setAll(4, iv);
    frame.setAll(16, sealed);
    return frame;
  }

  Map<String, dynamic>? _openJson(List<int> frame) {
    if (frame.length < 28) return null;
    try {
      final plain = aesGcmDecrypt(
        _key,
        frame.sublist(0, 12),
        frame.sublist(12),
      );
      final decoded = jsonDecode(utf8.decode(plain));
      if (decoded is Map<String, dynamic>) return decoded;
    } catch (_) {}
    return null;
  }

  Future<Uint8List?> _readFrame(Stream<List<int>> stream) async {
    final buffer = <int>[];
    try {
      await for (final chunk in stream.timeout(const Duration(seconds: 30))) {
        buffer.addAll(chunk);
        if (buffer.length < 4) continue;
        final len =
            (buffer[0] << 24) |
            (buffer[1] << 16) |
            (buffer[2] << 8) |
            buffer[3];
        if (len < 28 || len > clipboardPeerMaxImageBytes + 1024 * 1024)
          return null;
        if (buffer.length >= 4 + len) {
          return Uint8List.fromList(buffer.sublist(4, 4 + len));
        }
      }
    } catch (_) {}
    return null;
  }

  void broadcastImage(String fileName, String mime, Uint8List bytes) {
    final tcpPort = _tcpPort;
    if (tcpPort == null ||
        bytes.isEmpty ||
        bytes.length > clipboardPeerMaxImageBytes)
      return;
    final msgId = hexLower(randomBytes(12));
    _imageOffers[msgId] = _PeerImageOffer(
      fileName,
      mime,
      Uint8List.fromList(bytes),
    );
    _imageOfferOrder.add(msgId);
    while (_imageOfferOrder.length > 8) {
      _imageOffers.remove(_imageOfferOrder.removeAt(0));
    }
    final packet = {
      'hc': 1,
      't': 'img',
      'from': peerId,
      'name': deviceName,
      'msg': msgId,
      'port': tcpPort,
      'fileName': fileName,
      'mime': mime,
      'size': bytes.length,
    };
    _sendPacket(packet);
    Timer(const Duration(milliseconds: 120), () {
      if (!_disposed) _sendPacket(packet);
    });
  }

  Future<void> _fetchImage(String host, int port, String msgId) async {
    Socket? socket;
    try {
      socket = await Socket.connect(
        host,
        port,
        timeout: const Duration(seconds: 5),
      );
      socket.add(_sealJson({'hc': 1, 't': 'get', 'msg': msgId}));
      await socket.flush();
      final frame = await _readFrame(socket);
      if (frame == null) return;
      final resp = _openJson(frame);
      if (resp == null) return;
      final fileName = resp['fileName'];
      final mime = resp['mime'];
      final data = resp['data'];
      if (fileName is! String || mime is! String || data is! String) return;
      final bytes = base64.decode(data);
      if (bytes.isEmpty || bytes.length > clipboardPeerMaxImageBytes) return;
      onRemoteImage?.call(fileName, mime, Uint8List.fromList(bytes));
    } catch (e) {
      stderr.writeln(
        '[hyperconnect] clipboard image fetch from $host:$port failed: $e',
      );
    } finally {
      try {
        socket?.destroy();
      } catch (_) {}
    }
  }

  Future<void> _handleTcpClient(Socket socket) async {
    try {
      final frame = await _readFrame(socket);
      if (frame == null) return;
      final req = _openJson(frame);
      if (req == null || req['hc'] != 1 || req['t'] != 'get') return;
      final msgId = req['msg'];
      if (msgId is! String) return;
      final offer = _imageOffers[msgId];
      if (offer == null) return;
      final resp = _sealJson({
        'fileName': offer.fileName,
        'mime': offer.mime,
        'data': base64.encode(offer.bytes),
      });
      socket.add(resp);
      await socket.flush();
    } catch (_) {
    } finally {
      try {
        socket.destroy();
      } catch (_) {}
    }
  }

  Future<void> stop() async {
    _disposed = true;
    _announceTimer?.cancel();
    _announceTimer = null;
    await _sub?.cancel();
    _sub = null;
    try {
      _socket?.close();
    } catch (_) {}
    _socket = null;
    try {
      await _tcpServer?.close();
    } catch (_) {}
    _tcpServer = null;
  }
}
