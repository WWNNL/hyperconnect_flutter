import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import '../core/bytes.dart';
import '../core/crypto.dart';
import '../transfer/file_store.dart' show validName;
import '../core/app_logger.dart';

const int clipboardPeerPort = 45654;
const String clipboardPeerMulticast = '239.255.77.88';
const int clipboardPeerMaxImageBytes = 32 * 1024 * 1024;
const int clipboardPeerMaxFiles = 32;
const int clipboardPeerMaxFileBytes = 1024 * 1024 * 1024;
const int clipboardPeerMaxFileTotalBytes = 1024 * 1024 * 1024;
const int clipboardPeerFileChunkBytes = 1024 * 1024;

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

class _PeerFileEntry {
  final String name;
  final String path;
  final int size;
  _PeerFileEntry(this.name, this.path, this.size);
}

class _PeerFileOffer {
  final String id;
  final String digest;
  final List<_PeerFileEntry> files;
  final int totalSize;
  _PeerFileOffer({
    required this.id,
    required this.digest,
    required this.files,
    required this.totalSize,
  });
}

class _FrameReader {
  final StreamIterator<List<int>> _iterator;
  Uint8List _buffer = Uint8List(0);
  int _start = 0;
  int _end = 0;

  _FrameReader(Stream<List<int>> stream) : _iterator = StreamIterator(stream);

  int get _available => _end - _start;

  void _append(List<int> chunk) {
    if (chunk.isEmpty) return;
    final needed = _available + chunk.length;
    if (_end + chunk.length > _buffer.length) {
      if (needed <= _buffer.length && _start > 0) {
        _buffer.setRange(0, _available, _buffer, _start);
        _start = 0;
        _end = _available;
      } else {
        var capacity = _buffer.isEmpty ? 64 * 1024 : _buffer.length * 2;
        while (capacity < needed) {
          capacity *= 2;
        }
        final next = Uint8List(capacity);
        next.setRange(0, _available, _buffer, _start);
        _buffer = next;
        _start = 0;
        _end = _available;
      }
    }
    _buffer.setRange(_end, _end + chunk.length, chunk);
    _end += chunk.length;
  }

  Future<Uint8List?> readFrame(Duration timeout) async {
    while (true) {
      if (_available >= 4) {
        final len =
            (_buffer[_start] << 24) |
            (_buffer[_start + 1] << 16) |
            (_buffer[_start + 2] << 8) |
            _buffer[_start + 3];
        if (len < 28 || len > clipboardPeerMaxImageBytes + 1024 * 1024) {
          return null;
        }
        if (_available >= 4 + len) {
          final frame = Uint8List.fromList(
            Uint8List.sublistView(_buffer, _start + 4, _start + 4 + len),
          );
          _start += 4 + len;
          if (_start == _end) {
            _start = 0;
            _end = 0;
            if (_buffer.length > 256 * 1024) _buffer = Uint8List(0);
          } else if (_start > _buffer.length ~/ 2) {
            final remaining = _available;
            _buffer.setRange(0, remaining, _buffer, _start);
            _start = 0;
            _end = remaining;
          }
          return frame;
        }
      }
      bool more;
      try {
        more = await _iterator.moveNext().timeout(timeout);
      } catch (_) {
        return null;
      }
      if (!more) return null;
      _append(_iterator.current);
    }
  }

  Future<void> cancel() async {
    try {
      await _iterator.cancel();
    } catch (_) {}
  }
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
  final String clipboardFilesDir;
  final bool Function()? fileSyncEnabled;
  final Future<void> Function(List<String> paths, String digest)? onRemoteFiles;
  final void Function(List<Map<String, dynamic>> peers)? onPeersChanged;
  final Map<String, dynamic> Function()? statusProvider;
  final InternetAddress? bindAddress;
  final NetworkInterface? bindInterface;
  final int port;
  RawDatagramSocket? _socket;
  RawDatagramSocket? _sendSocket;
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
  final Map<String, _PeerFileOffer> _fileOffers = {};
  final List<String> _fileOfferOrder = [];

  ClipboardPeerService({
    required List<int> key,
    required this.deviceName,
    required this.onRemoteText,
    this.onRemoteImage,
    this.clipboardFilesDir = '',
    this.fileSyncEnabled,
    this.onRemoteFiles,
    this.onPeersChanged,
    this.statusProvider,
    this.bindAddress,
    this.bindInterface,
    this.port = clipboardPeerPort,
  }) : _key = Uint8List.fromList(key);

