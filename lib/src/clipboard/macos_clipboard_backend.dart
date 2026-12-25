import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:image/image.dart' as img;

import 'clipboard_backend.dart';

/// macOS clipboard backend using the built-in pbpaste / pbcopy commands.
class MacClipboardBackend implements ClipboardBackend {
  @override
  String get name => 'macos-pbcopy';

  /// Runs a macOS command with a hard timeout so a hung pasteboard helper can
  /// never permanently stall clipboard polling.
  Future<({int exitCode, String stdout, String stderr})?> _runCmd(
    String executable,
    List<String> args, {
    List<int>? stdinBytes,
    Duration timeout = const Duration(seconds: 3),
  }) async {
    Process process;
    try {
      process = await Process.start(executable, args);
    } catch (_) {
      return null;
    }
    final outFuture = process.stdout.fold<List<int>>(
      <int>[],
      (a, b) => a..addAll(b),
    );
    final errFuture = process.stderr.fold<List<int>>(
      <int>[],
      (a, b) => a..addAll(b),
    );
    try {
      if (stdinBytes != null) process.stdin.add(stdinBytes);
      await process.stdin.close().timeout(const Duration(seconds: 2));
    } catch (_) {}
    try {
      final code = await process.exitCode.timeout(timeout);
      final out = utf8.decode(
        await outFuture.timeout(timeout),
        allowMalformed: true,
      );
      final err = utf8.decode(
        await errFuture.timeout(timeout),
        allowMalformed: true,
      );
      return (exitCode: code, stdout: out, stderr: err);
    } on TimeoutException {
      try {
        process.kill(ProcessSignal.sigkill);
      } catch (_) {}
      stderr.writeln(
        '[hyperconnect] macOS clipboard command timed out: $executable',
      );
      return null;
    } catch (_) {
      try {
        process.kill(ProcessSignal.sigkill);
      } catch (_) {}
      return null;
    }
  }

