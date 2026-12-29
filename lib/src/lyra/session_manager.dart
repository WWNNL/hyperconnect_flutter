import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import '../account/account_client.dart';
import '../account/account_manager.dart';
import '../clipboard/clipboard_manager.dart';
import '../clipboard/clipboard_types.dart';
import '../core/address.dart';
import '../core/bytes.dart';
import '../core/crypto.dart';
import '../core/der.dart';
import '../core/device_types.dart';
import '../core/private_store.dart';
import '../devices/device_registry.dart';
import '../discovery/endpoint_cache.dart';
import '../discovery/interfaces.dart' show listUsableIpv4Interfaces;
import '../discovery/mdns_browser.dart';
import '../transfer/share_queue.dart';
import 'networking.dart';
import 'session.dart';
import '../core/app_logger.dart';

class _SessionSlot {
  bool stop = false;
  LyraSession? current;
  Future<void>? task;
}

class SessionManager {
  final String dataDir;
  String receiveDir;
  final AccountManager account;
  final MdnsBrowser browser;
  final ShareQueue shareQueue;
  final ClipboardManager clipboard;
  final DeviceRegistry registry;
  final SessionTimings timings;
  final void Function(String event, Map<String, dynamic> params) emit;
  final void Function(String text)? onPhoneClipboardText;
  final Duration supervisorInterval;

  final Map<HostPort, _SessionSlot> _slots = {};
  final Map<HostPort, DiscoveredEndpoint> _discovered = {};
  final Map<HostPort, String?> _discoveredModels = {};
  final List<String> _manualProbeIps = [];
  List<CachedEndpoint> _cachedEndpoints = [];
  bool _stopped = false;
  bool _ticking = false;
  bool _forceMdnsRefresh = false;
  bool _forceSubnetScan = false;
  Timer? _timer;
  String? _mitalkId;
  String? preferredLanInterface;
  String deviceName;
  final Map<String, ({int bytes, DateTime time, double speed})> _incomingSpeed =
      {};
  final Map<String, ({String fileName, int fileCount, int totalSize})>
  _incomingMeta = {};

  SessionManager({
    required this.dataDir,
    required this.receiveDir,
    required this.account,
    required this.browser,
    required this.shareQueue,
    required this.clipboard,
    required this.registry,
    required this.emit,
    this.onPhoneClipboardText,
    this.timings = const SessionTimings(),
    this.supervisorInterval = const Duration(milliseconds: 250),
    String? initialMitalkId,
  }) : _mitalkId = initialMitalkId,
       deviceName = localDeviceName();

  String? get mitalkId => _mitalkId;

  Future<void> start() async {
    _stopped = false;
    _cachedEndpoints = await loadCachedEndpoints(
      p.join(dataDir, 'last-endpoints.json'),
    );
    _mitalkId ??= await readFileStringIfExists(
      p.join(dataDir, 'mitalk-id.txt'),
    );
    try {
      await refreshNetworkInterfaces();
    } catch (_) {}
    await browser.start();
    await tick();
    _timer ??= Timer.periodic(supervisorInterval, (_) {
      tick().catchError((_) {});
    });
  }

  Future<void> stop() async {
    _stopped = true;
    _timer?.cancel();
    _timer = null;
    for (final slot in _slots.values) {
      slot.stop = true;
      slot.current?.stop();
    }
    final tasks = _slots.values
        .map((s) => s.task)
        .whereType<Future<void>>()
        .toList();
    for (final task in tasks) {
      try {
        await task.timeout(const Duration(seconds: 2));
      } catch (_) {}
    }
    _slots.clear();
    await browser.stop();
  }

  Future<void> refreshNetworkInterfaces() async {
    await listUsableIpv4Interfaces();
  }

  void requestRefreshDiscovery({bool forceSubnetScan = false}) {
    _forceMdnsRefresh = true;
    if (forceSubnetScan) _forceSubnetScan = true;
  }

