import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:image/image.dart' as img;

import 'dart:io';

import 'clipboard_backend.dart';
import 'win_dib.dart';

typedef _OpenClipboardNative = Int32 Function(Pointer<Void>);
typedef _OpenClipboardDart = int Function(Pointer<Void>);
typedef _CloseClipboardNative = Int32 Function();
typedef _CloseClipboardDart = int Function();
typedef _EmptyClipboardNative = Int32 Function();
typedef _EmptyClipboardDart = int Function();
typedef _GetClipboardDataNative = Pointer<Void> Function(Uint32);
typedef _GetClipboardDataDart = Pointer<Void> Function(int);
typedef _SetClipboardDataNative = Pointer<Void> Function(Uint32, Pointer<Void>);
typedef _SetClipboardDataDart = Pointer<Void> Function(int, Pointer<Void>);
typedef _GlobalLockNative = Pointer<Void> Function(Pointer<Void>);
typedef _GlobalLockDart = Pointer<Void> Function(Pointer<Void>);
typedef _GlobalUnlockNative = Int32 Function(Pointer<Void>);
typedef _GlobalUnlockDart = int Function(Pointer<Void>);
typedef _GlobalAllocNative = Pointer<Void> Function(Uint32, IntPtr);
typedef _GlobalAllocDart = Pointer<Void> Function(int, int);
typedef _GlobalFreeNative = Pointer<Void> Function(Pointer<Void>);
typedef _GlobalFreeDart = Pointer<Void> Function(Pointer<Void>);
typedef _GlobalSizeNative = IntPtr Function(Pointer<Void>);
typedef _GlobalSizeDart = int Function(Pointer<Void>);
typedef _RegisterClipboardFormatNative = Uint32 Function(Pointer<Utf16>);
typedef _RegisterClipboardFormatDart = int Function(Pointer<Utf16>);

/// Win32 clipboard backend (text via CF_UNICODETEXT) using dart:ffi.
class WindowsClipboardBackend implements ClipboardBackend {
  static const int _cfUnicodeText = 13;
  static const int _cfDib = 8;
  static const int _cfDropFiles = 15;
  static const int _gmemMoveable = 0x0002;

  final DynamicLibrary _user32 = DynamicLibrary.open('user32.dll');
  final DynamicLibrary _kernel32 = DynamicLibrary.open('kernel32.dll');

  late final _OpenClipboardDart _openClipboard = _user32
      .lookupFunction<_OpenClipboardNative, _OpenClipboardDart>(
        'OpenClipboard',
      );
  late final _CloseClipboardDart _closeClipboard = _user32
      .lookupFunction<_CloseClipboardNative, _CloseClipboardDart>(
        'CloseClipboard',
      );
  late final _EmptyClipboardDart _emptyClipboard = _user32
      .lookupFunction<_EmptyClipboardNative, _EmptyClipboardDart>(
        'EmptyClipboard',
      );
  late final _GetClipboardDataDart _getClipboardData = _user32
      .lookupFunction<_GetClipboardDataNative, _GetClipboardDataDart>(
        'GetClipboardData',
      );
  late final _SetClipboardDataDart _setClipboardData = _user32
      .lookupFunction<_SetClipboardDataNative, _SetClipboardDataDart>(
        'SetClipboardData',
      );
  late final _GlobalLockDart _globalLock = _kernel32
      .lookupFunction<_GlobalLockNative, _GlobalLockDart>('GlobalLock');
  late final _GlobalUnlockDart _globalUnlock = _kernel32
      .lookupFunction<_GlobalUnlockNative, _GlobalUnlockDart>('GlobalUnlock');
  late final _GlobalAllocDart _globalAlloc = _kernel32
      .lookupFunction<_GlobalAllocNative, _GlobalAllocDart>('GlobalAlloc');
  late final _GlobalFreeDart _globalFree = _kernel32
      .lookupFunction<_GlobalFreeNative, _GlobalFreeDart>('GlobalFree');
  late final _GlobalSizeDart _globalSize = _kernel32
      .lookupFunction<_GlobalSizeNative, _GlobalSizeDart>('GlobalSize');
  late final _RegisterClipboardFormatDart _registerClipboardFormat = _user32
      .lookupFunction<
        _RegisterClipboardFormatNative,
        _RegisterClipboardFormatDart
      >('RegisterClipboardFormatW');
  int? _pngFormatId;
  int? _svgFormatId;

