import 'dart:convert';
import 'dart:typed_data';

import '../core/bytes.dart';
import '../core/crypto.dart';
import '../core/tlv.dart';
import 'file_store.dart';

const int bulkMaxPacket = 65535;
const int bulkOverhead = 32;

/// Validates concatenated KCP-like segments before handing them to the reliability engine.
void validateBulkDatagram(List<int> raw) {
  final packet = raw is Uint8List ? raw : Uint8List.fromList(raw);
  if (packet.isEmpty || packet.length > bulkMaxPacket) {
    throw const FormatException('Invalid bulk datagram size');
  }
  var offset = 0;
  var count = 0;
  while (offset < packet.length) {
    count++;
    if (count > 64 || packet.length - offset < 24) {
      throw const FormatException('Invalid reliable bulk segment');
    }
    if (readU32le(packet, offset) != 0x12345678) {
      throw const FormatException('Unknown reliable bulk conversation');
    }
    final command = packet[offset + 4];
    final length = readU32le(packet, offset + 20);
    if (command < 81 || command > 84) {
      throw const FormatException('Unsupported reliable bulk command');
    }
    if (packet[offset + 5] >= 128) {
      throw const FormatException('Too many reliable bulk fragments');
    }
    if (length < 0 || length > 2048 || length > packet.length - offset - 24) {
      throw const FormatException('Invalid reliable bulk segment length');
    }
    if (command != 81 && length != 0) {
      throw const FormatException('Unexpected reliable bulk control payload');
    }
    offset += 24 + length;
  }
}

Uint8List sealBulk(List<int> key32, List<int> plaintext) {
  if (plaintext.isEmpty || plaintext.length > bulkMaxPacket - bulkOverhead) {
    throw const FormatException('Invalid bulk packet size');
  }
  final nonce = randomBytes(12);
  final ciphertext = aesGcmEncrypt(key32, nonce, plaintext);
  final out = Uint8List(4 + 12 + ciphertext.length);
  out[0] = 0x81;
  out[1] = 0x04;
  out.setAll(2, u16be(plaintext.length + bulkOverhead));
  out.setAll(4, nonce);
  out.setAll(16, ciphertext);
  return out;
}

Uint8List openBulk(List<int> key32, List<int> raw) {
  final packet = raw is Uint8List ? raw : Uint8List.fromList(raw);
  if (packet.length < bulkOverhead + 1 || packet.length > bulkMaxPacket) {
    throw const FormatException('Invalid bulk packet length');
  }
  int header;
  if (packet[0] == 0x81 && packet[1] == 0x04) {
    header = 4;
  } else if (packet[0] == 0x82 &&
      (packet[1] == 0x18 || packet[1] == 0x58) &&
      packet.length >= 8) {
    if (packet[4] != 0 || packet[5] != 0 || packet[6] != 0 || packet[7] != 1) {
      throw const FormatException('Multipart bulk packet requires reassembly');
    }
    header = 8;
  } else {
    throw const FormatException('Unsupported bulk packet header');
  }
  if (readU16be(packet, 2) != packet.length) {
    throw const FormatException('Incomplete bulk packet');
  }
  final nonce = packet.sublist(header, header + 12);
  final ciphertext = packet.sublist(header + 12);
  return aesGcmDecrypt(key32, nonce, ciphertext);
}

Uint8List? negotiationReply(List<int> input, int serverId) {
  final branch = tlvFrame(input);
  if (branch.kind != 0x100 || branch.tag != 0) return null;
  final fields = tlvNodes(branch.value);
  if (fields == null || fields.length != 3) {
    throw const FormatException('Invalid bulk client-info fields');
  }
  int integer(int tag) {
    final matching = fields.where((f) => f.tag == tag).toList();
    if (matching.length != 1) {
      throw const FormatException(
        'Missing or duplicate bulk client-info field',
      );
    }
    final node = matching.first;
    if (node.kind != 3 || node.value.length != 4) {
      throw const FormatException('Invalid bulk client-info field');
    }
    return readU32be(node.value, 0);
  }

  if (serverId == 0 || integer(0) != serverId) {
    throw const FormatException('Wrong bulk server identity');
  }
  if (integer(1) != 1) {
    throw const FormatException('Unsupported bulk event protocol version');
  }
  final maximum = integer(2);
  if (maximum < 32 || maximum > 0xff00) {
    throw const FormatException('Invalid bulk event packet limit');
  }
  final server = <int>[
    ...tlv(3, 0, u32be(serverId)),
    ...tlv(3, 1, u32be(maximum)),
  ];
  return tlvUnion(4, 0x100, server);
}

