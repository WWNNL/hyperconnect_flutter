import 'dart:typed_data';

const int maxClipboardImageBytes = 32 * 1024 * 1024;

sealed class ClipboardContent {
  const ClipboardContent();
}

class ClipboardText extends ClipboardContent {
  final String text;
  const ClipboardText(this.text);
}

class ClipboardImage extends ClipboardContent {
  final String name;
  final Uint8List bytes;
  const ClipboardImage(this.name, this.bytes);
}

class ClipboardFiles extends ClipboardContent {
  final List<String> paths;
  const ClipboardFiles(this.paths);
}

class ClipboardUnsupported extends ClipboardContent {
  const ClipboardUnsupported();
}
