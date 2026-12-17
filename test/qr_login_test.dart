import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:hyperconnect_flutter/src/account/account_client.dart';
import 'package:hyperconnect_flutter/src/account/account_manager.dart';
import 'package:hyperconnect_flutter/src/account/qr_login_coordinator.dart';
import 'package:hyperconnect_flutter/src/clipboard/clipboard_backend.dart';
import 'package:hyperconnect_flutter/src/core/bytes.dart';
import 'package:hyperconnect_flutter/src/core/crypto.dart';
import 'package:hyperconnect_flutter/src/core/http_client.dart';
import 'package:hyperconnect_flutter/src/pairing/adb.dart';
import 'package:hyperconnect_flutter/src/rpc/rpc_client.dart';
import 'package:hyperconnect_flutter/src/runtime.dart';
import 'support/fakes.dart';

final String qrSsecurity = b64Std(utf8.encode('qr-secret-key-0123'));
const String qrUserId = '10086';
const String qrPassToken = 'qr-pass-token';
const String qrCUid = 'qr-c-user';
const String qrServiceToken = 'qr-service-token';
const String qrLpUrl = 'https://c3.lp.account.xiaomi.com/lp/s?k=lp_test';
const String qrImageUrl = 'https://account.xiaomi.com/pass/qr/login?ticket=lp_test&sid=miconnect&_qrsize=480';
const String qrLoginUrl =
    'https://c3.account.xiaomi.com/longPolling/login?ticket=lp_test&dc=c3&sid=miconnect';

final Uint8List qrPng = Uint8List.fromList([137, 80, 78, 71, 13, 10, 26, 10, 1, 2, 3, 4]);

String qrStartJson() => '&&&START&&&${jsonEncode({
      'loginUrl': qrLoginUrl,
      'qr': qrImageUrl,
      'qrTips': '可使用小米手机扫码登录',
      'lp': qrLpUrl,
      'timeout': 300,
      'code': 0,
      'result': 'ok',
    })}';

String qrConfirmedJson() => '&&&START&&&${jsonEncode({
      'code': 0,
      'desc': 'success',
      'userId': int.parse(qrUserId),
      'passToken': qrPassToken,
      'cUserId': qrCUid,
      'ssecurity': qrSsecurity,
      'nonce': 1234567890123456789,
      'location': 'https://sts.example/check?foo=bar',
    })}';

HttpResponseData encryptedApiResponse(String plaintext, MockHttpRequest req) {
  final form = Uri.splitQueryString(utf8.decode(req.body!));
  final nonce = b64StdDecode(form['_nonce']!);
  final key = sha256Bytes([...b64StdDecode(qrSsecurity), ...nonce]);
  final iv = randomBytes(12);
  final ct = aesGcmEncrypt(key, iv, utf8.encode(plaintext));
  return HttpResponseData(
    status: 200,
    body: Uint8List.fromList(utf8.encode(b64Std([...iv, ...ct]))),
    setCookies: const [],
  );
}