  String get id => peerId;

  List<_PeerRecord> _dedupPeers() {
    final list = _peers.values.toList()
      ..sort((a, b) => b.lastSeen.compareTo(a.lastSeen));
    final seen = <String>{};
    final out = <_PeerRecord>[];
    for (final peer in list) {
      final key = peer.address.isEmpty ? 'id:${peer.id}' : peer.address;
      if (seen.add(key)) out.add(peer);
    }
    return out;
  }

  int get knownPeerCount => _dedupPeers().length;

  List<String> get knownPeerAddresses =>
      _dedupPeers().map((peer) => peer.address).toList();

  void _notifyPeersChanged() {
    try {
      onPeersChanged?.call(peerListJson());
    } catch (_) {}
  }

  List<Map<String, dynamic>> peerListJson() {
    final result = <Map<String, dynamic>>[];
    for (final peer in _dedupPeers()) {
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
      // Broadcast/multicast packets are only delivered to sockets bound to
      // the wildcard address; binding to a specific local IP silently drops
      // inbound hello/status broadcasts from other PCs on macOS.
      final bindAddr = InternetAddress.anyIPv4;
      RawDatagramSocket? socket;
      try {
        socket = await RawDatagramSocket.bind(
          bindAddr,
          port,
          reuseAddress: true,
          reusePort: !Platform.isWindows,
        );
      } catch (_) {
        socket = null;
      }
      if (socket == null) {
        try {
          socket = await RawDatagramSocket.bind(
            bindAddr,
            port,
            reuseAddress: true,
            reusePort: false,
          );
        } catch (_) {}
      }
      socket ??= await RawDatagramSocket.bind(
        InternetAddress.anyIPv4,
        port,
        reuseAddress: true,
        reusePort: false,
      );
      socket.broadcastEnabled = true;
      _socket = socket;
      // Outbound packets go through a separate socket bound to the chosen
      // interface address so they leave via the preferred NIC even when a
      // VPN/TUN owns the default route.
      if (bindAddress != null) {
        try {
          final sender = await RawDatagramSocket.bind(bindAddress!, 0);
          sender.broadcastEnabled = true;
          _sendSocket = sender;
        } catch (_) {}
      }
      final bound = socket;
      // Join the multicast group only on the selected interface when pinned.
      final group = InternetAddress(clipboardPeerMulticast);
      if (bindInterface != null) {
        try {
          bound.joinMulticast(group, bindInterface);
        } catch (_) {}
      } else {
        try {
          final interfaces = await NetworkInterface.list(
            type: InternetAddressType.IPv4,
            includeLoopback: false,
          );
          for (final iface in interfaces) {
            try {
              bound.joinMulticast(group, iface);
            } catch (_) {}
          }
        } catch (_) {}
      }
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
            logLine('[hyperconnect] clipboard peer socket error: $e');
          }
        },
        onDone: () {
          if (!_disposed) {
            logLine('[hyperconnect] clipboard peer socket closed');
          }
        },
      );
      try {
        final tcp = await ServerSocket.bind(
          bindAddress ?? InternetAddress.anyIPv4,
          0,
        );
        _tcpServer = tcp;
        _tcpPort = tcp.port;
        tcp.listen(_handleTcpClient);
      } catch (_) {
        if (bindAddress != null) {
          try {
            final tcp = await ServerSocket.bind(InternetAddress.anyIPv4, 0);
            _tcpServer = tcp;
            _tcpPort = tcp.port;
            tcp.listen(_handleTcpClient);
          } catch (_) {}
        }
      }
      // Periodic hello lets peers learn our current address; clipboard packets
      // are sent via broadcast, multicast and known-peer unicast.
      _announceTimer = Timer.periodic(const Duration(seconds: 5), (_) {
        _prunePeers();
        _sendHello();
      });
      _sendHello();
    } catch (e) {
      _socket?.close();
      _socket = null;
      _sendSocket?.close();
      _sendSocket = null;
      _started = false;
      rethrow;
    }
  }

  void _sendRaw(Map<String, dynamic> payload, List<InternetAddress> targets) {
    final socket = _sendSocket ?? _socket;
    if (socket == null || _disposed || targets.isEmpty) return;
    final data = Uint8List.fromList(utf8.encode(jsonEncode(payload)));
    for (final target in targets) {
      try {
        socket.send(data, target, port);
        _loggedSendError = false;
      } catch (e) {
        if (!_loggedSendError) {
          _loggedSendError = true;
          logLine(
            '[hyperconnect] clipboard peer send to ${target.address} failed: $e',
          );
        }
      }
    }
  }

  void _prunePeers() {
    final cutoff = DateTime.now().subtract(const Duration(seconds: 45));
    final before = _peers.length;
    _peers.removeWhere((_, peer) => peer.lastSeen.isBefore(cutoff));
    if (_peers.length != before) {
      _lastPeerStatus.removeWhere((id, _) => !_peers.containsKey(id));
      _notifyPeersChanged();
    }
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

  static bool _peerDisplayInfoChanged(String? previous, String current) {
    if (previous == current) return false;
    if (previous == null) return true;
    try {
      final a = jsonDecode(previous);
      final b = jsonDecode(current);
      if (a is Map && b is Map) {
        return a['platform'] != b['platform'] || a['backend'] != b['backend'];
      }
    } catch (_) {}
    return true;
  }

  bool _rememberPeer(String id, String address, String? name) {
    if (id.isEmpty || id == peerId) return false;
    final existing = _peers[id];
    if (existing == null) {
      final safeName = (name ?? '').trim();
      if (address.isNotEmpty) {
        // A peer restarting gets a new id but keeps the same address; drop
        // the stale record so the peer list never shows duplicates.
        final staleIds = <String>[];
        _peers.forEach((key, peer) {
          if (key != id && peer.address == address) staleIds.add(key);
        });
        for (final staleId in staleIds) {
          _peers.remove(staleId);
          _lastPeerStatus.remove(staleId);
        }
      }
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
        if (oldestId != null) {
          _peers.remove(oldestId);
          _lastPeerStatus.remove(oldestId);
        }
      }
      logLine(
        '[hyperconnect] clipboard peer discovered: ${safeName.isEmpty ? id : safeName} @ $address',
      );
      return true;
    }
    var changed = false;
    if (address.isNotEmpty && existing.address != address) {
      existing.address = address;
      changed = true;
      logLine(
        '[hyperconnect] clipboard peer moved: ${existing.name.isEmpty ? id : existing.name} -> $address',
      );
    }
    final trimmedName = (name ?? '').trim();
    if (trimmedName.isNotEmpty && existing.name != trimmedName) {
      existing.name = trimmedName;
      changed = true;
    }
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
        _notifyPeersChanged();
      }
      if (infoJson.isNotEmpty && _lastPeerStatus[from] != infoJson) {
        final previousInfo = _lastPeerStatus[from];
        _lastPeerStatus[from] = infoJson;
        if (_peerDisplayInfoChanged(previousInfo, infoJson)) {
          _notifyPeersChanged();
        }
        logLine(
          '[hyperconnect] clipboard peer status ${name ?? from} @ $sourceAddress: $infoJson',
        );
      }
      return;
    }
    if (type == 'ack') {
      if (_rememberPeer(from, sourceAddress, name)) _notifyPeersChanged();
      logLine(
        '[hyperconnect] clipboard peer ack ${msg['kind']} from $sourceAddress',
      );
      return;
    }
    if (type == 'img') {
      final msgId = msg['msg'];
      final port = msg['port'];
      if (msgId is! String || port is! int) return;
      if (_rememberPeer(from, sourceAddress, name)) _notifyPeersChanged();
      if (_seen.contains(msgId)) return;
      _remember(msgId);
      final host = sourceAddress.isNotEmpty
          ? sourceAddress
          : _peers[from]?.address;
      if (host != null && host.isNotEmpty) {
        logLine(
          '[hyperconnect] clipboard image offer ${msg['fileName']} from $host:$port',
        );
        unawaited(_fetchImage(host, port, msgId));
      }
      return;
    }
    if (type == 'files') {
      final msgId = msg['msg'];
      final port = msg['port'];
      final count = msg['count'];
      final total = msg['total'];
      final digest = msg['digest'];
      if (msgId is! String ||
          port is! int ||
          count is! int ||
          total is! int ||
          digest is! String) {
        return;
      }
      if (_rememberPeer(from, sourceAddress, name)) _notifyPeersChanged();
      if (fileSyncEnabled?.call() != true ||
          onRemoteFiles == null ||
          clipboardFilesDir.isEmpty) {
        return;
      }
      if (count < 1 || count > clipboardPeerMaxFiles) return;
      if (port <= 0 || port > 65535) return;
      if (total < 0 || total > clipboardPeerMaxFileTotalBytes) return;
      if (_seen.contains(msgId)) return;
      _remember(msgId);
      final host = sourceAddress.isNotEmpty
          ? sourceAddress
          : _peers[from]?.address;
      if (host == null || host.isEmpty) return;
      logLine(
        '[hyperconnect] clipboard files offer $count file(s), $total bytes from $host:$port',
      );
      unawaited(_fetchFiles(host, port, msgId, count, total, digest));
      return;
    }
    if (type != 'clip') return;
    final msgId = msg['msg'];
    final dataB64 = msg['data'];
    if (msgId is! String || dataB64 is! String) return;
    if (_rememberPeer(from, sourceAddress, name)) _notifyPeersChanged();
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
        logLine(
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

  Uint8List _sealBytes(List<int> plain) {
    final iv = randomBytes(12);
    final sealed = aesGcmEncrypt(_key, iv, plain);
    final frame = Uint8List(4 + 12 + sealed.length);
    frame.setAll(0, u32be(12 + sealed.length));
    frame.setAll(4, iv);
    frame.setAll(16, sealed);
    return frame;
  }

  Uint8List? _openBytes(Uint8List frame) {
    if (frame.length < 28) return null;
    try {
      return aesGcmDecrypt(
        _key,
        Uint8List.sublistView(frame, 0, 12),
        Uint8List.sublistView(frame, 12),
      );
    } catch (_) {
      return null;
    }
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

  static String _filesDigest(List<({String name, int size})> files) {
    final out = StringBuffer();
    for (final file in files) {
      out
        ..write(file.name)
        ..write('\u0000')
        ..write(file.size)
        ..write('\n');
    }
    return hexLower(sha256Bytes(utf8.encode(out.toString())));
  }

  Future<String?> broadcastFiles(List<String> paths) async {
    final tcpPort = _tcpPort;
    if (tcpPort == null ||
        paths.isEmpty ||
        paths.length > clipboardPeerMaxFiles) {
      return null;
    }
    final entries = <_PeerFileEntry>[];
    var total = 0;
    for (final path in paths) {
      try {
        final type = await FileSystemEntity.type(path, followLinks: false);
        if (type != FileSystemEntityType.file) continue;
        final stat = await File(path).stat();
        final name = p.basename(path);
        if (!validName(name)) continue;
        if (stat.size < 0 || stat.size > clipboardPeerMaxFileBytes) continue;
        if (total + stat.size > clipboardPeerMaxFileTotalBytes) continue;
        total += stat.size;
        entries.add(_PeerFileEntry(name, path, stat.size));
      } catch (_) {}
    }
    if (entries.isEmpty) return null;
    final digest = _filesDigest([
      for (final entry in entries) (name: entry.name, size: entry.size),
    ]);
    final msgId = hexLower(randomBytes(12));
    final offer = _PeerFileOffer(
      id: msgId,
      digest: digest,
      files: entries,
      totalSize: total,
    );
    _fileOffers[msgId] = offer;
    _fileOfferOrder.add(msgId);
    while (_fileOfferOrder.length > 8) {
      _fileOffers.remove(_fileOfferOrder.removeAt(0));
    }
    final packet = {
      'hc': 1,
      't': 'files',
      'from': peerId,
      'name': deviceName,
      'msg': msgId,
      'port': tcpPort,
      'count': entries.length,
      'total': total,
      'digest': digest,
    };
    _sendPacket(packet);
    for (final delay in const [120, 700]) {
      Timer(Duration(milliseconds: delay), () {
        if (!_disposed) _sendPacket(packet);
      });
    }
    return digest;
  }

  Future<Socket> _connectTcp(
    String host,
    int port, {
    Duration timeout = const Duration(seconds: 5),
  }) async {
    if (bindAddress != null) {
      try {
        return await Socket.connect(
          host,
          port,
          sourceAddress: bindAddress,
          timeout: timeout,
        );
      } catch (_) {}
    }
    return Socket.connect(host, port, timeout: timeout);
  }

  Future<Map<String, dynamic>?> _tcpRequest(
    String host,
    int port,
    Map<String, dynamic> request,
  ) async {
    Socket? socket;
    try {
      socket = await _connectTcp(host, port);
      socket.add(_sealJson(request));
      await socket.flush();
      final frame = await _readFrame(socket);
      if (frame == null) return null;
      return _openJson(frame);
    } catch (_) {
      return null;
    } finally {
      try {
        socket?.destroy();
      } catch (_) {}
    }
  }

  Future<void> _fetchFiles(
    String host,
    int port,
    String msgId,
    int count,
    int total,
    String digest,
  ) async {
    final targetDir = Directory(p.join(clipboardFilesDir, 'clip-$msgId'));
    try {
      final meta = await _tcpRequest(host, port, {
        'hc': 1,
        't': 'getFileList',
        'msg': msgId,
      });
      if (meta == null || meta['ok'] != true) {
        throw const FormatException('clipboard file list unavailable');
      }
      final rawFiles = meta['files'];
      if (rawFiles is! List) {
        throw const FormatException('Invalid clipboard file list');
      }
      final metas = <({String name, int size})>[];
      var sum = 0;
      for (final item in rawFiles) {
        if (item is! Map) {
          throw const FormatException('Invalid clipboard file entry');
        }
        final name = item['name'];
        final size = item['size'];
        if (name is! String ||
            size is! int ||
            size < 0 ||
            size > clipboardPeerMaxFileBytes ||
            !validName(name)) {
          throw const FormatException('Invalid clipboard file entry');
        }
        sum += size;
        if (sum > clipboardPeerMaxFileTotalBytes) {
          throw const FormatException('Clipboard files exceed size limit');
        }
        metas.add((name: name, size: size));
      }
      if (metas.isEmpty ||
          metas.length > clipboardPeerMaxFiles ||
          metas.length != count ||
          sum != total ||
          _filesDigest(metas) != digest) {
        throw const FormatException('Clipboard file offer mismatch');
      }
      if (fileSyncEnabled?.call() != true) return;
      await Directory(clipboardFilesDir).create(recursive: true);
      if (await targetDir.exists()) await targetDir.delete(recursive: true);
      await targetDir.create(recursive: true);
      final usedNames = <String>{};
      final finalPaths = <String>[];
      for (var i = 0; i < metas.length; i++) {
        if (fileSyncEnabled?.call() != true) {
          throw const FormatException('File clipboard sync disabled');
        }
        final name = _uniqueFileName(metas[i].name, usedNames);
        final partPath = p.join(targetDir.path, '.$name.part');
        final saved = await _downloadFile(
          host,
          port,
          msgId,
          i,
          metas[i].size,
          partPath,
        );
        if (!saved) {
          throw FormatException(
            'Failed to fetch clipboard file ${metas[i].name}',
          );
        }
        final finalPath = p.join(targetDir.path, name);
        await File(partPath).rename(finalPath);
        finalPaths.add(finalPath);
      }
      if (fileSyncEnabled?.call() != true) {
        throw const FormatException('File clipboard sync disabled');
      }
      await onRemoteFiles!(finalPaths, digest);
      _pruneReceivedDirs(targetDir.path);
      logLine(
        '[hyperconnect] clipboard files received from $host: ${finalPaths.length} file(s)',
      );
    } catch (e) {
      logLine('[hyperconnect] clipboard files fetch from $host failed: $e');
      try {
        if (await targetDir.exists()) await targetDir.delete(recursive: true);
      } catch (_) {}
    }
  }

  static String _uniqueFileName(String name, Set<String> used) {
    if (used.add(name)) return name;
    final ext = p.extension(name);
    final stem = p.basenameWithoutExtension(name);
    for (var i = 1; i < 10000; i++) {
      final candidate = '$stem ($i)$ext';
      if (validName(candidate) && used.add(candidate)) return candidate;
    }
    throw const FormatException('Too many duplicate clipboard filenames');
  }

  void _pruneReceivedDirs(String keepPath) {
    try {
      final dir = Directory(clipboardFilesDir);
      if (!dir.existsSync()) return;
      for (final entity in dir.listSync()) {
        if (entity is! Directory) continue;
        if (!p.basename(entity.path).startsWith('clip-')) continue;
        if (p.equals(entity.path, keepPath)) continue;
        try {
          entity.deleteSync(recursive: true);
        } catch (_) {}
      }
    } catch (_) {}
  }

  Future<bool> _downloadFile(
    String host,
    int port,
    String msgId,
    int index,
    int expectedSize,
    String savePath,
  ) async {
    Socket? socket;
    IOSink? out;
    _FrameReader? reader;
    try {
      socket = await _connectTcp(host, port);
      try {
        socket.setOption(SocketOption.tcpNoDelay, true);
      } catch (_) {}
      reader = _FrameReader(socket);
      socket.add(
        _sealJson({'hc': 1, 't': 'getFile', 'msg': msgId, 'index': index}),
      );
      await socket.flush();
      final headerRaw = await reader.readFrame(const Duration(seconds: 20));
      final header = headerRaw == null ? null : _openJson(headerRaw);
      if (header == null ||
          header['ok'] != true ||
          header['size'] != expectedSize) {
        return false;
      }
      final file = File(savePath);
      await file.parent.create(recursive: true);
      out = file.openWrite();
      var offset = 0;
      while (offset < expectedSize) {
        final frameRaw = await reader.readFrame(const Duration(seconds: 30));
        if (frameRaw == null) return false;
        final chunk = _openBytes(frameRaw);
        if (chunk == null || chunk.isEmpty) return false;
        if (offset + chunk.length > expectedSize) return false;
        out.add(chunk);
        offset += chunk.length;
      }
      await out.flush();
      await out.close();
      out = null;
      return offset == expectedSize;
    } catch (_) {
      return false;
    } finally {
      try {
        await reader?.cancel();
      } catch (_) {}
      try {
        await out?.close();
      } catch (_) {}
      try {
        socket?.destroy();
      } catch (_) {}
    }
  }

  Future<void> _fetchImage(String host, int port, String msgId) async {
    Socket? socket;
    try {
      socket = await _connectTcp(host, port);
      socket.add(_sealJson({'hc': 1, 't': 'get', 'msg': msgId}));
      await socket.flush();
      final frame = await _readFrame(socket);
      if (frame == null) return;
      final resp = _openJson(frame);
      if (resp == null) {
        logLine(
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
      logLine(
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
      try {
        socket.setOption(SocketOption.tcpNoDelay, true);
      } catch (_) {}
      final frame = await _readFrame(socket);
      if (frame == null) return;
      final req = _openJson(frame);
      if (req == null || req['hc'] != 1) return;
      final type = req['t'];
      final msgId = req['msg'];
      if (msgId is! String) return;
      if (type == 'get') {
        final offer = _imageOffers[msgId];
        if (offer == null) return;
        final resp = _sealJson({
          'fileName': offer.fileName,
          'mime': offer.mime,
          'data': base64.encode(offer.bytes),
        });
        socket.add(resp);
        await socket.flush();
        return;
      }
      if (type == 'getFileList') {
        final offer = _fileOffers[msgId];
        if (offer == null) {
          socket.add(_sealJson({'ok': false}));
          await socket.flush();
          return;
        }
        socket.add(
          _sealJson({
            'ok': true,
            'files': [
              for (final entry in offer.files)
                {'name': entry.name, 'size': entry.size},
            ],
            'total': offer.totalSize,
            'digest': offer.digest,
          }),
        );
        await socket.flush();
        return;
      }
      if (type == 'getFile') {
        final index = req['index'];
        final offer = _fileOffers[msgId];
        if (offer == null ||
            index is! int ||
            index < 0 ||
            index >= offer.files.length) {
          socket.add(_sealJson({'ok': false}));
          await socket.flush();
          return;
        }
        await _sendFileOverSocket(socket, offer.files[index]);
      }
    } catch (_) {
    } finally {
      try {
        socket.destroy();
      } catch (_) {}
    }
  }

  Future<void> _sendFileOverSocket(Socket socket, _PeerFileEntry entry) async {
    RandomAccessFile? raf;
    try {
      final type = await FileSystemEntity.type(entry.path, followLinks: false);
      if (type != FileSystemEntityType.file) {
        socket.add(_sealJson({'ok': false}));
        await socket.flush();
        return;
      }
      final stat = await File(entry.path).stat();
      if (stat.size != entry.size) {
        socket.add(_sealJson({'ok': false}));
        await socket.flush();
        return;
      }
      raf = await File(entry.path).open(mode: FileMode.read);
      socket.add(_sealJson({'ok': true, 'size': entry.size}));
      await socket.flush();
      var offset = 0;
      while (offset < entry.size) {
        final remaining = entry.size - offset;
        final want = remaining > clipboardPeerFileChunkBytes
            ? clipboardPeerFileChunkBytes
            : remaining;
        final chunk = await raf.read(want);
        if (chunk.isEmpty) return;
        socket.add(_sealBytes(chunk));
        offset += chunk.length;
        await socket.flush();
      }
    } catch (_) {
    } finally {
      try {
        await raf?.close();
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
      _sendSocket?.close();
    } catch (_) {}
    _sendSocket = null;
    try {
      await _tcpServer?.close();
    } catch (_) {}
    _tcpServer = null;
  }
}
