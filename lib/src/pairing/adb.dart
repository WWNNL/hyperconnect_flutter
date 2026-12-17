import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../core/address.dart';

class AdbDeviceStatus {
  final String kind; // ready, unauthorized, none
  final String? serial; // USB serial, TCP IP:port, or mDNS alias
  final bool isTcp;
  const AdbDeviceStatus(this.kind, {this.serial, this.isTcp = false});

  static const none = AdbDeviceStatus('none');
  bool get isReady => kind == 'ready';
  bool get isUnauthorized => kind == 'unauthorized';
}

class AdbDevicesSummary {
  final AdbDeviceStatus status;
  final List<String> readySerialAliases;
  final List<String> tcpReadySerials;
  final List<String> unauthorizedSerials;

  const AdbDevicesSummary({
    required this.status,
    required this.readySerialAliases,
    required this.tcpReadySerials,
    required this.unauthorizedSerials,
  });
}

AdbDevicesSummary parseAdbDevices(String output) {
  final aliases = <String>[];
  final tcp = <String>[];
  final unauthorized = <String>[];
  String? usbReady;
  for (final rawLine in const LineSplitter().convert(output)) {
    final line = rawLine.trim();
    if (line.isEmpty || line.startsWith('*') || line.startsWith('List of devices')) {
      continue;
    }
    final parts = line.split(RegExp(r'\s+'));
    if (parts.length < 2) continue;
    final serial = parts[0];
    final state = parts[1];
    if (state == 'device') {
      if (serial.contains('._adb-tls-connect._tcp')) {
        aliases.add(serial);
      } else if (HostPort.tryParseIpv4WithPort(serial) != null) {
        tcp.add(serial);
      } else if (usbReady == null) {
        usbReady = serial;
      }
    } else if (state == 'unauthorized') {
      unauthorized.add(serial);
    }
  }
  AdbDeviceStatus status;
  if (usbReady != null) {
    status = AdbDeviceStatus('ready', serial: usbReady);
  } else if (tcp.isNotEmpty) {
    status = AdbDeviceStatus('ready', serial: tcp.last, isTcp: true);
  } else if (aliases.isNotEmpty) {
    status = AdbDeviceStatus('ready', serial: aliases.first);
  } else if (unauthorized.isNotEmpty) {
    status = AdbDeviceStatus('unauthorized', serial: unauthorized.first);
  } else {
    status = AdbDeviceStatus.none;
  }
  return AdbDevicesSummary(
    status: status,
    readySerialAliases: aliases,
    tcpReadySerials: tcp,
    unauthorizedSerials: unauthorized,
  );
}

/// Parses `adb devices` into (peer IPs, any non-TCP ready, ready IPs) similar to the reference.
({List<String> peerIps, bool anyReady, List<String> readyIps}) parseAdbReadyInfo(String output) {
  final peerIps = <String>[];
  final readyIps = <String>[];
  var anyReady = false;
  for (final rawLine in const LineSplitter().convert(output)) {
    final line = rawLine.trim();
    if (line.isEmpty || line.startsWith('*') || line.startsWith('List of devices')) {
      continue;
    }
    final parts = line.split(RegExp(r'\s+'));
    if (parts.length < 2) continue;
    final serial = parts[0];
    final state = parts[1];
    if (state == 'device') {
      final hp = HostPort.tryParseIpv4WithPort(serial);
      if (hp != null) {
        if (!peerIps.contains(hp.ip)) peerIps.add(hp.ip);
        if (!hp.address.isLoopback && !readyIps.contains(hp.ip)) readyIps.add(hp.ip);
      } else {
        anyReady = true;
      }
    }
  }
  return (peerIps: peerIps, anyReady: anyReady, readyIps: readyIps);
}

List<String> parseAdbPeerIps(String devicesOutput, String mdnsOutput) {
  final ips = <String>[];
  final info = parseAdbReadyInfo(devicesOutput);
  for (final ip in info.peerIps) {
    if (!ips.contains(ip)) ips.add(ip);
  }
  for (final hp in parseAdbMdnsServices(mdnsOutput)) {
    if (!ips.contains(hp.ip)) ips.add(hp.ip);
  }
  return ips;
}

List<HostPort> parseAdbMdnsServices(String output) {
  final out = <HostPort>[];
  for (final rawLine in const LineSplitter().convert(output)) {
    final line = rawLine.trim();
    if (line.isEmpty) continue;
    final parts = line.split(RegExp(r'\s+'));
    if (parts.length < 3) continue;
    final hasConnect = parts.any((p) => p.contains('_adb-tls-connect._tcp'));
    final hasPairing = parts.any((p) => p.contains('_adb-tls-pairing._tcp'));
    if (!hasConnect && !hasPairing) continue;
    final hp = HostPort.tryParse(parts.last);
    if (hp == null) continue;
    if (!out.contains(hp)) out.add(hp);
  }
  return out;
}

