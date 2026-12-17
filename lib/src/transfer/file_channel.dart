import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:pointycastle/export.dart';

import '../clipboard/clipboard_files.dart';
import '../core/bytes.dart';
import '../core/crypto.dart';
import '../core/der.dart';
import '../core/tlv.dart';
import '../core/wire.dart';
import '../lyra/kcp.dart';
import '../lyra/udp.dart';
import 'file_protocol.dart';
import 'file_stream.dart';
import 'file_transport.dart';

const String shareService = 'com.xiaomi.hyperConnect:miLyraShareTransfer';
const String phoneShareService =
    'com.miui.mishare.connectivity:miLyraShareTransfer';

bool isClipboardService(String service) =>
    service == 'com.xiaomi.hyperConnect:universalClipboard' ||
    service == 'com.milink.service:universalClipboard';

Uint8List syncReplyForService({
  required List<int> key32,
  required BigInt signingScalar,
  required String uid,
  required String service,
}) {
  if (service != shareService &&
      service != phoneShareService &&
      !isClipboardService(service)) {
    throw const FormatException('Unsupported local service');
  }
  final challenge = randomBytes(32);
  final signature = derEcdsaSignature(ecdsaSign(signingScalar, challenge));
  final proof = Uint8List.fromList([
    ...wireMessage(1, challenge),
    ...wireMessage(2, signature),
  ]);
  final credential = Uint8List.fromList([
    ...wireInteger(1, 2),
    ...wireMessage(3, proof),
  ]);
  final group = Uint8List.fromList([
    ...wireInteger(1, 1),
    ...wireMessage(3, credential),
  ]);
  final iv = randomBytes(12);
  final encrypted = Uint8List.fromList([
    ...iv,
    ...aesGcmEncrypt(key32, iv, group),
  ]);
  final salt = randomBytes(8);
  final hash = sha256Bytes([...salt, ...sha256Bytes(utf8.encode(uid))]);
  final feature = Uint8List.fromList([
    ...wireMessage(1, salt),
    ...wireMessage(2, hash),
  ]);
  final sync = Uint8List.fromList([
    ...wireInteger(1, 15000),
    ...wireInteger(2, 48),
    ...wireInteger(3, 1),
    ...wireMessage(4, utf8.encode(service)),
    ...wireMessage(5, feature),
    ...wireMessage(6, encrypted),
  ]);
  return Uint8List.fromList([...wireInteger(1, 5), ...wireMessage(6, sync)]);
}

class IncomingChannel {
  final int peerId;
  final int nonce;
  final String service;
  const IncomingChannel({
    required this.peerId,
    required this.nonce,
    required this.service,
  });
}

class ChannelControl {
  final int kind;
  final int messageId;
  final Uint8List body;
  const ChannelControl({
    required this.kind,
    required this.messageId,
    required this.body,
  });
}

ChannelControl? channelControl(List<int> rawPacket) {
  final packet = rawPacket is Uint8List
      ? rawPacket
      : Uint8List.fromList(rawPacket);
  if (packet.length < 16 || packet.length > 65535) {
    throw const FormatException('Invalid channel control length');
  }
  if (packet[0] != 0x10 || packet[1] != 0 || packet[3] != 16) {
    throw const FormatException('Unsupported channel control header');
  }
  if (readU16be(packet, 4) != packet.length) {
    throw const FormatException('Channel control length mismatch');
  }
  final kind = packet[2];
  if (kind < 1 || kind > 7) {
    throw const FormatException('Unsupported channel control type');
  }
  if ((packet[6] != 0 && packet[6] != 0x12)) {
    throw const FormatException('Unsupported channel control options');
  }
  for (var i = 9; i < 16; i++) {
    if (packet[i] != 0) {
      throw const FormatException('Unsupported channel control options');
    }
  }
  final messageId = readU16be(packet, 7);
  if ((packet[6] == 0) != (messageId == 0)) {
    throw const FormatException('Invalid channel control message ID');
  }
  return ChannelControl(
    kind: kind,
    messageId: messageId,
    body: Uint8List.sublistView(packet, 16),
  );
}

