import 'package:flutter_test/flutter_test.dart';
import 'package:hyperconnect_flutter/src/core/address.dart';
import 'package:hyperconnect_flutter/src/devices/device_registry.dart';
import 'package:hyperconnect_flutter/src/lyra/networking.dart';
import 'package:hyperconnect_flutter/src/pairing/adb.dart';
import 'support/fakes.dart';

void main() {
  group('adb parsing', () {
    test('parses device states with priority', () {
      final usb = parseAdbDevices('List of devices attached\nABC123\tdevice\n192.168.1.8:5555\tdevice\n');
      expect(usb.status.kind, 'ready');
      expect(usb.status.serial, 'ABC123');
      expect(usb.tcpReadySerials, ['192.168.1.8:5555']);

      final alias = parseAdbDevices(
          'List of devices attached\nadb-123._adb-tls-connect._tcp\tdevice\n192.168.1.9:5555\tunauthorized\n');
      expect(alias.status.kind, 'ready');
      expect(alias.status.serial, 'adb-123._adb-tls-connect._tcp');
      expect(alias.unauthorizedSerials, ['192.168.1.9:5555']);

      final tcp = parseAdbDevices('List of devices attached\n192.168.1.8:5555\tdevice\n');
      expect(tcp.status.kind, 'ready');
      expect(tcp.status.isTcp, isTrue);
      expect(tcp.status.serial, '192.168.1.8:5555');

      final unauth = parseAdbDevices('List of devices attached\nXYZ\tunauthorized\n');
      expect(unauth.status.kind, 'unauthorized');

      final none = parseAdbDevices('List of devices attached\n\n');
      expect(none.status.kind, 'none');
    });

    test('ready info marks non-TCP serial as anyReady and TCP as IP-scoped', () {
      final info = parseAdbReadyInfo('List of devices attached\nUSB123\tdevice\n192.168.1.8:41234\tdevice\n');
      expect(info.anyReady, isTrue);
      expect(info.peerIps, ['192.168.1.8']);
      expect(info.readyIps, ['192.168.1.8']);
      final tcpOnly = parseAdbReadyInfo('List of devices attached\n192.168.1.8:41234\tdevice\n127.0.0.1:5555\tdevice\n');
      expect(tcpOnly.anyReady, isFalse);
      expect(tcpOnly.readyIps, ['192.168.1.8']);
    });

    test('parses adb mdns services', () {
      const output = 'List of discovered mdns services\n'
          'adb-501b74b8._adb-tls-connect._tcp\t_adb-tls-connect._tcp\t192.168.1.2:41234\n'
          'adb-501b74b8._adb-tls-pairing._tcp\t_adb-tls-pairing._tcp\t192.168.1.2:37891\n'
          'garbage line\n';
      final services = parseAdbMdnsServices(output);
      expect(services, [
        HostPort.tryParse('192.168.1.2:41234'),
        HostPort.tryParse('192.168.1.2:37891'),
      ]);
    });
  });

  group('adb pairing flows', () {
    test('pair submit pairs then connects and reports ready', () async {
      final runner = FakeAdbRunner()
        ..mdnsOutput =
            'adb-x._adb-tls-pairing._tcp\t_adb-tls-pairing._tcp\t192.168.1.8:37891\n';
      final service = AdbService(
        runner: runner,
        pollInterval: const Duration(milliseconds: 1),
        pairWaitTimeout: const Duration(milliseconds: 200),
      );
      final result = await service.executeAddDeviceProbe(
        target: '192.168.1.8',
        pairCode: '123456',
      );
      expect(result.ok, isTrue);
      expect(result.adbReady, isTrue);
      expect(result.message, '无线调试配对成功并已连接');
      expect(runner.calls.any((c) => c.length >= 3 && c[0] == 'pair' && c[1] == '192.168.1.8:37891' && c[2] == '123456'), isTrue);
      expect(runner.calls.any((c) => c.length >= 2 && c[0] == 'connect' && c[1] == '192.168.1.8:5555'), isTrue);
    });

    test('pair failure surfaces adb output', () async {
      final runner = FakeAdbRunner()..failPair = true;
      final service = AdbService(
        runner: runner,
        pollInterval: const Duration(milliseconds: 1),
        pairWaitTimeout: const Duration(milliseconds: 20),
      );
      final result = await service.executeAddDeviceProbe(
        target: '192.168.1.8:37891',
        pairCode: '123456',
      );
      expect(result.ok, isFalse);
      expect(result.message, contains('wrong password'));
    });

    test('invalid target is rejected', () async {
      final service = AdbService(runner: FakeAdbRunner());
      final result = await service.executeAddDeviceProbe(
        target: 'not-an-ip',
        pairCode: '',
      );
      expect(result.ok, isFalse);
      expect(result.message, contains('无法识别输入的 IP 或端口'));
    });

    test('probe without pair code connects explicit socket', () async {
      final runner = FakeAdbRunner();
      final service = AdbService(runner: runner, pollInterval: const Duration(milliseconds: 1));
      final result = await service.executeAddDeviceProbe(
        target: '192.168.1.8:40000',
        pairCode: '',
      );
      expect(result.ok, isTrue);
      expect(result.adbReady, isTrue);
      expect(runner.calls.any((c) => c.length >= 2 && c[0] == 'connect' && c[1] == '192.168.1.8:40000'), isTrue);
    });

    test('hints include mdns pairing addrs and candidates', () async {
      final runner = FakeAdbRunner()
        ..mdnsOutput =
            'adb-x._adb-tls-pairing._tcp\t_adb-tls-pairing._tcp\t192.168.1.8:37891\n'
            'adb-x._adb-tls-connect._tcp\t_adb-tls-connect._tcp\t192.168.1.8:41234\n';
      final service = AdbService(runner: runner);
      final hints = await service.getHints(extraCandidateIps: ['192.168.1.50']);
      expect(hints.pairingAddrs, ['192.168.1.8:37891']);
      expect(hints.candidateIps, containsAll(['192.168.1.50', '192.168.1.8']));
      expect(hints.adbReady, isFalse);
    });
  });

  group('device registry', () {
    Peer peer(String id, String name, {int type = 1, bool share = true}) {
      return Peer(
        name: name,
        id: id,
        deviceType: type,
        services: share
            ? [
                NetService.fileDiscovery(),
                NetService.fileTransfer(),
              ]
            : [],
      );
    }

    test('sorts dedups selects and refines adbReady', () {
      final registry = DeviceRegistry();
      final addr1 = HostPort.tryParse('192.168.1.2:45537')!;
      final addr2 = HostPort.tryParse('192.168.1.3:45537')!;
      registry.upsertPeer(addr: addr1, peer: peer('01020304', 'Alpha'), modelName: 'Alpha');
      registry.upsertPeer(addr: addr2, peer: peer('05060708', 'Beta'), modelName: 'Beta');
      registry.updateAdb(anyReady: false, readyIps: ['192.168.1.3']);
      registry.select('05060708');
      final list = registry.deviceListJson();
      expect(list.length, 2);
      expect(list[0]['id'], '01020304');
      expect(list[0]['selected'], isFalse);
      expect(list[0]['adbReady'], isFalse);
      expect(list[0]['statusLabel'], '局域网连接（投屏未配对）');
      expect(list[0]['capabilities']['fileTransfer'], isTrue);
      expect(list[0]['capabilities']['clipboard'], isTrue);
      expect(list[0]['capabilities']['sharedDesktop'], isFalse);
      expect(list[1]['id'], '05060708');
      expect(list[1]['selected'], isTrue);
      expect(list[1]['adbReady'], isTrue);
      expect(list[1]['statusLabel'], '局域网连接 · 投屏已就绪');

      // Non-IP ready serial globalizes adbReady.
      registry.updateAdb(anyReady: true, readyIps: []);
      expect(registry.deviceListJson()[0]['adbReady'], isTrue);

      // Duplicate peer id replaces previous address.
      final addr3 = HostPort.tryParse('192.168.1.2:50000')!;
      registry.upsertPeer(addr: addr3, peer: peer('01020304', 'AlphaNew'), modelName: 'Alpha');
      expect(registry.entries.where((e) => e.id == '01020304').length, 1);
      expect(registry.entryAt(addr1), isNull);
      expect(registry.entryAt(addr3)!.name, 'AlphaNew');

      // Removing returns entry for offline presence.
      final removed = registry.removeByAddress(addr3);
      expect(removed, isNotNull);
      expect(registry.presenceDevice(removed!, online: false)['hasWlan'], isFalse);
    });
  });
}