  @override
  String get name => 'win32';

  Uint8List? _readGlobalBytes(Pointer<Void> handle) {
    final size = _globalSize(handle);
    if (size <= 0 || size > 64 * 1024 * 1024) return null;
    final ptr = _globalLock(handle);
    if (ptr == nullptr) return null;
    try {
      return Uint8List.fromList(ptr.cast<Uint8>().asTypedList(size));
    } finally {
      _globalUnlock(handle);
    }
  }

  int _getFormatId(String name, {required bool png}) {
    if (png && _pngFormatId != null) return _pngFormatId!;
    if (!png && _svgFormatId != null) return _svgFormatId!;
    final native = name.toNativeUtf16();
    try {
      final id = _registerClipboardFormat(native);
      if (png) {
        _pngFormatId = id;
      } else {
        _svgFormatId = id;
      }
      return id;
    } finally {
      calloc.free(native);
    }
  }

  Pointer<Void> _allocGlobalBytes(Uint8List data) {
    final hMem = _globalAlloc(_gmemMoveable, data.length);
    if (hMem == nullptr) throw StateError('GlobalAlloc failed');
    final ptr = _globalLock(hMem);
    if (ptr == nullptr) {
      _globalFree(hMem);
      throw StateError('GlobalLock failed');
    }
    final dst = ptr.cast<Uint8>();
    for (var i = 0; i < data.length; i++) {
      dst[i] = data[i];
    }
    _globalUnlock(hMem);
    return hMem;
  }

  static Uint8List _buildDib(int width, int height, img.Image image) {
    final rowStride = width * 4;
    final out = Uint8List(40 + rowStride * height);
    final bd = ByteData.sublistView(out);
    bd.setUint32(0, 40, Endian.little);
    bd.setInt32(4, width, Endian.little);
    bd.setInt32(8, height, Endian.little);
    bd.setUint16(12, 1, Endian.little);
    bd.setUint16(14, 32, Endian.little);
    bd.setUint32(16, 0, Endian.little);
    bd.setUint32(20, rowStride * height, Endian.little);
    for (var y = 0; y < height; y++) {
      final srcY = height - 1 - y;
      var off = 40 + y * rowStride;
      for (var x = 0; x < width; x++) {
        final p = image.getPixel(x, srcY);
        out[off++] = p.b.toInt();
        out[off++] = p.g.toInt();
        out[off++] = p.r.toInt();
        out[off++] = p.a.toInt();
      }
    }
    return out;
  }

  static Uint8List _buildDropFiles(List<String> paths) {
    var units = 1; // trailing extra NUL for the double-NUL terminator
    for (final path in paths) {
      units += path.codeUnits.length + 1;
    }
    final out = Uint8List(20 + units * 2);
    final bd = ByteData.sublistView(out);
    bd.setUint32(0, 20, Endian.little); // DROPFILES.pFiles
    bd.setUint32(16, 1, Endian.little); // DROPFILES.fWide
    var off = 20;
    for (final path in paths) {
      for (final u in path.codeUnits) {
        out[off++] = u & 0xff;
        out[off++] = (u >> 8) & 0xff;
      }
      out[off++] = 0;
      out[off++] = 0;
    }
    out[off++] = 0;
    out[off++] = 0;
    return out;
  }

