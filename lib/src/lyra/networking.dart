import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../core/wire.dart';

const String defaultDeviceName = 'HyperConnect Linux';
const String fileDiscoveryService = 'miLyraShare';
const String fileTransferService = 'miLyraShareTransfer';
const String pcPackage = 'com.xiaomi.hyperConnect';
const String phonePackage = 'com.miui.mishare.connectivity';
const String assistantPackage = 'com.aios.osbot';
const String assistantA2a = 'assistantA2a';
const String assistantFile = 'assistantFile';

String normalizeDeviceName(String raw) {
  final cleaned = String.fromCharCodes(
    raw.runes.where((r) => r >= 0x20 && r != 0x7f),
  ).trim();
  if (cleaned.isEmpty) {
    throw const FormatException('设备名称不能为空');
  }
  final limited = String.fromCharCodes(cleaned.runes.take(48)).trim();
  if (limited.isEmpty) {
    throw const FormatException('设备名称不能为空');
  }
  return limited;
}

String localDeviceName() {
  final override = Platform.environment['HYPERCONNECT_DEVICE_NAME']?.trim();
  if (override != null && override.isNotEmpty) {
    try {
      return normalizeDeviceName(override);
    } catch (_) {}
  }
  try {
    final raw = File('/etc/hostname').readAsStringSync().trim();
    if (raw.isNotEmpty) {
      try {
        return normalizeDeviceName(raw);
      } catch (_) {}
    }
  } catch (_) {}
  try {
    final host = Platform.localHostname.trim();
    if (host.isNotEmpty) {
      try {
        return normalizeDeviceName(host);
      } catch (_) {}
    }
  } catch (_) {}
  return 'Linux PC';
}

bool validServiceIdentifier(String value) {
  final bytes = utf8.encode(value);
  if (value.isEmpty || bytes.length > 256) return false;
  for (final b in bytes) {
    final ok =
        (b >= 48 && b <= 57) ||
        (b >= 65 && b <= 90) ||
        (b >= 97 && b <= 122) ||
        b == 0x2e ||
        b == 0x5f ||
        b == 0x2d;
    if (!ok) return false;
  }
  return true;
}

Uint8List encodeMitalkTlv(String mitalkId) {
  final bytes = utf8.encode(mitalkId);
  final len = bytes.length > 255 ? 255 : bytes.length;
  return Uint8List.fromList([1, len, ...bytes.sublist(0, len)]);
}

class NetService {
  final String name;
  final String package;
  final List<int> data;

  const NetService({
    required this.name,
    required this.package,
    this.data = const [],
  });

  factory NetService.clipboard() => NetService(
    name: 'universalClipboard',
    package: 'com.milink.service',
    data: Uint8List.fromList([0]),
  );

  factory NetService.fileDiscovery() => NetService(
    name: fileDiscoveryService,
    package: pcPackage,
    data: Uint8List.fromList([0, 0, 0, 0, 0, 0, 0, 1]),
  );

  factory NetService.fileTransfer() => NetService(
    name: fileTransferService,
    package: pcPackage,
    data: Uint8List(0),
  );

  factory NetService.assistantFile(String id) => NetService(
    name: assistantFile,
    package: assistantPackage,
    data: encodeMitalkTlv(id),
  );

  factory NetService.assistantA2a(String id) => NetService(
    name: assistantA2a,
    package: assistantPackage,
    data: encodeMitalkTlv(id),
  );

  static List<NetService> localServicesWithMitalk(String? mitalkId) {
    final list = <NetService>[
      NetService.clipboard(),
      NetService.fileDiscovery(),
      NetService.fileTransfer(),
    ];
    final trimmed = mitalkId?.trim();
    if (trimmed != null &&
        trimmed.isNotEmpty &&
        utf8.encode(trimmed).length <= 128) {
      list.add(NetService.assistantFile(trimmed));
      list.add(NetService.assistantA2a(trimmed));
    }
    return list;
  }

  Uint8List encode() {
    if (!validServiceIdentifier(name) ||
        !validServiceIdentifier(package) ||
        data.length > 1024) {
      throw const FormatException('Invalid service advertisement');
    }
    final out = <int>[
      ...wireMessage(1, utf8.encode(name)),
      ...wireMessage(2, utf8.encode(package)),
    ];
    if (data.isNotEmpty) out.addAll(wireMessage(3, data));
    return Uint8List.fromList(out);
  }

  static NetService? decode(List<int> bytes) {
    final nameBytes = wireBytesField(bytes, 1);
    final packageBytes = wireBytesField(bytes, 2);
    if (nameBytes == null || packageBytes == null) return null;
    final String name;
    final String package;
    try {
      name = utf8.decode(nameBytes);
      package = utf8.decode(packageBytes);
    } catch (_) {
      return null;
    }
    final data = wireBytesField(bytes, 3) ?? Uint8List(0);
    if (!validServiceIdentifier(name) ||
        !validServiceIdentifier(package) ||
        data.length > 1024) {
      return null;
    }
    return NetService(
      name: name,
      package: package,
      data: Uint8List.fromList(data),
    );
  }
}

class Peer {
  final String name;
  final String id;
  final int deviceType;
  final List<NetService> services;

  const Peer({
    required this.name,
    required this.id,
    required this.deviceType,
    required this.services,
  });

  bool get canShareFiles {
    bool hasFile(String name) => services.any(
      (s) =>
          s.name == name &&
          (s.package == phonePackage || s.package == pcPackage),
    );
    return hasFile(fileDiscoveryService) && hasFile(fileTransferService);
  }
}

bool _isControlChar(int rune) => rune < 0x20 || (rune >= 0x7f && rune <= 0x9f);

Peer? parsePeer(List<int> rawPayload) {
  if (rawPayload.isEmpty || rawPayload[0] != 0) return null;
  final packet = rawPayload.sublist(1);
  final packetFields = wireFields(packet);
  if (packetFields == null) return null;
  int? command;
  for (final f in packetFields) {
    if (f is WireInteger && f.id == 1) {
      command = f.value;
      break;
    }
  }
  if (command == null) return null;
  Uint8List? device;
  if (command == 1) {
    final outer = wireBytesField(packet, 5);
    if (outer != null) device = wireBytesField(outer, 2);
  } else if (command == 2) {
    final outer = wireBytesField(packet, 6);
    if (outer != null) device = wireBytesField(outer, 3);
  }
  if (device == null) return null;
  final nameBytes = wireBytesField(device, 1);
  final idBytes = wireBytesField(device, 3);
  if (nameBytes == null || idBytes == null) return null;
  final String name;
  final String id;
  try {
    name = utf8.decode(nameBytes);
    id = utf8.decode(idBytes);
  } catch (_) {
    return null;
  }
  if (utf8.encode(name).length > 256 || name.runes.any(_isControlChar))
    return null;
  if (id.length < 8 || id.length > 128 || id.length.isOdd) return null;
  for (final c in id.codeUnits) {
    final hex =
        (c >= 48 && c <= 57) || (c >= 65 && c <= 70) || (c >= 97 && c <= 102);
    if (!hex) return null;
  }
  final fields = wireFields(device);
  if (fields == null) return null;
  int? deviceType;
  final services = <NetService>[];
  for (final f in fields) {
    if (f is WireInteger && f.id == 2) {
      deviceType = f.value;
    } else if (f is WireBytes && f.id == 14) {
      if (services.length >= 128) return null;
      final svc = NetService.decode(f.value);
      if (svc == null) return null;
      services.add(svc);
    }
  }
  if (deviceType == null) return null;
  return Peer(name: name, id: id, deviceType: deviceType, services: services);
}
