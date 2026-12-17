import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

class UdpPacket {
  final Uint8List data;
  final InternetAddress src;
  final int port;
  const UdpPacket(this.data, this.src, this.port);
}

/// Small abstraction over UDP sockets so protocol engines can be tested without IO.
abstract class UdpSocketLike {
  InternetAddress get localAddress;
  int get localPort;
  void send(Uint8List data, InternetAddress host, int port);
  Stream<UdpPacket> get incoming;
  Future<void> close();
}

class IoUdpSocket implements UdpSocketLike {
  @override
  final InternetAddress localAddress;
  @override
  final int localPort;
  final RawDatagramSocket _socket;
  final _controller = StreamController<UdpPacket>.broadcast();
  StreamSubscription<RawSocketEvent>? _subscription;

  IoUdpSocket._(this._socket, InternetAddress boundAddress, int boundPort)
      : localAddress = boundAddress,
        localPort = boundPort {
    _subscription = _socket.listen((event) {
      if (event == RawSocketEvent.read) {
        while (true) {
          final d = _socket.receive();
          if (d == null) break;
          if (!_controller.isClosed) {
            _controller.add(UdpPacket(d.data, d.address, d.port));
          }
        }
      }
    });
  }

  static Future<IoUdpSocket> bind(InternetAddress address, int port) async {
    final socket = await RawDatagramSocket.bind(
      address,
      port,
      reuseAddress: true,
      reusePort: false,
    );
    final addr = socket.address;
    return IoUdpSocket._(socket, addr, socket.port);
  }

  @override
  void send(Uint8List data, InternetAddress host, int port) {
    try {
      _socket.send(data, host, port);
    } catch (_) {}
  }

  @override
  Stream<UdpPacket> get incoming => _controller.stream;

  @override
  Future<void> close() async {
    await _subscription?.cancel();
    _subscription = null;
    _socket.close();
    await _controller.close();
  }
}
