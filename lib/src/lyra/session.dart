import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:pointycastle/export.dart';

import '../account/account_client.dart';
import '../clipboard/clipboard_files.dart';
import '../clipboard/clipboard_types.dart';
import '../clipboard/message_center.dart';
import '../core/address.dart';
import '../core/bytes.dart';
import '../core/device_types.dart';
import '../core/crypto.dart';
import '../core/wire.dart';
import '../transfer/file_channel.dart';
import '../transfer/share_queue.dart';
import '../transfer/share_sender.dart';
import 'handshake.dart';
import '../discovery/interfaces.dart' show resolveLocalIpForTarget;
import 'negotiation_transport.dart';
import 'networking.dart';
import 'udp.dart';

class SessionConfig {
  final String dataDir;
  final String receiveDir;
  final AccountSession session;
  final String? mitalkId;
  final String deviceName;
  final int deviceType;
  final BigInt devicePrivateScalar;
  final Uint8List deviceCertDer;
  final Uint8List lv2CertPemBytes;
  final Uint8List didBytes;

  const SessionConfig({
    required this.dataDir,
    required this.receiveDir,
    required this.session,
    this.mitalkId,
    required this.deviceName,
    this.deviceType = xiaomiDeviceTypePc,
    required this.devicePrivateScalar,
    required this.deviceCertDer,
    required this.lv2CertPemBytes,
    required this.didBytes,
  });
}

class SessionTimings {
  final Duration authTimeout;
  final Duration pingInterval;
  final Duration idleTimeout;
  final Duration unackedTimeout;
  final Duration clipboardScan;
  final Duration shareScan;
  final Duration tick;
  final Duration activeTick;

  const SessionTimings({
    this.authTimeout = const Duration(seconds: 20),
    this.pingInterval = const Duration(seconds: 4),
    this.idleTimeout = const Duration(seconds: 10),
    this.unackedTimeout = const Duration(seconds: 6),
    this.clipboardScan = const Duration(milliseconds: 350),
    this.shareScan = const Duration(milliseconds: 100),
    this.tick = const Duration(milliseconds: 20),
    this.activeTick = const Duration(milliseconds: 2),
  });
}

sealed class LyraSessionEvent {
  const LyraSessionEvent();
}

class SessionConnected extends LyraSessionEvent {
  const SessionConnected();
}

class SessionPeerCapabilities extends LyraSessionEvent {
  final Peer peer;
  const SessionPeerCapabilities(this.peer);
}

class SessionIncomingStarted extends LyraSessionEvent {
  final String operationId;
  final String fileName;
  final int fileCount;
  final int totalSize;
  const SessionIncomingStarted({
    required this.operationId,
    required this.fileName,
    required this.fileCount,
    required this.totalSize,
  });
}

class SessionIncomingProgress extends LyraSessionEvent {
  final String operationId;
  final int received;
  final int total;
  const SessionIncomingProgress(this.operationId, this.received, this.total);
}

class SessionIncomingCompleted extends LyraSessionEvent {
  final String operationId;
  final int files;
  const SessionIncomingCompleted(this.operationId, this.files);
}

class SessionIncomingFailed extends LyraSessionEvent {
  final String operationId;
  final String error;
  const SessionIncomingFailed(this.operationId, this.error);
}

class SessionClipboardSent extends LyraSessionEvent {
  final int bytes;
  const SessionClipboardSent(this.bytes);
}

class SessionClipboardReceived extends LyraSessionEvent {
  final int bytes;
  const SessionClipboardReceived(this.bytes);
}

class SessionClipboardText extends LyraSessionEvent {
  final String text;
  const SessionClipboardText(this.text);
}

class SessionClipboardImageOffered extends LyraSessionEvent {
  const SessionClipboardImageOffered();
}

class LyraSession {
  final SessionConfig config;
  final HostPort target;
  final ShareQueue shareQueue;
  final SessionTimings timings;
  final void Function(LyraSessionEvent event) onEvent;
  final Future<UdpSocketLike> Function(InternetAddress bind, int port)?
  socketFactory;

  bool _stopped = false;
  bool _finished = false;
  Object? _fatalError;
  UdpSocketLike? _socket;
  StreamSubscription<UdpPacket>? _udpSub;
  NegotiationTransport? _transport;

