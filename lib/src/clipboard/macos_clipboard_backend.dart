import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:image/image.dart' as img;

import 'clipboard_backend.dart';

/// macOS clipboard backend using the built-in pbpaste / pbcopy commands.
class MacClipboardBackend implements ClipboardBackend {
  @override
  String get name => 'macos-pbcopy';

  static String _readImageJxaFor(String outPath) {
    final escaped = outPath.replaceAll('\\', '\\\\').replaceAll("'", "\\'");
    return '''
ObjC.import('AppKit');
function isNil(x) {
  if (!x) return true;
  try {
    var n = x.isNil;
    if (typeof n === 'function') return !!n.call(x);
    if (typeof n === 'boolean') return n;
  } catch (e) {}
  return false;
}
try {
  var pb = \$.NSPasteboard.generalPasteboard;
  var data = pb.dataForType('public.png');
  if (isNil(data)) {
    var tiff = pb.dataForType('public.tiff');
    if (!isNil(tiff)) {
      var rep = \$.NSBitmapImageRep.imageRepWithData(tiff);
      if (!isNil(rep)) {
        data = rep.representationUsingTypeProperties(4, \$({}));
      }
    }
  }
  if (isNil(data)) {
    'none';
  } else {
    data.writeToFileAtomically('$escaped', true) ? 'ok' : 'fail';
  }
} catch (e) {
  'error';
}
''';
  }

  Future<ClipboardReadResult> _readImage() async {
    Directory? tempDir;
    try {
      tempDir = await Directory.systemTemp.createTemp('hc-clip-read-');
      final outPath = '${tempDir.path}/clip.png';
      final r = await Process.run('osascript', [
        '-l',
        'JavaScript',
        '-e',
        _readImageJxaFor(outPath),
      ]);
      if (r.exitCode != 0) return const ClipboardReadResult();
      final out = r.stdout is String ? (r.stdout as String).trim() : '';
      if (out != 'ok') return const ClipboardReadResult();
      final file = File(outPath);
      if (!await file.exists()) return const ClipboardReadResult();
      final bytes = await file.readAsBytes();
      if (bytes.isEmpty || bytes.length > 32 * 1024 * 1024) {
        return const ClipboardReadResult();
      }
      return ClipboardReadResult(imagePng: Uint8List.fromList(bytes));
    } catch (_) {
      return const ClipboardReadResult();
    } finally {
      try {
        await tempDir?.delete(recursive: true);
      } catch (_) {}
    }
  }

  static const String _readFilesJxa = r'''
ObjC.import('AppKit');
function isNil(x) {
  if (!x) return true;
  try {
    var n = x.isNil;
    if (typeof n === 'function') return !!n.call(x);
    if (typeof n === 'boolean') return n;
  } catch (e) {}
  return false;
}
try {
  var pb = $.NSPasteboard.generalPasteboard;
  var urls = pb.readObjectsForClassesOptions($([$.NSURL]), $({}));
  var out = [];
  if (!isNil(urls)) {
    var count = urls.count;
    for (var i = 0; i < count; i++) {
      var u = urls.objectAtIndex(i);
      if (!isNil(u)) {
        var up = u.path;
        if (!isNil(up)) out.push(up.js);
      }
    }
  }
  JSON.stringify({files: out});
} catch (e) {
  JSON.stringify({files: []});
}
''';