Uint8List controlPacket(int kind, int messageId, List<int> body) {
  final size = 16 + body.length;
  if (size > 65535) throw const FormatException('Oversized channel control');
  final packet = Uint8List(size);
  packet[0] = 0x10;
  packet[1] = 0;
  packet[2] = kind;
  packet[3] = 16;
  packet.setAll(4, u16be(size));
  packet[6] = messageId == 0 ? 0 : 0x12;
  packet.setAll(7, u16be(messageId));
  // bytes 9..16 stay zero
  packet.setAll(16, body);
  channelControl(packet);
  return packet;
}

class PortRequest {
  final int channelType;
  final int clientId;
  final int token;
  final Uint8List transferKey;
  final Uint8List userKey;
  const PortRequest({
    required this.channelType,
    required this.clientId,
    required this.token,
    required this.transferKey,
    required this.userKey,
  });
}

int _strictNumber(List<WireField> fields, int id) {
  final matching = fields.where((f) => f.id == id).toList();
  if (matching.length != 1 || matching.first is! WireInteger) {
    throw FormatException('Missing or duplicate integer field $id');
  }
  return (matching.first as WireInteger).value;
}

Uint8List _exactBytes(List<WireField> fields, int id) {
  final matching = fields.where((f) => f.id == id).toList();
  if (matching.length != 1 || matching.first is! WireBytes) {
    throw FormatException('Missing or duplicate byte field $id');
  }
  return (matching.first as WireBytes).value;
}

Uint8List _numberBytes(List<WireField> fields, int id) {
  final matching = fields.where((f) => f.id == id).toList();
  if (matching.length != 1 || matching.first is! WireBytes) {
    throw FormatException('Missing or duplicate byte field $id');
  }
  return (matching.first as WireBytes).value;
}

PortRequest portRequestFromControl(ChannelControl control) {
  if (control.kind != 2)
    throw const FormatException('Expected peer-port request');
  if (control.body.length > 512)
    throw const FormatException('Oversized peer-port request');
  final fields = wireFields(control.body);
  if (fields == null)
    throw const FormatException('Malformed peer-port request');
  int field(int id) {
    final value = _strictNumber(fields, id);
    if (value < 0 || value > 0xffffffff) {
      throw const FormatException('Invalid peer-port integer');
    }
    return value;
  }

  final clientId = field(1);
  if (clientId < 1 || clientId > 0x7fffffff) {
    throw const FormatException('Invalid bulk client ID');
  }
  final channelType = field(2);
  if (channelType != 1)
    throw const FormatException('Unsupported bulk transport type');
  final tokenRaw = _strictNumber(fields, 3);
  final tokenValid =
      (tokenRaw >= 0 && tokenRaw <= 0xffffffff) ||
      (tokenRaw >= -0x80000000 && tokenRaw < 0);
  if (!tokenValid) throw const FormatException('Invalid bulk nonce width');
  final token = tokenRaw & 0xffffffff;
  final transferKey = _exactBytes(fields, 4);
  final userKey = _exactBytes(fields, 5);
  if (transferKey.length != 32 || userKey.length != 32) {
    throw const FormatException('Invalid bulk keys');
  }
  return PortRequest(
    channelType: channelType,
    clientId: clientId,
    token: token,
    transferKey: Uint8List.fromList(transferKey),
    userKey: Uint8List.fromList(userKey),
  );
}

Uint8List portResponse(PortRequest request, int serverId, int port) {
  if (serverId == 0 || port == 0) {
    throw const FormatException('Invalid bulk listener');
  }
  final body = Uint8List.fromList([
    ...wireInteger(1, request.clientId),
    ...wireInteger(2, serverId),
    ...wireInteger(3, port),
    ...wireInteger(5, 1),
  ]);
  return controlPacket(3, 0, body);
}

class PortBinding {
  final int clientId;
  final Uint8List transferKey;
  final Uint8List userKey;

  const PortBinding({
    required this.clientId,
    required this.transferKey,
    required this.userKey,
  });

