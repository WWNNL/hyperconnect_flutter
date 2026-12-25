import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hyperconnect_flutter/src/clipboard/clipboard_backend.dart';
import 'package:hyperconnect_flutter/src/core/http_client.dart';
import 'package:hyperconnect_flutter/src/rpc/rpc_client.dart';
import 'package:hyperconnect_flutter/src/rpc/rpc_server.dart';
import 'package:hyperconnect_flutter/src/runtime.dart';

import 'support/fakes.dart';

void main() {
  test('rpc server framing, errors, permissions and event broadcast', () async {
    final dir = await Directory.systemTemp.createTemp('hc-rpc-');
    final path = '${dir.path}/rpc.sock';
    final server = RpcServer(
      socketPath: path,
      handler: (method, params) async {
        switch (method) {
          case 'echo':
            return {'p': params};
          case 'fail':
            throw const RpcError(-32602, 'bad');
          default:
            throw const RpcError(-32601, 'nope');
        }
      },
    );
    try {
      await server.start();
      final mode = (await File(path).stat()).mode & 0x1ff;
      expect(mode, 0x180);
      final c1 = await RpcClient.connect(path);
      final c2 = await RpcClient.connect(path);
      expect(await c1.call('echo', {'x': 1}), {
        'p': {'x': 1},
      });
      await expectLater(
        c2.call('fail'),
        throwsA(isA<RpcRemoteError>().having((e) => e.code, 'code', -32602)),
      );
      await expectLater(
        c1.call('unknown'),
        throwsA(isA<RpcRemoteError>().having((e) => e.code, 'code', -32601)),
      );
      final eventFuture = c1.events.first;
      server.emit('some.event', {'a': 1});
      final ev = await eventFuture.timeout(const Duration(seconds: 2));
      expect(ev['method'], 'some.event');
      expect(ev['params'], {'a': 1});
      await c1.close();
      await c2.close();
    } finally {
      await server.stop();
      expect(File(path).existsSync(), isFalse);
      await dir.delete(recursive: true);
    }
  });

  test('runtime exposes RPC methods over custom JSON-RPC', () async {
    final dir = await Directory.systemTemp.createTemp('hc-runtime-');
    final socketPath = '${dir.path}/rpc.sock';
    final receiveDir = '${dir.path}/downloads';
    final dataDir = '${dir.path}/data';
    final runtime = AppRuntime(
      dataDir: dataDir,
      receiveDir: receiveDir,
      socketPath: socketPath,
      http: MockHttpTransport([]),
      clipboardBackend: MemoryClipboardBackend(),
      mdnsBrowser: fakeMdnsBrowser(),
    );
    RpcClient? client;
    try {
      await runtime.start();
      expect(runtime.rpcServer, isNotNull);
      expect(Directory(dataDir).existsSync(), isTrue);
      expect(Directory(receiveDir).existsSync(), isTrue);
      client = await RpcClient.connect(socketPath);
      final events = <Map<String, dynamic>>[];
      client.events.listen(events.add);

      expect(await client.call('system.ping'), {'ok': true});
      final status = await client.call('system.getStatus') as Map;
      expect(status['platform'], 'linux');
      expect(status['devicesCount'], 0);
      expect(status['receiveDirectory'], receiveDir);

      final account = await client.call('account.getStatus') as Map;
      expect(account['loggedIn'], isFalse);
      expect(account['certsReady'], isFalse);
      await expectLater(
        client.call('account.sync', {'userId': '1', 'passToken': 't'}),
        throwsA(isA<RpcRemoteError>().having((e) => e.code, 'code', -32602)),
      );
      final syncResult =
          await client.call('account.sync', {'loggedIn': true}) as Map;
      expect(syncResult['accepted'], isTrue);
      expect(syncResult['certsError'], isNotNull);

      expect(await client.call('device.list'), {'devices': []});
      expect(
        (await client.call('device.select', {'deviceId': 'nope'}))['accepted'],
        isFalse,
      );
      expect(await client.call('device.probe', {'ip': '192.168.1.9'}), {
        'accepted': true,
      });
      await expectLater(
        client.call('device.probe', {'ip': 'not-ip'}),
        throwsA(isA<RpcRemoteError>().having((e) => e.code, 'code', -32602)),
      );
      await expectLater(
        client.call('transfer.send', {
          'deviceId': 'missing',
          'filePaths': ['/tmp/a'],
        }),
        throwsA(isA<RpcRemoteError>().having((e) => e.code, 'code', -32000)),
      );
      await expectLater(
        client.call('transfer.send', {'deviceId': 'missing'}),
        throwsA(isA<RpcRemoteError>().having((e) => e.code, 'code', -32602)),
      );
      expect(await client.call('transfer.getStatus'), {
        'running': false,
        'status': 'idle',
        'progress': 0,
      });
      expect((await client.call('transfer.cancel', {}))['accepted'], isFalse);

      final clip = await client.call('clipboard.getState') as Map;
      expect(clip['enabled'], isTrue);
      expect(clip['fileClipboardEnabled'], isFalse);
      expect(clip['backend'], 'memory');
      final disabled =
          await client.call('clipboard.setEnabled', {'enabled': false}) as Map;
      expect(disabled['enabled'], isFalse);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(
        events.any((e) => e['method'] == 'clipboard.stateChanged'),
        isTrue,
      );

      final settings = await client.call('settings.get') as Map;
      expect(settings['receiveDirectory'], receiveDir);
      expect(settings['deviceName'], runtime.deviceName);
      expect(settings['deviceType'], 4);
      expect(settings['fileClipboardEnabled'], isFalse);
      expect(
        await client.call('settings.set', {
          'key': 'fileClipboardEnabled',
          'value': true,
        }),
        {'accepted': true},
      );
      expect(runtime.fileClipboardEnabled, isTrue);
      expect(
        (await client.call('settings.get') as Map)['fileClipboardEnabled'],
        isTrue,
      );
      expect(
        File('$dataDir/file-clipboard-enabled.txt').readAsStringSync(),
        '1',
      );
      expect(
        (await client.call('settings.set', {
          'key': 'fileClipboardEnabled',
          'value': 'yes',
        }))['accepted'],
        isFalse,
      );
      expect(
        (await client.call('settings.set', {
          'key': 'deviceName',
          'value': '   ',
        }))['accepted'],
        isFalse,
      );
      expect(
        await client.call('settings.set', {
          'key': 'deviceName',
          'value': '我的电脑',
        }),
        {'accepted': true, 'deviceName': '我的电脑'},
      );
      expect(runtime.deviceName, '我的电脑');
      expect(
        (await client.call('system.getStatus') as Map)['deviceName'],
        '我的电脑',
      );
      expect(File('$dataDir/device-name.txt').readAsStringSync(), '我的电脑');
      expect(
        (await client.call('settings.set', {
          'key': 'deviceType',
          'value': 99,
        }))['accepted'],
        isFalse,
      );
      expect(
        await client.call('settings.set', {'key': 'deviceType', 'value': 14}),
        {'accepted': true, 'deviceType': 14},
      );
      expect((await client.call('system.getStatus') as Map)['deviceType'], 14);
      final longName = '电' * 60;
      final longResult = await client.call('settings.set', {
        'key': 'deviceName',
        'value': longName,
      }) as Map;
      expect(longResult['accepted'], isTrue);
      expect((longResult['deviceName'] as String).runes.length, 48);

      runtime.activeTransfer = {
        'operationId': 'recv-1',
        'deviceId': 'device-1',
        'direction': 'receive',
        'status': 'running',
        'progress': 42,
        'currentSize': 42,
        'totalSize': 100,
        'fileCount': 1,
        'fileName': 'clip.mp4',
        'savePath': receiveDir,
        'speed': 24.5,
      };
      final activeStatus = await client.call('transfer.getStatus') as Map;
      expect(activeStatus['running'], isTrue);
      expect(activeStatus['direction'], 'receive');
      expect(activeStatus['fileName'], 'clip.mp4');
      expect(activeStatus['currentSize'], 42);
      expect(activeStatus['totalSize'], 100);
      expect(activeStatus['speed'], 24.5);
      runtime.activeTransfer = null;
      final newReceive = '${dir.path}/new-recv';
      expect(
        await client.call('settings.set', {
          'key': 'receiveDirectory',
          'value': newReceive,
        }),
        {'accepted': true},
      );
      expect(Directory(newReceive).existsSync(), isTrue);
      expect(
        (await client.call('settings.set', {
          'key': 'receiveDirectory',
          'value': 'relative',
        }))['accepted'],
        isFalse,
      );
      expect(
        await client.call('settings.set', {
          'key': 'mitalkId',
          'value': 'v1:4:pc_test',
        }),
        {'accepted': true},
      );
      expect(runtime.sessionManager.mitalkId, 'v1:4:pc_test');

      await expectLater(
        client.call('does.not.exist'),
        throwsA(isA<RpcRemoteError>().having((e) => e.code, 'code', -32601)),
      );
    } finally {
      await client?.close();
      await runtime.stop();
      if (await dir.exists()) await dir.delete(recursive: true);
    }
  });
}
