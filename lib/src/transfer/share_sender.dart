import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../core/bytes.dart';
import '../core/tlv.dart';
import '../core/wire.dart';
import '../discovery/interfaces.dart' show resolveLocalIpForTarget;
import '../lyra/kcp.dart';
import '../lyra/networking.dart';
import '../lyra/udp.dart';
import 'file_channel.dart';
import 'file_protocol.dart';
import 'file_stream.dart';
import 'file_transport.dart';
import 'share_queue.dart';

class _OutStream {
  final int id;
  final int index;
  int offset = 0;
  bool requested = false;
  bool finished = false;
  _OutStream(this.id, this.index);
}

/// Initiating side of miLyraShareTransfer file sharing.
class ShareSender {
  final ShareRequest request;
  final String deviceName;
  final String? preferredLanInterface;
  final DateTime Function() _now;
  late final int nonce;
  late final Uint8List key;
  late final Uint8List userKey;
  final int clientId = 1;
  int? peerId;
  late DateTime started;
  late DateTime activity;
  Kcp? _reliable;
  UdpSocketLike? _udp;
  InternetAddress? _peerAddress;
  InternetAddress? _localAddress;
  Socket? _tcp;
  StreamSubscription<Uint8List>? _tcpSub;
  StreamSubscription<UdpPacket>? _udpSub;
  bool _tcpClosed = false;
  Uint8List? _dataKey;
  late final String task;
  bool accepted = false;
  bool announced = false;
  final List<_OutStream> _streams = [];
  final List<int> _savedStreams = [];
  bool finishSent = false;
  Uint8List? _pending;
  int _pendingStream = 0;
  final BytesAssembler _assembler = BytesAssembler();
  bool complete = false;