  static PortBinding fromUserInfo(List<int> user) {
    if (user.length > 4096)
      throw const FormatException('Oversized bulk user info');
    final fields = wireFields(user);
    if (fields == null) throw const FormatException('Malformed bulk user info');
    final platform = _strictNumber(fields, 1);
    if (platform != 1 && platform != 5) {
      throw const FormatException('Unsupported bulk peer platform');
    }
    final config = _numberBytes(fields, 10);
    final configFields = wireFields(config);
    if (configFields == null)
      throw const FormatException('Malformed bulk config');
    final clientId = _strictNumber(configFields, 1);
    if (clientId < 0 || clientId > 0xffffffff) {
      throw const FormatException('Missing bulk client ID');
    }
    final transferKey = _exactBytes(configFields, 4);
    final userKey = _exactBytes(configFields, 5);
    if (transferKey.length != 32 || userKey.length != 32) {
      throw const FormatException('Invalid bulk keys');
    }
    return PortBinding(
      clientId: clientId,
      transferKey: Uint8List.fromList(transferKey),
      userKey: Uint8List.fromList(userKey),
    );
  }

  void verify(PortRequest request) {
    if (request.channelType != 1 || clientId != request.clientId) {
      throw const FormatException(
        'Bulk control identity differs from authenticated request',
      );
    }
    if (!constantTimeEquals(transferKey, request.transferKey) ||
        !constantTimeEquals(userKey, request.userKey)) {
      throw const FormatException(
        'Bulk control keys differ from authenticated request',
      );
    }
  }
}

IncomingChannel? incomingChannel(
  List<int> logical,
  List<int> key,
  ECPoint peer,
  int destination,
) {
  int? numberOrNull(List<int> bytes, int id) {
    final fields = wireFields(bytes);
    if (fields == null) return null;
    for (final f in fields) {
      if (f is WireInteger && f.id == id) return f.value;
    }
    return null;
  }

  if ((numberOrNull(logical, 4) ?? 0) != 0) return null;
  final fieldsLogical = wireFields(logical);
  if (fieldsLogical == null)
    throw const FormatException('Malformed logical frame');
  final inner = _numberBytes(fieldsLogical, 5);
  if (numberOrNull(inner, 1) != 5) return null;
  final innerFields = wireFields(inner);
  if (innerFields == null)
    throw const FormatException('Malformed logical frame');
  final sync = _numberBytes(innerFields, 6);
  final syncFields = wireFields(sync);
  if (syncFields == null)
    throw const FormatException('Malformed file-channel sync info');
  final serviceFields = syncFields.where((f) => f.id == 4).toList();
  Uint8List? serviceName;
  if (serviceFields.isNotEmpty) {
    if (serviceFields.length != 1 || serviceFields.first is! WireBytes) {
      throw const FormatException('Invalid file-channel service name');
    }
    serviceName = (serviceFields.first as WireBytes).value;
  }
  final String service;
  if (serviceName == null || serviceName.isEmpty) {
    if (destination != 2) return null;
    service = phoneShareService;
  } else if (utf8.decode(serviceName, allowMalformed: true) == shareService) {
    service = shareService;
  } else if (utf8.decode(serviceName, allowMalformed: true) ==
      'com.xiaomi.hyperConnect:universalClipboard') {
    service = 'com.xiaomi.hyperConnect:universalClipboard';
  } else if (utf8.decode(serviceName, allowMalformed: true) ==
      'com.milink.service:universalClipboard') {
    service = 'com.milink.service:universalClipboard';
  } else if (utf8.decode(serviceName, allowMalformed: true) ==
          phoneShareService &&
      destination != 0) {
    service = phoneShareService;
  } else {
    return null;
  }
  if (logical.length > 4096)
    throw const FormatException('Oversized file-channel request');
  if ((numberOrNull(logical, 2) ?? 0) != destination) {
    throw const FormatException('Unexpected file-channel destination');
  }
  final peerId = numberOrNull(logical, 1) ?? 0;
  if (peerId <= 1 || peerId > 255)
    throw const FormatException('Invalid file-channel source');
  final nonceValue = numberOrNull(logical, 3);
  if (nonceValue == null || nonceValue < 0 || nonceValue > 0xffffffff) {
    throw const FormatException('Missing channel nonce');
  }
  final encrypted = _numberBytes(syncFields, 6);
  if (encrypted.length < 28 || encrypted.length > 2048) {
    throw const FormatException('Invalid file-channel credential size');
  }
  final Uint8List clear;
  try {
    clear = aesGcmDecrypt(key, encrypted.sublist(0, 12), encrypted.sublist(12));
  } catch (_) {
    throw const FormatException(
      'File-channel credential authentication failed',
    );
  }
  final clearFields = wireFields(clear);
  if (clearFields == null || _strictNumber(clearFields, 1) != 1) {
    throw const FormatException('Unsupported file-channel credential group');
  }
  final credential = _numberBytes(clearFields, 3);
  final credFields = wireFields(credential);
  if (credFields == null || _strictNumber(credFields, 1) != 2) {
    throw const FormatException('Unsupported file-channel credential type');
  }
  final proof = _numberBytes(credFields, 3);
  final proofFields = wireFields(proof);
  if (proofFields == null)
    throw const FormatException('Malformed file-channel proof');
  final challenge = _numberBytes(proofFields, 1);
  if (challenge.length != 32) {
    throw const FormatException('Invalid file-channel challenge');
  }
  final sigBytes = _numberBytes(proofFields, 2);
  final sig = derEcdsaSignatureDecode(sigBytes);
  if (!ecdsaVerify(peer, challenge, sig)) {
    throw const FormatException('File-channel peer signature failed');
  }
  return IncomingChannel(peerId: peerId, nonce: nonceValue, service: service);
}

