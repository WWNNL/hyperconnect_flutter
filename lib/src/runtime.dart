import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import 'clipboard/clipboard_backend.dart';
import 'clipboard/clipboard_manager.dart';
import 'clipboard/clipboard_peer.dart';
import 'clipboard/clipboard_types.dart';
import 'devices/device_registry.dart';
import 'discovery/interfaces.dart';
import 'discovery/mdns_browser.dart';
import 'lyra/networking.dart';
import 'lyra/session.dart';
import 'lyra/session_manager.dart';
import 'account/account_manager.dart';
import 'account/qr_login_coordinator.dart';
import 'core/bytes.dart';
import 'core/crypto.dart';
import 'core/http_client.dart';
import 'core/paths.dart';
import 'core/private_store.dart';
import 'rpc/rpc_router.dart';
import 'rpc/rpc_server.dart';
import 'transfer/share_queue.dart';
import 'core/app_logger.dart';

class AppRuntime {
  final String dataDir;
  String receiveDir;
  String socketPath;
  bool fileClipboardEnabled;

  late final AccountManager account;
  late final ClipboardManager clipboard;
  late final ShareQueue shareQueue;
  final DeviceRegistry registry = DeviceRegistry();
  late final MdnsBrowser browser;
  late final SessionManager sessionManager;
  late final QrLoginCoordinator qrLogin;
  late final RpcRouter router;
  RpcServer? rpcServer;
  RandomAccessFile? instanceLock;

  final _events = StreamController<Map<String, dynamic>>.broadcast();
  Map<String, dynamic>? activeTransfer;
  Map<String, dynamic>? lastClipboardState;
  bool _started = false;
  String _deviceName = localDeviceName();
  String? _preferredLanInterface;

  ClipboardPeerService? _peerService;
  String? _peerKeyHex;
  String? _peerInterfaceKey;
  bool _peerStarting = false;
  Timer? _clipTimer;
  bool _clipInitial = true;
  bool _clipPolling = false;
  DateTime _lastClipPoll = DateTime.now();
  String? _lastLocalClipKind;
  int _lastClipCount = 0;
  String? _lastTextHash;
  String? _lastImageHash;
  Set<String>? _lastAppliedFilePaths;

  AppRuntime({
    String? dataDir,
    String? receiveDir,
    String? socketPath,
    HttpTransport? http,
    ClipboardBackend? clipboardBackend,
    ClipboardManager? clipboardManager,
    MdnsBrowser? mdnsBrowser,
    SessionTimings? timings,
    String? initialMitalkId,
    bool clipboardEnabled = true,
    this.fileClipboardEnabled = false,
  }) : dataDir = dataDir ?? defaultDataDir(),
       receiveDir = receiveDir ?? defaultDownloadDir(),
       socketPath = socketPath ?? defaultSocketPath() {
    account = AccountManager(dataDir: this.dataDir, http: http);
    clipboard =
        clipboardManager ??
        ClipboardManager(
          backend: clipboardBackend ?? ProcessClipboardBackend(),
          enabled: clipboardEnabled,
        );
    shareQueue = ShareQueue();
    browser = mdnsBrowser ?? MdnsBrowser();
    sessionManager = SessionManager(
      dataDir: this.dataDir,
      receiveDir: this.receiveDir,
      account: account,
      browser: browser,
      shareQueue: shareQueue,
      clipboard: clipboard,
      registry: registry,
      emit: _emit,
      onPhoneClipboardText: _onPhoneClipboardText,
      timings: timings ?? const SessionTimings(),
      initialMitalkId: initialMitalkId,
    );
    qrLogin = QrLoginCoordinator(client: account.client, account: account);
    router = RpcRouter(this);
    account.statusChanges.listen((status) {
      _emit('account.statusChanged', status);
      _maybeStartPeerService();
    });
  }

  Stream<Map<String, dynamic>> get events => _events.stream;

  bool get isStarted => _started;

  String get deviceName => _deviceName;

  String? get preferredLanInterface => _preferredLanInterface;