  void addManualProbeIp(String ip) {
    final parsed = InternetAddress.tryParse(ip.trim());
    if (parsed == null || parsed.type != InternetAddressType.IPv4) return;
    if (!_manualProbeIps.contains(parsed.address)) {
      _manualProbeIps.add(parsed.address);
    }
    _forceMdnsRefresh = true;
  }

  Future<void> removeDevice(String deviceId) async {
    final entry = registry.findByDeviceId(deviceId);
    if (entry == null) return;
    registry.removeByAddress(entry.addr);
    _discovered.remove(entry.addr);
    _discoveredModels.remove(entry.addr);
    final idPrefix = deviceId.length >= 8
        ? deviceId.substring(0, 8).toLowerCase()
        : deviceId.toLowerCase();
    final before = _cachedEndpoints.length;
    _cachedEndpoints.removeWhere(
      (c) => c.deviceIdHex.toLowerCase() == idPrefix,
    );
    if (_cachedEndpoints.length != before) {
      await saveCachedEndpoints(
        p.join(dataDir, 'last-endpoints.json'),
        _cachedEndpoints,
      );
    }
    shareQueue.setConnected(entry.addr, false);
    final slot = _slots[entry.addr];
    if (slot != null) {
      slot.stop = true;
      slot.current?.stop();
    }
    _emitDevices();
  }

  Future<void> setMitalkId(String id) async {
    final trimmed = id.trim();
    if (trimmed.isEmpty || utf8.encode(trimmed).length > 128) {
      throw const FormatException(
        "continuity.setMitalkId requires string field 'mitalkId'",
      );
    }
    _mitalkId = trimmed;
    await privateSaveString(p.join(dataDir, 'mitalk-id.txt'), trimmed);
    // Republish: teardown existing sessions and reconnect with updated services.
    for (final slot in _slots.values) {
      slot.stop = true;
      slot.current?.stop();
    }
    emit('transport.restored', {});
    _forceMdnsRefresh = true;
  }

  Future<void> applyDeviceName(String name) async {
    final trimmed = name.trim();
    if (trimmed.isEmpty || trimmed == deviceName) return;
    deviceName = trimmed;
    requestReconnect();
  }

  void requestReconnect() {
    // Reconnect existing sessions so peers pick up the new handshake identity.
    for (final slot in _slots.values) {
      slot.stop = true;
      slot.current?.stop();
    }
    emit('transport.restored', {});
    _forceMdnsRefresh = true;
  }

  Future<SessionConfig?> _buildConfig() async {
    if (!account.isReady) return null;
    final session = account.session;
    if (session == null) return null;
    final identityRaw = await readFileStringIfExists(
      p.join(dataDir, 'device.json'),
    );
    final lv2Pem = await readFileStringIfExists(
      p.join(dataDir, 'lv2-cert.pem'),
    );
    final certPem = await readFileStringIfExists(
      p.join(dataDir, 'device-cert.pem'),
    );
    if (identityRaw == null || lv2Pem == null || certPem == null) return null;
    final DeviceIdentity identity;
    try {
      identity = DeviceIdentity.fromJson(
        jsonDecode(identityRaw) as Map<String, dynamic>,
      );
    } catch (_) {
      return null;
    }
    final Uint8List privateKeyBytes;
    final Uint8List didBytes;
    final Uint8List certDer;
    try {
      privateKeyBytes = b64StdDecode(identity.privateKey);
      didBytes = b64UrlNoPadDecode(identity.did);
      certDer = pemDecode(certPem, 'CERTIFICATE');
    } catch (_) {
      return null;
    }
    if (didBytes.length != 4) return null;
    final scalar = bytesToBigInt(privateKeyBytes);
    if (scalar <= BigInt.zero || scalar >= p256.n) return null;
    // Advertise the device type embedded in the current certificate so older
    // Mac-type (14) certificates keep working until refreshed; refreshed/new
    // certificates use Windows-PC type 4 (computer icon on phones).
    var certDeviceType = xiaomiDeviceTypePc;
    try {
      final cert = parseX509Der(certDer);
      if (cert.commonNames.length == 1) {
        final parts = cert.commonNames.single.split('.');
        if (parts.length == 4) {
          final parsed = int.tryParse(parts[3]);
          if (parsed != null && parsed > 0) certDeviceType = parsed;
        }
      }
    } catch (_) {}
    return SessionConfig(
      dataDir: dataDir,
      receiveDir: receiveDir,
      session: session,
      mitalkId: _mitalkId,
      deviceName: deviceName,
      deviceType: certDeviceType,
      devicePrivateScalar: scalar,
      deviceCertDer: certDer,
      lv2CertPemBytes: Uint8List.fromList(utf8.encode(lv2Pem)),
      didBytes: didBytes,
      preferredLanInterface: preferredLanInterface,
    );
  }