IncomingChannel? incomingShareResponse(
  List<int> logical,
  List<int> key,
  ECPoint peer,
  int nonce,
) {
  int? numberOrNull(List<int> bytes, int id) {
    final fields = wireFields(bytes);
    if (fields == null) return null;
    for (final f in fields) {
      if (f is WireInteger && f.id == id) return f.value;
    }
    return null;
  }

  if (numberOrNull(logical, 2) != 2 || numberOrNull(logical, 3) != nonce)
    return null;
  final fields = wireFields(logical);
  if (fields == null) throw const FormatException('Malformed logical frame');
  final inner = _numberBytes(fields, 5);
  if (numberOrNull(inner, 1) != 5) return null;
  final response = incomingChannel(logical, key, peer, 2);
  if (response == null || response.service != phoneShareService) {
    throw const FormatException('Unexpected share response service');
  }
  return response;
}

class ReceiveManifestInfo {
  final String firstName;
  final int fileCount;
  final int totalSize;
  const ReceiveManifestInfo({
    required this.firstName,
    required this.fileCount,
    required this.totalSize,
  });
}

class _ClipboardSend {
  final int index;
  final int id;
  bool ready = false;
  int offset = 0;
  bool ending = false;
  _ClipboardSend(this.index, this.id);
}

class FileReceiver {
  final String peerIp;
  final List<int> transferKey;
  final String receiveDirectory;
  final ServerSocket _listener;
  final UdpSocketLike _datagram;
  StreamSubscription<UdpPacket>? _udpSub;
  StreamSubscription<Socket>? _acceptSub;
  Socket? _stream;
  StreamSubscription<Uint8List>? _streamSub;
  final DateTime _started;
  DateTime _lastActivity;
  bool _done = false;
  bool _tcpEof = false;
  Kcp? _reliable;
  int? _peerPort;
  int _messageCount = 0;
  final BytesAssembler _assembler = BytesAssembler();
  List<({String name, Uint8List id, int size})>? _expected;
  Uint8List? _dataKey;
  final List<({int id, int index, FileStreamReceiver receiver})> _receivers =
      [];
  List<bool> _saved = [];
  int? _savedPending;
  ReceiveManifestInfo? _manifestPending;
  bool _loggedTcpData = false;
  int _nextProgressLog = 64 * 1024 * 1024;
  (int, int)? _progressPending;
  Uint8List? _completion;
  final List<Uint8List> _tcpChunks = [];
  Uint8List _tcpLeftover = Uint8List(0);
  ClipboardOffer? _clipboard;
  final List<_ClipboardSend> _sends = [];
  int _sent = 0;
  int? _sentPending;
  int _listenerPort = 0;