  // Handshake state
  late BigInt _ephemeralScalar;
  late Uint8List _clientRandom;
  Uint8List? _info;
  Uint8List? _serverNotify;
  Uint8List? _sessionKey;
  ECPoint? _peerKey;
  bool _finishedSent = false;
  bool _authenticated = false;
  bool _networkReady = false;
  late DateTime _started;
  late DateTime _lastReceived;
  DateTime? _lastKcpPing;

  // Channel state
  ({int peerId, int nonce})? _fileConnection;
  String? _fileService;
  PortBinding? _filePortBinding;
  FileReceiver? _portProbe;
  String? _incomingOpId;
  ShareSender? _sender;
  ClipboardOffer? _clipboardOffer;
  String? _lastText;
  int _sequence = 0;
  DateTime _lastShareScan = DateTime.fromMillisecondsSinceEpoch(0);

  LyraSession({
    required this.config,
    required this.target,
    required this.shareQueue,
    required this.timings,
    required this.onEvent,
    this.socketFactory,
  });

  bool get isNetworkReady => _networkReady;

  void stop() {
    _stopped = true;
  }

  Future<void> run() async {
    _stopped = false;
    _finished = false;
    _fatalError = null;
    final now = DateTime.now();
    _started = now;
    _lastReceived = now;

    _ephemeralScalar = randomScalar();
    final ephemeralPoint = p256.G * _ephemeralScalar;
    final clientPublic = encodePublicPoint(ephemeralPoint!);
    _clientRandom = randomBytes(32);
    final hello = clientHello(clientPublic, _clientRandom);
    final auth = syncAuth(
      config.session.userId,
      randomBytes(8),
      readU32le(randomBytes(4), 0),
      hello,
    );
    final request = syncRequestWithAuth(
      deviceId: readU32be(config.didBytes, 0),
      connectionId: readU32le(randomBytes(4), 0),
      nowMs: now.millisecondsSinceEpoch,
      auth: auth,
      deviceName: config.deviceName,
      deviceType: config.deviceType,
    );
    final bindAddr = target.isIpv4
        ? InternetAddress.anyIPv4
        : InternetAddress.anyIPv6;
    final socket = socketFactory != null
        ? await socketFactory!(bindAddr, 0)
        : await IoUdpSocket.bind(bindAddr, 0);
    _socket = socket;
    _transport = NegotiationTransport((data) {
      socket.send(data, target.address, target.port);
    }, now: DateTime.now);
    _udpSub = socket.incoming.listen((packet) {
      if (packet.src.address != target.ip || packet.port != target.port) return;
      try {
        _transport?.ingest(packet.data);
      } catch (e) {
        _fatalError = e;
      }
    });
    _transport!.sendBody(request);
    _sequence = randomBytes(1)[0];
    _lastShareScan = now.subtract(const Duration(seconds: 1));

    try {
      while (!_stopped && _fatalError == null) {
        await _pump();
        if (_stopped) break;
        final transferActive =
            _sender != null || (_portProbe != null && !_portProbe!.completed());
        await Future<void>.delayed(
          transferActive ? timings.activeTick : timings.tick,
        );
      }
      if (_fatalError != null) {
        throw _fatalError!;
      }
    } finally {
      await _cleanup();
    }
  }

  Future<void> _cleanup() async {
    if (_finished) return;
    _finished = true;
    await _udpSub?.cancel();
    _udpSub = null;
    await _socket?.close();
    _socket = null;
    if (_sender != null) {
      final s = _sender!;
      s.request.fail('Session disconnected');
      shareQueue.cleanupCancel(s.request.operationId);
      await s.dispose();
      _sender = null;
    }
    if (_portProbe != null) {
      final p = _portProbe!;
      final completed = p.completed();
      _portProbe = null;
      if (!completed && _incomingOpId != null) {
        onEvent(SessionIncomingFailed(_incomingOpId!, 'Session disconnected'));
      }
      _incomingOpId = null;
      await p.dispose();
    }
    if (_clipboardOffer != null) {
      await _clipboardOffer!.close();
      _clipboardOffer = null;
    }
  }

