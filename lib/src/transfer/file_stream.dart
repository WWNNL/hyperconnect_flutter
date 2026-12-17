import 'dart:typed_data';

import '../core/bytes.dart';
import '../core/crypto.dart';
import '../core/tlv.dart';
import 'file_store.dart';

const int fileStreamMaxRecord = 2 * 1024 * 1024 + 4096;

class FileStreamChunk {
  final int stream;
  final int offset;
  final Uint8List data;
  const FileStreamChunk(this.stream, this.offset, this.data);
}

int fileRecordSize(Uint8List header) {
  if (header.length < 10) {
    throw const FormatException('Unsupported file TCP header');
  }
  for (var i = 0; i < 6; i++) {
    if (header[i] != 0)
      throw const FormatException('Unsupported file TCP header');
  }
  final length = readU32be(header, 6);
  if (length < 28 || length > fileStreamMaxRecord) {
    throw const FormatException('Invalid file TCP record size');
  }
  return 10 + length;
}

FileStreamChunk openFileRecord(List<int> key16, List<int> rawRecord) {
  final record = rawRecord is Uint8List
      ? rawRecord
      : Uint8List.fromList(rawRecord);
  if (fileRecordSize(record) != record.length) {
    throw const FormatException('Incomplete file TCP record');
  }
  // Wire order: nonce (12) || tag (16) || ciphertext. AEAD expects ciphertext || tag.
  final nonce = record.sublist(10, 22);
  final tag = record.sublist(22, 38);
  final ciphertext = record.sublist(38);
  final Uint8List plain;
  try {
    plain = aesGcmDecrypt(key16, nonce, [...ciphertext, ...tag]);
  } catch (_) {
    throw const FormatException('File TCP authentication failed');
  }
  if (plain.length < 2) {
    throw const FormatException('Missing file stream footer');
  }
  final footerSize = readU16be(plain, plain.length - 2);
  if (footerSize < 8 || footerSize > 4096 || footerSize + 2 > plain.length) {
    throw const FormatException('Invalid file stream footer size');
  }
  final dataSize = plain.length - footerSize - 2;
  final footer = tlvFrame(plain.sublist(dataSize, plain.length - 2));
  if (footer.kind != 0x100 || footer.tag != 0x100) {
    throw const FormatException('Unsupported file stream footer');
  }
  final fields = tlvNodes(footer.value);
  if (fields == null || fields.length != 4) {
    throw const FormatException('Invalid file stream footer fields');
  }
  Uint8List get(int tag, int kind) {
    final matching = fields.where((f) => f.tag == tag).toList();
    if (matching.length != 1 || matching.first.kind != kind) {
      throw const FormatException('Invalid file stream footer field');
    }
    return matching.first.value;
  }

  if (get(0, 5).isNotEmpty) {
    throw const FormatException('Unexpected inline file stream bytes');
  }
  final stream = readU32be(get(1, 3), 0);
  final offset = ByteData.sublistView(get(2, 4)).getUint64(0, Endian.big);
  final length = readU32be(get(3, 3), 0);
  if (offset > maxFileSize || length != dataSize || length > 2 * 1024 * 1024) {
    throw const FormatException('File stream length or offset mismatch');
  }
  return FileStreamChunk(
    stream,
    offset,
    Uint8List.sublistView(plain, 0, dataSize),
  );
}

Uint8List sealFileRecord(
  List<int> key16,
  int stream,
  int offset,
  List<int> data,
) {
  if (data.length > 2 * 1024 * 1024) {
    throw const FormatException('Oversized outgoing file record');
  }
  final fields = <int>[
    ...tlv(5, 0, const []),
    ...tlv(3, 1, u32be(stream)),
    ...tlv(4, 2, u64be(offset)),
    ...tlv(3, 3, u32be(data.length)),
  ];
  final footer = tlvUnion(0x100, 0x100, fields);
  final plain = <int>[...data, ...footer, ...u16be(footer.length)];
  final nonce = randomBytes(12);
  final sealed = aesGcmEncrypt(key16, nonce, plain);
  final ciphertext = sealed.sublist(0, sealed.length - 16);
  final tag = sealed.sublist(sealed.length - 16);
  final out = Uint8List(10 + 12 + 16 + ciphertext.length);
  out.setAll(6, u32be(12 + 16 + ciphertext.length));
  out.setAll(10, nonce);
  out.setAll(22, tag);
  out.setAll(38, ciphertext);
  return out;
}

class FileStreamReceiver {
  final int stream;
  final String name;
  final int size;
  IncomingFile? _file;
  int _received = 0;

  FileStreamReceiver._(this.stream, this.name, this.size, this._file);

  static Future<FileStreamReceiver> create(
    int stream,
    String directory,
    String name,
    int size,
  ) async {
    final file = await IncomingFile.create(
      directory,
      name,
      size,
      hashBytes: false,
    );
    return FileStreamReceiver._(stream, name, size, file);
  }

  int get received => _received;

  /// Returns true when the authenticated final empty record commits the file.
  Future<bool> push(FileStreamChunk chunk) async {
    final file = _file;
    if (file == null) {
      throw const FormatException('Data after completed file');
    }
    if (chunk.stream != stream || chunk.offset != file.received) {
      throw const FormatException('File stream identity or offset mismatch');
    }
    final ended = chunk.data.isEmpty;
    await file.write(chunk.data);
    _received = file.received;
    if (ended) {
      await file.commit();
      _file = null;
    }
    return ended;
  }

  Future<void> abort() async {
    await _file?.abort();
    _file = null;
  }
}