  FileReceiver._({
    required this.peerIp,
    required this.transferKey,
    required this.receiveDirectory,
    required ServerSocket listener,
    required UdpSocketLike datagram,
  }) : _listener = listener,
       _datagram = datagram,
       _started = DateTime.now(),
       _lastActivity = DateTime.now();

  static Future<FileReceiver> open({
    required InternetAddress local,
    required InternetAddress peer,
    required List<int> transferKey,
    required String receiveDirectory,
  }) async {
    if (local.isLoopback == false && local.rawAddress.every((b) => b == 0)) {
      throw const FormatException(
        'Bulk listener requires a specific local interface',
      );
    }
    final listener = await ServerSocket.bind(local, 0);
    final port = listener.port;
    final UdpSocketLike datagram;
    try {
      datagram = await IoUdpSocket.bind(local, port);
    } catch (_) {
      await listener.close();
      rethrow;
    }
    final r = FileReceiver._(
      peerIp: peer.address,
      transferKey: List<int>.from(transferKey),
      receiveDirectory: receiveDirectory,
      listener: listener,
      datagram: datagram,
    );
    r._listenerPort = port;
    stderr.writeln(
      '[hyperconnect] file receiver listening on $port for ${peer.address}',
    );
    r._acceptSub = listener.listen((socket) {
      if (r._done ||
          socket.remoteAddress.address != r.peerIp ||
          r._stream != null) {
        try {
          socket.destroy();
        } catch (_) {}
        return;
      }
      r._stream = socket;
      stderr.writeln('[hyperconnect] file receiver TCP connected (port=$port)');
      r._streamSub = socket.listen(
        (data) {
          r._lastActivity = DateTime.now();
          r._tcpChunks.add(Uint8List.fromList(data));
        },
        onDone: () {
          r._tcpEof = true;
        },
        onError: (_) {
          r._tcpEof = true;
        },
        cancelOnError: false,
      );
    });
    r._udpSub = datagram.incoming.listen((packet) {
      if (r._done) return;
      if (packet.src.address != r.peerIp) return;
      try {
        validateBulkDatagram(packet.data);
        if (r._reliable == null) {
          r._peerPort = packet.port;
          final reliable = Kcp(0x12345678, (out) {
            datagram.send(out, InternetAddress(r.peerIp), r._peerPort!);
          });
          reliable.setNodelay(true, 20, 2, true);
          reliable.setWndSize(32, 128);
          reliable.setMtu(1400);
          r._reliable = reliable;
        }
        r._reliable!.input(packet.data);
        r._lastActivity = DateTime.now();
      } catch (_) {
        // Transport errors surface on the next poll.
        r._transportError = 'Invalid bulk datagram';
      }
    });
    r._udpSub!.onError((_) {});
    return r;
  }

  String? _transportError;

  int get port => _listenerPort;

  bool get running => !_done;

  void serveClipboard(ClipboardOffer offer) {
    _clipboard = offer;
  }

  int? takeManifestCount() => _savedPending;
  ReceiveManifestInfo? takeManifest() {
    final v = _manifestPending;
    _manifestPending = null;
    return v;
  }

  int? takeSaved() {
    final v = _savedPending;
    _savedPending = null;
    return v;
  }

  (int, int)? takeProgress() {
    final v = _progressPending;
    _progressPending = null;
    return v;
  }

  int? takeSent() {
    final v = _sentPending;
    _sentPending = null;
    return v;
  }

  bool completed() {
    if (_clipboard != null) {
      return _sent > 0 && _sends.isEmpty;
    }
    return _saved.isNotEmpty && _saved.every((s) => s);
  }

