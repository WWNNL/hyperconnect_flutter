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

class _PeerRecord {
  final String id;
  String address;
  String name;
  DateTime lastSeen;
  _PeerRecord(this.id, this.address, this.name) : lastSeen = DateTime.now();
}

class ClipboardPeerService {
  final List<int> _key;
  String deviceName;
  final void Function(String text) onRemoteText;
  final void Function(String fileName, String mime, Uint8List bytes)?
  onRemoteImage;
  final Map<String, dynamic> Function()? statusProvider;
  final int port;
  RawDatagramSocket? _socket;
  StreamSubscription<RawSocketEvent>? _sub;
  Timer? _announceTimer;
  bool _started = false;
  bool _disposed = false;
  final String peerId = hexLower(randomBytes(8));
  final Set<String> _seen = {};
  final List<String> _seenOrder = [];
  final Map<String, _PeerRecord> _peers = {};
  final Map<String, String> _lastPeerStatus = {};
  final Set<String> _loggedDecryptErrors = {};
  bool _loggedSendError = false;

  ServerSocket? _tcpServer;
  int? _tcpPort;
  final Map<String, _PeerImageOffer> _imageOffers = {};
  final List<String> _imageOfferOrder = [];

  ClipboardPeerService({
    required List<int> key,
    required this.deviceName,
    required this.onRemoteText,
    this.onRemoteImage,
    this.statusProvider,
    this.port = clipboardPeerPort,
  }) : _key = Uint8List.fromList(key);

  String get id => peerId;

  int get knownPeerCount => _peers.length;

  List<String> get knownPeerAddresses =>
      _peers.values.map((peer) => peer.address).toList();

  List<Map<String, dynamic>> peerListJson() {
    final result = <Map<String, dynamic>>[];
    for (final peer in _peers.values) {
      String platform = '';
      String backend = '';
      final infoRaw = _lastPeerStatus[peer.id];
      if (infoRaw != null) {
        try {
          final info = jsonDecode(infoRaw);
          if (info is Map) {
            platform = info['platform']?.toString() ?? '';
            backend = info['backend']?.toString() ?? '';
          }
        } catch (_) {}
      }
      if (platform.isEmpty) {
        final lower = backend.toLowerCase();
        if (lower.contains('mac')) {
          platform = 'macos';
        } else if (lower.contains('win')) {
          platform = 'windows';
        } else if (lower.contains('gtk') ||
            lower.contains('wayland') ||
            lower.contains('xclip') ||
            lower.contains('wl-')) {
          platform = 'linux';
        }
      }
      result.add({
        'id': peer.id,
        'name': peer.name.isEmpty ? peer.address : peer.name,
        'address': peer.address,
        'platform': platform,
        'backend': backend,
        'lastSeen': peer.lastSeen.millisecondsSinceEpoch,
      });
    }
    result.sort(
      (a, b) => (b['lastSeen'] as int).compareTo(a['lastSeen'] as int),
    );
    return result;
  }

  void updateDeviceName(String name) {
    if (name.isEmpty || name == deviceName) return;
    deviceName = name;
    _sendHello();
  }