Uint8List dataSocketOffer(int port, List<int> challenge16) {
  if (port == 0) throw const FormatException('Invalid file data socket port');
  if (challenge16.length != 16)
    throw const FormatException('Invalid challenge length');
  final handshake = <int>[
    ...tlv(3, 0, u32be(0)),
    ...tlv(3, 1, u32be(1)),
    ...tlv(3, 2, u32be(0)),
    ...tlv(3, 3, u32be(port)),
    ...tlv(5, 4, challenge16),
    ...tlv(1, 5, const [1]),
  ];
  final express = tlvUnion(1, 0x100, handshake);
  return tlvUnion(1, 0x100, tlv(5, 0, express));
}

Uint8List byteMessage(int id, List<int> bytes) {
  if (bytes.length > 61440) {
    throw const FormatException('Oversized Express byte response');
  }
  final fields = <int>[
    ...tlv(3, 0, u32be(id)),
    ...tlv(5, 1, bytes),
    ...tlv(1, 2, const [0]),
  ];
  final express = tlvUnion(2, 0x100, fields);
  return tlvUnion(1, 0x100, tlv(5, 0, express));
}

class StreamOffer {
  final int id;
  final int? length;
  final String name;
  final Uint8List tag;

  const StreamOffer({
    required this.id,
    required this.length,
    required this.name,
    required this.tag,
  });
}

StreamOffer? streamOffer(List<int> input) {
  final packet = tlvFrame(input);
  if (packet.kind != 0x100 || packet.tag != 3) return null;
  final fields = tlvNodes(packet.value);
  if (fields == null || fields.length != 6) {
    throw const FormatException('Invalid stream-offer fields');
  }
  Uint8List get(int tag, int kind) {
    final matching = fields.where((f) => f.tag == tag).toList();
    if (matching.length != 1) {
      throw const FormatException('Missing or duplicate stream-offer field');
    }
    final f = matching.first;
    if (f.kind != kind) {
      throw const FormatException('Invalid stream-offer field kind');
    }
    return f.value;
  }

  // tag 0: packet type
  final _ = get(0, 3);
  final idBytes = get(1, 3);
  final id = readU32be(idBytes, 0);
  final lengthBytes = get(2, 4);
  final length = ByteData.sublistView(lengthBytes).getInt64(0, Endian.big);
  get(3, 5); // content type
  final String name;
  try {
    name = utf8.decode(get(4, 5));
  } catch (_) {
    throw const FormatException('Invalid stream filename');
  }
  final tag = get(5, 5);
  if (id > 0x7fffffff || length < -1 || length > maxFileSize) {
    throw const FormatException('Invalid stream identity or length');
  }
  if (!validName(name)) {
    throw const FormatException('Unsafe stream filename');
  }
  return StreamOffer(
    id: id,
    length: length >= 0 ? length : null,
    name: name,
    tag: tag,
  );
}

/// Receiver -> sender notification that one share stream was saved successfully.
Uint8List streamResult(int id, {int result = 1}) {
  if (id <= 0 || id > 0x7fffffff) {
    throw const FormatException('Invalid share stream identity');
  }
  final fields = <int>[...tlv(3, 1, u32be(id)), ...tlv(3, 2, u32be(result))];
  return sdkBytes(tlvUnion(5, 0x100, fields));
}

Uint8List streamBegin(int id) {
  final fields = <int>[
    ...tlv(3, 0, u32be(0)),
    ...tlv(3, 1, u32be(id)),
    ...tlv(3, 2, u32be(2)),
  ];
  final express = tlvUnion(4, 0x100, fields);
  return tlvUnion(1, 0x100, tlv(5, 0, express));
}

Uint8List sdkBytes(List<int> bytes) {
  if (bytes.length > 61440) {
    throw const FormatException('Oversized clipboard response');
  }
  return tlvUnion(1, 0x100, tlv(5, 0, bytes));
}