  Future<void> _finish() async {
    if (_done) return;
    _done = true;
    try {
      await _streamSub?.cancel();
    } catch (_) {}
    try {
      await _stream?.close();
    } catch (_) {}
    _stream = null;
    if (_sends.isNotEmpty ||
        (_clipboard != null && !completed()) ||
        (_clipboard == null && !completed())) {
      throw const FormatException(
        'File connection ended before transfer completed',
      );
    }
  }

  Future<void> poll() async {
    if (_done) return;
    final error = _transportError;
    if (error != null) {
      _transportError = null;
      throw FormatException(error);
    }
    if (DateTime.now().difference(_lastActivity).inSeconds >= 60) {
      await _finish();
      return;
    }
    final reliable = _reliable;
    if (reliable != null) {
      final elapsed = DateTime.now().difference(_started).inMilliseconds;
      reliable.update(elapsed);
      reliable.flush();
      final size = reliable.peekSize();
      if (size != null) {
        if (_messageCount >= 512) {
          throw const FormatException('Too many bulk control messages');
        }
        if (size > bulkMaxPacket) {
          throw const FormatException('Oversized bulk control');
        }
        final message = reliable.recv()!;
        _messageCount++;
        var opened = false;
        Uint8List plaintext = Uint8List(0);
        try {
          plaintext = openBulk(transferKey, message);
          opened = true;
        } catch (_) {
          opened = false;
        }
        if (opened) {
          TlvNode? packet;
          try {
            packet = tlvFrame(plaintext);
          } catch (_) {
            packet = null;
          }
          if (packet != null) {
            _lastActivity = DateTime.now();
            await _handleEncryptedPacket(packet, reliable);
            return;
          }
        } else {
          final negotiation = negotiationReply(message, 1);
          if (negotiation != null) {
            reliable.send(negotiation);
            if (_clipboard != null) {
              reliable.flush();
              return;
            }
            final challenge = randomBytes(16);
            _dataKey = challenge;
            final offer = dataSocketOffer(_listenerPort, challenge);
            reliable.send(sealBulk(transferKey, offer));
            reliable.flush();
            return;
          }
        }
        // Neither decryptable nor negotiation client-info: finish (fails if incomplete).
        await _finish();
        return;
      }
    }
    // Drain any buffered TCP records before treating EOF as end-of-transfer.
    await _receivePending();
    if (_tcpEof) {
      await _finish();
      return;
    }
    await _sendPending();
  }