  ShareSender({
    required this.request,
    required this.deviceName,
    this.preferredLanInterface,
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now {
    nonce = readU32le(randomBytes(4), 0) & 0x7fffffff;
    key = randomBytes(32);
    userKey = randomBytes(32);
    task = hexLower(randomBytes(8));
    started = _now();
    activity = started;
  }

  DateTime get lastActivity => activity;

  Uint8List logicalRequest() {
    final config = Uint8List.fromList([
      ...wireInteger(1, clientId),
      ...wireMessage(4, key),
      ...wireMessage(5, userKey),
    ]);
    final link = tlvUnion(1, 0x100, tlv(5, 0, const []));
    final user = Uint8List.fromList([
      ...wireInteger(1, 5),
      ...wireMessage(2, utf8.encode(pcPackage)),
      ...wireMessage(4, utf8.encode(b64Std(link))),
      ...wireMessage(10, config),
    ]);
    final body = Uint8List.fromList([
      ...wireInteger(1, 1),
      ...wireMessage(2, utf8.encode(phoneShareService)),
      ...wireMessage(3, user),
      ...wireInteger(4, 48),
      ...wireInteger(5, 10000),
      ...wireInteger(6, 128),
      ...wireInteger(7, 1),
    ]);
    return Uint8List.fromList([...wireInteger(1, 1), ...wireMessage(2, body)]);
  }

  Uint8List portRequest() {
    final body = Uint8List.fromList([
      ...wireInteger(1, clientId),
      ...wireInteger(2, 1),
      ...wireInteger(3, nonce),
      ...wireMessage(4, key),
      ...wireMessage(5, userKey),
    ]);
    return controlPacket(2, 0, body);
  }

  Future<void> connect(ChannelControl control, InternetAddress peerIp) async {
    if (_reliable != null || control.kind != 3) {
      throw const FormatException('Unexpected outgoing port response');
    }
    if (handshakeControlNumber(control.body, 1) != clientId) {
      throw const FormatException('Wrong share client identity');
    }
    final server = handshakeControlNumber(control.body, 2);
    final port = handshakeControlNumber(control.body, 3);
    if (server == 0 || port == 0) {
      throw const FormatException('Invalid share peer port');
    }
    InternetAddress bind;
    if (peerIp.type == InternetAddressType.IPv4) {
      final localIp = await resolveLocalIpForTarget(
        peerIp,
        preferredName: preferredLanInterface,
      );
      if (localIp.rawAddress.every((b) => b == 0)) {
        bind = InternetAddress.anyIPv4;
        _localAddress = null;
      } else {
        bind = localIp;
        _localAddress = localIp;
      }
    } else {
      bind = InternetAddress.anyIPv6;
      _localAddress = null;
    }
    final udp = await IoUdpSocket.bind(bind, 0);
    _udp = udp;
    _peerAddress = peerIp;
    final reliable = Kcp(0x12345678, (out) => udp.send(out, peerIp, port));
    reliable.setNodelay(true, 20, 2, true);
    reliable.setWndSize(32, 128);
    reliable.setMtu(1400);
    _reliable = reliable;
    _udpSub = udp.incoming.listen((packet) {
      if (packet.src.address != peerIp.address) return;
      try {
        validateBulkDatagram(packet.data);
        reliable.input(packet.data);
      } catch (_) {
        _udpError = 'Invalid bulk datagram';
      }
    });
    final info = Uint8List.fromList([
      ...tlv(3, 0, u32be(server)),
      ...tlv(3, 1, u32be(1)),
      ...tlv(3, 2, u32be(0xff00)),
    ]);
    reliable.send(tlvUnion(0, 0x100, info));
    reliable.flush();
    activity = _now();
  }

  String? _udpError;

  void _send(List<int> message) {
    final reliable = _reliable;
    if (reliable == null) {
      throw const FormatException('Share transport unavailable');
    }
    reliable.send(sealBulk(key, message));
  }

  Uint8List manifest() {
    final files = <({String name, int size, String id, String mime})>[];
    for (var i = 0; i < request.offer.files.length; i++) {
      final f = request.offer.files[i];
      files.add((name: f.name, size: f.size, id: 'file_id_$i', mime: f.mime));
    }
    return buildShareRequest(deviceName: deviceName, task: task, files: files);
  }

  void announceStreams() {
    for (var index = 0; index < request.offer.files.length; index++) {
      final id = index + 1;
      final file = request.offer.files[index];
      final body = Uint8List.fromList([
        ...tlv(3, 0, u32be(0)),
        ...tlv(3, 1, u32be(id)),
        ...tlv(4, 2, i64be(file.size)),
        ...tlv(5, 3, utf8.encode(file.mime)),
        ...tlv(5, 4, utf8.encode(file.name)),
        ...tlv(5, 5, utf8.encode('file_id_$index')),
      ]);
      final express = tlvUnion(3, 0x100, body);
      _send(sdkBytes(express));
      _streams.add(_OutStream(id, index));
    }
  }

  Uint8List _node(List<TlvNode> nodes, int tag, int kind) {
    final matching = nodes.where((n) => n.tag == tag).toList();
    if (matching.length != 1 || matching.first.kind != kind) {
      throw const FormatException('Invalid share transport field');
    }
    return matching.first.value;
  }

  Uint8List _bytes(List<int> input, int id) {
    final b = wireBytesField(input, id);
    if (b == null) throw FormatException('Missing share response field $id');
    return b;
  }

  int _wireNumber(List<int> input, int id) {
    final fields = wireFields(input);
    if (fields == null) throw const FormatException('Malformed share response');
    final matching = fields.where((f) => f.id == id).toList();
    if (matching.isEmpty) return 0;
    if (matching.length > 1 || matching.first is! WireInteger) {
      throw const FormatException('Invalid share integer');
    }
    return (matching.first as WireInteger).value;
  }

  void _acceptResponse(List<int> response) {
    if (_wireNumber(response, 1) != 1) {
      throw const FormatException('Wrong share request kind');
    }
    final fields = wireFields(response);
    if (fields == null)
      throw const FormatException('Malformed share acceptance');
    final ids = fields.where((f) => f.id == 2).toList();
    if (ids.isNotEmpty) {
      if (ids.length > 1 || ids.first is! WireBytes) {
        throw const FormatException('Wrong share task');
      }
      final value = (ids.first as WireBytes).value;
      if (value.isNotEmpty && !constantTimeEquals(value, utf8.encode(task))) {
        throw const FormatException('Wrong share task');
      }
    }
    if (_wireNumber(response, 3) != 0) {
      throw const FormatException('Phone declined file sharing');
    }
  }

  Future<void> _receive(Uint8List packet) async {
    bool isNegotiationReply = false;
    try {
      final f = tlvFrame(packet);
      isNegotiationReply = f.tag == 4;
    } catch (_) {}
    if (isNegotiationReply) return;
    final plaintext = openBulk(key, packet);
    final frame = tlvFrame(plaintext);
    if (frame.kind != 0x100 || frame.tag != 1) {
      throw const FormatException('Unsupported share event');
    }
    final fields = tlvNodes(frame.value);
    if (fields == null) throw const FormatException('Unsupported share event');
    final express = _node(fields, 0, 5);
    final inner = tlvFrame(express);
    switch ((inner.kind, inner.tag)) {
      case (0x100, 1):
        if (_tcp != null) {
          throw const FormatException('Duplicate share socket offer');
        }
        final offerFields = tlvNodes(inner.value);
        if (offerFields == null)
          throw const FormatException('Invalid share socket offer');
        final port = readU32be(_node(offerFields, 3, 3), 0);
        final keyBytes = _node(offerFields, 4, 5);
        if (port == 0 || keyBytes.length != 16) {
          throw const FormatException('Invalid share data port');
        }
        final socket = await Socket.connect(
          _peerAddress!,
          port,
          sourceAddress: _localAddress,
          timeout: const Duration(seconds: 3),
        );
        _tcp = socket;
        _dataKey = Uint8List.fromList(keyBytes);
        _tcpSub = socket.listen(
          (_) {},
          onDone: () => _tcpClosed = true,
          onError: (_) => _tcpClosed = true,
          cancelOnError: false,
        );
        _send(byteMessage(0, manifest()));
        announced = true;
        request.status('waiting', 0);
        activity = _now();
      case (0x100, 2):
        final message = _assembler.push(express);
        if (message != null) {
          final kind = _wireNumber(message, 1);
          if (kind == 2) {
            if (!announced || accepted) {
              throw const FormatException('Unexpected share acceptance');
            }
            final response = _bytes(message, 2);
            _acceptResponse(response);
            accepted = true;
            request.status('sending', 0);
            announceStreams();
          } else if (kind == 8) {
            final bytes = _bytes(message, 2);
            if (!accepted ||
                _wireNumber(bytes, 1) != 1 ||
                !_streams.every((s) => s.finished) ||
                _pending != null) {
              throw const FormatException('Premature share completion');
            }
            request.complete();
            complete = true;
          } else {
            throw const FormatException(
              'Phone declined or cancelled file sharing',
            );
          }
        }
      case (0x100, 4):
        final f = tlvNodes(inner.value);
        if (f == null) throw const FormatException('Invalid stream begin');
        final id = readU32be(_node(f, 1, 3), 0);
        if (readU32be(_node(f, 2, 3), 0) != 2) {
          throw const FormatException('Unsupported share transfer mode');
        }
        final stream = _streams.where((s) => s.id == id).firstOrNull;
        if (stream == null) {
          throw const FormatException('Unknown share stream');
        }
        if (stream.requested) {
          throw const FormatException('Duplicate share stream request');
        }
        stream.requested = true;
      case (0x100, 5):
        final f = tlvNodes(inner.value);
        if (f == null) throw const FormatException('Invalid stream result');
        final id = readU32be(_node(f, 1, 3), 0);
        final resultBytes = _node(f, 2, 3);
        final result = ByteData.sublistView(resultBytes)
            .getInt32(0, Endian.big);
        if (result != 1) {
          throw FormatException('Phone failed to save share stream ($result)');
        }
        final stream = _streams.where((s) => s.id == id).firstOrNull;
        if (stream == null) {
          throw const FormatException('Unknown share stream completion');
        }
        if (!stream.requested ||
            !stream.finished ||
            (_pending != null && _pendingStream == id)) {
          throw const FormatException('Premature share stream completion');
        }
        if (!_savedStreams.contains(id)) _savedStreams.add(id);
      default:
        throw FormatException(
          'Unsupported share response ${inner.kind}/${inner.tag}',
        );
    }
  }

  Future<bool> poll() async {
    if (!request.exists) throw const FormatException('Share cancelled');
    final elapsedActivity = _now().difference(activity);
    final elapsedStarted = _now().difference(started);
    if (elapsedActivity.inSeconds >= 60 ||
        (!accepted && elapsedStarted.inSeconds >= 600)) {
      throw const FormatException('Share timed out');
    }
    final udpError = _udpError;
    if (udpError != null) {
      _udpError = null;
      throw FormatException(udpError);
    }
    final reliable = _reliable;
    if (reliable != null) {
      reliable.update(elapsedStarted.inMilliseconds);
      reliable.flush();
    }
    if (reliable != null) {
      for (var i = 0; i < 8; i++) {
        final size = reliable.peekSize();
        if (size == null) break;
        if (size > bulkMaxPacket) {
          throw const FormatException('Oversized share event');
        }
        final packet = reliable.recv()!;
        activity = _now();
        await _receive(packet);
        if (complete) return true;
      }
    }
    if (complete) return true;
    // Send file data chunks over the TCP data socket.
    final tcp = _tcp;
    final dataKey = _dataKey;
    if (tcp != null && dataKey != null) {
      for (var i = 0; i < 32; i++) {
        if (_pending == null) {
          final stream = _streams
              .where((s) => s.requested && !s.finished)
              .firstOrNull;
          if (stream == null) break;
          final bytes = await request.offer.read(stream.index, stream.offset);
          final record = sealFileRecord(
            dataKey,
            stream.id,
            stream.offset,
            bytes,
          );
          stream.offset += bytes.length;
          stream.finished = bytes.isEmpty;
          _pending = record;
          _pendingStream = stream.id;
        }
        if (_tcpClosed) {
          throw const FormatException('TCP data socket closed during write');
        }
        try {
          tcp.add(_pending!);
        } catch (_) {
          throw const FormatException('TCP data socket closed during write');
        }
        _pending = null;
        activity = _now();
        try {
          // Flush each chunk so backpressure tracks the phone and progress
          // stays close to what the receiver has actually accepted.
          await tcp.flush();
        } catch (_) {
          throw const FormatException('TCP data socket closed during write');
        }
        final totalSent = _streams.fold<int>(0, (a, s) => a + s.offset);
        request.status('sending', totalSent);
      }
    }
    if (accepted &&
        !finishSent &&
        _streams.isNotEmpty &&
        _savedStreams.length == _streams.length &&
        _streams.every((s) => s.finished) &&
        _pending == null) {
      final finish = Uint8List.fromList([
        ...wireInteger(1, 7),
        ...wireMessage(2, wireInteger(1, 1)),
      ]);
      _send(byteMessage(0, finish));
      finishSent = true;
    }
    return complete;
  }

  Future<void> dispose() async {
    try {
      await _tcpSub?.cancel();
    } catch (_) {}
    try {
      _tcp?.destroy();
    } catch (_) {}
    try {
      await _udpSub?.cancel();
    } catch (_) {}
    try {
      await _udp?.close();
    } catch (_) {}
    await request.offer.close();
  }
}

int handshakeControlNumber(List<int> body, int id) {
  final fields = wireFields(body);
  if (fields == null) throw const FormatException('Malformed control body');
  final matching = fields.where((f) => f.id == id).toList();
  if (matching.length != 1 || matching.first is! WireInteger) {
    throw const FormatException('Missing control integer');
  }
  final v = (matching.first as WireInteger).value;
  if (v < 0 || v > 0xffffffff)
    throw const FormatException('Invalid control integer');
  return v;
}
