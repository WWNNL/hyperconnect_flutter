import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

class ClipboardReadResult {
  final String? text;
  final List<String>? files;
  final Uint8List? imagePng;
  final Uint8List? imageRgba;
  final int? imageWidth;
  final int? imageHeight;

  const ClipboardReadResult({
    this.text,
    this.files,
    this.imagePng,
    this.imageRgba,
    this.imageWidth,
    this.imageHeight,
  });
}

abstract class ClipboardBackend {
  String get name;
  Future<ClipboardReadResult> read();
  Future<void> writeText(String text);
  Future<void> writeImage(String fileName, String mime, Uint8List bytes) async {
    throw UnsupportedError('image clipboard not supported by $name');
  }

  Future<void> writeFiles(List<String> paths) async {
    throw UnsupportedError('file clipboard not supported by $name');
  }
}

class MemoryClipboardBackend implements ClipboardBackend {
  String? text;
  List<String>? files;
  Uint8List? imagePng;
  Uint8List? imageRgba;
  int? imageWidth;
  int? imageHeight;
  final List<String> writtenTexts = [];
  final List<({String fileName, String mime, Uint8List bytes})> writtenImages =
      [];
  final List<List<String>> writtenFileLists = [];

  MemoryClipboardBackend({this.text});

  @override
  String get name => 'memory';

  void setText(String? value) {
    text = value;
    files = null;
    imagePng = null;
    imageRgba = null;
  }

  void setFiles(List<String>? paths) {
    files = paths;
    text = null;
    imagePng = null;
    imageRgba = null;
  }

  void setImageRgba(int width, int height, Uint8List rgba) {
    imageRgba = rgba;
    imageWidth = width;
    imageHeight = height;
    imagePng = null;
    text = null;
    files = null;
  }

  void setImagePng(Uint8List png) {
    imagePng = png;
    text = null;
    files = null;
    imageRgba = null;
  }

  @override
  Future<ClipboardReadResult> read() async => ClipboardReadResult(
    text: text,
    files: files,
    imagePng: imagePng,
    imageRgba: imageRgba,
    imageWidth: imageWidth,
    imageHeight: imageHeight,
  );

  @override
  Future<void> writeText(String value) async {
    writtenTexts.add(value);
    setText(value);
  }

  @override
  Future<void> writeImage(String fileName, String mime, Uint8List bytes) async {
    writtenImages.add((
      fileName: fileName,
      mime: mime,
      bytes: Uint8List.fromList(bytes),
    ));
    setImagePng(Uint8List.fromList(bytes));
  }

  @override
  Future<void> writeFiles(List<String> paths) async {
    final copy = List<String>.of(paths);
    writtenFileLists.add(copy);
    setFiles(copy);
  }
}

String? percentDecodeStrict(String input) {
  final bytes = utf8.encode(input);
  final out = <int>[];
  var i = 0;
  while (i < bytes.length) {
    if (bytes[i] == 0x25) {
      if (i + 2 >= bytes.length) return null;
      final hex = String.fromCharCodes([bytes[i + 1], bytes[i + 2]]);
      final value = int.tryParse(hex, radix: 16);
      if (value == null || value < 0 || value > 255) return null;
      out.add(value);
      i += 3;
    } else {
      out.add(bytes[i]);
      i += 1;
    }
  }
  try {
    return utf8.decode(out);
  } catch (_) {
    return null;
  }
}

List<String> parseFileUriList(String raw) {
  final paths = <String>[];
  for (final line in const LineSplitter().convert(raw)) {
    final trimmed = line.trim();
    if (trimmed.isEmpty ||
        trimmed.startsWith('#') ||
        trimmed == 'copy' ||
        trimmed == 'cut') {
      continue;
    }
    if (!trimmed.startsWith('file://')) continue;
    var rest = trimmed.substring('file://'.length);
    if (rest.startsWith('localhost')) rest = rest.substring('localhost'.length);
    if (!rest.startsWith('/')) continue;
    final decoded = percentDecodeStrict(rest);
    if (decoded == null) continue;
    final type = FileSystemEntity.typeSync(decoded, followLinks: true);
    if (type == FileSystemEntityType.file) {
      paths.add(decoded);
    }
  }
  return paths;
}