void main() {
  test('AccountClient QR start, poll and STS exchange', () async {
    final transport = MockHttpTransport([
      (req) async {
        expect(req.method, 'GET');
        final uri = Uri.parse(req.url);
        expect(uri.host, 'account.xiaomi.com');
        expect(uri.path, '/longPolling/loginUrl');
        expect(uri.queryParameters['sid'], 'miconnect');
        expect(uri.queryParameters['qs'], '?sid=miconnect&_json=true');
        expect(uri.queryParameters.containsKey('callback'), isFalse);
        return HttpResponseData(
          status: 200,
          body: utf8.encode(qrStartJson()),
          setCookies: const [],
        );
      },
      (req) async {
        expect(req.url, qrImageUrl);
        return HttpResponseData(status: 200, body: qrPng, setCookies: const []);
      },
      (req) async {
        expect(req.url, qrLpUrl);
        return HttpResponseData(status: 500, body: Uint8List(0), setCookies: const []);
      },
      (req) async {
        expect(req.url, qrLpUrl);
        return HttpResponseData(
          status: 200,
          body: utf8.encode(qrConfirmedJson()),
          setCookies: const [],
        );
      },
      (req) async {
        final uri = Uri.parse(req.url);
        expect(uri.host, 'sts.example');
        final expectedSign = b64Std(sha1Bytes(utf8.encode('nonce=1234567890123456789&$qrSsecurity')));
        expect(uri.queryParameters['clientSign'], expectedSign);
        return HttpResponseData(
          status: 200,
          body: Uint8List(0),
          setCookies: const ['serviceToken=$qrServiceToken; Path=/'],
        );
      },
    ]);
    final client = AccountClient(transport);
    final start = await client.startQrLogin();
    expect(start.qrImagePng, qrPng);
    expect(start.lpUrl, qrLpUrl);
    expect(start.loginUrl, qrLoginUrl);
    expect(start.timeoutSeconds, 300);
    expect(start.tips, '可使用小米手机扫码登录');
    expect(await client.pollQrLogin(start), isNull);
    final result = await client.pollQrLogin(start);
    expect(result, isNotNull);
    final completion = await client.completeQrLogin(result!);
    expect(completion.session.userId, qrUserId);
    expect(completion.session.cUserId, qrCUid);
    expect(completion.session.serviceToken, qrServiceToken);
    expect(completion.session.ssecurity, qrSsecurity);
    expect(completion.passToken, qrPassToken);
    expect(transport.requests.length, 5);
  });

  test('QR coordinator handles expired and cancelled sessions', () async {
    final dir = await Directory.systemTemp.createTemp('hc-qr-unit-');
    try {
      var clock = DateTime(2026, 1, 1, 12);
      final transport = MockHttpTransport([
        (req) async => HttpResponseData(
              status: 200,
              body: utf8.encode(qrStartJson()),
              setCookies: const [],
            ),
        (req) async => HttpResponseData(status: 200, body: qrPng, setCookies: const []),
        (req) async => HttpResponseData(
              status: 200,
              body: utf8.encode(qrStartJson()),
              setCookies: const [],
            ),
        (req) async => HttpResponseData(status: 200, body: qrPng, setCookies: const []),
      ]);
      final client = AccountClient(transport);
      final manager = AccountManager(dataDir: dir.path, client: client);
      final coordinator = QrLoginCoordinator(
        client: client,
        account: manager,
        now: () => clock,
      );
      final started = await coordinator.start();
      final sid = started['sessionId'] as String;
      clock = clock.add(const Duration(seconds: 400));
      expect(await coordinator.poll(sid), {'status': 'expired'});

      final started2 = await coordinator.start();
      final sid2 = started2['sessionId'] as String;
      coordinator.cancel(sid2);
      expect(await coordinator.poll(sid2), {'status': 'cancelled'});
      await manager.dispose();
    } finally {
      await dir.delete(recursive: true);
    }
  });

  test('runtime RPC exposes QR login and enrolls certificates', () async {
    final dir = await Directory.systemTemp.createTemp('hc-qr-rt-');
    final socketPath = '${dir.path}/rpc.sock';
    final dataDir = '${dir.path}/data';
    final receiveDir = '${dir.path}/dl';
    final transport = MockHttpTransport([
      (req) async => HttpResponseData(
            status: 200,
            body: utf8.encode(qrStartJson()),
            setCookies: const [],
          ),
      (req) async => HttpResponseData(status: 200, body: qrPng, setCookies: const []),
      (req) async => HttpResponseData(
            status: 200,
            body: utf8.encode(qrConfirmedJson()),
            setCookies: const [],
          ),
      (req) async {
        expect(Uri.parse(req.url).host, 'sts.example');
        return HttpResponseData(
          status: 200,
          body: Uint8List(0),
          setCookies: const ['serviceToken=$qrServiceToken; Path=/'],
        );
      },
      (req) async {
        expect(req.headers['Cookie'], contains('serviceToken=$qrServiceToken'));
        return encryptedApiResponse(
          jsonEncode({
            'code': 0,
            'result': {'cert': '-----BEGIN CERTIFICATE-----\nLV2\n-----END CERTIFICATE-----\n'},
          }),
          req,
        );
      },
      (req) async {
        expect(req.headers['Cookie'], contains('serviceToken=$qrServiceToken'));
        return encryptedApiResponse(
          jsonEncode({
            'code': 0,
            'result': {'cert': '-----BEGIN CERTIFICATE-----\nDEV\n-----END CERTIFICATE-----\n'},
          }),
          req,
        );
      },
    ]);
    final runtime = AppRuntime(
      dataDir: dataDir,
      receiveDir: receiveDir,
      socketPath: socketPath,
      http: transport,
      adbService: AdbService(runner: FakeAdbRunner()),
      clipboardBackend: MemoryClipboardBackend(),
      mdnsBrowser: fakeMdnsBrowser(),
    );
    RpcClient? client;
    try {
      await runtime.start();
      client = await RpcClient.connect(socketPath);
      final start = await client.call('account.qrStart') as Map;
      final sid = start['sessionId'] as String;
      expect(start['mime'], 'image/png');
      expect(base64Decode(start['qrImageBase64'] as String), qrPng);
      expect(start['loginUrl'], qrLoginUrl);

      final result = await client.call('account.qrPoll', {'sessionId': sid}) as Map;
      expect(result['status'], 'confirmed');
      final account = result['account'] as Map;
      expect(account['loggedIn'], isTrue);
      expect(account['certsReady'], isTrue);
      expect(account['userId'], qrUserId);

      final status = await client.call('account.getStatus') as Map;
      expect(status['loggedIn'], isTrue);
      expect(status['certsReady'], isTrue);
      expect(File('$dataDir/device.json').existsSync(), isTrue);
      expect(File('$dataDir/device-cert.pem').existsSync(), isTrue);
      expect(File('$dataDir/lv2-cert.pem').existsSync(), isTrue);
      final sessionJson = jsonDecode(File('$dataDir/session.json').readAsStringSync()) as Map;
      expect(sessionJson['userId'], qrUserId);
      expect(sessionJson['serviceToken'], qrServiceToken);

      // Second poll for the consumed session reports expired, not a crash.
      final again = await client.call('account.qrPoll', {'sessionId': sid}) as Map;
      expect(again['status'], 'expired');
      expect(await client.call('account.qrCancel', {'sessionId': sid}), {'accepted': true});

      // Logout clears in-memory account state.
      final loggedOut = await client.call('account.logout') as Map;
      expect(loggedOut['loggedIn'], isFalse);
      await expectLater(
        client.call('account.qrPoll', {}),
        throwsA(isA<RpcRemoteError>().having((e) => e.code, 'code', -32602)),
      );
    } finally {
      await client?.close();
      await runtime.stop();
      if (await dir.exists()) await dir.delete(recursive: true);
    }
  });
}