  Future<List<Map<String, dynamic>>> lanInterfacesJson() async {
    final ifaces = await listUsableIpv4Interfaces();
    return [
      for (final iface in ifaces)
        {'name': iface.name, 'address': iface.address.address},
    ];
  }

  Future<void> setPreferredLanInterface(String? raw) async {
    final name = (raw ?? '').trim();
    final next = name.isEmpty ? null : name;
    _preferredLanInterface = next;
    await privateSaveString(p.join(dataDir, 'lan-interface.txt'), next ?? '');
    sessionManager.preferredLanInterface = next;
    final old = _peerService;
    _peerService = null;
    _peerKeyHex = null;
    _peerInterfaceKey = null;
    if (old != null) await old.stop();
    await _maybeStartPeerService();
    sessionManager.requestReconnect();
    _emit('settings.lanInterfaceChanged', {'lanInterface': next ?? ''});
  }

  Future<void> setLogLevel(String raw) async {
    final level = AppLogger.parseLevel(raw);
    if (level == null) {
      throw const FormatException('Invalid log level');
    }
    AppLogger.instance.setLevel(level);
    await privateSaveString(
      p.join(dataDir, 'log-level.txt'),
      level.name.toUpperCase(),
    );
  }

  List<Map<String, dynamic>> get lanPeerList =>
      _peerService?.peerListJson() ?? const [];

  Future<void> setDeviceType(int type) async {
    await account.setDeviceType(type);
    sessionManager.requestReconnect();
    _emit('settings.deviceTypeChanged', {'deviceType': account.deviceType});
  }

  Future<void> setDeviceName(String raw) async {
    final name = normalizeDeviceName(raw);
    if (name == _deviceName) return;
    _deviceName = name;
    await privateSaveString(p.join(dataDir, 'device-name.txt'), name);
    _peerService?.updateDeviceName(name);
    await sessionManager.applyDeviceName(name);
    _emit('settings.deviceNameChanged', {'deviceName': name});
  }

  Future<void> setFileClipboardEnabled(bool enabled) async {
    fileClipboardEnabled = enabled;
    await privateSaveString(
      p.join(dataDir, 'file-clipboard-enabled.txt'),
      enabled ? '1' : '0',
    );
    _emit('clipboard.stateChanged', {
      'event': 'fileClipboardChanged',
      'enabled': enabled,
      'fileClipboardEnabled': enabled,
    });
  }

  void _emit(String event, Map<String, dynamic> params) {
    if (event == 'transfer.progress') {
      final status = params['status'];
      final terminal =
          status == 'completed' ||
          status == 'failed' ||
          status == 'cancelled' ||
          status == 'rejected';
      if (terminal) {
        activeTransfer = null;
      } else {
        activeTransfer = Map<String, dynamic>.from(params);
      }
    } else if (event == 'clipboard.stateChanged') {
      lastClipboardState = params;
    }
    rpcServer?.emit(event, params);
    if (!_events.isClosed) {
      _events.add({'event': event, 'params': params});
    }
  }