/// Clipboard backend for headless runs using wl-clipboard / xclip when available.
class ProcessClipboardBackend implements ClipboardBackend {
  String? _wayland;
  String? _x11;
  String? _gdbus;
  bool _initialized = false;

  @override
  String get name =>
      _wayland != null ? 'wl-clipboard' : (_x11 != null ? 'xclip' : 'none');

  Future<void> _init() async {
    if (_initialized) return;
    _initialized = true;
    for (final dir in const ['/usr/bin', '/usr/sbin', '/bin', '/sbin']) {
      final candidate = '$dir/gdbus';
      if (File(candidate).existsSync()) {
        _gdbus = candidate;
        break;
      }
    }
    _gdbus ??= await _which('gdbus');
    if ((Platform.environment['WAYLAND_DISPLAY'] ?? '').isNotEmpty) {
      if (await _which('wl-paste') != null && await _which('wl-copy') != null) {
        _wayland = 'wl';
        return;
      }
    }
    if ((Platform.environment['DISPLAY'] ?? '').isNotEmpty) {
      if (await _which('xclip') != null) _x11 = 'xclip';
    }
  }

  static Future<String?> _which(String name) async {
    try {
      final r = await Process.run('which', [name]);
      if (r.exitCode == 0) {
        final path = (r.stdout as String).trim();
        if (path.isNotEmpty) return path;
      }
    } catch (_) {}
    return null;
  }

  Future<ProcessResult?> _run(
    String bin,
    List<String> args, {
    List<int>? stdin,
  }) async {
    try {
      if (stdin == null) {
        return await Process.run(
          bin,
          args,
          stdoutEncoding: null,
          stderrEncoding: null,
        ).timeout(const Duration(seconds: 3));
      }
      // Tools like wl-copy/xclip fork a background process that keeps serving
      // the clipboard. Redirect stdout/stderr so the daemon does not inherit
      // Dart's pipes and keep the streams open forever.
      final proc = Platform.isWindows
          ? await Process.start('cmd', ['/c', bin, ...args])
          : await Process.start('/bin/sh', [
              '-c',
              r'exec "$@" >/dev/null 2>&1',
              'hc',
              bin,
              ...args,
            ]);
      proc.stdin.add(stdin);
      await proc.stdin.close().timeout(const Duration(seconds: 3));
      final code = await proc.exitCode.timeout(const Duration(seconds: 5));
      return ProcessResult(proc.pid, code, const <int>[], const <int>[]);
    } catch (_) {
      return null;
    }
  }

  static String _encodeGvariantString(String value) {
    final out = StringBuffer("'");
    for (final rune in value.runes) {
      switch (rune) {
        case 0x5c:
          out.write(r'\\');
        case 0x27:
          out.write(r"\'");
        case 0x0a:
          out.write(r'\n');
        case 0x0d:
          out.write(r'\r');
        case 0x09:
          out.write(r'\t');
        default:
          out.writeCharCode(rune);
      }
    }
    out.write("'");
    return out.toString();
  }

  static String? _decodeGvariantString(String raw) {
    var text = raw.trim();
    if (!text.startsWith('(') || !text.endsWith(')')) return null;
    var inner = text.substring(1, text.length - 1).trim();
    if (inner.endsWith(','))
      inner = inner.substring(0, inner.length - 1).trim();
    if (inner.length < 2 || !inner.startsWith("'") || !inner.endsWith("'"))
      return null;
    inner = inner.substring(1, inner.length - 1);
    final out = StringBuffer();
    for (var i = 0; i < inner.length; i++) {
      final c = inner.codeUnitAt(i);
      if (c == 0x5c && i + 1 < inner.length) {
        i++;
        final n = inner[i];
        switch (n) {
          case 'n':
            out.writeCharCode(10);
          case 't':
            out.writeCharCode(9);
          case 'r':
            out.writeCharCode(13);
          default:
            out.write(n);
        }
      } else {
        out.writeCharCode(c);
      }
    }
    return out.toString();
  }