  @override
  Future<ClipboardReadResult> read() async {
    if (_openClipboard(nullptr) == 0) return const ClipboardReadResult();
    try {
      // Copied files (Explorer etc.) take priority, matching Linux behavior.
      final dropHandle = _getClipboardData(_cfDropFiles);
      if (dropHandle != nullptr) {
        final bytes = _readGlobalBytes(dropHandle);
        if (bytes != null) {
          final files = decodeWindowsDropFiles(bytes);
          if (files != null && files.isNotEmpty) {
            return ClipboardReadResult(files: files);
          }
        }
      }
      // Text has priority when both text and image formats are present.
      final textHandle = _getClipboardData(_cfUnicodeText);
      if (textHandle != nullptr) {
        final ptr = _globalLock(textHandle);
        if (ptr != nullptr) {
          try {
            final units = ptr.cast<Uint16>();
            final chars = <int>[];
            const limit = 1 << 21;
            for (var i = 0; i < limit; i++) {
              final c = units[i];
              if (c == 0) break;
              chars.add(c);
            }
            final text = String.fromCharCodes(chars);
            if (text.isNotEmpty) return ClipboardReadResult(text: text);
          } finally {
            _globalUnlock(textHandle);
          }
        }
      }
      // Registered "PNG" clipboard format (browsers / many apps).
      final pngHandle = _getClipboardData(_getFormatId('PNG', png: true));
      if (pngHandle != nullptr) {
        final bytes = _readGlobalBytes(pngHandle);
        if (bytes != null &&
            bytes.length > 8 &&
            bytes[0] == 0x89 &&
            bytes[1] == 0x50) {
          return ClipboardReadResult(imagePng: bytes);
        }
      }
      // CF_DIBV5 (17) / CF_DIB (8).
      for (final format in const [17, 8]) {
        final dibHandle = _getClipboardData(format);
        if (dibHandle == nullptr) continue;
        final bytes = _readGlobalBytes(dibHandle);
        if (bytes == null) continue;
        final decoded = decodeWindowsDib(bytes);
        if (decoded != null) {
          return ClipboardReadResult(
            imageRgba: decoded.rgba,
            imageWidth: decoded.width,
            imageHeight: decoded.height,
          );
        }
      }
      return const ClipboardReadResult();
    } finally {
      _closeClipboard();
    }
  }

  @override
  Future<void> writeText(String text) async {
    final units = (text + '\u0000').codeUnits;
    if (_openClipboard(nullptr) == 0) {
      throw StateError('OpenClipboard failed');
    }
    try {
      _emptyClipboard();
      final sizeBytes = units.length * 2;
      final hMem = _globalAlloc(_gmemMoveable, sizeBytes);
      if (hMem == nullptr) throw StateError('GlobalAlloc failed');
      final ptr = _globalLock(hMem);
      if (ptr == nullptr) {
        _globalFree(hMem);
        throw StateError('GlobalLock failed');
      }
      final dst = ptr.cast<Uint16>();
      for (var i = 0; i < units.length; i++) {
        dst[i] = units[i] & 0xffff;
      }
      _globalUnlock(hMem);
      final result = _setClipboardData(_cfUnicodeText, hMem);
      if (result == nullptr) {
        _globalFree(hMem);
        throw StateError('SetClipboardData failed');
      }
    } finally {
      _closeClipboard();
    }
  }

  @override
  Future<void> writeImage(String fileName, String mime, Uint8List bytes) async {
    final decoded = img.decodeImage(bytes);
    Uint8List primaryData;
    final formats = <int, Uint8List>{};
    String? tempPath;
    if (decoded != null) {
      final pngBytes = Uint8List.fromList(img.encodePng(decoded));
      primaryData = _buildDib(decoded.width, decoded.height, decoded);
      formats[_cfDib] = primaryData;
      formats[_getFormatId('PNG', png: true)] = pngBytes;
    } else {
      // Vector formats (SVG): publish as a temporary file + registered format.
      final dir = Directory.systemTemp;
      tempPath =
          '${dir.path}${Platform.pathSeparator}hc-clip-${DateTime.now().microsecondsSinceEpoch}.svg';
      await File(tempPath).writeAsBytes(bytes);
      formats[_cfDropFiles] = _buildDropFiles([tempPath]);
      formats[_getFormatId('image/svg+xml', png: false)] = bytes;
    }
    if (_openClipboard(nullptr) == 0) {
      throw StateError('OpenClipboard failed');
    }
    try {
      _emptyClipboard();
      for (final entry in formats.entries) {
        final hMem = _allocGlobalBytes(entry.value);
        final result = _setClipboardData(entry.key, hMem);
        if (result == nullptr) {
          _globalFree(hMem);
        }
      }
    } finally {
      _closeClipboard();
    }
  }

  @override
  Future<void> writeFiles(List<String> paths) async {
    if (paths.isEmpty) throw ArgumentError('No files to write');
    final data = _buildDropFiles(paths);
    if (_openClipboard(nullptr) == 0) {
      throw StateError('OpenClipboard failed');
    }
    try {
      _emptyClipboard();
      final hMem = _allocGlobalBytes(data);
      final result = _setClipboardData(_cfDropFiles, hMem);
      if (result == nullptr) {
        _globalFree(hMem);
        throw StateError('SetClipboardData failed');
      }
    } finally {
      _closeClipboard();
    }
  }
}