  Future<void> start({bool enableRpc = true}) async {
    if (_started) return;
    await Directory(dataDir).create(recursive: true);
    await Directory(receiveDir).create(recursive: true);
    final savedName = await readFileStringIfExists(
      p.join(dataDir, 'device-name.txt'),
    );
    if (savedName != null) {
      try {
        _deviceName = normalizeDeviceName(savedName);
      } catch (_) {}
    }
    final savedFileClipboard = await readFileStringIfExists(
      p.join(dataDir, 'file-clipboard-enabled.txt'),
    );
    if (savedFileClipboard != null) {
      fileClipboardEnabled = savedFileClipboard.trim() == '1';
    }
    final savedLanInterface = await readFileStringIfExists(
      p.join(dataDir, 'lan-interface.txt'),
    );
    if (savedLanInterface != null) {
      final trimmed = savedLanInterface.trim();
      _preferredLanInterface = trimmed.isEmpty ? null : trimmed;
    } else {
      final envIface = Platform.environment['HYPERCONNECT_LAN_IFACE']?.trim();
      if (envIface != null && envIface.isNotEmpty) {
        _preferredLanInterface = envIface;
      }
    }
    sessionManager.preferredLanInterface = _preferredLanInterface;
    final savedLogLevel = await readFileStringIfExists(
      p.join(dataDir, 'log-level.txt'),
    );
    if (savedLogLevel != null) {
      final level = AppLogger.parseLevel(savedLogLevel);
      if (level != null) AppLogger.instance.setLevel(level);
    }
    sessionManager.deviceName = _deviceName;
    await account.restoreCachedSession();
    if (account.needsCertificateReissue) {
      unawaited(account.reissueCertificatesIfNeeded());
    }
    await _maybeStartPeerService();
    if (enableRpc) {
      rpcServer = RpcServer(
        socketPath: socketPath,
        handler: (method, params) => router.handle(method, params),
      );
      await rpcServer!.start();
      socketPath = rpcServer!.socketPath;
    }
    await sessionManager.start();
    _lastClipCount = clipboard.changeSeq;
    _clipInitial = true;
    _clipTimer?.cancel();
    _clipTimer = Timer.periodic(
      const Duration(milliseconds: 350),
      (_) => _pollClipboard(),
    );
    _started = true;
  }

  Future<void> _maybeStartPeerService() async {
    if (_peerStarting) return;
    _peerStarting = true;
    try {
      final pem = await readFileStringIfExists(p.join(dataDir, 'lv2-cert.pem'));
      if (pem == null || pem.isEmpty) return;
      final key = sha256Bytes(utf8.encode(pem));
      final keyHex = hexLower(key);
      final lan = await selectLanInterface(
        preferredName: _preferredLanInterface,
      );
      final interfaceKey = lan == null
          ? ''
          : '${lan.name}|${lan.address.address}';
      if (_peerService != null &&
          _peerKeyHex == keyHex &&
          _peerInterfaceKey == interfaceKey) {
        _peerService!.updateDeviceName(_deviceName);
        return;
      }
      final old = _peerService;
      _peerService = null;
      _peerKeyHex = null;
      _peerInterfaceKey = null;
      if (old != null) await old.stop();
      final service = ClipboardPeerService(
        key: key,
        deviceName: _deviceName,
        onRemoteText: _onPeerText,
        onRemoteImage: _onPeerImage,
        clipboardFilesDir: p.join(dataDir, 'clipboard-files'),
        fileSyncEnabled: () => fileClipboardEnabled,
        onRemoteFiles: _onPeerFiles,
        onPeersChanged: _onLanPeersChanged,
        bindAddress: lan?.address,
        bindInterface: lan?.networkInterface,
        statusProvider: () => {
          'seq': clipboard.changeSeq,
          'enabled': clipboard.enabled,
          'fileClipboard': fileClipboardEnabled,
          'backend': clipboard.backend.name,
          'platform': Platform.isMacOS
              ? 'macos'
              : Platform.isWindows
              ? 'windows'
              : 'linux',
          'interface': lan?.name ?? '',
          'pollMs': _lastClipPoll.millisecondsSinceEpoch,
          'polling': _clipPolling,
          'lastKind': _lastLocalClipKind,
        },
      );
      await service.start();
      _peerService = service;
      _peerKeyHex = keyHex;
      _peerInterfaceKey = interfaceKey;
      logLine(
        '[hyperconnect] LAN clipboard peer service started '
        '(id=${service.id}, interface=${lan?.name ?? 'any'}${lan != null ? ' ${lan.address.address}' : ''})',
      );
    } catch (e) {
      logLine('[hyperconnect] LAN clipboard peer service failed: $e');
    } finally {
      _peerStarting = false;
    }
  }