  Future<String?> _klipperGet() async {
    final gdbus = _gdbus;
    if (gdbus == null) return null;
    final r = await _run(gdbus, [
      'call',
      '--session',
      '--dest',
      'org.kde.klipper',
      '--object-path',
      '/klipper',
      '--method',
      'org.kde.klipper.klipper.getClipboardContents',
    ]);
    if (r == null || r.exitCode != 0) return null;
    final out = r.stdout is List<int>
        ? utf8.decode(r.stdout as List<int>, allowMalformed: true)
        : r.stdout.toString();
    return _decodeGvariantString(out);
  }

  Future<bool> _klipperSet(String text) async {
    final gdbus = _gdbus;
    if (gdbus == null) return false;
    final r = await _run(gdbus, [
      'call',
      '--session',
      '--dest',
      'org.kde.klipper',
      '--object-path',
      '/klipper',
      '--method',
      'org.kde.klipper.klipper.setClipboardContents',
      _encodeGvariantString(text),
    ]);
    return r != null && r.exitCode == 0;
  }

  @override
  Future<void> writeImage(String fileName, String mime, Uint8List bytes) async {
    await _init();
    if (_wayland != null) {
      final r = await _run('wl-copy', ['--type', mime], stdin: bytes);
      if (r == null || r.exitCode != 0) {
        throw StateError('wl-copy image failed');
      }
    } else if (_x11 != null) {
      final r = await _run('xclip', [
        '-selection',
        'clipboard',
        '-t',
        mime,
        '-i',
      ], stdin: bytes);
      if (r == null || r.exitCode != 0) {
        throw StateError('xclip image failed');
      }
    } else {
      throw StateError('Clipboard unavailable');
    }
  }