  Future<void> _handleEncryptedPacket(TlvNode packet, Kcp reliable) async {
    final offer = _clipboard;
    if (offer != null) {
      if (packet.kind == 0x100 && packet.tag == 1) {
        final fields = tlvNodes(packet.value);
        if (fields == null ||
            fields.length != 1 ||
            fields.first.kind != 5 ||
            fields.first.tag != 0) {
          throw const FormatException('Invalid clipboard byte frame');
        }
        final reply = await offer.reply(fields.first.value);
        reliable.send(sealBulk(transferKey, sdkBytes(reply.message)));
        final index = reply.fileIndex;
        if (index != null) {
          if (_sends.length >= 128) {
            throw const FormatException('Too many clipboard file requests');
          }
          final id = (readU32le(randomBytes(4), 0) & 0x3fffffff) + 1;
          if (_sends.any((s) => s.id == id)) {
            throw const FormatException('Duplicate stream identity');
          }
          final source = offer.files[index];
          await source.check();
          reliable.send(
            sealBulk(
              transferKey,
              sdkStream(id, source.size, source.name, source.mime),
            ),
          );
          _sends.add(_ClipboardSend(index, id));
        }
        reliable.flush();
        return;
      }
      if (packet.kind == 0x100 && packet.tag == 2) {
        final ev = sdkEventValue(packet);
        final send = _sends.where((s) => s.id == ev.id).firstOrNull;
        if (send == null) {
          throw const FormatException('Unknown clipboard stream identity');
        }
        if (ev.event == 2) {
          send.ready = true;
        } else if (ev.event == 3) {
          final source = offer.files[send.index];
          await source.check();
          if (!send.ready || send.offset != source.size) {
            throw const FormatException('Premature clipboard completion');
          }
          _sends.removeWhere((s) => s.id == ev.id);
          _sent++;
          _sentPending = _sent;
        } else {
          throw const FormatException('Phone cancelled clipboard file request');
        }
        reliable.flush();
        return;
      }
      throw const FormatException('Unsupported clipboard SDK frame');
    }
    if (packet.kind == 0x100 && packet.tag == 1) {
      final fields = tlvNodes(packet.value);
      if (fields != null) {
        TlvNode? dataField;
        for (final f in fields) {
          if (f.kind == 5 && f.tag == 0) {
            dataField = f;
            break;
          }
        }
        if (dataField != null) {
          final complete = _assembler.push(dataField.value);
          if (complete != null && _expected == null) {
            final manifest = parseShareRequest(complete);
            final totalSize = manifest.files.fold<int>(0, (a, f) => a + f.size);
            final firstName = manifest.files.isEmpty
                ? ''
                : manifest.files.first.name;
            stderr.writeln(
              '[hyperconnect] incoming manifest: ${manifest.files.length} file(s), $totalSize bytes',
            );
            _manifestPending = ReceiveManifestInfo(
              firstName: firstName,
              fileCount: manifest.files.length,
              totalSize: totalSize,
            );
            _saved = List.filled(manifest.files.length, false);
            _completion = shareCompletion(manifest);
            _expected = [
              for (final f in manifest.files)
                (name: f.name, id: f.id, size: f.size),
            ];
            final response = shareAcceptResponse(manifest);
            reliable.send(sealBulk(transferKey, byteMessage(0, response)));
            reliable.flush();
          }
          if (dataField.value.isNotEmpty) {
            final offerStream = streamOffer(dataField.value);
            if (offerStream != null) {
              final expectedList = _expected;
              if (expectedList == null) {
                throw const FormatException(
                  'Stream differs from accepted file manifest',
                );
              }
              int? index;
              for (var i = 0; i < expectedList.length; i++) {
                final e = expectedList[i];
                if (e.name == offerStream.name &&
                    constantTimeEquals(e.id, offerStream.tag) &&
                    (offerStream.length == null ||
                        offerStream.length == e.size)) {
                  index = i;
                  break;
                }
              }
              if (index == null) {
                throw const FormatException(
                  'Stream differs from accepted file manifest',
                );
              }
              if (_saved[index]) {
                throw const FormatException(
                  'File already received in this transfer',
                );
              }
              final existing = _receivers
                  .where((r) => r.id == offerStream.id && r.index == index)
                  .firstOrNull;
              if (existing == null) {
                if (_receivers.any(
                  (r) => r.id == offerStream.id || r.index == index,
                )) {
                  throw const FormatException(
                    'Conflicting file stream identity',
                  );
                }
                final receiver = await FileStreamReceiver.create(
                  offerStream.id,
                  receiveDirectory,
                  offerStream.name,
                  expectedList[index].size,
                );
                _receivers.add((
                  id: offerStream.id,
                  index: index,
                  receiver: receiver,
                ));
              }
              final received = _receivers.fold<int>(
                0,
                (a, r) => a + r.receiver.received,
              );
              final total = expectedList.fold<int>(0, (a, e) => a + e.size);
              _progressPending = (received, total);
              stderr.writeln(
                '[hyperconnect] incoming stream offer id=${offerStream.id} name=${offerStream.name} size=${offerStream.length}',
              );
              final begin = streamBegin(offerStream.id);
              reliable.send(sealBulk(transferKey, begin));
              reliable.flush();
            }
          }
        }
      }
      return;
    }
    // Unrecognized frames are ignored in share mode.
  }

