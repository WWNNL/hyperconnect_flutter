import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

const int _evpCtrlGcmGetTag = 0x10;
const int _evpCtrlGcmSetTag = 0x11;

typedef _CtxNewNative = Pointer<Void> Function();
typedef _CtxNewDart = Pointer<Void> Function();
typedef _CtxFreeNative = Void Function(Pointer<Void>);
typedef _CtxFreeDart = void Function(Pointer<Void>);
typedef _CipherNative = Pointer<Void> Function();
typedef _CipherDart = Pointer<Void> Function();
typedef _InitExNative = Int32 Function(
  Pointer<Void>,
  Pointer<Void>,
  Pointer<Void>,
  Pointer<Uint8>,
  Pointer<Uint8>,
);
typedef _InitExDart = int Function(
  Pointer<Void>,
  Pointer<Void>,
  Pointer<Void>,
  Pointer<Uint8>,
  Pointer<Uint8>,
);
typedef _UpdateNative = Int32 Function(
  Pointer<Void>,
  Pointer<Uint8>,
  Pointer<Int32>,
  Pointer<Uint8>,
  Int32,
);
typedef _UpdateDart = int Function(
  Pointer<Void>,
  Pointer<Uint8>,
  Pointer<Int32>,
  Pointer<Uint8>,
  int,
);
typedef _FinalExNative = Int32 Function(
  Pointer<Void>,
  Pointer<Uint8>,
  Pointer<Int32>,
);
typedef _FinalExDart = int Function(
  Pointer<Void>,
  Pointer<Uint8>,
  Pointer<Int32>,
);
typedef _CtrlNative = Int32 Function(
  Pointer<Void>,
  Int32,
  Int32,
  Pointer<Void>,
);
typedef _CtrlDart = int Function(Pointer<Void>, int, int, Pointer<Void>);

class _Scratch {
  Pointer<Uint8> inPtr = nullptr;
  int inCap = 0;
  Pointer<Uint8> outPtr = nullptr;
  int outCap = 0;
  final Pointer<Uint8> keyPtr = calloc<Uint8>(32);
  final Pointer<Uint8> ivPtr = calloc<Uint8>(16);
  final Pointer<Uint8> tagPtr = calloc<Uint8>(16);
  final Pointer<Int32> outLenPtr = calloc<Int32>(1);
  final Pointer<Int32> finLenPtr = calloc<Int32>(1);

  void ensureIn(int n) {
    final want = n < 16 ? 16 : n;
    if (want <= inCap) return;
    if (inPtr != nullptr) calloc.free(inPtr);
    inPtr = calloc<Uint8>(want);
    inCap = want;
  }

  void ensureOut(int n) {
    final want = n < 32 ? 32 : n;
    if (want <= outCap) return;
    if (outPtr != nullptr) calloc.free(outPtr);
    outPtr = calloc<Uint8>(want);
    outCap = want;
  }
}

/// Native AES-GCM backed by OpenSSL libcrypto via FFI when available.
/// Falls back to the pure Dart implementation in crypto.dart otherwise.
class NativeGcm {
  final DynamicLibrary _lib;
  late final _CtxNewDart _ctxNew;
  late final _CtxFreeDart _ctxFree;
  late final _CipherDart _aes128Gcm;
  late final _CipherDart _aes192Gcm;
  late final _CipherDart _aes256Gcm;
  late final _InitExDart _encryptInit;
  late final _UpdateDart _encryptUpdate;
  late final _FinalExDart _encryptFinal;
  late final _InitExDart _decryptInit;
  late final _UpdateDart _decryptUpdate;
  late final _FinalExDart _decryptFinal;
  late final _CtrlDart _ctrl;
  _Scratch? _scratch;

  NativeGcm._(this._lib) {
    _ctxNew = _lib.lookupFunction<_CtxNewNative, _CtxNewDart>(
      'EVP_CIPHER_CTX_new',
    );
    _ctxFree = _lib.lookupFunction<_CtxFreeNative, _CtxFreeDart>(
      'EVP_CIPHER_CTX_free',
    );
    _aes128Gcm = _lib.lookupFunction<_CipherNative, _CipherDart>(
      'EVP_aes_128_gcm',
    );
    _aes192Gcm = _lib.lookupFunction<_CipherNative, _CipherDart>(
      'EVP_aes_192_gcm',
    );
    _aes256Gcm = _lib.lookupFunction<_CipherNative, _CipherDart>(
      'EVP_aes_256_gcm',
    );
    _encryptInit = _lib.lookupFunction<_InitExNative, _InitExDart>(
      'EVP_EncryptInit_ex',
    );
    _encryptUpdate = _lib.lookupFunction<_UpdateNative, _UpdateDart>(
      'EVP_EncryptUpdate',
    );
    _encryptFinal = _lib.lookupFunction<_FinalExNative, _FinalExDart>(
      'EVP_EncryptFinal_ex',
    );
    _decryptInit = _lib.lookupFunction<_InitExNative, _InitExDart>(
      'EVP_DecryptInit_ex',
    );
    _decryptUpdate = _lib.lookupFunction<_UpdateNative, _UpdateDart>(
      'EVP_DecryptUpdate',
    );
    _decryptFinal = _lib.lookupFunction<_FinalExNative, _FinalExDart>(
      'EVP_DecryptFinal_ex',
    );
    _ctrl = _lib.lookupFunction<_CtrlNative, _CtrlDart>('EVP_CIPHER_CTX_ctrl');
  }

