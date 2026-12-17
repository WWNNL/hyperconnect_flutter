import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hyperconnect_flutter/src/clipboard/clipboard_backend.dart';
import 'package:hyperconnect_flutter/src/core/http_client.dart';
import 'package:hyperconnect_flutter/src/pairing/adb.dart';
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
      expect(await c1.call('echo', {'x': 1}), {'p': {'x': 1}});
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
      adbService: AdbService(
        runner: FakeAdbRunner(),
        pollInterval: const Duration(milliseconds: 1),
        pairWaitTimeout: const Duration(milliseconds: 30),
      ),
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
      final syncResult = await client.call('account.sync', {
        'loggedIn': true,
      }) as Map;
      expect(syncResult['accepted'], isTrue);
      expect(syncResult['certsError'], isNotNull);

      expect(await client.call('device.list'), {'devices': []});
      expect((await client.call('device.select', {'deviceId': 'nope'}))['accepted'], isFalse);
      expect(await client.call('device.probe', {'ip': '192.168.1.9'}), {'accepted': true});
      await expectLater(
        client.call('device.probe', {'ip': 'not-ip'}),
        throwsA(isA<RpcRemoteError>().having((e) => e.code, 'code', -32602)),
      );
      await expectLater(
        client.call('transfer.send', {'deviceId': 'missing', 'filePaths': ['/tmp/a']}),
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
      expect(clip['backend'], 'memory');
      final disabled = await client.call('clipboard.setEnabled', {'enabled': false}) as Map;
      expect(disabled['enabled'], isFalse);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(events.any((e) => e['method'] == 'clipboard.stateChanged'), isTrue);

      final settings = await client.call('settings.get') as Map;
      expect(settings['receiveDirectory'], receiveDir);
      final newReceive = '${dir.path}/new-recv';
      expect(
        await client.call('settings.set', {'key': 'receiveDirectory', 'value': newReceive}),
        {'accepted': true},
      );
      expect(Directory(newReceive).existsSync(), isTrue);
      expect(
        (await client.call('settings.set', {'key': 'receiveDirectory', 'value': 'relative'}))['accepted'],
        isFalse,
      );
      expect(
        await client.call('settings.set', {'key': 'mitalkId', 'value': 'v1:4:pc_test'}),
        {'accepted': true},
      );
      expect(runtime.sessionManager.mitalkId, 'v1:4:pc_test');

      final hints = await client.call('pairing.getHints') as Map;
      expect(hints['candidateIps'], isA<List>());
      expect(hints['adbReady'], isFalse);
      final submit = await client.call('pairing.submit', {'target': '', 'pairCode': ''}) as Map;
      expect(submit['accepted'], isTrue);
      expect(submit['adbReady'], isFalse);
      expect(submit['message'], '已触发局域网重新扫描');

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