({String? service, HostPort? endpoint})? parseAdbTargetAndIp(String raw) {
  final text = raw.trim();
  if (text.isEmpty) return null;
  final hp = HostPort.tryParse(text);
  if (hp != null) return (service: null, endpoint: hp);
  final ip = InternetAddress.tryParse(text);
  if (ip != null) return (service: null, endpoint: HostPort(ip, 0));
  return null;
}

/// Resolves the adb binary using the same preference order as the reference.
String? resolveAdbPath() {
  final env = Platform.environment['ADB'];
  if (env != null && env.isNotEmpty && File(env).existsSync()) return env;
  if (Platform.isWindows) {
    final local = Platform.environment['LOCALAPPDATA'];
    final user = Platform.environment['USERPROFILE'];
    final candidates = <String>[
      if (local != null) '$local\\Android\\Sdk\\platform-tools\\adb.exe',
      if (user != null) '$user\\AppData\\Local\\Android\\Sdk\\platform-tools\\adb.exe',
    ];
    for (final c in candidates) {
      if (File(c).existsSync()) return c;
    }
    final pathEnv = Platform.environment['PATH'] ?? '';
    for (final dir in pathEnv.split(';')) {
      if (dir.isEmpty) continue;
      final candidate = '$dir\\adb.exe';
      if (File(candidate).existsSync()) return candidate;
    }
    return null;
  }
  final macCandidates = <String>[
    if (Platform.isMacOS)
      p.join(Platform.environment['HOME'] ?? '', 'Library', 'Android', 'sdk', 'platform-tools', 'adb'),
  ];
  for (final path in [...macCandidates, '/usr/bin/adb', '/usr/local/bin/adb']) {
    if (File(path).existsSync()) return path;
  }
  final pathEnv = Platform.environment['PATH'] ?? '';
  for (final dir in pathEnv.split(':')) {
    if (dir.isEmpty) continue;
    final candidate = '$dir/adb';
    if (File(candidate).existsSync()) return candidate;
  }
  return null;
}

class AdbRunResult {
  final int exitCode;
  final String stdout;
  final String stderr;
  const AdbRunResult(this.exitCode, this.stdout, this.stderr);

  String combined() {
    final out = stdout.trim();
    final err = stderr.trim();
    if (out.isEmpty) return err;
    if (err.isEmpty) return out;
    return '$out\n$err';
  }
}

abstract class AdbRunner {
  String? get adbPath;
  Future<AdbRunResult> run(List<String> args, {Duration? timeout});
}

class ProcessAdbRunner implements AdbRunner {
  @override
  final String? adbPath;

  ProcessAdbRunner([this.adbPath]);

  @override
  Future<AdbRunResult> run(List<String> args, {Duration? timeout}) async {
    final path = adbPath;
    if (path == null) {
      throw const AdbException('adb not found');
    }
    try {
      final result = await Process.run(path, args).timeout(
        timeout ?? const Duration(seconds: 20),
        onTimeout: () {
          throw const AdbException('adb command timed out');
        },
      );
      return AdbRunResult(
        result.exitCode,
        result.stdout.toString(),
        result.stderr.toString(),
      );
    } on TimeoutException {
      throw const AdbException('adb command timed out');
    } on ProcessException catch (e) {
      throw AdbException('failed to run adb: ${e.message}');
    }
  }
}

class AdbException implements Exception {
  final String message;
  const AdbException(this.message);
  @override
  String toString() => message;
}

class AdbSnapshot {
  final String devicesOutput;
  final String mdnsOutput;
  final ({List<String> peerIps, bool anyReady, List<String> readyIps}) readyInfo;
  final AdbDevicesSummary devices;
  final List<HostPort> mdnsConnect;
  final List<HostPort> mdnsPairing;

  const AdbSnapshot({
    required this.devicesOutput,
    required this.mdnsOutput,
    required this.readyInfo,
    required this.devices,
    required this.mdnsConnect,
    required this.mdnsPairing,
  });

  List<String> get peerIps => [
        ...readyInfo.peerIps,
        for (final hp in [...mdnsConnect, ...mdnsPairing])
          if (!readyInfo.peerIps.contains(hp.ip)) hp.ip,
      ];
}

class AdbProbeResult {
  final bool ok;
  final bool adbReady;
  final String? message;
  const AdbProbeResult({required this.ok, required this.adbReady, this.message});
}