  @override
  Future<ClipboardReadResult> read() async {
    await _init();
    if (_wayland != null) {
      final targets = await _run('wl-paste', ['--list-types']);
      final types = targets?.exitCode == 0
          ? latin1.decode(targets!.stdout as List<int>).toLowerCase()
          : '';
      if (types.contains('text/uri-list') ||
          types.contains('x-special/gnome-copied-files')) {
        if (types.contains('x-special/gnome-copied-files')) {
          final r = await _run('wl-paste', [
            '-n',
            '--type',
            'x-special/gnome-copied-files',
          ]);
          if (r?.exitCode == 0) {
            final files = parseFileUriList(
              utf8.decode(r!.stdout as List<int>, allowMalformed: true),
            );
            if (files.isNotEmpty) return ClipboardReadResult(files: files);
          }
        }
        final r = await _run('wl-paste', ['-n', '--type', 'text/uri-list']);
        if (r?.exitCode == 0) {
          final files = parseFileUriList(
            utf8.decode(r!.stdout as List<int>, allowMalformed: true),
          );
          if (files.isNotEmpty) return ClipboardReadResult(files: files);
        }
      }
      if (types.contains('image/png')) {
        final r = await _run('wl-paste', ['-n', '--type', 'image/png']);
        if (r?.exitCode == 0) {
          final bytes = r!.stdout as List<int>;
          if (bytes.isNotEmpty)
            return ClipboardReadResult(imagePng: Uint8List.fromList(bytes));
        }
      }
      if (types.contains('text/plain') ||
          types.contains('utf8_string') ||
          types.contains('string')) {
        final r = await _run('wl-paste', ['-n']);
        if (r?.exitCode == 0) {
          final bytes = r!.stdout as List<int>;
          if (bytes.isNotEmpty) {
            final text = utf8.decode(bytes, allowMalformed: true);
            if (!text.startsWith('▨ ')) return ClipboardReadResult(text: text);
          }
        }
      }
      return const ClipboardReadResult();
    }
    if (_x11 != null) {
      final targets = await _run('xclip', [
        '-selection',
        'clipboard',
        '-o',
        '-t',
        'TARGETS',
      ]);
      final targetText = targets?.exitCode == 0
          ? latin1.decode(targets!.stdout as List<int>)
          : '';
      if (targetText.contains('text/uri-list') ||
          targetText.contains('x-special/gnome-copied-files')) {
        List<String>? files;
        if (targetText.contains('x-special/gnome-copied-files')) {
          final r = await _run('xclip', [
            '-selection',
            'clipboard',
            '-o',
            '-t',
            'x-special/gnome-copied-files',
          ]);
          if (r?.exitCode == 0) {
            files = parseFileUriList(
              utf8.decode(r!.stdout as List<int>, allowMalformed: true),
            );
          }
        }
        if (files == null || files.isEmpty) {
          final r = await _run('xclip', [
            '-selection',
            'clipboard',
            '-o',
            '-t',
            'text/uri-list',
          ]);
          if (r?.exitCode == 0) {
            files = parseFileUriList(
              utf8.decode(r!.stdout as List<int>, allowMalformed: true),
            );
          }
        }
        if (files != null && files.isNotEmpty)
          return ClipboardReadResult(files: files);
      }
      final text = await _run('xclip', [
        '-selection',
        'clipboard',
        '-o',
        '-t',
        'UTF8_STRING',
      ]);
      if (text?.exitCode == 0) {
        final bytes = text!.stdout as List<int>;
        if (bytes.isNotEmpty) {
          return ClipboardReadResult(
            text: utf8.decode(bytes, allowMalformed: true),
          );
        }
      }
      final image = await _run('xclip', [
        '-selection',
        'clipboard',
        '-o',
        '-t',
        'image/png',
      ]);
      if (image?.exitCode == 0) {
        final bytes = image!.stdout as List<int>;
        if (bytes.isNotEmpty)
          return ClipboardReadResult(imagePng: Uint8List.fromList(bytes));
      }
    } else {
      final klipperText = await _klipperGet();
      if (klipperText != null &&
          klipperText.isNotEmpty &&
          !klipperText.startsWith('▨ ')) {
        return ClipboardReadResult(text: klipperText);
      }
    }
    return const ClipboardReadResult();
  }

  @override
  Future<void> writeText(String text) async {
    await _init();
    final bytes = utf8.encode(text);
    if (_wayland != null) {
      await _run('wl-copy', [], stdin: bytes);
    } else if (_x11 != null) {
      await _run('xclip', ['-selection', 'clipboard', '-i'], stdin: bytes);
    } else if (!await _klipperSet(text)) {
      throw StateError('Clipboard unavailable');
    }
  }

  @override
  Future<void> writeFiles(List<String> paths) async {
    await _init();
    if (paths.isEmpty) throw ArgumentError('No files to write');
    final uris = paths.map((path) => Uri.file(path).toString()).join('\r\n');
    final payload = utf8.encode('$uris\r\n');
    if (_wayland != null) {
      final r = await _run('wl-copy', [
        '--type',
        'text/uri-list',
      ], stdin: payload);
      if (r == null || r.exitCode != 0) {
        throw StateError('wl-copy file clipboard write failed');
      }
    } else if (_x11 != null) {
      final r = await _run('xclip', [
        '-selection',
        'clipboard',
        '-t',
        'text/uri-list',
        '-i',
      ], stdin: payload);
      if (r == null || r.exitCode != 0) {
        throw StateError('xclip file clipboard write failed');
      }
    } else {
      throw StateError('Clipboard unavailable');
    }
  }
}

/// Best-effort download directory for clipboard image files (not used by manager).
String clipboardTempName(String original) => p.basename(original);