  Future<void> _pollClipboard() async {
    if (_clipPolling || !_started) return;
    _clipPolling = true;
    if (_peerService == null) {
      unawaited(_maybeStartPeerService());
    }
    try {
      final update = await clipboard
          .readUpdate(lastCount: _lastClipCount, initial: _clipInitial)
          .timeout(const Duration(seconds: 6));
      _clipInitial = false;
      if (update == null) return;
      _lastClipCount = update.seq;
      switch (update.content) {
        case ClipboardText(:final text):
          final hash = hexLower(sha256Bytes(utf8.encode(text)));
          if (hash == _lastTextHash) return;
          _lastTextHash = hash;
          _lastLocalClipKind = 'text';
          _lastAppliedFilePaths = null;
          await sessionManager.broadcastLocalClipboardContent(update.content);
          _peerService?.broadcastText(text);
          logLine(
            '[hyperconnect] local clipboard changed: text (${utf8.encode(text).length} bytes)',
          );
        case ClipboardImage(:final name, :final bytes):
          _lastLocalClipKind = 'image';
          _lastAppliedFilePaths = null;
          // Images are not synced to phones; only mirror them to other PCs.
          await _broadcastLocalImageToPeers(name, 'image/png', bytes);
          logLine(
            '[hyperconnect] local clipboard changed: image (${bytes.length} bytes)',
          );
        case ClipboardFiles(:final paths):
          _lastLocalClipKind = 'files';
          final applied = _lastAppliedFilePaths;
          if (applied != null &&
              applied.length == paths.length &&
              paths.every(applied.contains)) {
            _lastAppliedFilePaths = null;
            logLine('[hyperconnect] clipboard files updated from LAN peer');
            break;
          }
          // Copied files are not synced to phones. When PC↔PC file clipboard
          // sync is enabled, send them as files so the peer can paste them in
          // its file manager; otherwise keep mirroring image files as images.
          final digest = fileClipboardEnabled
              ? await _peerService?.broadcastFiles(paths)
              : null;
          if (digest == null) {
            await _broadcastLocalImageFileToPeers(paths);
          }
          logLine(
            '[hyperconnect] local clipboard changed: files (${paths.length}${digest != null ? ', synced to PCs' : ''})',
          );
        case ClipboardUnsupported():
          _lastLocalClipKind = 'unsupported';
          break;
      }
    } catch (e) {
      logLine('[hyperconnect] clipboard poll failed: $e');
    } finally {
      _lastClipPoll = DateTime.now();
      _clipPolling = false;
    }
  }

  static String? _imageMimeForPath(String path) {
    final lower = path.toLowerCase();
    if (lower.endsWith('.png')) return 'image/png';
    if (lower.endsWith('.jpg') || lower.endsWith('.jpeg')) return 'image/jpeg';
    if (lower.endsWith('.gif')) return 'image/gif';
    if (lower.endsWith('.svg')) return 'image/svg+xml';
    if (lower.endsWith('.webp')) return 'image/webp';
    if (lower.endsWith('.bmp')) return 'image/bmp';
    return null;
  }

  Future<void> _broadcastLocalImageToPeers(
    String fileName,
    String mime,
    Uint8List bytes,
  ) async {
    final hash = hexLower(sha256Bytes(bytes));
    if (hash == _lastImageHash) return;
    _lastImageHash = hash;
    _peerService?.broadcastImage(fileName, mime, bytes);
  }

  Future<void> _broadcastLocalImageFileToPeers(List<String> paths) async {
    for (final path in paths) {
      final mime = _imageMimeForPath(path);
      if (mime == null) continue;
      try {
        final file = File(path);
        if (!await file.exists()) continue;
        final stat = await file.stat();
        if (stat.size <= 0 || stat.size > clipboardPeerMaxImageBytes) continue;
        final bytes = await file.readAsBytes();
        final fileName = path
            .split(Platform.pathSeparator)
            .last
            .split('/')
            .last;
        await _broadcastLocalImageToPeers(fileName, mime, bytes);
        return;
      } catch (_) {}
    }
  }

  void _onPeerImage(String fileName, String mime, Uint8List bytes) {
    unawaited(_applyRemoteClipboardImage(fileName, mime, bytes));
  }

  Future<void> _onPeerFiles(List<String> paths, String digest) {
    return _applyRemoteClipboardFiles(paths, digest);
  }