  Future<void> _receivePending() async {
    if (_tcpLeftover.isEmpty && _tcpChunks.isEmpty) return;
    final dataKey = _dataKey;
    if (dataKey == null) {
      throw const FormatException('File data arrived before key negotiation');
    }
    final merged = BytesBuilder(copy: false);
    merged.add(_tcpLeftover);
    for (final chunk in _tcpChunks) {
      merged.add(chunk);
    }
    _tcpChunks.clear();
    _tcpLeftover = Uint8List(0);
    final bytes = merged.takeBytes();
    if (!_loggedTcpData) {
      _loggedTcpData = true;
      stderr.writeln(
        '[hyperconnect] incoming TCP data buffered=${bytes.length} bytes',
      );
    }
    var consumed = 0;
    try {
      while (bytes.length - consumed >= 10) {
        final rest = Uint8List.sublistView(bytes, consumed);
        final size = fileRecordSize(rest);
        if (size > rest.length) break;
        final chunk = openFileRecord(dataKey, rest.sublist(0, size));
        final idx = _receivers.indexWhere((r) => r.id == chunk.stream);
        if (idx < 0)
          throw const FormatException('Unrequested file data stream');
        final r = _receivers[idx];
        if (await r.receiver.push(chunk)) {
          _saved[r.index] = true;
          final reliable = _reliable;
          if (reliable != null) {
            reliable.send(sealBulk(transferKey, streamResult(r.id)));
            reliable.flush();
          }
          stderr.writeln(
            '[hyperconnect] incoming stream ${r.id} saved (${_saved.where((x) => x).length}/${_saved.length})',
          );
        }
        final received = _receivers.fold<int>(
          0,
          (a, x) => a + x.receiver.received,
        );
        final total = _expected?.fold<int>(0, (a, e) => a + e.size) ?? 0;
        _progressPending = (received, total);
        if (received >= _nextProgressLog) {
          stderr.writeln(
            '[hyperconnect] incoming progress: $received / $total bytes',
          );
          _nextProgressLog = received + 64 * 1024 * 1024;
        }
        consumed += size;
      }
    } catch (_) {
      await _abortReceivers();
      rethrow;
    } finally {
      if (consumed < bytes.length) {
        _tcpLeftover = Uint8List.fromList(
          Uint8List.sublistView(bytes, consumed),
        );
      }
    }
    _lastActivity = DateTime.now();
    if (_tcpLeftover.length > fileStreamMaxRecord + 10) {
      throw const FormatException('Oversized pending file data');
    }
    if (_saved.isNotEmpty && _saved.every((s) => s) && _completion != null) {
      final completion = _completion!;
      _completion = null;
      _savedPending = _saved.length;
      final message = byteMessage(0, completion);
      final reliable = _reliable;
      if (reliable == null) {
        throw const FormatException(
          'File event transport closed before completion',
        );
      }
      reliable.send(sealBulk(transferKey, message));
      reliable.flush();
    }
  }

  Future<void> _sendPending() async {
    final offer = _clipboard;
    final reliable = _reliable;
    if (offer == null || reliable == null) return;
    for (final send in _sends) {
      if (!send.ready || send.ending) continue;
      for (var i = 0; i < 4; i++) {
        if (reliable.waitSnd >= 64) break;
        final bytes = await offer.files[send.index].read(send.offset);
        final ending = bytes.isEmpty;
        final message = sdkData(send.id, send.offset, bytes);
        reliable.send(sealBulk(transferKey, message));
        send.offset += bytes.length;
        send.ending = ending;
        _lastActivity = DateTime.now();
        if (ending) break;
      }
      reliable.flush();
      break;
    }
  }

  Future<void> _abortReceivers() async {
    for (final r in _receivers) {
      await r.receiver.abort();
    }
  }

  Future<void> dispose() async {
    _done = true;
    await _abortReceivers();
    try {
      await _acceptSub?.cancel();
    } catch (_) {}
    try {
      await _udpSub?.cancel();
    } catch (_) {}
    try {
      await _streamSub?.cancel();
    } catch (_) {}
    try {
      _stream?.destroy();
    } catch (_) {}
    try {
      await _listener.close();
    } catch (_) {}
    try {
      await _datagram.close();
    } catch (_) {}
  }
}