  Future<void> _pump() async {
    final transport = _transport;
    final key = _sessionKey;
    if (transport == null) return;
    transport.flush();
    while (true) {
      final message = transport.takeMessage();
      if (message == null) break;
      _lastReceived = DateTime.now();
      await _handleMessage(message);
    }
    // Local clipboard content is polled centrally by AppRuntime and pushed to
    // sessions via handleLocalClipboardContent(), so phone and LAN peers all
    // share one clipboard watcher.
    // Share queue scan
    if (_networkReady &&
        key != null &&
        _sender == null &&
        _fileConnection == null &&
        DateTime.now().difference(_lastShareScan) >= timings.shareScan) {
      _lastShareScan = DateTime.now();
      final request = await shareQueue.nextFor(target);
      if (request != null) {
        final sender = ShareSender(
          request: request,
          deviceName: config.deviceName,
        );
        _sender = sender;
        try {
          final inner = syncReplyForService(
            key32: key,
            signingScalar: config.devicePrivateScalar,
            uid: config.session.userId,
            service: phoneShareService,
          );
          _transport?.sendBody(
            logicalPlainPacket(source: 2, nonce: sender.nonce, inner: inner),
          );
        } catch (e) {
          request.fail(e.toString());
          shareQueue.cleanupCancel(request.operationId);
          await sender.dispose();
          _sender = null;
        }
      }
    }
    // Incoming file probe poll
    final probe = _portProbe;
    if (probe != null) {
      try {
        await probe.poll();
        final sentCount = probe.takeSent();
        if (sentCount != null) {
          onEvent(SessionClipboardSent(sentCount));
          _lastReceived = DateTime.now();
        }
        final manifest = probe.takeManifest();
        if (manifest != null) {
          final op = 'recv-${hexLower(randomBytes(8))}';
          _incomingOpId = op;
          onEvent(
            SessionIncomingStarted(
              operationId: op,
              fileName: manifest.firstName,
              fileCount: manifest.fileCount,
              totalSize: manifest.totalSize,
            ),
          );
        }
        final progress = probe.takeProgress();
        if (progress != null) {
          _lastReceived = DateTime.now();
          final op = _incomingOpId;
          if (op != null) {
            onEvent(SessionIncomingProgress(op, progress.$1, progress.$2));
          }
        }
        final saved = probe.takeSaved();
        if (saved != null) {
          final op = _incomingOpId;
          if (op != null) {
            _incomingOpId = null;
            onEvent(SessionIncomingCompleted(op, saved));
            stderr.writeln(
              '[hyperconnect] incoming file completed: $saved file(s)',
            );
          }
        }
      } catch (e) {
        final completed = probe.completed();
        stderr.writeln(
          '[hyperconnect] incoming file probe failed (completed=$completed): $e',
        );
        _portProbe = null;
        _filePortBinding = null;
        _fileService = null;
        await probe.dispose();
        if (!completed && _incomingOpId != null) {
          final op = _incomingOpId!;
          _incomingOpId = null;
          onEvent(SessionIncomingFailed(op, e.toString()));
        }
      }
    }
    // Outgoing share sender poll
    final sender = _sender;
    if (sender != null) {
      try {
        final done = await sender.poll();
        if (sender.lastActivity.isAfter(_lastReceived)) {
          _lastReceived = sender.lastActivity;
        }
        if (done) {
          shareQueue.cleanupCancel(sender.request.operationId);
          await sender.dispose();
          _sender = null;
          _fileConnection = null;
          _fileService = null;
        }
      } catch (e) {
        sender.request.fail(e.toString());
        shareQueue.cleanupCancel(sender.request.operationId);
        await sender.dispose();
        _sender = null;
        _fileConnection = null;
        _fileService = null;
      }
    }
    // Timeouts and liveness
    final nowAfter = DateTime.now();
    if (!_authenticated &&
        nowAfter.difference(_started) >= timings.authTimeout) {
      throw const FormatException('Phone authentication timed out');
    }
    if (_authenticated) {
      final lastActivity = _transport!.lastPeerActivity.isAfter(_lastReceived)
          ? _transport!.lastPeerActivity
          : _lastReceived;
      if (nowAfter.difference(lastActivity) >= timings.pingInterval &&
          (_lastKcpPing == null ||
              nowAfter.difference(_lastKcpPing!) >= timings.pingInterval)) {
        _transport!.ping();
        _lastKcpPing = nowAfter;
      }
      if (nowAfter.difference(lastActivity) >= timings.idleTimeout ||
          (_transport!.unackedElapsed() ?? Duration.zero) >=
              timings.unackedTimeout) {
        throw const FormatException('Phone connection timed out');
      }
    }
  }