class PairingHints {
  final List<String> candidateIps;
  final List<String> pairingAddrs;
  final bool adbReady;
  const PairingHints({
    required this.candidateIps,
    required this.pairingAddrs,
    required this.adbReady,
  });

  Map<String, dynamic> toJson() => {
        'candidateIps': candidateIps,
        'pairingAddrs': pairingAddrs,
        'adbReady': adbReady,
      };
}

class AdbService {
  final AdbRunner runner;
  final Duration pollInterval;
  final Duration pairWaitTimeout;
  final Duration probeWait;

  AdbService({
    AdbRunner? runner,
    this.pollInterval = const Duration(milliseconds: 250),
    this.pairWaitTimeout = const Duration(seconds: 5),
    this.probeWait = const Duration(milliseconds: 1200),
  }) : runner = runner ?? ProcessAdbRunner(resolveAdbPath());

  Future<void> warmServer() async {
    if (runner.adbPath == null) return;
    try {
      await runner.run(const ['start-server'], timeout: const Duration(seconds: 10));
    } catch (_) {}
  }

  Future<AdbSnapshot> snapshot() async {
    if (runner.adbPath == null) {
      return const AdbSnapshot(
        devicesOutput: '',
        mdnsOutput: '',
        readyInfo: (peerIps: [], anyReady: false, readyIps: []),
        devices: AdbDevicesSummary(
          status: AdbDeviceStatus.none,
          readySerialAliases: [],
          tcpReadySerials: [],
          unauthorizedSerials: [],
        ),
        mdnsConnect: [],
        mdnsPairing: [],
      );
    }
    String devicesOut = '';
    String mdnsOut = '';
    try {
      final r = await runner.run(const ['devices']);
      devicesOut = r.stdout;
    } catch (_) {}
    try {
      final r = await runner.run(const ['mdns', 'services']);
      mdnsOut = r.stdout;
    } catch (_) {}
    final connect = <HostPort>[];
    final pairing = <HostPort>[];
    // We need to distinguish connect/pairing; parse again per line.
    for (final rawLine in const LineSplitter().convert(mdnsOut)) {
      final parts = rawLine.trim().split(RegExp(r'\s+'));
      if (parts.length < 3) continue;
      final hp = HostPort.tryParse(parts.last);
      if (hp == null) continue;
      if (parts.any((p) => p.contains('_adb-tls-connect._tcp')) && !connect.contains(hp)) {
        connect.add(hp);
      } else if (parts.any((p) => p.contains('_adb-tls-pairing._tcp')) &&
          !pairing.contains(hp)) {
        pairing.add(hp);
      }
    }
    return AdbSnapshot(
      devicesOutput: devicesOut,
      mdnsOutput: mdnsOut,
      readyInfo: parseAdbReadyInfo(devicesOut),
      devices: parseAdbDevices(devicesOut),
      mdnsConnect: connect,
      mdnsPairing: pairing,
    );
  }

  Future<AdbDeviceStatus> _queryStatus() async {
    if (runner.adbPath == null) return AdbDeviceStatus.none;
    try {
      final r = await runner.run(const ['devices']);
      return parseAdbDevices(r.stdout).status;
    } catch (_) {
      return AdbDeviceStatus.none;
    }
  }

  static List<HostPort> _prioritize(List<HostPort> endpoints, String? peerIp) {
    if (peerIp == null) return endpoints;
    final matching = endpoints.where((e) => e.ip == peerIp).toList();
    final rest = endpoints.where((e) => e.ip != peerIp).toList();
    return [...matching, ...rest];
  }

  Future<({AdbDeviceStatus status, List<HostPort> pairingEndpoints})> detectOrConnect({
    String? peerIp,
    List<HostPort> extraMdnsConnect = const [],
    List<HostPort> extraMdnsPairing = const [],
  }) async {
    var status = await _queryStatus();
    if (status.isReady || status.isUnauthorized) {
      return (status: status, pairingEndpoints: extraMdnsPairing);
    }
    final snap = await snapshot();
    final mergedConnect = <HostPort>[...extraMdnsConnect, ...snap.mdnsConnect];
    final mergedPairing = <HostPort>[...extraMdnsPairing, ...snap.mdnsPairing];
    final connectOrder = _prioritize(mergedConnect, peerIp);
    for (final hp in connectOrder) {
      if (runner.adbPath == null) break;
      try {
        await runner.run(['connect', hp.toString()]);
      } catch (_) {}
      status = await _queryStatus();
      if (status.isReady || status.isUnauthorized) break;
    }
    if (!status.isReady && !status.isUnauthorized && peerIp != null) {
      final legacy = '$peerIp:5555';
      try {
        await runner.run(['connect', legacy]);
      } catch (_) {}
      status = await _queryStatus();
    }
    return (status: status, pairingEndpoints: mergedPairing);
  }

