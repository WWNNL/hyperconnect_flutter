import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:image/image.dart' as img;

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

  static const String _readFilesJxa = r'''
ObjC.import('AppKit');
try {
  var pb = $.NSPasteboard.generalPasteboard;
  var urls = pb.readObjectsForClassesOptions($([$.NSURL]), $({}));
  var out = [];
  if (urls && !urls.isNil()) {
    var count = urls.count;
    for (var i = 0; i < count; i++) {
      var u = urls.objectAtIndex(i);
      if (u.isFileURL) out.push(u.path.js);
    }
  }
  JSON.stringify({files: out});
} catch (e) {
  JSON.stringify({files: []});
}
''';

  Future<List<String>?> _readFiles() async {
    try {
      final r = await Process.run(
        'osascript',
        const ['-l', 'JavaScript', '-e', _readFilesJxa],
      );
      if (r.exitCode != 0) return null;
      final out = r.stdout is String ? (r.stdout as String).trim() : '';
      if (out.isEmpty) return null;
      final decoded = jsonDecode(out);
      if (decoded is! Map<String, dynamic>) return null;
      final files = decoded['files'];
      if (files is! List) return null;
      final result = files.whereType<String>().where((f) => f.isNotEmpty).toList();
      return result.isEmpty ? null : result;
    } catch (_) {
      return null;
    }
  }

  @override
  Future<ClipboardReadResult> read() async {
    final files = await _readFiles();
    if (files != null && files.isNotEmpty) {
      return ClipboardReadResult(files: files);
    }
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
  Future<void> writeImage(String fileName, String mime, Uint8List bytes) async {
    final tempDir = await Directory.systemTemp.createTemp('hc-clip-');
    String? tempPath;
    try {
      final decoded = img.decodeImage(bytes);
      final isSvg = mime == 'image/svg+xml' || fileName.toLowerCase().endsWith('.svg');
      if (decoded != null) {
        final pngBytes = img.encodePng(decoded);
        tempPath = '${tempDir.path}/clip.png';
        await File(tempPath).writeAsBytes(pngBytes);
      } else if (isSvg) {
        tempPath = '${tempDir.path}/clip.svg';
        await File(tempPath).writeAsBytes(bytes);
      } else {
        throw UnsupportedError('unsupported image format: $mime');
      }
      final escaped = tempPath.replaceAll('\\', '\\\\').replaceAll("'", "\\'");
      final script = isSvg
          ? '''
ObjC.import('AppKit');
try {
  var path = '$escaped';
  var data = \$.NSData.dataWithContentsOfFile(path);
  var pb = \$.NSPasteboard.generalPasteboard;
  pb.clearContents;
  pb.setDataForType(data, 'public.svg-image');
  JSON.stringify({ok: true});
} catch (e) { JSON.stringify({ok: false}); }
'''
          : '''
ObjC.import('AppKit');
try {
  var path = '$escaped';
  var data = \$.NSData.dataWithContentsOfFile(path);
  var rep = \$.NSBitmapImageRep.imageRepWithData(data);
  var tiff = rep.representationUsingTypeProperties(0, \$({}));
  var pb = \$.NSPasteboard.generalPasteboard;
  pb.clearContents;
  pb.setDataForType(data, 'public.png');
  if (tiff && !tiff.isNil()) pb.setDataForType(tiff, 'public.tiff');
  JSON.stringify({ok: true});
} catch (e) { JSON.stringify({ok: false}); }
''';
      final r = await Process.run('osascript', ['-l', 'JavaScript', '-e', script]);
      if (r.exitCode != 0) {
        throw StateError('osascript writeImage failed: ${r.stderr}');
      }
    } finally {
      try {
        await tempDir.delete(recursive: true);
      } catch (_) {}
    }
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