  static String _readClipboardJxaFor(String outPath) {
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
function readClipboard() {
  var pb = \$.NSPasteboard.generalPasteboard;
  var urls = pb.readObjectsForClassesOptions(\$([\$.NSURL]), \$({}));
  var files = [];
  if (!isNil(urls)) {
    var count = urls.count;
    for (var i = 0; i < count; i++) {
      var u = urls.objectAtIndex(i);
      if (!isNil(u)) {
        var up = u.path;
        if (!isNil(up)) {
          var pd = up.dataUsingEncoding(\$.NSUTF8StringEncoding);
          if (!isNil(pd)) files.push(pd.base64EncodedStringWithOptions(0).js);
        }
      }
    }
  }
  if (files.length > 0) return {type: 'files', files: files};
  var s = pb.stringForType('public.utf8-plain-text');
  if (isNil(s)) s = pb.stringForType('NSStringPboardType');
  if (!isNil(s)) {
    var textData = s.dataUsingEncoding(\$.NSUTF8StringEncoding);
    if (!isNil(textData)) {
      return {type: 'text', data: textData.base64EncodedStringWithOptions(0).js};
    }
  }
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
  if (!isNil(data)) {
    if (data.writeToFileAtomically('$escaped', true)) return {type: 'image'};
  }
  return {type: 'none'};
}
try {
  JSON.stringify(readClipboard());
} catch (e) {
  JSON.stringify({type: 'none'});
}
''';
  }

  @override
  Future<ClipboardReadResult> read() async {
    final outPath =
        '${Directory.systemTemp.path}${Platform.pathSeparator}hc-clip-read-$pid.png';
    try {
      final r = await _runCmd('/usr/bin/osascript', [
        '-l',
        'JavaScript',
        '-e',
        _readClipboardJxaFor(outPath),
      ]);
      if (r == null || r.exitCode != 0) return const ClipboardReadResult();
      final out = r.stdout.trim();
      if (out.isEmpty) return const ClipboardReadResult();
      final decoded = jsonDecode(out);
      if (decoded is! Map<String, dynamic>) {
        return const ClipboardReadResult();
      }
      final type = decoded['type'];
      if (type == 'files') {
        final files = decoded['files'];
        if (files is List) {
          final result = <String>[];
          for (final item in files) {
            if (item is! String || item.isEmpty) continue;
            try {
              final path = utf8.decode(base64.decode(item));
              if (path.isNotEmpty) result.add(path);
            } catch (_) {}
          }
          if (result.isNotEmpty) return ClipboardReadResult(files: result);
        }
        return const ClipboardReadResult();
      }
      if (type == 'text') {
        final data = decoded['data'];
        if (data is String && data.isNotEmpty) {
          final bytes = base64.decode(data);
          if (bytes.isNotEmpty && bytes.length <= 4 * 1024 * 1024) {
            return ClipboardReadResult(
              text: utf8.decode(bytes, allowMalformed: true),
            );
          }
        }
        return const ClipboardReadResult();
      }
      if (type == 'image') {
        final file = File(outPath);
        if (await file.exists()) {
          final bytes = await file.readAsBytes();
          try {
            await file.delete();
          } catch (_) {}
          if (bytes.isNotEmpty && bytes.length <= 32 * 1024 * 1024) {
            return ClipboardReadResult(imagePng: Uint8List.fromList(bytes));
          }
        }
        return const ClipboardReadResult();
      }
      return const ClipboardReadResult();
    } catch (_) {
      return const ClipboardReadResult();
    }
  }

  Future<bool> _writeTextJxa(String text) async {
    final b64 = base64.encode(utf8.encode(text));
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
try {
  var data = \$.NSData.alloc.initWithBase64EncodedStringOptions('$b64', 0);
  if (isNil(data)) {
    JSON.stringify({ok: false});
  } else {
    var s = \$.NSString.alloc.initWithDataEncoding(data, \$.NSUTF8StringEncoding);
    if (isNil(s)) {
      JSON.stringify({ok: false});
    } else {
      var pb = \$.NSPasteboard.generalPasteboard;
      pb.clearContents;
      var ok = pb.setStringForType(s, 'public.utf8-plain-text');
      JSON.stringify({ok: !!ok});
    }
  }
} catch (e) {
  JSON.stringify({ok: false});
}
''';
    try {
      final r = await _runCmd('/usr/bin/osascript', [
        '-l',
        'JavaScript',
        '-e',
        script,
      ], timeout: const Duration(seconds: 5));
      return r != null &&
          r.exitCode == 0 &&
          r.stdout.trim().contains('"ok":true');
    } catch (_) {
      return false;
    }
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
try {
  var pb = \$.NSPasteboard.generalPasteboard;
  pb.clearContents;
  var wrote = false;
  var tiffPath = '$tiff';
  if (tiffPath.length > 0) {
    var tiffData = \$.NSData.dataWithContentsOfFile(tiffPath);
    if (!isNil(tiffData)) {
      pb.setDataForType(tiffData, 'public.tiff');
      wrote = true;
    }
  }
  var pngPath = '$png';
  if (pngPath.length > 0) {
    var pngData = \$.NSData.dataWithContentsOfFile(pngPath);
    if (!isNil(pngData)) {
      pb.setDataForType(pngData, 'public.png');
      wrote = true;
    }
  }
  var svgPath = '$svg';
  if (svgPath.length > 0) {
    var svgData = \$.NSData.dataWithContentsOfFile(svgPath);
    if (!isNil(svgData)) {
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
    final r = await _runCmd('/usr/bin/osascript', [
      '-l',
      'JavaScript',
      '-e',
      script,
    ], timeout: const Duration(seconds: 5));
    final out = r?.stdout.trim() ?? '';
    if (r == null || r.exitCode != 0 || !out.contains('"ok":true')) {
      stderr.writeln(
        '[hyperconnect] macOS pasteboard JXA write failed: exit=${r?.exitCode} out=$out err=${r?.stderr}',
      );
      return false;
    }
    return true;
  }

  Future<bool> _runSetPasteboardAppleScript(String path, String asType) async {
    final escaped = path.replaceAll('\\', '\\\\').replaceAll('"', '\\"');
    final script =
        'set the clipboard to (read (POSIX file "$escaped") as «class $asType»)';
    final r = await _runCmd('/usr/bin/osascript', [
      '-e',
      script,
    ], timeout: const Duration(seconds: 5));
    return r != null && r.exitCode == 0;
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
          final sips = await _runCmd('/usr/bin/sips', [
            '-s',
            'format',
            'tiff',
            pngPath,
            '--out',
            tiffPath,
          ], timeout: const Duration(seconds: 5));
          if (sips == null ||
              sips.exitCode != 0 ||
              !await File(tiffPath).exists()) {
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

  Future<bool> _writeFilesJxa(List<String> paths) async {
    final literal = paths.map(jsonEncode).join(', ');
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
try {
  var pb = \$.NSPasteboard.generalPasteboard;
  var paths = [$literal];
  var urls = [];
  for (var i = 0; i < paths.length; i++) {
    urls.push(\$.NSURL.fileURLWithPath(paths[i]));
  }
  if (urls.length === 0) {
    JSON.stringify({ok: false});
  } else {
    pb.clearContents;
    var ok = pb.writeObjects(\$(urls));
    JSON.stringify({ok: !!ok});
  }
} catch (e) {
  JSON.stringify({ok: false, error: String(e)});
}
''';
    final r = await _runCmd('/usr/bin/osascript', [
      '-l',
      'JavaScript',
      '-e',
      script,
    ], timeout: const Duration(seconds: 5));
    return r != null &&
        r.exitCode == 0 &&
        r.stdout.trim().contains('"ok":true');
  }

  Future<bool> _writeFilesAppleScript(List<String> paths) async {
    String escape(String value) =>
        value.replaceAll('\\', '\\\\').replaceAll('"', '\\"');
    final items = paths
        .map((path) => 'POSIX file "${escape(path)}"')
        .join(', ');
    final target = paths.length == 1 ? items : '{$items}';
    final r = await _runCmd('/usr/bin/osascript', [
      '-e',
      'set the clipboard to $target',
    ], timeout: const Duration(seconds: 5));
    return r != null && r.exitCode == 0;
  }

  @override
  Future<void> writeFiles(List<String> paths) async {
    if (paths.isEmpty) throw ArgumentError('No files to write');
    var ok = await _writeFilesJxa(paths);
    if (!ok) ok = await _writeFilesAppleScript(paths);
    if (!ok) throw StateError('macOS clipboard file write failed');
  }

  @override
  Future<void> writeText(String text) async {
    if (await _writeTextJxa(text)) return;
    final r = await _runCmd(
      '/usr/bin/pbcopy',
      const [],
      stdinBytes: utf8.encode(text),
    );
    if (r == null || r.exitCode != 0) {
      throw StateError('pbcopy failed with exit code ${r?.exitCode}');
    }
  }
}