  Future<void> start() async {
    if (_started || _disposed) return;
    _started = true;
    try {
      RawDatagramSocket? socket;
      try {
        socket = await RawDatagramSocket.bind(
          InternetAddress.anyIPv4,
          port,
          reuseAddress: true,
          reusePort: !Platform.isWindows,
        );
      } catch (_) {
        socket = null;
      }
      socket ??= await RawDatagramSocket.bind(
        InternetAddress.anyIPv4,
        port,
        reuseAddress: true,
        reusePort: false,
      );
      socket.broadcastEnabled = true;
      _socket = socket;
      final bound = socket;
      // Join multicast group on every IPv4 interface (best effort).
      try {
        final interfaces = await NetworkInterface.list(
          type: InternetAddressType.IPv4,
          includeLoopback: false,
        );
        final group = InternetAddress(clipboardPeerMulticast);
        for (final iface in interfaces) {
          try {
            bound.joinMulticast(group, iface);
          } catch (_) {}
        }
      } catch (_) {}
      _sub = bound.listen(
        (event) {
          if (event == RawSocketEvent.read) {
            while (true) {
              final d = bound.receive();
              if (d == null) break;
              _onDatagram(d.data, d.address.address);
            }
          }
        },
        onError: (Object e) {
          if (!_disposed) {
            stderr.writeln('[hyperconnect] clipboard peer socket error: $e');
          }
        },
        onDone: () {
          if (!_disposed) {
            stderr.writeln('[hyperconnect] clipboard peer socket closed');
          }
        },
      );
      try {
        final tcp = await ServerSocket.bind(InternetAddress.anyIPv4, 0);
        _tcpServer = tcp;
        _tcpPort = tcp.port;
        tcp.listen(_handleTcpClient);
      } catch (_) {}
      // Periodic hello lets peers learn our current address; clipboard packets
      // are sent via broadcast, multicast and known-peer unicast.
      _announceTimer = Timer.periodic(const Duration(seconds: 5), (_) {
        _prunePeers();
        _sendHello();
      });
      _sendHello();
    } catch (e) {
      _socket = null;
      _started = false;
      rethrow;
    }
  }

  void _sendRaw(Map<String, dynamic> payload, List<InternetAddress> targets) {
    final socket = _socket;
    if (socket == null || _disposed || targets.isEmpty) return;
    final data = Uint8List.fromList(utf8.encode(jsonEncode(payload)));
    for (final target in targets) {
      try {
        socket.send(data, target, port);
        _loggedSendError = false;
      } catch (e) {
        if (!_loggedSendError) {
          _loggedSendError = true;
          stderr.writeln(
            '[hyperconnect] clipboard peer send to ${target.address} failed: $e',
          );
        }
      }
    }
  }

  void _prunePeers() {
    final cutoff = DateTime.now().subtract(const Duration(seconds: 45));
    _peers.removeWhere((_, peer) => peer.lastSeen.isBefore(cutoff));
  }

  void _sendPacket(Map<String, dynamic> payload) {
    final targets = <String, InternetAddress>{
      '255.255.255.255': InternetAddress('255.255.255.255'),
      clipboardPeerMulticast: InternetAddress(clipboardPeerMulticast),
    };
    for (final peer in _peers.values) {
      final addr = InternetAddress.tryParse(peer.address);
      if (addr != null) targets[addr.address] = addr;
    }
    _sendRaw(payload, targets.values.toList());
  }

  void _sendUnicast(Map<String, dynamic> payload, String address) {
    final addr = InternetAddress.tryParse(address);
    if (addr == null) return;
    _sendRaw(payload, [addr]);
  }

  void _sendHello({String? replyTo}) {
    final Map<String, dynamic> payload = {
      'hc': 1,
      't': 'hello',
      'from': peerId,
      'name': deviceName,
    };
    try {
      final info = statusProvider?.call();
      if (info != null && info.isNotEmpty) payload['info'] = info;
    } catch (_) {}
    if (replyTo != null) {
      _sendUnicast(payload, replyTo);
    } else {
      _sendPacket(payload);
    }
  }

