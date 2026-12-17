import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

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
  static const int _gmemMoveable = 0x0002;

  final DynamicLibrary _user32 = DynamicLibrary.open('user32.dll');
  final DynamicLibrary _kernel32 = DynamicLibrary.open('kernel32.dll');

  late final _OpenClipboardDart _openClipboard =
      _user32.lookupFunction<_OpenClipboardNative, _OpenClipboardDart>('OpenClipboard');
  late final _CloseClipboardDart _closeClipboard =
      _user32.lookupFunction<_CloseClipboardNative, _CloseClipboardDart>('CloseClipboard');
  late final _EmptyClipboardDart _emptyClipboard =
      _user32.lookupFunction<_EmptyClipboardNative, _EmptyClipboardDart>('EmptyClipboard');
  late final _GetClipboardDataDart _getClipboardData =
      _user32.lookupFunction<_GetClipboardDataNative, _GetClipboardDataDart>('GetClipboardData');
  late final _SetClipboardDataDart _setClipboardData =
      _user32.lookupFunction<_SetClipboardDataNative, _SetClipboardDataDart>('SetClipboardData');
  late final _GlobalLockDart _globalLock =
      _kernel32.lookupFunction<_GlobalLockNative, _GlobalLockDart>('GlobalLock');
  late final _GlobalUnlockDart _globalUnlock =
      _kernel32.lookupFunction<_GlobalUnlockNative, _GlobalUnlockDart>('GlobalUnlock');
  late final _GlobalAllocDart _globalAlloc =
      _kernel32.lookupFunction<_GlobalAllocNative, _GlobalAllocDart>('GlobalAlloc');
  late final _GlobalFreeDart _globalFree =
      _kernel32.lookupFunction<_GlobalFreeNative, _GlobalFreeDart>('GlobalFree');
  late final _GlobalSizeDart _globalSize =
      _kernel32.lookupFunction<_GlobalSizeNative, _GlobalSizeDart>('GlobalSize');
  late final _RegisterClipboardFormatDart _registerClipboardFormat =
      _user32.lookupFunction<_RegisterClipboardFormatNative, _RegisterClipboardFormatDart>(
          'RegisterClipboardFormatW');
  int? _pngFormatId;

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

  int _getPngFormatId() {
    var id = _pngFormatId;
    if (id != null) return id;
    final name = 'PNG'.toNativeUtf16();
    try {
      id = _registerClipboardFormat(name);
    } finally {
      calloc.free(name);
    }
    _pngFormatId = id;
    return id;
  }

  @override
  Future<ClipboardReadResult> read() async {
    if (_openClipboard(nullptr) == 0) return const ClipboardReadResult();
    try {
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
      final pngHandle = _getClipboardData(_getPngFormatId());
      if (pngHandle != nullptr) {
        final bytes = _readGlobalBytes(pngHandle);
        if (bytes != null && bytes.length > 8 && bytes[0] == 0x89 && bytes[1] == 0x50) {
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
}