  void _emitDevices() {
    final devices = registry.deviceListJson();
    emit('device.listChanged', {'devices': devices});
  }

  void _emitPresence(DeviceEntry entry, {required bool online}) {
    emit('device.presence', {
      'state': online ? 'online' : 'offline',
      'device': registry.presenceDevice(entry, online: online),
    });
  }

  Future<void> tick() async {
    if (_ticking || _stopped) return;
    _ticking = true;
    try {
      final unicastPeers = <String>[];
      void addPeerIp(String ip) {
        if (ip.isNotEmpty && !unicastPeers.contains(ip)) unicastPeers.add(ip);
      }

      for (final ip in _manualProbeIps) {
        addPeerIp(ip);
      }
      for (final ep in _cachedEndpoints) {
        addPeerIp(ep.addr.ip);
      }
      browser.setUnicastPeers(unicastPeers);
      final refresh = _forceMdnsRefresh;
      final forceScan = _forceSubnetScan;
      _forceMdnsRefresh = false;
      _forceSubnetScan = false;
      if (refresh) {
        try {
          await browser.sendQuery(scanSubnets: true, forceScan: forceScan);
        } catch (_) {}
      }
      final live = browser.endpoints();

      List<DiscoveredEndpoint> effective;
      if (live.isNotEmpty) {
        final newCache = [
          for (final ep in live)
            CachedEndpoint(
              addr: ep.addr,
              deviceIdHex: ep.deviceIdHex,
              deviceType: ep.deviceType,
              model: ep.model,
            ),
        ];
        if (!_cacheEquals(newCache, _cachedEndpoints)) {
          _cachedEndpoints = newCache;
          try {
            await saveCachedEndpoints(
              p.join(dataDir, 'last-endpoints.json'),
              newCache,
            );
          } catch (_) {}
        }
        effective = live;
      } else {
        effective = fallbackEndpointsFromCache(
          _cachedEndpoints,
          unicastPeers,
          DateTime.now(),
        );
      }
      final currentAddrs = <HostPort>{};
      for (final ep in effective) {
        currentAddrs.add(ep.addr);
        _discovered[ep.addr] = ep;
        _discoveredModels[ep.addr] = ep.model;
      }
      _discovered.removeWhere((addr, _) => !currentAddrs.contains(addr));
      _discoveredModels.removeWhere((addr, _) => !currentAddrs.contains(addr));

      // Stop sessions for vanished endpoints unless a share channel is active.
      for (final entry in _slots.entries.toList()) {
        final addr = entry.key;
        if (!currentAddrs.contains(addr) && !shareQueue.isConnected(addr)) {
          entry.value.stop = true;
          entry.value.current?.stop();
        }
      }

      if (!account.isReady) {
        for (final slot in _slots.values) {
          slot.stop = true;
          slot.current?.stop();
        }
        return;
      }

      for (final ep in effective) {
        if (_slots.containsKey(ep.addr)) continue;
        final addr = ep.addr;
        final slot = _SessionSlot();
        _slots[addr] = slot;
        slot.task = _runSlot(addr, slot);
      }
    } finally {
      _ticking = false;
    }
  }