  Future<List<String>?> _readFiles() async {
    try {
      final r = await Process.run('osascript', const [
        '-l',
        'JavaScript',
        '-e',
        _readFilesJxa,
      ]);
      if (r.exitCode != 0) return null;
      final out = r.stdout is String ? (r.stdout as String).trim() : '';
      if (out.isEmpty) return null;
      final decoded = jsonDecode(out);
      if (decoded is! Map<String, dynamic>) return null;
      final files = decoded['files'];
      if (files is! List) return null;
      final result = files
          .whereType<String>()
          .where((f) => f.isNotEmpty)
          .toList();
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

  Future<bool> _runSetPasteboardJxa({
    required String pngPath,
    String? tiffPath,
    String? svgPath,
  }) async {
    String escape(String v) =>
        v.replaceAll('\\', '\\\\').replaceAll("'", "\\'");
    final png = escape(pngPath);
    final tiff = tiffPath == null ? '' : escape(tiffPath);
    final svg = svgPath == null ? '' : escape(svgPath);
    final script =
        '''
ObjC.import('AppKit');
function isNil(x) {
  if (!x) return true;
  try {
    var n = x.isNil;
    if (typeof n === 'function') return !!n.call(x);
    if (typeof n === 'boolean') return n;
  } catch (e) {}
  return false;
}
function call0(o, name) {
  var v = o[name];
  return typeof v === 'function' ? v.call(o) : v;
}
try {
  var pb = \$.NSPasteboard.generalPasteboard;
  var wrote = false;
  var tiffPath = '$tiff';
  if (tiffPath.length > 0) {
    var tiffData = \$.NSData.dataWithContentsOfFile(tiffPath);
    if (!isNil(tiffData)) {
      call0(pb, 'clearContents');
      pb.setDataForType(tiffData, 'public.tiff');
      wrote = true;
    }
  }
  var pngPath = '$png';
  if (pngPath.length > 0) {
    var pngData = \$.NSData.dataWithContentsOfFile(pngPath);
    if (!isNil(pngData)) {
      if (!wrote) call0(pb, 'clearContents');
      pb.setDataForType(pngData, 'public.png');
      wrote = true;
    }
  }
  var svgPath = '$svg';
  if (svgPath.length > 0) {
    var svgData = \$.NSData.dataWithContentsOfFile(svgPath);
    if (!isNil(svgData)) {
      if (!wrote) call0(pb, 'clearContents');
      pb.setDataForType(svgData, 'public.svg-image');
      wrote = true;
    }
  }
  var verify = pb.dataForType('public.tiff');
  if (isNil(verify)) verify = pb.dataForType('public.png');
  if (isNil(verify)) verify = pb.dataForType('public.svg-image');
  JSON.stringify({ok: wrote && !isNil(verify)});
} catch (e) {
  JSON.stringify({ok: false, error: String(e)});
}
''';
    final r = await Process.run('osascript', [
      '-l',
      'JavaScript',
      '-e',
      script,
    ]);
    final out = r.stdout is String ? (r.stdout as String).trim() : '';
    if (r.exitCode != 0 || !out.contains('"ok":true')) {
      stderr.writeln(
        '[hyperconnect] macOS pasteboard JXA write failed: exit=${r.exitCode} out=$out err=${r.stderr}',
      );
      return false;
    }
    return true;
  }

  Future<bool> _runSetPasteboardAppleScript(String path, String asType) async {
    final escaped = path.replaceAll('\\', '\\\\').replaceAll('"', '\\"');
    final script =
        'set the clipboard to (read (POSIX file "$escaped") as «class $asType»)';
    final r = await Process.run('osascript', ['-e', script]);
    return r.exitCode == 0;
  }

  @override
  Future<void> writeImage(String fileName, String mime, Uint8List bytes) async {
    final tempDir = await Directory.systemTemp.createTemp('hc-clip-');
    String? pngPath;
    String? tiffPath;
    String? svgPath;
    try {
      final decoded = img.decodeImage(bytes);
      final isSvg =
          mime == 'image/svg+xml' || fileName.toLowerCase().endsWith('.svg');
      if (decoded != null) {
        pngPath = '${tempDir.path}/clip.png';
        await File(pngPath).writeAsBytes(img.encodePng(decoded));
        // Best effort TIFF conversion for apps that only paste TIFF images.
        tiffPath = '${tempDir.path}/clip.tiff';
        try {
          final sips = await Process.run('sips', [
            '-s',
            'format',
            'tiff',
            pngPath,
            '--out',
            tiffPath,
          ]);
          if (sips.exitCode != 0 || !await File(tiffPath).exists()) {
            tiffPath = null;
          }
        } catch (_) {
          tiffPath = null;
        }
      } else if (isSvg) {
        svgPath = '${tempDir.path}/clip.svg';
        await File(svgPath).writeAsBytes(bytes);
      } else {
        throw UnsupportedError('unsupported image format: $mime');
      }
      var ok = await _runSetPasteboardJxa(
        pngPath: pngPath ?? '',
        tiffPath: tiffPath,
        svgPath: svgPath,
      );
      if (!ok && pngPath != null) {
        // Legacy fallback for older macOS versions.
        ok = await _runSetPasteboardAppleScript(pngPath, 'PNGf');
        if (!ok) {
          stderr.writeln(
            '[hyperconnect] macOS pasteboard AppleScript fallback failed',
          );
        }
      }
      if (!ok) {
        throw StateError('macOS clipboard image write failed');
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