  Future<void> _handleMessage(Uint8List message) async {
    if (message.length < 4) return;
    final body = message.sublist(4);
    // Peer device info
    try {
      _info = nestedField(body, [2, 2, 4, 2]);
    } catch (_) {}
    // Server notify / credential
    if (!_finishedSent && hasNestedField(body, [2, 1, 5, 7, 2, 6, 3])) {
      final info = _info;
      if (info == null) {
        throw const FormatException('Missing peer device info');
      }
      final result = clientFinished(
        clientPrivateScalar: _ephemeralScalar,
        clientPublic65: encodePublicPoint((p256.G * _ephemeralScalar)!),
        devicePrivateScalar: config.devicePrivateScalar,
        deviceCertDer: config.deviceCertDer,
        lv2CertPemBytes: config.lv2CertPemBytes,
        uid: config.session.userId,
        replyBody: body,
        info: info,
      );
      _peerKey = result.peerKey;
      _transport!.sendBody(result.frame);
      _finishedSent = true;
      _serverNotify = body;
    }
    // Server Finished
    if (hasNestedField(body, [2, 1, 5, 7, 2, 6, 5])) {
      final notify = _serverNotify;
      if (notify == null) {
        throw const FormatException('Unexpected server Finished');
      }
      _sessionKey = verifyFinished(
        clientPrivateScalar: _ephemeralScalar,
        clientRandom: _clientRandom,
        notifyReply: notify,
        finishedReply: body,
      );
      _authenticated = true;
      final req = Uint8List.fromList([
        ...wireMessage(2, utf8.encode('00150323')),
        ...wireInteger(4, 16),
        ...wireInteger(5, 10000),
        ...wireInteger(6, 256),
        ...wireInteger(7, 1),
      ]);
      final inner = Uint8List.fromList([
        ...wireInteger(1, 1),
        ...wireMessage(2, req),
      ]);
      _transport!.sendBody(logicalEncrypted(body, _sessionKey!, inner));
    }
    final key = _sessionKey;
    if (key != null && hasNestedField(body, [2, 1])) {
      await _handleLogical(body, key);
    }
    try {
      final heartbeat = nestedField(body, [2, 2, 6]);
      final physical = Uint8List.fromList([
        ...wireInteger(2, 5),
        ...wireMessage(7, heartbeat),
      ]);
      _transport!.sendBody(
        lyraFrame(9, wireMessage(2, wireMessage(2, physical))),
      );
    } catch (_) {}
    if ((message[0] == 0x29 || message[0] == 0x21) &&
        message.length >= 34 &&
        key != null) {
      await _handleModulePayload(message, key);
    }
  }

  int? _optNumber(List<int> input, int id) {
    final fields = wireFields(input);
    if (fields == null) return null;
    for (final f in fields) {
      if (f is WireInteger && f.id == id) return f.value;
    }
    return null;
  }

