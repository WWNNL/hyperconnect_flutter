import 'dart:convert';
import 'dart:io';

import 'clipboard_backend.dart';

/// macOS clipboard backend using the built-in pbpaste / pbcopy commands.
class MacClipboardBackend implements ClipboardBackend {
  @override
  String get name => 'macos-pbcopy';

  @override
  Future<ClipboardReadResult> read() async {
    try {
      final r = await Process.run('pbpaste', const []);
      if (r.exitCode != 0) return const ClipboardReadResult();
      final out = r.stdout is String ? r.stdout as String : '';
      final text = out;
      if (text.isEmpty) return const ClipboardReadResult();
      return ClipboardReadResult(text: text);
    } catch (_) {
      return const ClipboardReadResult();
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