  bool _cacheEquals(List<CachedEndpoint> a, List<CachedEndpoint> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  Future<void> _runSlot(HostPort addr, _SessionSlot slot) async {
    var backoff = 2;
    while (!slot.stop && !_stopped) {
      final config = await _buildConfig();
      if (config == null) break;
      final session = LyraSession(
        config: config,
        target: addr,
        shareQueue: shareQueue,
        timings: timings,
        onEvent: (event) => _onSessionEvent(addr, event),
      );
      slot.current = session;
      Object? error;
      try {
        await session.run();
      } catch (e) {
        error = e;
      }
      slot.current = null;
      shareQueue.setConnected(addr, false);
      final removed = registry.removeByAddress(addr);
      if (removed != null) {
        _emitDevices();
        _emitPresence(removed, online: false);
      }
      if (slot.stop || _stopped) break;
      if (error != null) {
        logLine('[hyperconnect] session to $addr ended: $error');
        shareQueue.failPending(addr, error.toString());
      }
      final steps = backoff * 4;
      for (var i = 0; i < steps && !slot.stop && !_stopped; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 250));
      }
      backoff = backoff * 2 > 20 ? 20 : backoff * 2;
    }
    if (identical(_slots[addr], slot)) {
      _slots.remove(addr);
    }
  }

  Future<void> _onSessionEvent(HostPort addr, LyraSessionEvent event) async {
    switch (event) {
      case SessionConnected():
        shareQueue.setConnected(addr, true);
      case SessionPeerCapabilities(:final peer):
        final model =
            _discoveredModels[addr] ??
            _discovered[addr]?.model ??
            'Xiaomi Device';
        registry.upsertPeer(addr: addr, peer: peer, modelName: model);
        final entry = registry.entryAt(addr);
        _emitDevices();
        if (entry != null) {
          emit('transport.restored', {});
          _emitPresence(entry, online: true);
          final devObj = registry.presenceDevice(entry, online: true);
          for (final svc in peer.services) {
            if (svc.name == 'assistantA2a' || svc.name == 'assistantFile') {
              final payload = <String, dynamic>{
                'serviceName': svc.name,
                'source': 'service',
                'state': 'online',
                'device': devObj,
              };
              if (svc.data.isNotEmpty) {
                payload['serviceDataBase64'] = b64Std(svc.data);
              }
              emit('service.presence', payload);
            }
          }
        }
      case SessionIncomingStarted(
        :final operationId,
        :final fileName,
        :final fileCount,
        :final totalSize,
      ):
        _incomingMeta[operationId] = (
          fileName: fileName,
          fileCount: fileCount,
          totalSize: totalSize,
        );
        _incomingSpeed[operationId] = (
          bytes: 0,
          time: DateTime.now(),
          speed: 0,
        );
        final deviceId = registry.entryAt(addr)?.id ?? addr.toString();
        _emitTransfer(
          TransferUpdate(
            operationId: operationId,
            deviceId: deviceId,
            direction: 'receive',
            status: 'running',
            progress: 0,
            currentSize: 0,
            totalSize: totalSize,
            fileName: fileName,
            fileCount: fileCount,
            savePath: receiveDir,
            speed: 0,
          ),
        );
      case SessionIncomingProgress(
        :final operationId,
        :final received,
        :final total,
      ):
        final meta = _incomingMeta[operationId];
        final now = DateTime.now();
        final state =
            _incomingSpeed[operationId] ?? (bytes: 0, time: now, speed: 0.0);
        final elapsedMs = now.difference(state.time).inMilliseconds;
        if (received < total && elapsedMs < 100) {
          return;
        }
        var speed = state.speed;
        if (elapsedMs > 0 && received >= state.bytes) {
          final instant = (received - state.bytes) * 1000 / elapsedMs;
          speed = speed == 0 ? instant : speed * 0.5 + instant * 0.5;
        }
        _incomingSpeed[operationId] = (
          bytes: received,
          time: now,
          speed: speed,
        );
        final deviceId = registry.entryAt(addr)?.id ?? addr.toString();
        final pct = total == 0
            ? 100
            : ((received * 100) ~/ total).clamp(0, 100);
        _emitTransfer(
          TransferUpdate(
            operationId: operationId,
            deviceId: deviceId,
            direction: 'receive',
            status: 'running',
            progress: pct,
            currentSize: received,
            totalSize: total,
            fileName: meta?.fileName,
            fileCount: meta?.fileCount ?? 1,
            savePath: receiveDir,
            speed: speed,
          ),
        );
      case SessionIncomingCompleted(:final operationId, :final files):
        final meta = _incomingMeta.remove(operationId);
        final speedState = _incomingSpeed.remove(operationId);
        final deviceId = registry.entryAt(addr)?.id ?? addr.toString();
        final totalSize = (meta?.totalSize ?? 1) < 1
            ? 1
            : (meta?.totalSize ?? 1);
        _emitTransfer(
          TransferUpdate(
            operationId: operationId,
            deviceId: deviceId,
            direction: 'receive',
            status: 'completed',
            progress: 100,
            currentSize: totalSize,
            totalSize: totalSize,
            fileName: meta?.fileName,
            fileCount: files > (meta?.fileCount ?? 0)
                ? files
                : (meta?.fileCount ?? files),
            savePath: receiveDir,
            speed: speedState?.speed,
          ),
        );
      case SessionIncomingFailed(:final operationId, :final error):
        final meta = _incomingMeta.remove(operationId);
        _incomingSpeed.remove(operationId);
        final deviceId = registry.entryAt(addr)?.id ?? addr.toString();
        _emitTransfer(
          TransferUpdate(
            operationId: operationId,
            deviceId: deviceId,
            direction: 'receive',
            status: 'failed',
            progress: 0,
            currentSize: 0,
            totalSize: meta?.totalSize ?? 0,
            fileName: meta?.fileName,
            fileCount: meta?.fileCount ?? 1,
            error: error,
          ),
        );
      case SessionClipboardSent(:final bytes):
        emit('clipboard.stateChanged', {'event': 'sent', 'bytes': bytes});
      case SessionClipboardText(:final text):
        onPhoneClipboardText?.call(text);
      case SessionClipboardReceived(:final bytes):
        emit('clipboard.stateChanged', {'event': 'received', 'bytes': bytes});
    }
  }

  /// Pushes one locally copied clipboard content item to every connected phone session.
  Future<void> broadcastLocalClipboardContent(ClipboardContent content) async {
    for (final slot in List.of(_slots.values)) {
      final session = slot.current;
      if (session == null) continue;
      try {
        await session.handleLocalClipboardContent(content);
      } catch (e) {
        logLine('[hyperconnect] clipboard push failed: $e');
      }
    }
  }

  void _emitTransfer(TransferUpdate update) {
    emit('transfer.progress', update.toJson());
  }

  /// Enqueues an outgoing file transfer. Returns operation id.
  String sendFiles({
    required DeviceEntry device,
    required List<String> filePaths,
  }) {
    final opId =
        'ft-linux-${DateTime.now().millisecondsSinceEpoch}-${_nextSeq++}';
    shareQueue.enqueue(
      operationId: opId,
      deviceId: device.id,
      target: device.addr,
      paths: filePaths,
      sink: _emitTransfer,
    );
    return opId;
  }

  int _nextSeq = 1;

  Map<String, dynamic> statusJson() => {
    'deviceName': deviceName,
    'mitalkId': _mitalkId,
    'endpoints': _discovered.length,
    'sessions': _slots.length,
  };
}