  Future<void> _handleLogical(Uint8List body, List<int> key) async {
    final logical = nestedField(body, [2, 1]);
    final flag = _optNumber(logical, 4) ?? 0;
    final peerKey = _peerKey;
    final sender = _sender;
    if (sender != null && peerKey != null) {
      final dest = _optNumber(logical, 2) ?? 0;
      final nonce = _optNumber(logical, 3) ?? 0;
      if (dest == 2 && nonce == sender.nonce && flag == 0) {
        // body field 1 == 4 means peer closed the channel
        try {
          final inner = nestedField(logical, [5]);
          if (_optNumber(inner, 1) == 4) {
            int code = 0;
            try {
              final closeInfo = nestedField(logical, [5, 5]);
              code = _optNumber(closeInfo, 1) ?? 0;
            } catch (_) {}
            sender.request.fail('Peer closed share channel (code $code)');
            shareQueue.cleanupCancel(sender.request.operationId);
            await sender.dispose();
            _sender = null;
            _fileConnection = null;
            _fileService = null;
            return;
          }
        } catch (_) {}
      }
      if (dest == 2 && nonce == sender.nonce && flag == 0) {
        IncomingChannel? incoming;
        try {
          incoming = incomingShareResponse(logical, key, peerKey, sender.nonce);
        } catch (e) {
          sender.request.fail(e.toString());
          shareQueue.cleanupCancel(sender.request.operationId);
          await sender.dispose();
          _sender = null;
          _fileConnection = null;
          _fileService = null;
          return;
        }
        if (incoming == null) return;
        sender.peerId = incoming.peerId;
        _fileConnection = (peerId: incoming.peerId, nonce: incoming.nonce);
        _fileService = phoneShareService;
        _transport!.sendBody(
          logicalPacket(
            source: 2,
            destination: incoming.peerId,
            nonce: incoming.nonce,
            sessionKey: key,
            inner: sender.logicalRequest(),
          ),
        );
        return;
      }
    }
    if (peerKey != null) {
      IncomingChannel? incoming;
      try {
        incoming = incomingChannel(logical, key, peerKey, 0);
      } catch (_) {
        incoming = null;
      }
      if (incoming != null) {
        if (_sender != null) return;
        if (isClipboardService(incoming.service) && _clipboardOffer == null) {
          return;
        }
        await _dropProbe();
        _filePortBinding = null;
        _fileService = incoming.service;
        final inner = syncReplyForService(
          key32: key,
          signingScalar: config.devicePrivateScalar,
          uid: config.session.userId,
          service: incoming.service,
        );
        final response = Uint8List.fromList([
          ...wireInteger(1, 2),
          ...wireInteger(2, incoming.peerId),
          ...wireInteger(3, incoming.nonce),
          ...wireMessage(5, inner),
        ]);
        _transport!.sendBody(
          lyraFrame(17, wireMessage(2, wireMessage(1, response))),
        );
        _fileConnection = (peerId: incoming.peerId, nonce: incoming.nonce);
      }
    }
    if (flag != 1) {
      // Unencrypted logical branch: peer channel close.
      if (_fileConnection != null) {
        int? innerType;
        try {
          final inner = nestedField(logical, [5]);
          innerType = _optNumber(inner, 1);
        } catch (_) {}
        if (innerType == 4 &&
            _optNumber(logical, 2) == 2 &&
            _optNumber(logical, 1) == _fileConnection!.peerId &&
            _optNumber(logical, 3) == _fileConnection!.nonce) {
          int code = 0;
          try {
            final closeInfo = nestedField(logical, [5, 5]);
            code = _optNumber(closeInfo, 1) ?? 0;
          } catch (_) {}
          if (_sender != null) {
            final s = _sender!;
            s.request.fail('Peer closed share channel (code $code)');
            shareQueue.cleanupCancel(s.request.operationId);
            await s.dispose();
            _sender = null;
          }
          _fileConnection = null;
          _filePortBinding = null;
          if (_portProbe != null && !_portProbe!.completed()) {
            if (_incomingOpId != null) {
              final op = _incomingOpId!;
              _incomingOpId = null;
              onEvent(
                SessionIncomingFailed(op, 'Peer closed channel (code $code)'),
              );
            }
          }
          await _dropProbe();
          _fileService = null;
          return;
        }
      }
      return;
    }
    // Encrypted logical payload
    final encrypted = nestedField(logical, [5]);
    if (encrypted.length < 28) {
      throw const FormatException('Truncated encrypted logical frame');
    }
    final Uint8List plaintext;
    try {
      plaintext = aesGcmDecrypt(
        key,
        encrypted.sublist(0, 12),
        encrypted.sublist(12),
      );
    } catch (_) {
      throw const FormatException('Logical frame auth failed');
    }
    if (!_networkReady && _optNumber(plaintext, 1) == 2) {
      final response = nestedField(plaintext, [3]);
      if ((_optNumber(response, 1) ?? 0) != 0) {
        throw const FormatException('Phone rejected logical connection');
      }
      final ack = Uint8List.fromList([
        ...wireInteger(1, 3),
        ...wireMessage(4, const []),
      ]);
      _transport!.sendBody(logicalEncrypted(body, key, ack));
      _transport!.sendBody(
        networkingProbe(
          deviceName: config.deviceName,
          deviceType: config.deviceType,
          mitalkId: config.mitalkId,
          did4: config.didBytes,
          uid: config.session.userId,
          devicePrivateScalar: config.devicePrivateScalar,
          deviceCertDer: config.deviceCertDer,
          sessionKey: key,
        ),
      );
      _networkReady = true;
      stderr.writeln(
        '[hyperconnect] session ${target.toString()} network ready (deviceName=${config.deviceName}, deviceType=${config.deviceType})',
      );
      onEvent(const SessionConnected());
      return;
    }
    if (_optNumber(logical, 2) == 2) {
      final conn = _fileConnection;
      if (conn == null ||
          _optNumber(logical, 1) != conn.peerId ||
          _optNumber(logical, 3) != conn.nonce) {
        throw const FormatException(
          'Unexpected file-channel connection identity',
        );
      }
      final outgoing = _sender;
      if (outgoing != null) {
        final response = nestedField(plaintext, [3]);
        final code = _optNumber(response, 1) ?? 0;
        if (code != 0) {
          outgoing.request.fail('Peer rejected share channel (code $code)');
          shareQueue.cleanupCancel(outgoing.request.operationId);
          await outgoing.dispose();
          _sender = null;
          _fileConnection = null;
          _fileService = null;
          return;
        }
        final ack = Uint8List.fromList([
          ...wireInteger(1, 3),
          ...wireMessage(4, const []),
        ]);
        _transport!.sendBody(logicalEncrypted(body, key, ack));
        final payload = <int>[outgoing.peerId!, 0, ...outgoing.portRequest()];
        _transport!.sendBody(lyraFrame(0x29, payload));
        return;
      }
      if (_optNumber(plaintext, 1) == 1) {
        final request = nestedField(plaintext, [2]);
        final serviceBytes = nestedField(request, [2]);
        if (_fileService == null ||
            !constantTimeEquals(utf8.encode(_fileService!), serviceBytes)) {
          throw const FormatException('Unexpected file-channel service');
        }
        _filePortBinding = PortBinding.fromUserInfo(nestedField(request, [3]));
        final response = Uint8List.fromList([
          ...wireInteger(1, 2),
          ...wireMessage(3, wireInteger(3, 1)),
        ]);
        _transport!.sendBody(logicalEncrypted(body, key, response));
      }
      return;
    }
  }

