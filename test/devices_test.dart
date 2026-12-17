import 'package:flutter_test/flutter_test.dart';
import 'package:hyperconnect_flutter/src/core/address.dart';
import 'package:hyperconnect_flutter/src/devices/device_registry.dart';
import 'package:hyperconnect_flutter/src/lyra/networking.dart';

void main() {
  group('device registry', () {
    Peer peer(String id, String name, {required bool share}) {
      return Peer(
        name: name,
        id: id,
        deviceType: 1,
        services: share
            ? [NetService.fileDiscovery(), NetService.fileTransfer()]
            : [],
      );
    }

    test('sorts dedups selects and status labels', () {
      final registry = DeviceRegistry();
      final addr1 = HostPort.tryParse('192.168.1.2:45537')!;
      final addr2 = HostPort.tryParse('192.168.1.3:45537')!;
      registry.upsertPeer(
        addr: addr1,
        peer: peer('01020304', 'Alpha', share: true),
        modelName: 'Alpha',
      );
      registry.upsertPeer(
        addr: addr2,
        peer: peer('05060708', 'Beta', share: false),
        modelName: 'Beta',
      );
      registry.select('05060708');
      final list = registry.deviceListJson();
      expect(list.length, 2);
      expect(list[0]['id'], '01020304');
      expect(list[0]['selected'], isFalse);
      expect(list[0]['statusLabel'], '已连接');
      expect(list[0]['connectionState'], 'connected');
      expect(list[0]['capabilities']['fileTransfer'], isTrue);
      expect(list[0]['capabilities']['clipboard'], isTrue);
      expect(list[1]['id'], '05060708');
      expect(list[1]['selected'], isTrue);
      expect(list[1]['statusLabel'], '已连接（仅剪贴板）');

      // Duplicate peer id replaces previous address.
      final addr3 = HostPort.tryParse('192.168.1.2:50000')!;
      registry.upsertPeer(
        addr: addr3,
        peer: peer('01020304', 'AlphaNew', share: true),
        modelName: 'Alpha',
      );
      expect(registry.entries.where((e) => e.id == '01020304').length, 1);
      expect(registry.entryAt(addr1), isNull);
      expect(registry.entryAt(addr3)!.name, 'AlphaNew');

      // Removing returns entry for offline presence.
      final removed = registry.removeByAddress(addr3);
      expect(removed, isNotNull);
      final presence = registry.presenceDevice(removed!, online: false);
      expect(presence['hasWlan'], isFalse);
      expect(presence['deviceType'], 'phone');
    });
  });
}
