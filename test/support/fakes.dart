import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:hyperconnect_flutter/src/discovery/interfaces.dart';
import 'package:hyperconnect_flutter/src/discovery/mdns_browser.dart';
import 'package:hyperconnect_flutter/src/pairing/adb.dart';

class NoopMdnsTransport implements MdnsTransport {
  final _controller = StreamController<MdnsDatagram>.broadcast();
  final List<Uint8List> sent = [];

  @override
  Future<void> joinMulticast(InternetAddress group, NetworkInterface? iface) async {}

  @override
  void send(Uint8List data, InternetAddress dest, int port, {NetworkInterface? iface}) {
    sent.add(data);
  }

  @override
  Stream<MdnsDatagram> get inbound => _controller.stream;

  @override
  Future<void> close() async {
    await _controller.close();
  }
}

MdnsBrowser fakeMdnsBrowser() {
  return MdnsBrowser(
    transport: NoopMdnsTransport(),
    interfaceProvider: () async => const <LanInterface>[],
  );
}

class FakeAdbRunner implements AdbRunner {
  @override
  final String? adbPath = '/fake/adb';
  String devicesOutput = 'List of devices attached\n\n';
  String mdnsOutput = '';
  bool failPair = false;
  bool connectedAfterConnect = true;
  final List<List<String>> calls = [];

  @override
  Future<AdbRunResult> run(List<String> args, {Duration? timeout}) async {
    calls.add(args);
    if (args.isEmpty) return const AdbRunResult(0, '', '');
    switch (args[0]) {
      case 'start-server':
        return const AdbRunResult(0, '', '');
      case 'devices':
        return AdbRunResult(0, devicesOutput, '');
      case 'mdns':
        return AdbRunResult(0, mdnsOutput, '');
      case 'pair':
        if (failPair) {
          return const AdbRunResult(1, '', 'Failed: wrong password');
        }
        // Simulate pairing success: future detect/connect can succeed.
        return const AdbRunResult(0, 'Successfully paired to 192.168.1.8:37891', '');
      case 'connect':
        final target = args.length > 1 ? args[1] : '';
        if (connectedAfterConnect && target.isNotEmpty) {
          final ip = target.split(':').first;
          devicesOutput = 'List of devices attached\n$ip:5555\tdevice\n';
        }
        return AdbRunResult(0, 'connected to $target', '');
      default:
        return const AdbRunResult(0, '', '');
    }
  }
}