  Future<void> _handleModulePayload(Uint8List message, List<int> key) async {
    stderr.writeln(
      '[hyperconnect] rx frame kind=0x${message[0].toRadixString(16)} len=${message.length} head=${message.sublist(4, 8).toList()}',
    );
    if (message[0] == 0x21) {
      if (message.length < 4 + 2 + 28 || message[4] != 1) return;
      final payload = message.sublist(5);
      try {
        final plaintext = aesGcmDecrypt(
          key,
          payload.sublist(0, 12),
          payload.sublist(12),
        );
        await _handleDecryptedNetworking(plaintext);
      } catch (_) {}
      return;
    }
    if (message[4] == 2 && _fileConnection == null) return;
    if (_fileConnection != null &&
        message[4] == 2 &&
        (message[5] == 0 || message[5] == 1)) {
      final Uint8List plaintext;
      if (message[5] == 1) {
        try {
          plaintext = aesGcmDecrypt(
            key,
            message.sublist(6, 18),
            message.sublist(18),
          );
        } catch (_) {
          throw const FormatException('File-channel payload auth failed');
        }
      } else {
        plaintext = message.sublist(6);
      }
      ChannelControl? control;
      try {
        control = channelControl(plaintext);
      } catch (_) {
        control = null;
      }
      if (control == null) return;
      final outgoing = _sender;
      if (outgoing != null) {
        try {
          await outgoing.connect(control, target.address);
        } catch (e) {
          outgoing.request.fail(e.toString());
          shareQueue.cleanupCancel(outgoing.request.operationId);
          await outgoing.dispose();
          _sender = null;
          _fileConnection = null;
          _fileService = null;
          rethrow;
        }
        return;
      }
      if (control.kind == 2) {
        final request = portRequestFromControl(control);
        final binding = _filePortBinding;
        if (binding == null) {
          throw const FormatException('Missing bulk port binding');
        }
        binding.verify(request);
        final localIp = await resolveLocalIpForTarget(target.address);
        final probe = await FileReceiver.open(
          local: localIp,
          peer: target.address,
          transferKey: request.transferKey,
          receiveDirectory: config.receiveDir,
        );
        if (_fileService != null && isClipboardService(_fileService!)) {
          final offer = _clipboardOffer;
          if (offer == null) {
            await probe.dispose();
            throw const FormatException('Expired clipboard offer');
          }
          probe.serveClipboard(offer);
        }
        final response = portResponse(request, 1, probe.port);
        final payload = <int>[_fileConnection!.peerId, 0, ...response];
        _transport!.sendBody(lyraFrame(0x29, payload));
        _portProbe = probe;
      }
      return;
    }
    if (message[4] == 1 && (message[5] == 1 || message[5] == 0)) {
      final Uint8List plaintext;
      if (message[5] == 1) {
        try {
          plaintext = aesGcmDecrypt(
            key,
            message.sublist(6, 18),
            message.sublist(18),
          );
        } catch (_) {
          throw const FormatException('Networking payload auth failed');
        }
      } else {
        plaintext = message.sublist(6);
      }
      await _handleDecryptedNetworking(plaintext);
    }
  }

