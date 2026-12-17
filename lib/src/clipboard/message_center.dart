import 'dart:convert';
import 'dart:typed_data';

import '../core/wire.dart';

const int clipboardTopic = 2;
const int maxInlineClipboardText = 3072;
const int _maxPacket = 131072;

class ClipboardTopic {
  final int id;
  final int sequence;
  final Uint8List base;
  final Uint8List extension;

  const ClipboardTopic({
    required this.id,
    required this.sequence,
    required this.base,
    required this.extension,
  });

  /// Only a single inline text item matches this marker.
  String? shortText() {
    if (id != clipboardTopic || base.length != 2) return null;
    if (base[0] & 1 != 0) return null;
    if (base[1] != 236) return null;
    try {
      return utf8.decode(extension);
    } catch (_) {
      return null;
    }
  }
}

List<ClipboardTopic>? decodeClipboardTopics(List<int> rawPacket) {
  final packet = rawPacket is Uint8List
      ? rawPacket
      : Uint8List.fromList(rawPacket);
  if (packet.isEmpty || packet.length > _maxPacket) return null;
  var pos = 1; // skip packet flags
  final topics = <ClipboardTopic>[];
  while (pos < packet.length) {
    if (topics.length == 256) return null;
    if (pos + 2 > packet.length) return null;
    final id = packet[pos];
    final header1 = packet[pos + 1];
    pos += 2;
    if (id >= 254) return null;
    final baseLen = header1 >> 4;
    if (pos + baseLen > packet.length) return null;
    final base = Uint8List.sublistView(packet, pos, pos + baseLen);
    pos += baseLen;
    if (pos + 1 > packet.length) return null;
    final low = packet[pos++];
    int length;
    if (low & 0x80 == 0) {
      length = low;
    } else {
      if (pos + 1 > packet.length) return null;
      final high = packet[pos++];
      if (high & 0x80 != 0) return null;
      length = (low & 0x7f) | (high << 7);
    }
    if (pos + length > packet.length) return null;
    final extension = Uint8List.sublistView(packet, pos, pos + length);
    pos += length;
    topics.add(
      ClipboardTopic(
        id: id,
        sequence: header1 & 15,
        base: Uint8List.fromList(base),
        extension: Uint8List.fromList(extension),
      ),
    );
  }
  return topics;
}

sealed class ClipboardEvent {
  const ClipboardEvent();
}

class ClipboardTextEvent extends ClipboardEvent {
  final String text;
  const ClipboardTextEvent(this.text);
}

class ClipboardUnsupportedEvent extends ClipboardEvent {
  const ClipboardUnsupportedEvent();
}

ClipboardEvent? parseClipboardEvent(List<int> payload) {
  if (payload.isEmpty || payload[0] != 1) return null;
  final networking = payload.sublist(1);
  final fields = wireFields(networking);
  if (fields == null || !fields.contains(const WireInteger(1, 4))) return null;
  final message = wireBytesField(networking, 8);
  if (message == null) return null;
  final packet = wireBytesField(message, 1);
  if (packet == null) return null;
  final topics = decodeClipboardTopics(packet);
  if (topics == null) return null;
  ClipboardTopic? topic;
  for (var i = topics.length - 1; i >= 0; i--) {
    if (topics[i].id == clipboardTopic) {
      topic = topics[i];
      break;
    }
  }
  if (topic == null) return null;
  final text = topic.shortText();
  if (text != null) return ClipboardTextEvent(text);
  return const ClipboardUnsupportedEvent();
}

Uint8List _envelope(List<int> topicPacket) {
  return Uint8List.fromList([
    1,
    ...wireInteger(1, 4),
    ...wireMessage(8, wireMessage(1, topicPacket)),
  ]);
}

Uint8List? clipboardTextPayload(String text, int sequence) {
  final bytes = utf8.encode(text);
  if (bytes.isEmpty || bytes.length > maxInlineClipboardText) return null;
  final packet = <int>[
    0,
    clipboardTopic,
    0x20 | (sequence & 15),
    (sequence & 127) << 1,
    236,
  ];
  final len = bytes.length;
  if (len < 128) {
    packet.add(len);
  } else {
    packet.add((len & 127) | 128);
    packet.add(len >> 7);
  }
  packet.addAll(bytes);
  return _envelope(packet);
}

Uint8List? clipboardFilePayload(String name, int sequence, List<int> mimes) {
  final nameBytes = utf8.encode(name);
  if (nameBytes.isEmpty || nameBytes.length > 240) return null;
  if (mimes.isEmpty || mimes.length > 128) return null;
  final base = <int>[((sequence & 127) << 1) | 1, ...mimes.take(7)];
  final packet = <int>[
    0,
    clipboardTopic,
    ((base.length & 0xff) << 4) | (sequence & 15),
    ...base,
  ];
  final len = nameBytes.length;
  if (len < 128) {
    packet.add(len);
  } else {
    packet.add((len & 127) | 128);
    packet.add(len >> 7);
  }
  packet.addAll(nameBytes);
  return _envelope(packet);
}
