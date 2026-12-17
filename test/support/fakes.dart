import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:hyperconnect_flutter/src/discovery/interfaces.dart';
import 'package:hyperconnect_flutter/src/discovery/mdns_browser.dart';

class NoopMdnsTransport implements MdnsTransport {
  final _controller = StreamController<MdnsDatagram>.broadcast();
  final List<Uint8List> sent = [];

  @override
  Future<void> joinMulticast(
    InternetAddress group,
    NetworkInterface? iface,
  ) async {}

  @override
  void send(
    Uint8List data,
    InternetAddress dest,
    int port, {
    NetworkInterface? iface,
  }) {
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