  Future<void> _handleDecryptedNetworking(Uint8List plaintext) async {
    final peer = parsePeer(plaintext);
    if (peer != null) {
      onEvent(SessionPeerCapabilities(peer));
    }
    final ev = parseClipboardEvent(plaintext);
    if (ev == null) {
      stderr.writeln(
        '[hyperconnect] rx networking plaintext (${plaintext.length} bytes) not clipboard/peer: ${plaintext.length > 48 ? plaintext.sublist(0, 48).toList() : plaintext.toList()}',
      );
    }
    if (ev is ClipboardTextEvent) {
      if (_lastText != ev.text) {
        stderr.writeln(
          '[hyperconnect] phone clipboard -> pc (${utf8.encode(ev.text).length} bytes)',
        );
        await _closeClipboardOffer();
        if (_fileService != null && isClipboardService(_fileService!)) {
          await _dropProbe();
          _fileConnection = null;
          _filePortBinding = null;
          _fileService = null;
        }
        _lastText = ev.text;
        onEvent(SessionClipboardText(ev.text));
        onEvent(SessionClipboardReceived(utf8.encode(ev.text).length));
      }
    }
  }

  /// Pushes locally copied clipboard content to the connected phone.
  Future<void> handleLocalClipboardContent(ClipboardContent content) async {
    final key = _sessionKey;
    final transport = _transport;
    if (!_networkReady || key == null || transport == null) return;
    switch (content) {
      case ClipboardText(:final text):
        if (text == _lastText) return;
        _sequence = (_sequence % 127) + 1;
        final payload = clipboardTextPayload(text, _sequence);
        if (payload != null) {
          transport.sendBody(encryptedPayload(key, payload));
          stderr.writeln(
            '[hyperconnect] clipboard -> phone (${utf8.encode(text).length} bytes, seq=$_sequence)',
          );
          onEvent(SessionClipboardSent(utf8.encode(text).length));
        } else {
          stderr.writeln(
            '[hyperconnect] clipboard text skipped (empty or >3072 bytes)',
          );
        }
        _lastText = text;
      case ClipboardImage(:final name, :final bytes):
        _sequence = (_sequence % 127) + 1;
        try {
          await _closeClipboardOffer();
          final offer = await ClipboardOffer.fromContent(
            ClipboardImage(name, bytes),
            _sequence,
          );
          transport.sendBody(encryptedPayload(key, offer.announcement()));
          onEvent(const SessionClipboardImageOffered());
          _clipboardOffer = offer;
          _lastText = null;
        } catch (_) {}
      case ClipboardFiles(:final paths):
        _sequence = (_sequence % 127) + 1;
        try {
          await _closeClipboardOffer();
          final offer = await ClipboardOffer.fromContent(
            ClipboardFiles(paths),
            _sequence,
          );
          transport.sendBody(encryptedPayload(key, offer.announcement()));
          _clipboardOffer = offer;
          _lastText = null;
        } catch (_) {}
      case ClipboardUnsupported():
        break;
    }
  }

  Future<void> _closeClipboardOffer() async {
    final offer = _clipboardOffer;
    _clipboardOffer = null;
    if (offer != null) {
      await offer.close();
    }
  }

  Future<void> _dropProbe() async {
    final probe = _portProbe;
    _portProbe = null;
    if (probe != null) {
      await probe.dispose();
    }
  }
}
