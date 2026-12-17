import 'dart:convert';
import 'dart:typed_data';

import '../core/bytes.dart';

/// Xiaomi DNS-SD `AppData` advertisement payload.
class Advertisement {
  final int deviceType;
  final Uint8List deviceId;
  final int? kcpPort;
  final String? model;

  const Advertisement({
    required this.deviceType,
    required this.deviceId,
    this.kcpPort,
    this.model,
  });

  static Advertisement parse(List<int> raw) {
    final bytes = raw is Uint8List ? raw : Uint8List.fromList(raw);
    if (bytes.length < 7 || bytes.length > 3072) {
      throw const FormatException('invalid advertisement header');
    }
    final flags = readU16be(bytes, 0);
    final result = _MutableAdvertisement(
      deviceType: bytes[2],
      deviceId: Uint8List.fromList(bytes.sublist(3, 7)),
    );
    var p = 7;
    for (final (bit, length) in [(1, 2), (2, 2), (4, 3)]) {
      if (flags & bit != 0) p += length;
    }
    if (p > bytes.length) {
      throw const FormatException('truncated advertisement');
    }
    while (p < bytes.length) {
      if (p + 2 > bytes.length) {
        throw const FormatException('truncated advertisement tag');
      }
      final tag = bytes[p];
      final length = bytes[p + 1];
      p += 2;
      if (p + length > bytes.length) {
        throw const FormatException('truncated advertisement value');
      }
      final value = Uint8List.sublistView(bytes, p, p + length);
      switch (tag) {
        case 0:
          if (value.isEmpty) {
            throw const FormatException('invalid extended info');
          }
          final f = value[0];
          final required = 1 +
              (f & 1 != 0 ? 1 : 0) +
              (f & 8 != 0 ? 2 : 0) +
              (f & 16 != 0 ? 1 : 0);
          if (value.length < required) {
            throw const FormatException('invalid extended info');
          }
        case 10:
          if (value.isEmpty) {
            throw const FormatException('invalid connection record');
          }
          final f = value[0];
          if (f & 1 != 0) {
            if (value.length < 3) {
              throw const FormatException('invalid connection record');
            }
            result.kcpPort = readU16be(value, 1);
          }
        case 2:
          if (flags & 8 == 0) {
            final String name;
            try {
              name = utf8.decode(value);
            } catch (_) {
              throw const FormatException('invalid model name');
            }
            if (name.contains('\u0000')) {
              throw const FormatException('invalid model name');
            }
            result.model = name;
          }
      }
      p += length;
    }
    return result.build();
  }
}

class _MutableAdvertisement {
  final int deviceType;
  final Uint8List deviceId;
  int? kcpPort;
  String? model;

  _MutableAdvertisement({
    required this.deviceType,
    required this.deviceId,
  });

  Advertisement build() => Advertisement(
        deviceType: deviceType,
        deviceId: deviceId,
        kcpPort: kcpPort,
        model: model,
      );
}
