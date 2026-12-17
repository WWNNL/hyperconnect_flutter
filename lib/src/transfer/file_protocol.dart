import 'dart:convert';
import 'dart:typed_data';

import '../core/bytes.dart';
import '../core/wire.dart';
import 'file_store.dart';

const int maxOutgoingShareSize = 0x7fffffffffffffff;

class ShareManifest {
  final int kind;
  final Uint8List task;
  final List<ShareFileInfo> files;

  const ShareManifest({
    required this.kind,
    required this.task,
    required this.files,
  });
}

class ShareFileInfo {
  final String name;
  final Uint8List id;
  final int size;

  const ShareFileInfo({
    required this.name,
    required this.id,
    required this.size,
  });
}

Uint8List _bytesFieldExact(List<WireField> fields, int id, String label) {
  final matching = fields.where((f) => f.id == id).toList();
  if (matching.length != 1 || matching.first is! WireBytes) {
    throw FormatException('Missing or duplicate $label');
  }
  return (matching.first as WireBytes).value;
}

int _integerFieldExact(List<WireField> fields, int id, String label) {
  final matching = fields.where((f) => f.id == id).toList();
  if (matching.length != 1 || matching.first is! WireInteger) {
    throw FormatException('Missing or duplicate $label');
  }
  return (matching.first as WireInteger).value;
}

void _validateIdentifier(List<int> value) {
  if (value.isEmpty || value.length > 128) {
    throw const FormatException('Invalid file-share identifier');
  }
  for (final c in value) {
    final ok =
        (c >= 48 && c <= 57) ||
        (c >= 65 && c <= 90) ||
        (c >= 97 && c <= 122) ||
        c == 0x2d || // -
        c == 0x5f; // _
    if (!ok) throw const FormatException('Invalid file-share identifier');
  }
}

ShareManifest parseShareRequest(
  List<int> input, {
  int maxTotalSize = maxFileSize,
}) {
  final root = wireFieldsWithLimit(input, 4 * 1024 * 1024);
  if (root == null)
    throw const FormatException('Malformed file-share metadata');
  if (_integerFieldExact(root, 1, 'request kind') != 1) {
    throw const FormatException('Not a file-send request');
  }
  final requestBytes = _bytesFieldExact(root, 2, 'request body');
  final request = wireFieldsWithLimit(requestBytes, 4 * 1024 * 1024);
  if (request == null)
    throw const FormatException('Malformed file-share metadata');
  final kind = _integerFieldExact(request, 1, 'request kind');
  if (kind < 0 || kind > 0xffffffff) {
    throw const FormatException('Invalid share kind');
  }
  final task = _bytesFieldExact(request, 3, 'task');
  _validateIdentifier(task);
  final files = <ShareFileInfo>[];
  var total = 0;
  for (final field in request) {
    if (field is WireBytes && field.id == 5) {
      if (files.length >= 128) {
        throw const FormatException('Too many shared files');
      }
      final fileFields = wireFieldsWithLimit(field.value, 4 * 1024 * 1024);
      if (fileFields == null)
        throw const FormatException('Malformed file-share metadata');
      final nameBytes = _bytesFieldExact(fileFields, 1, 'filename');
      final String name;
      try {
        name = utf8.decode(nameBytes);
      } catch (_) {
        throw const FormatException('Invalid filename');
      }
      if (!validName(name))
        throw const FormatException('Unsafe shared filename');
      final id = _bytesFieldExact(fileFields, 3, 'file id');
      _validateIdentifier(id);
      if (files.any((f) => constantTimeEquals(f.id, id))) {
        throw const FormatException('Duplicate shared file ID');
      }
      final size = _integerFieldExact(fileFields, 2, 'file size');
      if (size < 0) throw const FormatException('Invalid file size');
      total += size;
      if (total > maxTotalSize || total < 0) {
        throw const FormatException('Shared files exceed size limit');
      }
      files.add(ShareFileInfo(name: name, id: id, size: size));
    }
  }
  if (files.isEmpty) {
    throw const FormatException('File-share request contains no files');
  }
  return ShareManifest(kind: kind, task: task, files: files);
}

Uint8List shareAcceptResponse(ShareManifest manifest) {
  final response = <int>[
    ...wireInteger(1, manifest.kind),
    ...wireMessage(2, manifest.task),
    ...wireInteger(3, 0),
  ];
  return Uint8List.fromList([
    ...wireInteger(1, 2),
    ...wireMessage(2, response),
  ]);
}

Uint8List shareCompletion(ShareManifest manifest) {
  return Uint8List.fromList([
    ...wireInteger(1, 8),
    ...wireMessage(2, wireInteger(1, manifest.kind)),
  ]);
}

/// Builds the sender-side manifest (kind 1, task, files with MIME).
Uint8List buildShareRequest({
  required String deviceName,
  required String task,
  required List<({String name, int size, String id, String mime})> files,
}) {
  final body = <int>[
    ...wireInteger(1, 1),
    ...wireMessage(2, utf8.encode(deviceName)),
    ...wireMessage(3, utf8.encode(task)),
  ];
  for (final f in files) {
    final file = <int>[
      ...wireMessage(1, utf8.encode(f.name)),
      ...wireInteger(2, f.size),
      ...wireMessage(3, utf8.encode(f.id)),
      ...wireMessage(5, utf8.encode(f.mime)),
    ];
    body.addAll(wireMessage(5, file));
  }
  return Uint8List.fromList([...wireInteger(1, 1), ...wireMessage(2, body)]);
}
