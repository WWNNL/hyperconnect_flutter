import '../core/address.dart';
import '../lyra/networking.dart';

String deviceTypeName(int type) {
  return switch (type) {
    1 => 'phone',
    2 || 3 => 'pad',
    5 || 14 => 'pc',
    _ => 'phone',
  };
}

class DeviceEntry {
  final String id;
  String name;
  String deviceType;
  HostPort addr;
  bool online;
  bool sameAccount;
  bool canShare;
  String modelName;
  DateTime lastSeen;
  final List<NetService> services;

  DeviceEntry({
    required this.id,
    required this.name,
    required this.deviceType,
    required this.addr,
    required this.online,
    required this.sameAccount,
    required this.canShare,
    required this.modelName,
    required this.lastSeen,
    this.services = const [],
  });
}

class DeviceRegistry {
  final Map<HostPort, DeviceEntry> _devices = {};
  bool adbAnyReady = false;
  List<String> adbReadyIps = [];
  String? selectedDeviceId;

  Iterable<DeviceEntry> get entries => _devices.values;

  bool get isEmpty => _devices.isEmpty;

  DeviceEntry? entryAt(HostPort addr) => _devices[addr];

  void updateAdb({required bool anyReady, required List<String> readyIps}) {
    adbAnyReady = anyReady;
    adbReadyIps = List.of(readyIps);
  }

  bool _adbReadyFor(DeviceEntry d) {
    if (!d.online) return false;
    return adbAnyReady || adbReadyIps.contains(d.addr.ip);
  }

  /// Inserts or updates a device from authenticated peer capabilities, dedup by peer id.
  void upsertPeer({
    required HostPort addr,
    required Peer peer,
    required String modelName,
  }) {
    _devices.removeWhere((key, entry) => key != addr && entry.id == peer.id);
    final name = peer.name.isEmpty ? modelName : peer.name;
    _devices[addr] = DeviceEntry(
      id: peer.id,
      name: name,
      deviceType: deviceTypeName(peer.deviceType),
      addr: addr,
      online: true,
      sameAccount: true,
      canShare: peer.canShareFiles,
      modelName: modelName,
      lastSeen: DateTime.now(),
      services: peer.services,
    );
  }

  void updateModelName(HostPort addr, String modelName) {
    final entry = _devices[addr];
    if (entry != null) entry.modelName = modelName;
  }

  DeviceEntry? removeByAddress(HostPort addr) => _devices.remove(addr);

  void clear() => _devices.clear();

  List<DeviceEntry> sortedDevices() {
    final list = _devices.values.toList()
      ..sort((a, b) {
        final byName = a.name.compareTo(b.name);
        return byName != 0 ? byName : a.id.compareTo(b.id);
      });
    final seen = <String>{};
    final out = <DeviceEntry>[];
    for (final d in list) {
      if (seen.add(d.id)) out.add(d);
    }
    return out;
  }

  void select(String? id) {
    selectedDeviceId = id;
  }

  Map<String, dynamic> deviceJson(DeviceEntry d, int index, bool hasSelected) {
    final selected = hasSelected ? selectedDeviceId == d.id : index == 0;
    final adbReady = _adbReadyFor(d);
    final clipboard = d.online && d.sameAccount;
    return {
      'id': d.id,
      'name': d.name,
      'type': d.deviceType,
      'addr': d.addr.toString(),
      'online': d.online,
      'adbReady': adbReady,
      'adbState': adbReady ? 'ready' : 'unpaired',
      'selected': selected,
      'sameAccount': d.sameAccount,
      'interconnectEligible': d.sameAccount,
      'connectionState': d.online ? 'connected' : 'offline',
      'statusLabel': selectedStatusLabel(d, adbReady),
      'modelCode': d.deviceType,
      'modelName': d.modelName,
      'marketName': d.modelName,
      'capabilities': {
        'fileTransfer': d.canShare,
        'sharedDesktop': false,
        'screenMirroring': false,
        'networkCollaboration': false,
        'keyboardMouseShare': false,
        'hotspot': false,
        'clipboard': clipboard,
        'recentApps': false,
        'distributedCamera': false,
        'padExtension': false,
      },
    };
  }

  String selectedStatusLabel(DeviceEntry d, bool adbReady) {
    if (!d.online) return '离线';
    if (adbReady) return '局域网连接 · 投屏已就绪';
    if (d.canShare) return '局域网连接（投屏未配对）';
    return '仅互传/剪贴板（投屏未配对）';
  }

  List<Map<String, dynamic>> deviceListJson() {
    final list = sortedDevices();
    final hasSelected =
        selectedDeviceId != null && list.any((d) => d.id == selectedDeviceId);
    return [
      for (var i = 0; i < list.length; i++) deviceJson(list[i], i, hasSelected),
    ];
  }

  Map<String, dynamic>? selectedDevice() {
    final list = sortedDevices();
    if (list.isEmpty) return null;
    if (selectedDeviceId != null) {
      for (final d in list) {
        if (d.id == selectedDeviceId) return deviceJson(d, 0, true);
      }
    }
    return deviceJson(list.first, 0, false);
  }

  DeviceEntry? findByDeviceId(String id) {
    for (final d in sortedDevices()) {
      if (d.id == id) return d;
    }
    return null;
  }

  Map<String, dynamic> presenceDevice(DeviceEntry d, {required bool online}) {
    final continuityId = d.id.length > 8 ? d.id.substring(0, 8) : d.id;
    return {
      'continuityId': continuityId,
      'deviceName': d.name,
      'deviceType': d.deviceType,
      'hasWlan': online,
    };
  }
}