  bool _rememberPeer(String id, String address, String? name) {
    if (id.isEmpty || id == peerId) return false;
    final existing = _peers[id];
    if (existing == null) {
      final safeName = (name ?? '').trim();
      _peers[id] = _PeerRecord(id, address, safeName);
      if (_peers.length > 64) {
        String? oldestId;
        DateTime? oldest;
        for (final entry in _peers.entries) {
          if (oldest == null || entry.value.lastSeen.isBefore(oldest)) {
            oldest = entry.value.lastSeen;
            oldestId = entry.key;
          }
        }
        if (oldestId != null) _peers.remove(oldestId);
      }
      stderr.writeln(
        '[hyperconnect] clipboard peer discovered: ${safeName.isEmpty ? id : safeName} @ $address',
      );
      return true;
    }
    var changed = false;
    if (address.isNotEmpty && existing.address != address) {
      existing.address = address;
      changed = true;
      stderr.writeln(
        '[hyperconnect] clipboard peer moved: ${existing.name.isEmpty ? id : existing.name} -> $address',
      );
    }
    if (name != null && name.trim().isNotEmpty) existing.name = name.trim();
    existing.lastSeen = DateTime.now();
    return changed;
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
    // Duplicate as cheap loss protection; receivers dedup by msg id.
    for (final delay in const [120, 700]) {
      Timer(Duration(milliseconds: delay), () {
        if (!_disposed) _sendPacket(packet);
      });
    }
  }

  void _remember(String msgId) {
    if (!_seen.add(msgId)) return;
    _seenOrder.add(msgId);
    if (_seenOrder.length > 512) {
      final oldest = _seenOrder.removeAt(0);
      _seen.remove(oldest);
    }
  }

  void _onDatagram(Uint8List data, String sourceAddress) {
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
    final rawName = msg['name'];
    final name = rawName is String ? rawName : null;
    if (type == 'hello') {
      final info = msg['info'];
      final infoJson = info is Map ? jsonEncode(info) : '';
      final changed = _rememberPeer(from, sourceAddress, name);
      if (changed) {
        // Reply by unicast so the peer also learns our address even when
        // broadcast/multicast is blocked in one direction.
        _sendHello(replyTo: sourceAddress);
      }
      if (infoJson.isNotEmpty && _lastPeerStatus[from] != infoJson) {
        _lastPeerStatus[from] = infoJson;
        stderr.writeln(
          '[hyperconnect] clipboard peer status ${name ?? from} @ $sourceAddress: $infoJson',
        );
      }
      return;
    }
    if (type == 'ack') {
      _rememberPeer(from, sourceAddress, name);
      stderr.writeln(
        '[hyperconnect] clipboard peer ack ${msg['kind']} from $sourceAddress',
      );
      return;
    }
    if (type == 'img') {
      final msgId = msg['msg'];
      final port = msg['port'];
      if (msgId is! String || port is! int) return;
      _rememberPeer(from, sourceAddress, name);
      if (_seen.contains(msgId)) return;
      _remember(msgId);
      final host = sourceAddress.isNotEmpty
          ? sourceAddress
          : _peers[from]?.address;
      if (host != null && host.isNotEmpty) {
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
    _rememberPeer(from, sourceAddress, name);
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
      _sendUnicast({
        'hc': 1,
        't': 'ack',
        'from': peerId,
        'name': deviceName,
        'msg': msgId,
        'kind': 'text',
      }, sourceAddress);
    } catch (_) {
      // Wrong account key or malformed packet: log once per peer and ignore.
      if (_loggedDecryptErrors.add(from)) {
        stderr.writeln(
          '[hyperconnect] clipboard text packet from $sourceAddress could not be decrypted',
        );
      }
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
    for (final delay in const [120, 700]) {
      Timer(Duration(milliseconds: delay), () {
        if (!_disposed) _sendPacket(packet);
      });
    }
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
      if (resp == null) {
        stderr.writeln(
          '[hyperconnect] clipboard image response from $host:$port could not be decrypted',
        );
        return;
      }
      final fileName = resp['fileName'];
      final mime = resp['mime'];
      final data = resp['data'];
      if (fileName is! String || mime is! String || data is! String) return;
      final bytes = base64.decode(data);
      if (bytes.isEmpty || bytes.length > clipboardPeerMaxImageBytes) return;
      onRemoteImage?.call(fileName, mime, Uint8List.fromList(bytes));
      _sendUnicast({
        'hc': 1,
        't': 'ack',
        'from': peerId,
        'name': deviceName,
        'msg': msgId,
        'kind': 'image',
      }, host);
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