Uint8List sdkStream(int id, int size, String name, String mime) {
  if (id <= 0 ||
      id > 0x7fffffff ||
      size < 0 ||
      size > maxFileSize ||
      !validName(name)) {
    throw const FormatException('Invalid clipboard stream');
  }
  final mimeBytes = ascii.encode(mime);
  if (mimeBytes.length > 128 || mimeBytes.any((b) => b < 0x21 || b > 0x7e)) {
    throw const FormatException('Invalid file MIME');
  }
  final header = <int>[
    ...tlv(4, 0, u64be(size)),
    ...tlv(5, 1, mimeBytes),
    ...tlv(5, 2, utf8.encode(name)),
    ...tlv(5, 3, const []),
  ];
  final payload = <int>[...u16be(0), ...tlv(0x100, 0, header)];
  final fields = <int>[
    ...tlv(3, 0, u32be(id)),
    ...tlv(3, 1, u32be(1)),
    ...tlv(0x101, 2, payload),
  ];
  return tlvUnion(2, 0x100, fields);
}

Uint8List sdkEvent(int id, int event) {
  if (id <= 0 || event < 2 || event > 5) {
    throw const FormatException('Invalid clipboard stream event');
  }
  final fields = <int>[
    ...tlv(3, 0, u32be(id)),
    ...tlv(3, 1, u32be(event)),
    ...tlv(0x101, 2, const [0xff, 0xff]),
  ];
  return tlvUnion(2, 0x100, fields);
}

({int id, int event}) sdkEventValue(TlvNode packet) {
  if (packet.kind != 0x100 || packet.tag != 2) {
    throw const FormatException('Unexpected clipboard frame');
  }
  final fields = tlvNodes(packet.value);
  if (fields == null ||
      fields.length != 3 ||
      fields[0].kind != 3 ||
      fields[0].tag != 0 ||
      fields[1].kind != 3 ||
      fields[1].tag != 1 ||
      fields[2].kind != 0x101 ||
      fields[2].tag != 2 ||
      fields[2].value.length != 2 ||
      fields[2].value[0] != 0xff ||
      fields[2].value[1] != 0xff) {
    throw const FormatException('Invalid clipboard stream event');
  }
  final id = readU32be(fields[0].value, 0);
  final event = readU32be(fields[1].value, 0);
  if (id <= 0 || event < 2 || event > 5) {
    throw const FormatException('Unknown clipboard stream event');
  }
  return (id: id, event: event);
}

Uint8List sdkData(int id, int offset, List<int> data) {
  if (id <= 0 || data.length > 16384 || offset < 0) {
    throw const FormatException('Invalid clipboard data chunk');
  }
  final fields = <int>[
    ...tlv(3, 0, u32be(id)),
    ...tlv(4, 1, i64be(offset)),
    ...tlv(3, 2, u32be(data.length)),
    ...tlv(5, 3, data),
  ];
  return tlvUnion(3, 0x100, fields);
}

class BytesAssembler {
  int? _id;
  final BytesBuilder _bytes = BytesBuilder(copy: false);

  Uint8List? push(List<int> packet) {
    final branch = tlvFrame(packet);
    if (branch.kind != 0x100 || branch.tag != 2) return null;
    final fields = tlvNodes(branch.value);
    if (fields == null || fields.length != 3) {
      throw const FormatException('Invalid Express byte fields');
    }
    Uint8List get(int tag, int kind) {
      final matching = fields.where((f) => f.tag == tag).toList();
      if (matching.length != 1) {
        throw const FormatException('Missing or duplicate Express byte field');
      }
      final f = matching.first;
      if (f.kind != kind) {
        throw const FormatException('Invalid Express byte field kind');
      }
      return f.value;
    }

    final id = readU32be(get(0, 3), 0);
    final bytes = get(1, 5);
    final moreBytes = get(2, 1);
    if (moreBytes.length != 1 || moreBytes[0] > 1 || bytes.length > 61440) {
      throw const FormatException('Invalid Express byte chunk');
    }
    final more = moreBytes[0];
    if (_id != null && _id != id) {
      throw const FormatException('Interleaved Express byte packets');
    }
    if (_bytes.length + bytes.length > 4 * 1024 * 1024) {
      throw const FormatException('Oversized Express control message');
    }
    _id = id;
    _bytes.add(bytes);
    if (more == 0) {
      _id = null;
      return _bytes.takeBytes();
    }
    return null;
  }
}