  static NativeGcm? tryCreate() {
    final candidates = <String>[
      if (Platform.isWindows) ...[
        'libcrypto-3-x64.dll',
        'libcrypto-3.dll',
        'libcrypto-1_1-x64.dll',
        'libcrypto.dll',
      ] else if (Platform.isMacOS) ...[
        '/opt/homebrew/opt/openssl@3/lib/libcrypto.3.dylib',
        '/usr/local/opt/openssl@3/lib/libcrypto.3.dylib',
        'libcrypto.3.dylib',
        'libcrypto.dylib',
      ] else ...[
        'libcrypto.so.3',
        'libcrypto.so.1.1',
        'libcrypto.so',
      ],
    ];
    for (final path in candidates) {
      try {
        final lib = DynamicLibrary.open(path);
        return NativeGcm._(lib);
      } catch (_) {}
    }
    return null;
  }

  _Scratch get _scratchState => _scratch ??= _Scratch();

  Pointer<Void> _cipherFor(int keyLength) {
    return switch (keyLength) {
      16 => _aes128Gcm(),
      24 => _aes192Gcm(),
      32 => _aes256Gcm(),
      _ => throw const FormatException('Unsupported AES key length'),
    };
  }

  void _prepareKeyIv(_Scratch scratch, List<int> key, List<int> iv) {
    final keyBytes = key is Uint8List ? key : Uint8List.fromList(key);
    final ivBytes = iv is Uint8List ? iv : Uint8List.fromList(iv);
    scratch.keyPtr.asTypedList(keyBytes.length).setAll(0, keyBytes);
    scratch.ivPtr.asTypedList(12).setAll(0, ivBytes);
  }

  Uint8List encrypt(List<int> key, List<int> iv, List<int> plaintext) {
    final scratch = _scratchState;
    _prepareKeyIv(scratch, key, iv);
    final input = plaintext is Uint8List
        ? plaintext
        : Uint8List.fromList(plaintext);
    final n = input.length;
    scratch.ensureIn(n);
    scratch.ensureOut(n + 16);
    if (n > 0) {
      scratch.inPtr.asTypedList(n).setAll(0, input);
    }
    final ctx = _ctxNew();
    if (ctx == nullptr) throw StateError('OpenSSL context allocation failed');
    try {
      if (_encryptInit(
            ctx,
            _cipherFor(key.length),
            nullptr,
            scratch.keyPtr,
            scratch.ivPtr,
          ) !=
          1) {
        throw StateError('OpenSSL GCM encrypt init failed');
      }
      if (_encryptUpdate(
            ctx,
            scratch.outPtr,
            scratch.outLenPtr,
            scratch.inPtr,
            n,
          ) !=
          1) {
        throw StateError('OpenSSL GCM encrypt update failed');
      }
      var outLen = scratch.outLenPtr.value;
      if (_encryptFinal(
            ctx,
            scratch.outPtr.elementAt(outLen),
            scratch.finLenPtr,
          ) !=
          1) {
        throw StateError('OpenSSL GCM encrypt final failed');
      }
      outLen += scratch.finLenPtr.value;
      final tagPtr = scratch.outPtr.elementAt(outLen);
      if (_ctrl(ctx, _evpCtrlGcmGetTag, 16, tagPtr.cast<Void>()) != 1) {
        throw StateError('OpenSSL GCM tag retrieval failed');
      }
      final result = Uint8List(outLen + 16);
      result.setAll(0, scratch.outPtr.asTypedList(outLen));
      result.setAll(outLen, tagPtr.asTypedList(16));
      return result;
    } finally {
      _ctxFree(ctx);
    }
  }

  Uint8List decrypt(List<int> key, List<int> iv, List<int> ciphertextWithTag) {
    if (ciphertextWithTag.length < 16) {
      throw const FormatException('Invalid AES-GCM ciphertext');
    }
    final scratch = _scratchState;
    _prepareKeyIv(scratch, key, iv);
    final input = ciphertextWithTag is Uint8List
        ? ciphertextWithTag
        : Uint8List.fromList(ciphertextWithTag);
    final n = input.length - 16;
    scratch.ensureIn(n);
    scratch.ensureOut(n + 16);
    if (n > 0) {
      scratch.inPtr.asTypedList(n).setRange(0, n, input);
    }
    scratch.tagPtr.asTypedList(16).setRange(0, 16, input, n);
    final ctx = _ctxNew();
    if (ctx == nullptr) throw StateError('OpenSSL context allocation failed');
    try {
      if (_decryptInit(
            ctx,
            _cipherFor(key.length),
            nullptr,
            scratch.keyPtr,
            scratch.ivPtr,
          ) !=
          1) {
        throw StateError('OpenSSL GCM decrypt init failed');
      }
      if (_decryptUpdate(
            ctx,
            scratch.outPtr,
            scratch.outLenPtr,
            scratch.inPtr,
            n,
          ) !=
          1) {
        throw const FormatException('AES-GCM authentication failed');
      }
      final outLen = scratch.outLenPtr.value;
      if (_ctrl(ctx, _evpCtrlGcmSetTag, 16, scratch.tagPtr.cast<Void>()) != 1) {
        throw StateError('OpenSSL GCM tag setup failed');
      }
      if (_decryptFinal(
            ctx,
            scratch.outPtr.elementAt(outLen),
            scratch.finLenPtr,
          ) !=
          1) {
        throw const FormatException('AES-GCM authentication failed');
      }
      final total = outLen + scratch.finLenPtr.value;
      return Uint8List.fromList(scratch.outPtr.asTypedList(total));
    } finally {
      _ctxFree(ctx);
    }
  }
}
