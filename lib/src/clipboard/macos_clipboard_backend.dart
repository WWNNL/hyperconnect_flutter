import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'clipboard_backend.dart';

/// macOS clipboard backend using the built-in pbpaste / pbcopy commands.
class MacClipboardBackend implements ClipboardBackend {
  @override
  String get name => 'macos-pbcopy';

  static const String _readImageJxa = r'''
ObjC.import('AppKit');
function isNil(x) { return !x || (x.isNil && x.isNil()); }
try {
  var pb = $.NSPasteboard.generalPasteboard;
  var data = pb.dataForType('public.png');
  if (isNil(data)) {
    var tiff = pb.dataForType('public.tiff');
    if (!isNil(tiff)) {
      var rep = $.NSBitmapImageRep.imageRepWithData(tiff);
      if (!isNil(rep)) {
        data = rep.representationUsingTypeProperties(4, $({}));
      }
    }
  }
  if (isNil(data)) {
    JSON.stringify({type: 'none'});
  } else {
    JSON.stringify({
      type: 'png',
      data: data.base64EncodedStringWithOptions(0).js
    });
  }
} catch (e) {
  JSON.stringify({type: 'none'});
}
''';

  Future<ClipboardReadResult> _readImage() async {
    try {
      final r = await Process.run(
        'osascript',
        const ['-l', 'JavaScript', '-e', _readImageJxa],
      );
      if (r.exitCode != 0) return const ClipboardReadResult();
      final out = r.stdout is String ? (r.stdout as String).trim() : '';
      if (out.isEmpty) return const ClipboardReadResult();
      final decoded = jsonDecode(out);
      if (decoded is! Map<String, dynamic>) return const ClipboardReadResult();
      if (decoded['type'] != 'png') return const ClipboardReadResult();
      final data = decoded['data'];
      if (data is! String || data.isEmpty) return const ClipboardReadResult();
      final bytes = base64Decode(data);
      if (bytes.isEmpty || bytes.length > 32 * 1024 * 1024) {
        return const ClipboardReadResult();
      }
      return ClipboardReadResult(imagePng: Uint8List.fromList(bytes));
    } catch (_) {
      return const ClipboardReadResult();
    }
  }

  @override
  Future<ClipboardReadResult> read() async {
    try {
      final r = await Process.run('pbpaste', const []);
      if (r.exitCode == 0) {
        final out = r.stdout is String ? r.stdout as String : '';
        if (out.isNotEmpty) return ClipboardReadResult(text: out);
      }
    } catch (_) {}
    return _readImage();
  }

  @override
  Future<void> writeText(String text) async {
    final proc = await Process.start('pbcopy', const []);
    proc.stdin.add(utf8.encode(text));
    await proc.stdin.close();
    final code = await proc.exitCode;
    if (code != 0) {
      throw StateError('pbcopy failed with exit code $code');
    }
  }
}