  Future<AdbProbeResult> executeAddDeviceProbe({
    required String target,
    required String pairCode,
    List<HostPort> inMemoryConnect = const [],
    List<HostPort> inMemoryPairing = const [],
  }) async {
    final trimmed = target.trim();
    String? targetIp;
    HostPort? targetSocket;
    if (trimmed.isNotEmpty) {
      final socket = HostPort.tryParse(trimmed);
      if (socket != null) {
        targetSocket = socket;
        targetIp = socket.ip;
      } else {
        final ip = InternetAddress.tryParse(trimmed);
        if (ip == null) {
          return AdbProbeResult(
            ok: false,
            adbReady: false,
            message: '无法识别输入的 IP 或端口：「$trimmed」',
          );
        }
        targetIp = ip.address;
      }
    }

    if (pairCode.isNotEmpty) {
      if (runner.adbPath == null) {
        return const AdbProbeResult(ok: false, adbReady: false, message: '未找到 adb 工具，请安装 android-tools / adb');
      }
      final snap = await snapshot();
      final pairingEndpoints = _prioritize(
        <HostPort>[...inMemoryPairing, ...snap.mdnsPairing],
        targetIp,
      );
      HostPort? pairSocket = targetSocket;
      if (pairSocket == null) {
        if (targetIp != null) {
          for (final ep in pairingEndpoints) {
            if (ep.ip == targetIp) {
              pairSocket = ep;
              break;
            }
          }
        }
        pairSocket ??= pairingEndpoints.isNotEmpty ? pairingEndpoints.first : null;
      }
      if (pairSocket == null) {
        return const AdbProbeResult(
          ok: false,
          adbReady: false,
          message: '请输入手机显示的 IP:配对端口 与 6 位配对码',
        );
      }
      final pairResult = await runner.run(['pair', pairSocket.toString(), pairCode]);
      if (pairResult.exitCode != 0) {
        return AdbProbeResult(
          ok: false,
          adbReady: false,
          message: pairResult.combined(),
        );
      }
      final ip = pairSocket.ip;
      final deadline = DateTime.now().add(pairWaitTimeout);
      while (DateTime.now().isBefore(deadline)) {
        final detect = await detectOrConnect(
          peerIp: ip,
          extraMdnsConnect: <HostPort>[...inMemoryConnect, ...snap.mdnsConnect],
          extraMdnsPairing: <HostPort>[...inMemoryPairing, ...snap.mdnsPairing],
        );
        if (detect.status.isReady) {
          return const AdbProbeResult(
            ok: true,
            adbReady: true,
            message: '无线调试配对成功并已连接',
          );
        }
        await Future<void>.delayed(pollInterval);
      }
      return const AdbProbeResult(
        ok: true,
        adbReady: false,
        message: '配对成功，正在连接无线调试端口与扫描设备…',
      );
    }

    // No pairing code: connect explicitly or trigger a probe.
    if (targetSocket != null && runner.adbPath != null) {
      try {
        await runner.run(['connect', targetSocket.toString()]);
      } catch (_) {}
      final status = await _queryStatus();
      if (status.isReady) {
        return const AdbProbeResult(ok: true, adbReady: true, message: '无线调试已连接');
      }
    }
    final detect = await detectOrConnect(
      peerIp: targetIp,
      extraMdnsConnect: inMemoryConnect,
      extraMdnsPairing: inMemoryPairing,
    );
    final message = targetIp != null ? '已触发局域网单播定向探测' : '已触发局域网重新扫描';
    return AdbProbeResult(
      ok: true,
      adbReady: detect.status.isReady,
      message: message,
    );
  }

  Future<PairingHints> getHints({List<String> extraCandidateIps = const []}) async {
    final snap = await snapshot();
    final candidateIps = <String>[];
    void addIp(String ip) {
      if (ip.isNotEmpty && !candidateIps.contains(ip)) candidateIps.add(ip);
    }

    for (final ip in extraCandidateIps) {
      addIp(ip);
    }
    for (final ip in snap.peerIps) {
      addIp(ip);
    }
    for (final hp in [...snap.mdnsPairing, ...snap.mdnsConnect]) {
      addIp(hp.ip);
    }
    return PairingHints(
      candidateIps: candidateIps,
      pairingAddrs: snap.mdnsPairing.map((e) => e.toString()).toList(),
      adbReady: snap.devices.status.isReady,
    );
  }
}