  void _onLanPeersChanged(List<Map<String, dynamic>> peers) {
    _emit('clipboard.stateChanged', {
      'event': 'lanPeersChanged',
      'lanPeers': peers.length,
      'lanPeerList': peers,
    });
  }

  Future<void> _applyRemoteClipboardFiles(
    List<String> paths,
    String digest,
  ) async {
    if (!fileClipboardEnabled || paths.isEmpty) {
      throw StateError('File clipboard sync disabled');
    }
    final seq = await clipboard.writeRemoteFiles(paths);
    _lastClipCount = seq;
    _lastLocalClipKind = 'files';
    _lastAppliedFilePaths = paths.toSet();
    logLine(
      '[hyperconnect] received clipboard files from LAN peer (${paths.length} file(s), digest ${digest.length > 12 ? digest.substring(0, 12) : digest})',
    );
  }

  Future<void> _applyRemoteClipboardImage(
    String fileName,
    String mime,
    Uint8List bytes,
  ) async {
    if (bytes.isEmpty) return;
    final hash = hexLower(sha256Bytes(bytes));
    if (hash == _lastImageHash) return;
    try {
      final seq = await clipboard.writeRemoteImage(fileName, mime, bytes);
      _lastClipCount = seq;
      _lastImageHash = hash;
      logLine(
        '[hyperconnect] received clipboard image from LAN peer: $fileName ($mime, ${bytes.length} bytes)',
      );
    } catch (e) {
      logLine('[hyperconnect] apply remote clipboard image failed: $e');
    }
  }

  void _onPhoneClipboardText(String text) {
    unawaited(_applyRemoteClipboardText(text, broadcastToPeers: true));
  }

  void _onPeerText(String text) {
    unawaited(_applyRemoteClipboardText(text, broadcastToPeers: false));
  }

  Future<void> _applyRemoteClipboardText(
    String text, {
    required bool broadcastToPeers,
  }) async {
    if (text.isEmpty) return;
    final hash = hexLower(sha256Bytes(utf8.encode(text)));
    if (hash == _lastTextHash) return;
    try {
      final seq = await clipboard.writeText(text);
      _lastClipCount = seq;
      _lastTextHash = hash;
      if (broadcastToPeers) {
        _peerService?.broadcastText(text);
      } else {
        logLine(
          '[hyperconnect] received clipboard text from LAN peer (${utf8.encode(text).length} bytes)',
        );
      }
    } catch (e) {
      logLine('[hyperconnect] apply remote clipboard failed: $e');
    }
  }

  Future<void> reloadMitalkId() async {
    // initialMitalkId is loaded by SessionManager.start from disk.
  }

  Future<void> stop() async {
    _started = false;
    _clipTimer?.cancel();
    _clipTimer = null;
    await _peerService?.stop();
    _peerService = null;
    _peerKeyHex = null;
    await sessionManager.stop();
    await rpcServer?.stop();
    rpcServer = null;
    qrLogin.dispose();
    await account.dispose();
    if (!_events.isClosed) await _events.close();
  }

  Future<Map<String, dynamic>> statusSnapshot() async {
    return {
      'platform': Platform.isMacOS
          ? 'macos'
          : Platform.isWindows
          ? 'windows'
          : 'linux',
      'hostVersion': '0.1.3.11-flutter',
      'protocolVersion': '1.0.0',
      'deviceName': _deviceName,
      'deviceType': account.deviceType,
      'singleInstance': instanceLock != null,
      'dataDir': dataDir,
      'receiveDirectory': receiveDir,
      'fileClipboardEnabled': fileClipboardEnabled,
      'socketPath': socketPath,
      'account': account.statusJson(),
      'clipboard': {
        'enabled': clipboard.enabled,
        'backend': clipboard.backend.name,
        'changeSeq': clipboard.changeSeq,
        'lanPeers': _peerService?.knownPeerCount ?? 0,
        'lanPeerList': lanPeerList,
      },
      'supervisor': sessionManager.statusJson(),
      'devicesCount': registry.sortedDevices().length,
    };
  }
}
