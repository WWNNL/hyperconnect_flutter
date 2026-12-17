import 'dart:typed_data';

const int negotiationMtu = 1200;
const int negotiationLimit = 131072;
const int negotiationWindow = 128;
const Duration negotiationRetransmit = Duration(milliseconds: 350);

class WireSegment {
  final int command;
  final int fragment;
  final int timestamp;
  final int sequence;
  final Uint8List body;
  const WireSegment({
    required this.command,
    required this.fragment,
    required this.timestamp,
    required this.sequence,
    required this.body,
  });
}

Uint8List wirePacket(
  int command,
  int timestamp,
  int sequence,
  int next,
  List<int> body,
) {
  final out = Uint8List(24 + body.length);
  final bd = ByteData.sublistView(out);
  bd.setUint32(0, 0x12345678, Endian.little);
  out[4] = command;
  out[5] = 0;
  out.setAll(6, [128, 0]);
  bd.setUint32(8, timestamp, Endian.little);
  bd.setUint32(12, sequence, Endian.little);
  bd.setUint32(16, next, Endian.little);
  bd.setUint32(20, body.length, Endian.little);
  out.setAll(24, body);
  return out;
}

List<WireSegment>? wireSegments(List<int> raw) {
  final input = raw is Uint8List ? raw : Uint8List.fromList(raw);
  if (input.isEmpty || input.length > 65535) return null;
  var p = 0;
  final result = <WireSegment>[];
  final bd = ByteData.sublistView(input);
  while (p < input.length) {
    if (p + 24 > input.length) return null;
    if (bd.getUint32(p, Endian.little) != 0x12345678) return null;
    final command = input[p + 4];
    if (command < 81 || command > 84) return null;
    final length = bd.getUint32(p + 20, Endian.little);
    if (length < 0) return null;
    final end = p + 24 + length;
    if (end > input.length) return null;
    result.add(
      WireSegment(
        command: command,
        fragment: input[p + 5],
        timestamp: bd.getUint32(p + 8, Endian.little),
        sequence: bd.getUint32(p + 12, Endian.little),
        body: Uint8List.sublistView(input, p + 24, end),
      ),
    );
    p = end;
  }
  return result;
}

class _Outbound {
  final Uint8List body;
  final int fragment;
  DateTime? sent;
  _Outbound(this.body, this.fragment);
}

/// Minimal reliable message transport used for Lyra negotiation (not full KCP).
class NegotiationTransport {
  final void Function(Uint8List data) _sendRaw;
  final DateTime Function() _now;
  late final DateTime _start = _now();

  final Map<int, _Outbound> _outbound = {};
  final Map<int, ({int fragment, Uint8List body})> _incoming = {};
  final List<Uint8List> _ready = [];
  final BytesBuilder _partial = BytesBuilder(copy: false);
  int? _fragmentsLeft;
  int _sendNext = 0;
  int _receiveNext = 0;
  late DateTime _lastPeerPacket = _start;

  NegotiationTransport(this._sendRaw, {DateTime Function()? now})
    : _now = now ?? DateTime.now;

  DateTime get lastPeerActivity => _lastPeerPacket;

  int _elapsedMs() => _now().difference(_start).inMilliseconds;

  Duration? unackedElapsed() {
    DateTime? oldest;
    for (final o in _outbound.values) {
      final sent = o.sent;
      if (sent != null && (oldest == null || sent.isBefore(oldest))) {
        oldest = sent;
      }
    }
    return oldest == null ? null : _now().difference(oldest);
  }

  void ping() {
    final packet = wirePacket(83, _elapsedMs(), 0, _receiveNext, const []);
    _sendRaw(packet);
  }

  void sendBody(List<int> body) {
    if (body.isEmpty || body.length > negotiationLimit) {
      throw const FormatException('Negotiation message exceeds limit');
    }
    final chunkSize = negotiationMtu - 24;
    final count = (body.length + chunkSize - 1) ~/ chunkSize;
    if (_outbound.length + count > negotiationWindow) {
      throw const FormatException('Negotiation send window full');
    }
    final bytes = body is Uint8List ? body : Uint8List.fromList(body);
    for (var i = 0; i < count; i++) {
      final start = i * chunkSize;
      final end = start + chunkSize > bytes.length
          ? bytes.length
          : start + chunkSize;
      _outbound[_sendNext] = _Outbound(
        Uint8List.sublistView(bytes, start, end),
        count - i - 1,
      );
      _sendNext++;
    }
    flush();
  }

  void flush() {
    final now = _now();
    for (final sn in _outbound.keys.toList()) {
      final value = _outbound[sn];
      if (value == null) continue;
      final sent = value.sent;
      if (sent == null || now.difference(sent) >= negotiationRetransmit) {
        final packet = wirePacket(
          81,
          _elapsedMs(),
          sn,
          _receiveNext,
          value.body,
        );
        packet[5] = value.fragment;
        _sendRaw(packet);
        if (_outbound.containsKey(sn)) value.sent = now;
      }
    }
  }

  void ingest(List<int> raw) {
    final segments = wireSegments(raw);
    if (segments == null) return;
    if (segments.isNotEmpty) _lastPeerPacket = _now();
    for (final s in segments) {
      switch (s.command) {
        case 82:
          _outbound.remove(s.sequence);
        case 83:
          _sendRaw(wirePacket(84, 0, 0, _receiveNext, const []));
        case 81:
          if (s.sequence < _receiveNext ||
              s.sequence - _receiveNext < negotiationWindow) {
            if (s.sequence >= _receiveNext) {
              if (s.body.length > 4096 || s.fragment >= 128) {
                throw const FormatException(
                  'Peer segment exceeds negotiation window',
                );
              }
              var buffered = 0;
              for (final v in _incoming.values) {
                buffered += v.body.length;
              }
              if (buffered + s.body.length > negotiationLimit) {
                throw const FormatException(
                  'Peer receive buffer exceeds negotiation limit',
                );
              }
              _incoming.putIfAbsent(
                s.sequence,
                () => (fragment: s.fragment, body: Uint8List.fromList(s.body)),
              );
            }
            while (_incoming.containsKey(_receiveNext)) {
              final entry = _incoming.remove(_receiveNext)!;
              if (_fragmentsLeft != null && entry.fragment != _fragmentsLeft) {
                throw const FormatException(
                  'Invalid negotiation fragment sequence',
                );
              }
              if (_partial.length + entry.body.length > negotiationLimit) {
                throw const FormatException(
                  'Peer message exceeds negotiation limit',
                );
              }
              _partial.add(entry.body);
              _receiveNext++;
              if (entry.fragment == 0) {
                if (_ready.length >= 32) {
                  throw const FormatException('Peer message queue full');
                }
                _ready.add(_partial.takeBytes());
                _fragmentsLeft = null;
              } else {
                _fragmentsLeft = entry.fragment - 1;
              }
            }
            final ack = Uint8List(24);
            final bd = ByteData.sublistView(ack);
            bd.setUint32(0, 0x12345678, Endian.little);
            ack[4] = 82;
            ack.setAll(6, [128, 0]);
            bd.setUint32(8, s.timestamp, Endian.little);
            bd.setUint32(12, s.sequence, Endian.little);
            bd.setUint32(16, _receiveNext, Endian.little);
            _sendRaw(ack);
          }
      }
    }
  }

  Uint8List? takeMessage() => _ready.isEmpty ? null : _ready.removeAt(0);
}
