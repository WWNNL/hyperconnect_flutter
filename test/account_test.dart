import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:hyperconnect_flutter/src/account/account_manager.dart';
import 'package:hyperconnect_flutter/src/core/bytes.dart';
import 'package:hyperconnect_flutter/src/core/crypto.dart';
import 'package:hyperconnect_flutter/src/core/http_client.dart';

Uint8List encryptedApiResponse(
  String ssecurity,
  String plaintext,
  MockHttpRequest req,
) {
  final form = Uri.splitQueryString(utf8.decode(req.body!));
  final nonce = b64StdDecode(form['_nonce']!);
  final security = b64StdDecode(ssecurity);
  final key = sha256Bytes([...security, ...nonce]);
  final iv = randomBytes(12);
  final ct = aesGcmEncrypt(key, iv, utf8.encode(plaintext));
  return Uint8List.fromList(utf8.encode(b64Std([...iv, ...ct])));
}

void main() {
  final ssecurity = b64Std(utf8.encode('0123456789abcdef'));
  final userId = '10086';
  final passToken = 'ptoken';

  MockHttpTransport buildTransport({
    String? grantBody,
    int loginCalls = 0,
    List<int>? seenDeviceTypes,
  }) {
    return MockHttpTransport([
      (req) async {
        expect(req.method, 'GET');
        expect(req.url, contains('account.xiaomi.com/pass/serviceLogin'));
        expect(req.headers['Cookie'], 'userId=$userId; passToken=$passToken');
        return HttpResponseData(
          status: 200,
          body: utf8.encode(
            (grantBody ??
                '&&&START&&&${jsonEncode({'code': 0, 'location': 'https://sts.example/check?foo=bar', 'ssecurity': ssecurity, 'nonce': 1234567890123456789, 'cUserId': 'c-user-1', 'userId': int.parse(userId)})}'),
          ),
          setCookies: ['cUserId=c-user-1; Path=/'],
        );
      },
      (req) async {
        expect(req.method, 'GET');
        expect(
          req.url,
          contains('https://sts.example/check?foo=bar&clientSign='),
        );
        final expectedSign = b64Std(
          sha1Bytes(utf8.encode('nonce=1234567890123456789&$ssecurity')),
        );
        expect(Uri.parse(req.url).queryParameters['clientSign'], expectedSign);
        return HttpResponseData(
          status: 200,
          body: Uint8List(0),
          setCookies: const ['serviceToken=svc-token; Path=/'],
        );
      },
      // lv2Cert
      (req) async {
        expect(req.method, 'POST');
        expect(req.headers['X-XIAOMI-PROTOCAL-FLAG'], 'PROTOCAL-HTTPS');
        expect(
          req.headers['Cookie'],
          'serviceToken=svc-token; cUserId=c-user-1',
        );
        final form = Uri.splitQueryString(utf8.decode(req.body!));
        expect(form.keys.toSet(), {
          '_nonce',
          'data',
          'rc4_hash__',
          'signature',
        });
        final nonce = b64StdDecode(form['_nonce']!);
        final key = sha256Bytes([...b64StdDecode(ssecurity), ...nonce]);
        final encrypted = b64StdDecode(form['data']!);
        final plain = aesGcmDecrypt(
          key,
          encrypted.sublist(0, 12),
          encrypted.sublist(12),
        );
        expect(utf8.decode(plain), '{}\n');
        // Verify signature formatting.
        final sigInput =
            'POST&/appgateway/miot/miconnect_server/MiconnectService/common/lv2Cert'
            '&data=${form['data']}&rc4_hash__=${form['rc4_hash__']}&${b64Std(key)}';
        expect(form['signature'], b64Std(sha256Bytes(utf8.encode(sigInput))));
        final body = encryptedApiResponse(
          ssecurity,
          jsonEncode({
            'code': 0,
            'result': {
              'cert': '-----BEGIN CERTIFICATE-----\nLV2\n-----END CERTIFICATE-----\n',
            },
          }),
          req,
        );
        return HttpResponseData(status: 200, body: body, setCookies: const []);
      },
      // lyra/getCert
      (req) async {
        final encrypted = Uri.splitQueryString(utf8.decode(req.body!));
        final nonce = b64StdDecode(encrypted['_nonce']!);
        final key = sha256Bytes([...b64StdDecode(ssecurity), ...nonce]);
        final data = b64StdDecode(encrypted['data']!);
        final plain = aesGcmDecrypt(key, data.sublist(0, 12), data.sublist(12));
        final request = jsonDecode(utf8.decode(plain)) as Map<String, dynamic>;
        seenDeviceTypes?.add(request['deviceType'] as int);
        expect(request['did'], hasLength(6));
        expect(request['csr'], contains('BEGIN CERTIFICATE REQUEST'));
        final body = encryptedApiResponse(
          ssecurity,
          jsonEncode({
            'code': 0,
            'result': {
              'cert': '-----BEGIN CERTIFICATE-----\nDEV\n-----END CERTIFICATE-----\n',
            },
          }),
          req,
        );
        return HttpResponseData(status: 200, body: body, setCookies: const []);
      },
    ]);
  }

  test('login, encrypted API and certificate enrollment', () async {
    final dir = await Directory.systemTemp.createTemp('hc-account-');
    try {
      final deviceTypes = <int>[];
      final transport = buildTransport(seenDeviceTypes: deviceTypes);
      transport.handlers.addAll(
        buildTransport(seenDeviceTypes: deviceTypes).handlers,
      );
      final manager = AccountManager(dataDir: dir.path, http: transport);
      final events = <Map<String, dynamic>>[];
      manager.statusChanges.listen(events.add);
      await manager.syncAccount(
        loggedIn: true,
        userId: userId,
        passToken: passToken,
      );
      await Future<void>.delayed(Duration.zero);
      expect(manager.certsReady, isTrue);
      expect(manager.certsError, isNull);
      expect(manager.session!.serviceToken, 'svc-token');
      expect(File('${dir.path}/device.json').existsSync(), isTrue);
      expect(File('${dir.path}/device.csr').existsSync(), isTrue);
      expect(File('${dir.path}/device-cert.pem').existsSync(), isTrue);
      expect(File('${dir.path}/lv2-cert.pem').existsSync(), isTrue);
      expect(File('${dir.path}/session.json').existsSync(), isTrue);
      expect(File('${dir.path}/pass-token.txt').readAsStringSync(), passToken);
      final sessionJson = jsonDecode(
        File('${dir.path}/session.json').readAsStringSync(),
      );
      expect(sessionJson['sid'], 'miconnect');
      expect(sessionJson['userId'], userId);
      expect(events.last['certsReady'], isTrue);

      // Second sync with same credentials reuses cached session & certs (no new requests).
      final before = transport.requests.length;
      manager.certsReady = false;
      await manager.syncAccount(
        loggedIn: true,
        userId: userId,
        passToken: passToken,
      );
      expect(manager.certsReady, isTrue);
      expect(transport.requests.length, before);

      // Explicit refresh re-logins with the saved passToken and re-issues certs.
      await manager.refreshCertificates();
      expect(manager.certsReady, isTrue);
      expect(transport.requests.length, before + 4);
      expect(deviceTypes, [4, 4]);

      // Switching device type persists and re-issues the device certificate.
      final switchingTransport = buildTransport(seenDeviceTypes: deviceTypes);
      switchingTransport.handlers.addAll(
        buildTransport(seenDeviceTypes: deviceTypes).handlers,
      );
      final switcher = AccountManager(
        dataDir: dir.path,
        http: switchingTransport,
      );
      await switcher.syncAccount(
        loggedIn: true,
        userId: userId,
        passToken: passToken,
      );
      await switcher.setDeviceType(14);
      expect(switcher.deviceType, 14);
      expect(File('${dir.path}/device-type.txt').readAsStringSync(), '14');
      expect(deviceTypes.last, 14);
      await expectLater(
        switcher.setDeviceType(99),
        throwsA(isA<FormatException>()),
      );
      await expectLater(
        switcher.setDeviceType(3),
        throwsA(isA<FormatException>()),
      );
      await expectLater(
        switcher.setDeviceType(5),
        throwsA(isA<FormatException>()),
      );
      expect(switcher.deviceType, 14);
      await switcher.dispose();
    } finally {
      await dir.delete(recursive: true);
    }
  });

  test(
    'refreshCertificates works from cached QR session without passToken',
    () async {
      final dir = await Directory.systemTemp.createTemp('hc-account-cached-');
      try {
        await File('${dir.path}/session.json').writeAsString(
          jsonEncode({
            'sid': 'miconnect',
            'userId': userId,
            'cUserId': 'c-user-1',
            'ssecurity': ssecurity,
            'serviceToken': 'cached-svc-token',
          }),
        );
        await File('${dir.path}/lv2-cert.pem').writeAsString('LV2-OLD');
        await File('${dir.path}/device-cert.pem').writeAsString('DEV-OLD');
        final transport = MockHttpTransport([
          (req) async => HttpResponseData(
            status: 200,
            body: encryptedApiResponse(
              ssecurity,
              jsonEncode({
                'code': 0,
                'result': {'cert': 'LV2-NEW'},
              }),
              req,
            ),
            setCookies: const [],
          ),
          (req) async => HttpResponseData(
            status: 200,
            body: encryptedApiResponse(
              ssecurity,
              jsonEncode({
                'code': 0,
                'result': {'cert': 'DEV-NEW'},
              }),
              req,
            ),
            setCookies: const [],
          ),
        ]);
        final manager = AccountManager(dataDir: dir.path, http: transport);
        expect(await manager.restoreCachedSession(), isTrue);
        expect(manager.passToken, isNull);
        expect(manager.statusJson()['hasPassToken'], isFalse);
        await manager.refreshCertificates();
        expect(manager.certsReady, isTrue);
        expect(transport.requests.length, 2);
        expect(File('${dir.path}/lv2-cert.pem').readAsStringSync(), 'LV2-NEW');
        expect(
          File('${dir.path}/device-cert.pem').readAsStringSync(),
          'DEV-NEW',
        );
        await manager.dispose();
      } finally {
        await dir.delete(recursive: true);
      }
    },
  );

  test(
    'legacy unsupported device type falls back to PC and reissues certs',
    () async {
      final dir = await Directory.systemTemp.createTemp('hc-account-legacy-');
      try {
        await File('${dir.path}/session.json').writeAsString(
          jsonEncode({
            'sid': 'miconnect',
            'userId': userId,
            'cUserId': 'c-user-1',
            'ssecurity': ssecurity,
            'serviceToken': 'cached-svc-token',
          }),
        );
        await File('${dir.path}/lv2-cert.pem').writeAsString('LV2-OLD');
        await File('${dir.path}/device-cert.pem').writeAsString('DEV-OLD');
        await File('${dir.path}/device-type.txt').writeAsString('5');
        final requestedTypes = <int>[];
        final transport = MockHttpTransport([
          (req) async => HttpResponseData(
            status: 200,
            body: encryptedApiResponse(
              ssecurity,
              jsonEncode({
                'code': 0,
                'result': {'cert': 'LV2-NEW'},
              }),
              req,
            ),
            setCookies: const [],
          ),
          (req) async {
            final form = Uri.splitQueryString(utf8.decode(req.body!));
            final nonce = b64StdDecode(form['_nonce']!);
            final key = sha256Bytes([...b64StdDecode(ssecurity), ...nonce]);
            final data = b64StdDecode(form['data']!);
            final plain = aesGcmDecrypt(
              key,
              data.sublist(0, 12),
              data.sublist(12),
            );
            final body = jsonDecode(utf8.decode(plain)) as Map<String, dynamic>;
            requestedTypes.add(body['deviceType'] as int);
            return HttpResponseData(
              status: 200,
              body: encryptedApiResponse(
                ssecurity,
                jsonEncode({
                  'code': 0,
                  'result': {'cert': 'DEV-NEW'},
                }),
                req,
              ),
              setCookies: const [],
            );
          },
        ]);
        final manager = AccountManager(dataDir: dir.path, http: transport);
        expect(await manager.restoreCachedSession(), isTrue);
        expect(manager.deviceType, 4);
        expect(manager.needsCertificateReissue, isTrue);
        expect(manager.certsReady, isFalse);
        expect(File('${dir.path}/device-type.txt').readAsStringSync(), '4');
        await manager.reissueCertificatesIfNeeded();
        expect(requestedTypes, [4]);
        expect(manager.needsCertificateReissue, isFalse);
        expect(manager.certsReady, isTrue);
        expect(
          File('${dir.path}/device-cert.pem').readAsStringSync(),
          'DEV-NEW',
        );
        await manager.dispose();
      } finally {
        await dir.delete(recursive: true);
      }
    },
  );

  test('account manager clears state on logout', () async {
    final dir = await Directory.systemTemp.createTemp('hc-account-');
    try {
      final manager = AccountManager(dataDir: dir.path, http: buildTransport());
      await manager.syncAccount(
        loggedIn: true,
        userId: userId,
        passToken: passToken,
      );
      expect(manager.certsReady, isTrue);
      expect(File('${dir.path}/pass-token.txt').existsSync(), isTrue);
      await manager.syncAccount(loggedIn: false);
      expect(manager.loggedIn, isFalse);
      expect(File('${dir.path}/pass-token.txt').existsSync(), isFalse);
      expect(manager.session, isNull);
      expect(manager.certsReady, isFalse);
    } finally {
      await dir.delete(recursive: true);
    }
  });
}
