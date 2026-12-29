import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui show PlatformDispatcher;

import 'package:flutter/foundation.dart' as foundation show FlutterError;
import 'package:flutter/services.dart'
    show Clipboard, ClipboardData, MethodCall, MethodChannel;
import 'package:desktop_drop/desktop_drop.dart';
import 'package:file_selector/file_selector.dart';
import 'package:material_ui/material_ui.dart';

import 'desktop_shell.dart';
import 'src/clipboard/clipboard_backend.dart';
import 'src/clipboard/gtk_clipboard_backend.dart';
import 'src/clipboard/macos_clipboard_backend.dart';
import 'src/clipboard/windows_clipboard_backend.dart';
import 'src/core/autostart.dart';
import 'src/core/macos_dock.dart';
import 'src/core/update_checker.dart';
import 'src/runtime.dart';
import 'src/rpc/rpc_client.dart';
import 'src/core/app_logger.dart';

bool _hasCommand(String name) {
  final path = Platform.environment['PATH'] ?? '/usr/bin:/bin';
  for (final dir in path.split(Platform.isWindows ? ';' : ':')) {
    if (dir.isEmpty) continue;
    if (File('$dir/$name').existsSync()) return true;
  }
  return false;
}

ClipboardBackend _linuxClipboardBackend() {
  final wayland = (Platform.environment['WAYLAND_DISPLAY'] ?? '').isNotEmpty;
  if (wayland && _hasCommand('wl-paste') && _hasCommand('wl-copy')) {
    return ProcessClipboardBackend();
  }
  return GtkClipboardBackend();
}

Future<void> main(List<String> args) async {
  WidgetsFlutterBinding.ensureInitialized();
  await AppLogger.instance.init();
  foundation.FlutterError.onError = (details) {
    AppLogger.instance.crash('FlutterError', details.exception, details.stack);
    foundation.FlutterError.presentError(details);
  };
  ui.PlatformDispatcher.instance.onError = (error, stack) {
    AppLogger.instance.crash('Uncaught', error, stack);
    return true;
  };
  try {
    await _bootstrapApp(args);
  } catch (e, stack) {
    AppLogger.instance.crash('main', e, stack);
    rethrow;
  }
}

Future<void> _bootstrapApp(List<String> args) async {
  var startHidden =
      args.contains('--hidden') ||
      Platform.environment['HYPERCONNECT_START_HIDDEN'] == '1';
  final runtime = AppRuntime(
    clipboardBackend: Platform.isMacOS
        ? MacClipboardBackend()
        : Platform.isWindows
        ? WindowsClipboardBackend()
        : _linuxClipboardBackend(),
  );
  logLine('[hyperconnect] data dir: ${runtime.dataDir}');
  // Keep a single instance per data directory: two instances share the same
  // LAN clipboard ports (SO_REUSEPORT) and split incoming packets, which can
  // break sending clipboard contents to other PCs.
  await Directory(runtime.dataDir).create(recursive: true);
  final sep = Platform.pathSeparator;
  final requestFile = File('${runtime.dataDir}${sep}show-window.request');
  final lockFile = File('${runtime.dataDir}${sep}.instance.lock');
  RandomAccessFile? lock;
  try {
    lock = await lockFile.open(mode: FileMode.append);
    await lock.lock(FileLock.exclusive, 0, 1);
  } catch (_) {
    try {
      await lock?.close();
    } catch (_) {}
    try {
      await requestFile.writeAsString(DateTime.now().toIso8601String());
    } catch (_) {}
    logLine(
      '[hyperconnect] another instance is already running; requested existing window to show',
    );
    exit(0);
  }
  runtime.instanceLock = lock;
  try {
    if (await requestFile.exists()) await requestFile.delete();
  } catch (_) {}
  if (Platform.isMacOS) {
    final autostart = AutostartService(dataDir: runtime.dataDir);
    await autostart.migrateLegacyMacAutostart();
    if (!startHidden && Platform.environment['HYPERCONNECT_AUTOSTART'] == '1') {
      startHidden = await autostart.isStartHidden();
    }
    final dock = MacDockPreference(runtime.dataDir);
    await dock.apply(await dock.load());
  }
  await runtime.start();
  runApp(HyperConnectApp(runtime: runtime, startHidden: startHidden));
}

class HyperConnectApp extends StatefulWidget {
  final AppRuntime runtime;
  final bool startHidden;
  const HyperConnectApp({
    super.key,
    required this.runtime,
    this.startHidden = false,
  });

  @override
  State<HyperConnectApp> createState() => _HyperConnectAppState();
}

class _HyperConnectAppState extends State<HyperConnectApp> {
  final GlobalKey<NavigatorState> _navigatorKey = GlobalKey<NavigatorState>();
  late final DesktopShell _shell;

  @override
  void initState() {
    super.initState();
    _shell = DesktopShell(
      dataDir: widget.runtime.dataDir,
      askClose: _askClose,
      onWindowShown: () => WidgetsBinding.instance.scheduleForcedFrame(),
    );
    WidgetsBinding.instance.addPostFrameCallback((_) => _initShell());
  }

  Future<void> _initShell() async {
    try {
      await _shell.init();
      if (widget.startHidden) {
        await Future<void>.delayed(const Duration(milliseconds: 350));
        await _shell.hideToTray();
        logLine('[hyperconnect] started hidden to tray');
      }
    } catch (e) {
      logLine('[hyperconnect] desktop shell init failed: $e');
    }
  }

  Future<CloseChoice?> _askClose() async {
    final navigator = _navigatorKey.currentState;
    final context = navigator?.overlay?.context ?? navigator?.context;
    if (context == null) return null;
    return showDialog<CloseChoice>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        title: const Text('关闭窗口'),
        content: const Text(
          '要退出程序，还是隐藏到系统托盘继续在后台运行？\n'
          '本次选择会被记住，可随时在右上角「设置」中修改。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(CloseChoice.tray),
            child: const Text('隐藏到托盘'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(CloseChoice.exit),
            child: const Text('退出程序'),
          ),
        ],
      ),
    );
  }

  @override
  void dispose() {
    _shell.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'HyperConnect',
      navigatorKey: _navigatorKey,
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorSchemeSeed: const Color(0xFF2F6BFF),
        useMaterial3: true,
        scaffoldBackgroundColor: const Color(0xFFF6F7F9),
        fontFamily: 'HarmonyOS Sans SC',
      ),
      home: RuntimePage(
        runtime: widget.runtime,
        shell: _shell,
        startHidden: widget.startHidden,
      ),
    );
  }
}

class RuntimePage extends StatefulWidget {
  final AppRuntime runtime;
  final DesktopShell shell;
  final bool startHidden;
  const RuntimePage({
    super.key,
    required this.runtime,
    required this.shell,
    this.startHidden = false,
  });

  @override
  State<RuntimePage> createState() => _RuntimePageState();
}

class _RuntimePageState extends State<RuntimePage> {
  RpcClient? _client;
  StreamSubscription<Map<String, dynamic>>? _eventSub;
  Timer? _pollTimer;
  Timer? _retryTimer;
  Timer? _activateTimer;
  bool _checkingActivate = false;
  final List<String> _log = [];

  Map<String, dynamic>? _status;
  Map<String, dynamic>? _account;
  List<Map<String, dynamic>> _devices = [];
  List<Map<String, dynamic>> _lanPeers = [];
  Map<String, dynamic>? _clipboardState;
  Map<String, dynamic>? _transfer;
  bool _busy = false;
  bool _connected = false;

  final _userId = TextEditingController();
  final _passToken = TextEditingController();
  final _nickName = TextEditingController();

  @override
  void initState() {
    super.initState();
    _connect();
    _activateTimer = Timer.periodic(const Duration(milliseconds: 300), (_) {
      _checkShowRequest();
    });
  }

  Future<void> _checkShowRequest() async {
    if (_checkingActivate) return;
    _checkingActivate = true;
    try {
      final file = File(
        '${widget.runtime.dataDir}${Platform.pathSeparator}show-window.request',
      );
      if (await file.exists()) {
        await file.delete();
        logLine(
          '[hyperconnect] another instance requested showing the existing window',
        );
        await widget.shell.showWindow();
      }
    } catch (_) {
    } finally {
      _checkingActivate = false;
    }
  }

  Future<void> _connect() async {
    _retryTimer?.cancel();
    try {
      final client = await RpcClient.connect(widget.runtime.socketPath);
      if (!mounted) {
        client.close();
        return;
      }
      _client = client;
      _connected = true;
      _eventSub = client.events.listen(_onEvent);
      await _refreshAll(silent: true);
      _pollTimer?.cancel();
      _pollTimer = Timer.periodic(
        const Duration(seconds: 2),
        (_) => _refreshAll(silent: true),
      );
      if (mounted) setState(() {});
    } catch (_) {
      if (!mounted) return;
      setState(() => _connected = false);
      _retryTimer = Timer(const Duration(seconds: 1), _connect);
    }
  }

  void _onEvent(Map<String, dynamic> event) {
    final method = event['method'] as String? ?? '';
    final params = event['params'];
    if (!mounted) return;
    var finishedMessage = '';
    setState(() {
      _log.insert(0, '$method ${params is Map ? params.toString() : ''}');
      if (_log.length > 30) _log.removeLast();
      if (method == 'device.listChanged' && params is Map) {
        final list = params['devices'];
        if (list is List) {
          _devices = [
            for (final d in list) Map<String, dynamic>.from(d as Map),
          ];
        }
      } else if (method == 'account.statusChanged' && params is Map) {
        _account = Map<String, dynamic>.from(params);
      } else if (method == 'clipboard.stateChanged' && params is Map) {
        _clipboardState = {
          ...?_clipboardState,
          ...Map<String, dynamic>.from(params),
        };
        if (params['lanPeerList'] is List) {
          _lanPeers = _normalizeLanPeers(params['lanPeerList']);
        }
      } else if (method == 'transfer.progress' && params is Map) {
        _transfer = Map<String, dynamic>.from(params);
        final status = _transfer?['status'];
        if (status == 'completed' ||
            status == 'failed' ||
            status == 'cancelled' ||
            status == 'rejected') {
          final name = _transfer?['fileName']?.toString() ?? '';
          final direction = _transfer?['direction']?.toString() ?? 'send';
          final savePath = _transfer?['savePath']?.toString();
          if (status == 'completed') {
            if (direction == 'receive') {
              final where = (savePath == null || savePath.isEmpty)
                  ? ''
                  : '（已保存到 $savePath）';
              finishedMessage = '接收完成${name.isEmpty ? '' : '：$name'}$where';
            } else {
              finishedMessage = '发送完成${name.isEmpty ? '' : '：$name'}';
            }
          } else {
            final verb = direction == 'receive' ? '接收' : '发送';
            finishedMessage = '$verb结束${name.isEmpty ? '' : '：$name'}（$status）';
          }
        }
      }
    });
    if (finishedMessage.isNotEmpty) _toast(finishedMessage);
  }

  List<Map<String, dynamic>> _normalizeLanPeers(Object? raw) {
    if (raw is! List) return [];
    final seen = <String>{};
    final out = <Map<String, dynamic>>[];
    for (final item in raw) {
      if (item is! Map) continue;
      final peer = Map<String, dynamic>.from(item);
      final address = '${peer['address'] ?? ''}'.trim();
      final key = address.isNotEmpty ? address : 'id:${peer['id'] ?? ''}';
      if (seen.add(key)) out.add(peer);
    }
    return out;
  }

  Future<void> _refreshAll({bool silent = false}) async {
    final client = _client;
    if (client == null) return;
    try {
      final status = await client.call('system.getStatus');
      final account = await client.call('account.getStatus');
      final deviceList = await client.call('device.list');
      final clipboard = await client.call('clipboard.getState');
      final transfer = await client.call('transfer.getStatus');
      if (!mounted) return;
      setState(() {
        _status = Map<String, dynamic>.from(status as Map);
        _account = Map<String, dynamic>.from(account as Map);
        final list = (deviceList as Map)['devices'];
        _devices = [
          if (list is List)
            for (final d in list) Map<String, dynamic>.from(d as Map),
        ];
        _clipboardState = Map<String, dynamic>.from(clipboard as Map);
        final peerList = _clipboardState?['lanPeerList'];
        if (peerList is List) {
          _lanPeers = _normalizeLanPeers(peerList);
        }
        final t = Map<String, dynamic>.from(transfer as Map);
        if (t['running'] == true) {
          _transfer = {...?_transfer, ...t};
        } else {
          _transfer = null;
        }
      });
    } catch (e) {
      if (!silent && mounted) _toast('刷新状态失败：$e');
    }
  }

  void _toast(String text) {
    if (!mounted) return;
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger == null) return;
    messenger
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(text),
          behavior: SnackBarBehavior.floating,
          duration: const Duration(seconds: 3),
        ),
      );
  }

  Future<dynamic> _call(
    String method,
    Map<String, dynamic> params, {
    String? successMessage,
    bool silentSuccess = false,
  }) async {
    if (_busy) return null;
    setState(() => _busy = true);
    try {
      final result = await _client?.call(method, params);
      if (!mounted) return result;
      await _refreshAll(silent: true);
      if (!silentSuccess && successMessage != null) {
        _toast(successMessage);
      }
      return result;
    } catch (e) {
      if (mounted) _toast('操作失败：$e');
      return null;
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _openQrLogin() async {
    final client = _client;
    if (client == null) return;
    final ok = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (_) => QrLoginDialog(client: client),
    );
    if (ok == true && mounted) {
      await _refreshAll(silent: true);
      final uid = _account?['userId'];
      if (uid is String) _userId.text = uid;
      final ready = _account?['certsReady'] == true;
      _toast(ready ? '扫码登录成功，证书已就绪' : '扫码登录成功，正在申请设备证书');
    }
  }

  Future<void> _logout() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('退出登录'),
        content: const Text('退出后将停止设备发现、互传和剪贴板同步，确定继续吗？'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('退出'),
          ),
        ],
      ),
    );
    if (confirmed == true) {
      await _call('account.logout', {}, successMessage: '已退出登录');
    }
  }

  Future<void> _showManualLoginDialog() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('使用账号令牌登录'),
        content: SizedBox(
          width: 380,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              _field(_userId, '小米 userId'),
              const SizedBox(height: 10),
              _field(_passToken, 'passToken', obscure: true),
              const SizedBox(height: 10),
              _field(_nickName, '昵称（可选）'),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('登录'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    if (_userId.text.trim().isEmpty || _passToken.text.trim().isEmpty) {
      _toast('请输入 userId 和 passToken');
      return;
    }
    await _call('account.sync', {
      'loggedIn': true,
      'userId': _userId.text.trim(),
      'passToken': _passToken.text.trim(),
      if (_nickName.text.trim().isNotEmpty) 'nickName': _nickName.text.trim(),
    }, successMessage: '账号已提交，正在申请设备证书');
  }

  Future<void> _showSendDialog(Map<String, dynamic>? selected) async {
    if (selected == null) {
      _toast('请先在上方选择一台设备');
      return;
    }
    final files = await showDialog<List<String>>(
      context: context,
      builder: (_) => SendFilesDialog(deviceName: '${selected['name']}'),
    );
    if (files == null || files.isEmpty) return;
    await _call('transfer.send', {
      'deviceId': selected['id'],
      'filePaths': files,
    }, successMessage: '已开始发送 ${files.length} 个文件');
  }

  Future<void> _showDeviceNameDialog() async {
    final current = (_status?['deviceName'] ?? widget.runtime.deviceName)
        .toString();
    final controller = TextEditingController(text: current);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('设备名称'),
        content: SizedBox(
          width: 380,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              TextField(
                controller: controller,
                autofocus: true,
                maxLength: 48,
                decoration: const InputDecoration(
                  labelText: '其他设备看到的本机名称',
                  border: OutlineInputBorder(),
                  isDense: true,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                '修改后会重新连接附近设备，使新名称立即生效。',
                style: TextStyle(
                  fontSize: 12,
                  color: Theme.of(ctx).colorScheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('保存'),
          ),
        ],
      ),
    );
    final value = controller.text;
    controller.dispose();
    if (ok != true) return;
    final result = await _call('settings.set', {
      'key': 'deviceName',
      'value': value,
    }, silentSuccess: true);
    if (!mounted) return;
    if (result is Map && result['accepted'] == true) {
      _toast('设备名称已更新');
    } else if (result is Map) {
      _toast('保存失败：${result['reason'] ?? '未知错误'}');
    }
  }

  Future<void> _showSettingsDialog() async {
    final autostart = AutostartService(dataDir: widget.runtime.dataDir);
    final macDock = MacDockPreference(widget.runtime.dataDir);
    bool? autostartEnabled;
    bool? startHiddenEnabled;
    bool dockVisible = true;
    var fileClipboardEnabled = false;
    var lanInterface = '';
    var logLevel = 'INFO';
    var lanInterfaces = <Map<String, dynamic>>[];
    try {
      autostartEnabled = await autostart.isEnabled();
      startHiddenEnabled = await autostart.isStartHidden();
      if (Platform.isMacOS) dockVisible = await macDock.load();
      final settings = await _client?.call('settings.get');
      if (settings is Map) {
        if (settings['fileClipboardEnabled'] == true) {
          fileClipboardEnabled = true;
        }
        if (settings['lanInterface'] is String) {
          lanInterface = settings['lanInterface'] as String;
        }
        if (settings['logLevel'] is String) {
          logLevel = settings['logLevel'] as String;
        }
        final list = settings['lanInterfaces'];
        if (list is List) {
          lanInterfaces = [
            for (final item in list)
              if (item is Map) Map<String, dynamic>.from(item),
          ];
        }
      }
    } catch (_) {
      autostartEnabled ??= false;
      startHiddenEnabled ??= false;
    }
    var autostartBusy = false;
    var startHiddenBusy = false;
    var dockBusy = false;
    var fileClipboardBusy = false;
    var lanBusy = false;
    var logLevelBusy = false;
    String? autostartError;
    String? startHiddenError;
    String? dockError;
    String? fileClipboardError;
    String? lanError;
    String? logLevelError;
    final updateChecker = UpdateChecker();
    final currentVersion = (_status?['hostVersion'] as String?)?.trim() ?? '';
    var updateBusy = false;
    bool? updateHasUpdate;
    UpdateInfo? updateLatest;
    String? updateError;
    await showDialog<void>(
      context: context,
      builder: (ctx) {
        final cs = Theme.of(ctx).colorScheme;
        Widget option(CloseChoice? choice, String title, String subtitle) {
          return ValueListenableBuilder<CloseChoice?>(
            valueListenable: widget.shell.preferenceNotifier,
            builder: (context, value, _) {
              final selected = value == choice;
              return Padding(
                padding: const EdgeInsets.only(bottom: 5),
                child: Material(
                  color: selected
                      ? cs.primary.withValues(alpha: 0.09)
                      : Colors.transparent,
                  borderRadius: BorderRadius.circular(10),
                  child: InkWell(
                    borderRadius: BorderRadius.circular(10),
                    onTap: () => widget.shell.setPreference(choice),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 8,
                      ),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Icon(
                            selected
                                ? Icons.radio_button_checked
                                : Icons.radio_button_unchecked,
                            size: 20,
                            color: selected ? cs.primary : cs.outline,
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  title,
                                  style: TextStyle(
                                    fontSize: 13.5,
                                    fontWeight: selected
                                        ? FontWeight.w600
                                        : FontWeight.w500,
                                  ),
                                ),
                                const SizedBox(height: 1),
                                Text(
                                  subtitle,
                                  style: TextStyle(
                                    fontSize: 11.5,
                                    color: cs.onSurfaceVariant,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              );
            },
          );
        }

        return StatefulBuilder(
          builder: (ctx, setDialogState) {
            final supported = autostart.isSupported;
            Widget switchRow({
              required String title,
              required String subtitle,
              required bool? value,
              required bool busy,
              required String? error,
              Future<void> Function(bool value)? onChanged,
            }) {
              return Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          title,
                          style: const TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          subtitle,
                          style: TextStyle(
                            fontSize: 12,
                            color: cs.onSurfaceVariant,
                          ),
                        ),
                        if (error != null) ...[
                          const SizedBox(height: 4),
                          Text(
                            error,
                            style: TextStyle(fontSize: 11.5, color: cs.error),
                          ),
                        ],
                      ],
                    ),
                  ),
                  const SizedBox(width: 8),
                  if (busy)
                    const Padding(
                      padding: EdgeInsets.all(12),
                      child: SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      ),
                    )
                  else
                    Switch(
                      value: value == true,
                      onChanged: value == null || onChanged == null
                          ? null
                          : onChanged,
                    ),
                ],
              );
            }

            Future<void> toggleAutostart(bool value) async {
              if (autostartBusy) return;
              final previous = autostartEnabled ?? false;
              setDialogState(() {
                autostartBusy = true;
                autostartError = null;
              });
              try {
                await autostart.setEnabled(value);
                final actual = await autostart.isEnabled();
                autostartEnabled = actual;
                if (mounted) {
                  _toast(actual ? '已开启开机自启动' : '已关闭开机自启动');
                }
              } catch (e) {
                autostartEnabled = previous;
                autostartError = '设置失败：$e';
              } finally {
                autostartBusy = false;
                if (ctx.mounted) setDialogState(() {});
              }
            }

            Future<void> toggleStartHidden(bool value) async {
              if (startHiddenBusy) return;
              final previous = startHiddenEnabled ?? false;
              setDialogState(() {
                startHiddenBusy = true;
                startHiddenError = null;
              });
              try {
                await autostart.setStartHidden(value);
                final actual = await autostart.isStartHidden();
                startHiddenEnabled = actual;
                if (mounted) {
                  _toast(actual ? '自启动后将隐藏到托盘' : '自启动后将显示主窗口');
                }
              } catch (e) {
                startHiddenEnabled = previous;
                startHiddenError = '设置失败：$e';
              } finally {
                startHiddenBusy = false;
                if (ctx.mounted) setDialogState(() {});
              }
            }

            Future<void> toggleDock(bool value) async {
              if (dockBusy) return;
              final previous = dockVisible;
              setDialogState(() {
                dockBusy = true;
                dockError = null;
              });
              try {
                await macDock.setVisible(value);
                final actual = await macDock.load();
                dockVisible = actual;
                if (mounted) {
                  _toast(actual ? '已在 Dock 栏显示图标' : '已隐藏 Dock 图标，仅保留菜单栏托盘');
                }
              } catch (e) {
                dockVisible = previous;
                dockError = '设置失败：$e';
              } finally {
                dockBusy = false;
                if (ctx.mounted) setDialogState(() {});
              }
            }

            Future<void> toggleFileClipboard(bool value) async {
              if (fileClipboardBusy) return;
              final previous = fileClipboardEnabled;
              setDialogState(() {
                fileClipboardBusy = true;
                fileClipboardError = null;
              });
              try {
                final res = await _client?.call('settings.set', {
                  'key': 'fileClipboardEnabled',
                  'value': value,
                });
                if (res is! Map || res['accepted'] != true) {
                  throw StateError(
                    res is Map ? '${res['reason'] ?? '设置失败'}' : '后台服务未连接',
                  );
                }
                fileClipboardEnabled = value;
                if (mounted) {
                  _toast(value ? '已开启 PC间文件剪贴板同步' : '已关闭 PC间文件剪贴板同步');
                }
              } catch (e) {
                fileClipboardEnabled = previous;
                fileClipboardError = '设置失败：$e';
              } finally {
                fileClipboardBusy = false;
                if (ctx.mounted) setDialogState(() {});
              }
            }

            Future<void> changeLanInterface(String value) async {
              if (lanBusy) return;
              final previous = lanInterface;
              setDialogState(() {
                lanBusy = true;
                lanError = null;
              });
              try {
                final res = await _client?.call('settings.set', {
                  'key': 'lanInterface',
                  'value': value,
                });
                if (res is! Map || res['accepted'] != true) {
                  throw StateError(
                    res is Map ? '${res['reason'] ?? '设置失败'}' : '后台服务未连接',
                  );
                }
                lanInterface = value;
                if (mounted) {
                  _toast(value.isEmpty ? '已切换为自动选择网卡' : '首选网卡：$value');
                }
              } catch (e) {
                lanInterface = previous;
                lanError = '设置失败：$e';
              } finally {
                lanBusy = false;
                if (ctx.mounted) setDialogState(() {});
              }
            }

            Future<void> changeLogLevel(String value) async {
              if (logLevelBusy) return;
              final previous = logLevel;
              setDialogState(() {
                logLevelBusy = true;
                logLevelError = null;
              });
              try {
                final res = await _client?.call('settings.set', {
                  'key': 'logLevel',
                  'value': value,
                });
                if (res is! Map || res['accepted'] != true) {
                  throw StateError(
                    res is Map ? '${res['reason'] ?? '设置失败'}' : '后台服务未连接',
                  );
                }
                logLevel = (res['logLevel'] ?? value).toString();
                if (mounted) _toast('日志级别已切换为 $logLevel');
              } catch (e) {
                logLevel = previous;
                logLevelError = '设置失败：$e';
              } finally {
                logLevelBusy = false;
                if (ctx.mounted) setDialogState(() {});
              }
            }

            Future<void> checkUpdate() async {
              if (updateBusy) return;
              setDialogState(() {
                updateBusy = true;
                updateError = null;
              });
              try {
                final result = await updateChecker.check(currentVersion);
                updateLatest = result.latest;
                updateHasUpdate = result.hasUpdate;
              } catch (e) {
                updateError = '检查更新失败：$e';
              } finally {
                updateBusy = false;
                if (ctx.mounted) setDialogState(() {});
              }
            }

            Future<void> openReleaseUrl(String url) async {
              try {
                if (Platform.isWindows) {
                  await Process.start('cmd', [
                    '/c',
                    'start',
                    '',
                    url,
                  ], mode: ProcessStartMode.detached);
                } else if (Platform.isMacOS) {
                  await Process.start('open', [url]);
                } else {
                  await Process.start('xdg-open', [url]);
                }
              } catch (e) {
                if (mounted) _toast('打开链接失败：$e');
              }
            }

            Widget sectionCard({
              required IconData icon,
              required String title,
              required List<Widget> children,
            }) {
              return Container(
                width: double.infinity,
                padding: const EdgeInsets.fromLTRB(14, 12, 14, 14),
                decoration: BoxDecoration(
                  color: cs.surfaceContainerLow,
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(
                    color: cs.outlineVariant.withValues(alpha: 0.45),
                  ),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Icon(icon, size: 16, color: cs.primary),
                        const SizedBox(width: 6),
                        Text(
                          title,
                          style: TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w600,
                            color: cs.primary,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    ...children,
                  ],
                ),
              );
            }

            Widget rowDivider() => Divider(
              height: 18,
              thickness: 1,
              color: cs.outlineVariant.withValues(alpha: 0.35),
            );

            final hasUpdate = updateHasUpdate == true && updateLatest != null;
            final lanOptions = <String, String>{'': '自动'};
            for (final item in lanInterfaces) {
              final name = '${item['name'] ?? ''}'.trim();
              if (name.isEmpty) continue;
              final address = '${item['address'] ?? ''}'.trim();
              lanOptions[name] = address.isEmpty ? name : '$name · $address';
            }
            if (lanInterface.isNotEmpty &&
                !lanOptions.containsKey(lanInterface)) {
              lanOptions[lanInterface] = '$lanInterface（当前不可用）';
            }
            const logLevels = ['TRACE', 'DEBUG', 'INFO', 'WARN', 'ERROR'];
            final currentLogLevel = logLevels.contains(logLevel)
                ? logLevel
                : 'INFO';
            final maxContentHeight = MediaQuery.sizeOf(ctx).height * 0.72;
            return AlertDialog(
              insetPadding: const EdgeInsets.symmetric(
                horizontal: 16,
                vertical: 24,
              ),
              titlePadding: const EdgeInsets.fromLTRB(20, 18, 20, 0),
              contentPadding: const EdgeInsets.fromLTRB(20, 14, 20, 4),
              actionsPadding: const EdgeInsets.fromLTRB(20, 0, 20, 14),
              title: Row(
                children: [
                  Container(
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(
                      color: cs.primaryContainer,
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Icon(
                      Icons.settings_outlined,
                      size: 20,
                      color: cs.onPrimaryContainer,
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text(
                          '设置',
                          style: TextStyle(
                            fontSize: 18,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        const SizedBox(height: 1),
                        Text(
                          '窗口启动、剪贴板与版本更新',
                          style: TextStyle(
                            fontSize: 11.5,
                            color: cs.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              content: SizedBox(
                width: 400,
                child: ConstrainedBox(
                  constraints: BoxConstraints(maxHeight: maxContentHeight),
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.only(bottom: 10),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        sectionCard(
                          icon: Icons.desktop_windows,
                          title: '窗口与启动',
                          children: [
                            const Text(
                              '关闭窗口时',
                              style: TextStyle(
                                fontSize: 13,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            const SizedBox(height: 6),
                            option(null, '每次询问', '关闭时选择退出程序或隐藏到托盘'),
                            option(CloseChoice.tray, '隐藏到托盘', '关闭窗口后继续在后台运行'),
                            option(CloseChoice.exit, '退出程序', '关闭窗口时直接退出'),
                            rowDivider(),
                            switchRow(
                              title: '开机自启动',
                              subtitle: supported
                                  ? '登录系统后自动启动 HyperConnect'
                                  : '当前平台不支持开机自启动',
                              value: autostartEnabled,
                              busy: autostartBusy,
                              error: autostartError,
                              onChanged:
                                  (!supported || autostartEnabled == null)
                                  ? null
                                  : toggleAutostart,
                            ),
                            rowDivider(),
                            switchRow(
                              title: '自启动时隐藏到托盘',
                              subtitle: '开机自启动后不显示主窗口，仅保留托盘图标',
                              value: startHiddenEnabled,
                              busy: startHiddenBusy,
                              error: startHiddenError,
                              onChanged: startHiddenEnabled == null
                                  ? null
                                  : toggleStartHidden,
                            ),
                            if (Platform.isMacOS) ...[
                              rowDivider(),
                              switchRow(
                                title: '在 Dock 栏显示图标',
                                subtitle: '关闭后不常驻 Dock，仅在菜单栏显示托盘图标',
                                value: dockVisible,
                                busy: dockBusy,
                                error: dockError,
                                onChanged: toggleDock,
                              ),
                            ],
                          ],
                        ),
                        const SizedBox(height: 12),
                        sectionCard(
                          icon: Icons.content_paste,
                          title: '剪贴板',
                          children: [
                            switchRow(
                              title: 'PC间文件剪贴板同步',
                              subtitle: '复制文件后在另一台电脑的文件管理器中可直接粘贴（需两端开启）',
                              value: fileClipboardEnabled,
                              busy: fileClipboardBusy,
                              error: fileClipboardError,
                              onChanged: toggleFileClipboard,
                            ),
                          ],
                        ),
                        const SizedBox(height: 12),
                        sectionCard(
                          icon: Icons.lan,
                          title: '网络与日志',
                          children: [
                            Row(
                              children: [
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      const Text(
                                        '首选网络接口',
                                        style: TextStyle(
                                          fontSize: 13.5,
                                          fontWeight: FontWeight.w500,
                                        ),
                                      ),
                                      const SizedBox(height: 2),
                                      Text(
                                        '局域网 UDP/TCP 绑定到该网卡，避开 VPN / TUN 路由干扰',
                                        style: TextStyle(
                                          fontSize: 11.5,
                                          color: cs.onSurfaceVariant,
                                        ),
                                      ),
                                      if (lanError != null) ...[
                                        const SizedBox(height: 4),
                                        Text(
                                          lanError!,
                                          style: TextStyle(
                                            fontSize: 11.5,
                                            color: cs.error,
                                          ),
                                        ),
                                      ],
                                    ],
                                  ),
                                ),
                                const SizedBox(width: 8),
                                SizedBox(
                                  width: 145,
                                  child: lanBusy
                                      ? const Center(
                                          child: Padding(
                                            padding: EdgeInsets.all(8),
                                            child: SizedBox(
                                              width: 18,
                                              height: 18,
                                              child: CircularProgressIndicator(
                                                strokeWidth: 2,
                                              ),
                                            ),
                                          ),
                                        )
                                      : DropdownButton<String>(
                                          value: lanInterface,
                                          isExpanded: true,
                                          isDense: true,
                                          underline: const SizedBox.shrink(),
                                          style: TextStyle(
                                            fontSize: 12.5,
                                            color: cs.onSurface,
                                          ),
                                          items: [
                                            for (final entry
                                                in lanOptions.entries)
                                              DropdownMenuItem(
                                                value: entry.key,
                                                child: Text(
                                                  entry.value,
                                                  overflow:
                                                      TextOverflow.ellipsis,
                                                ),
                                              ),
                                          ],
                                          onChanged: (value) {
                                            if (value != null &&
                                                value != lanInterface) {
                                              changeLanInterface(value);
                                            }
                                          },
                                        ),
                                ),
                              ],
                            ),
                            rowDivider(),
                            Row(
                              children: [
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      const Text(
                                        '日志级别',
                                        style: TextStyle(
                                          fontSize: 13.5,
                                          fontWeight: FontWeight.w500,
                                        ),
                                      ),
                                      const SizedBox(height: 2),
                                      Text(
                                        '日志目录：${AppLogger.instance.logDir ?? '未知'}',
                                        style: TextStyle(
                                          fontSize: 11.5,
                                          color: cs.onSurfaceVariant,
                                        ),
                                      ),
                                      if (logLevelError != null) ...[
                                        const SizedBox(height: 4),
                                        Text(
                                          logLevelError!,
                                          style: TextStyle(
                                            fontSize: 11.5,
                                            color: cs.error,
                                          ),
                                        ),
                                      ],
                                    ],
                                  ),
                                ),
                                const SizedBox(width: 8),
                                SizedBox(
                                  width: 110,
                                  child: logLevelBusy
                                      ? const Center(
                                          child: Padding(
                                            padding: EdgeInsets.all(8),
                                            child: SizedBox(
                                              width: 18,
                                              height: 18,
                                              child: CircularProgressIndicator(
                                                strokeWidth: 2,
                                              ),
                                            ),
                                          ),
                                        )
                                      : DropdownButton<String>(
                                          value: currentLogLevel,
                                          isExpanded: true,
                                          isDense: true,
                                          underline: const SizedBox.shrink(),
                                          style: TextStyle(
                                            fontSize: 12.5,
                                            color: cs.onSurface,
                                          ),
                                          items: [
                                            for (final level in logLevels)
                                              DropdownMenuItem(
                                                value: level,
                                                child: Text(level),
                                              ),
                                          ],
                                          onChanged: (value) {
                                            if (value != null &&
                                                value != currentLogLevel) {
                                              changeLogLevel(value);
                                            }
                                          },
                                        ),
                                ),
                              ],
                            ),
                          ],
                        ),
                        const SizedBox(height: 12),
                        sectionCard(
                          icon: Icons.system_update_alt,
                          title: '版本更新',
                          children: [
                            Row(
                              children: [
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      const Text(
                                        'GitHub 检测更新',
                                        style: TextStyle(
                                          fontSize: 13.5,
                                          fontWeight: FontWeight.w500,
                                        ),
                                      ),
                                      const SizedBox(height: 2),
                                      Text(
                                        currentVersion.isEmpty
                                            ? '当前版本：未知'
                                            : '当前版本：$currentVersion',
                                        style: TextStyle(
                                          fontSize: 11.5,
                                          color: cs.onSurfaceVariant,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                                const SizedBox(width: 8),
                                if (updateBusy)
                                  const Padding(
                                    padding: EdgeInsets.all(10),
                                    child: SizedBox(
                                      width: 18,
                                      height: 18,
                                      child: CircularProgressIndicator(
                                        strokeWidth: 2,
                                      ),
                                    ),
                                  )
                                else
                                  OutlinedButton.icon(
                                    onPressed: checkUpdate,
                                    icon: const Icon(Icons.refresh, size: 16),
                                    label: const Text('检查更新'),
                                  ),
                              ],
                            ),
                            if (updateLatest != null) ...[
                              const SizedBox(height: 10),
                              Container(
                                width: double.infinity,
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 10,
                                  vertical: 8,
                                ),
                                decoration: BoxDecoration(
                                  color: updateHasUpdate == true
                                      ? cs.primary.withValues(alpha: 0.08)
                                      : cs.surfaceContainerHighest.withValues(
                                          alpha: 0.6,
                                        ),
                                  borderRadius: BorderRadius.circular(10),
                                ),
                                child: Row(
                                  children: [
                                    Icon(
                                      updateHasUpdate == true
                                          ? Icons.info_outline
                                          : Icons.check_circle_outline,
                                      size: 16,
                                      color: updateHasUpdate == true
                                          ? cs.primary
                                          : cs.onSurfaceVariant,
                                    ),
                                    const SizedBox(width: 8),
                                    Expanded(
                                      child: Text(
                                        updateHasUpdate == true
                                            ? '发现新版本：${updateLatest!.version}'
                                            : currentVersion.isNotEmpty
                                            ? '已是最新版本（GitHub 最新：${updateLatest!.version}）'
                                            : 'GitHub 最新版本：${updateLatest!.version}',
                                        style: TextStyle(
                                          fontSize: 12,
                                          fontWeight: FontWeight.w500,
                                          color: updateHasUpdate == true
                                              ? cs.primary
                                              : cs.onSurfaceVariant,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ],
                            if (updateError != null) ...[
                              const SizedBox(height: 8),
                              Container(
                                width: double.infinity,
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 10,
                                  vertical: 8,
                                ),
                                decoration: BoxDecoration(
                                  color: cs.errorContainer.withValues(
                                    alpha: 0.5,
                                  ),
                                  borderRadius: BorderRadius.circular(10),
                                ),
                                child: Row(
                                  children: [
                                    Icon(
                                      Icons.error_outline,
                                      size: 16,
                                      color: cs.error,
                                    ),
                                    const SizedBox(width: 8),
                                    Expanded(
                                      child: Text(
                                        updateError!,
                                        style: TextStyle(
                                          fontSize: 11.5,
                                          color: cs.error,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ],
                            if (hasUpdate) ...[
                              const SizedBox(height: 8),
                              Row(
                                mainAxisAlignment: MainAxisAlignment.end,
                                children: [
                                  TextButton.icon(
                                    onPressed: () {
                                      Clipboard.setData(
                                        ClipboardData(
                                          text: updateLatest!.releaseUrl,
                                        ),
                                      );
                                      _toast('下载链接已复制');
                                    },
                                    icon: const Icon(Icons.copy, size: 16),
                                    label: const Text('复制链接'),
                                  ),
                                  const SizedBox(width: 4),
                                  FilledButton.icon(
                                    onPressed: () => openReleaseUrl(
                                      updateLatest!.releaseUrl,
                                    ),
                                    icon: const Icon(
                                      Icons.open_in_new,
                                      size: 16,
                                    ),
                                    label: const Text('打开下载页'),
                                  ),
                                ],
                              ),
                            ],
                          ],
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              actions: [
                FilledButton.tonal(
                  onPressed: () => Navigator.of(ctx).pop(),
                  child: const Text('关闭'),
                ),
              ],
            );
          },
        );
      },
    );
  }

  Future<void> _showDeviceTypeDialog() async {
    var switching = false;
    await showDialog<void>(
      context: context,
      builder: (ctx) {
        final cs = Theme.of(ctx).colorScheme;
        return StatefulBuilder(
          builder: (ctx, setDialogState) {
            final deviceType = (_status?['deviceType'] as num?)?.toInt() ?? 4;
            Future<void> chooseDeviceType(int type) async {
              if (switching || type == deviceType) return;
              setDialogState(() => switching = true);
              try {
                final res = await _client?.call('settings.set', {
                  'key': 'deviceType',
                  'value': type,
                });
                if (!mounted) return;
                await _refreshAll(silent: true);
                final accepted = res is Map && res['accepted'] == true;
                if (accepted) {
                  _toast('设备类型已切换，设备证书已重新签发');
                } else {
                  final reason = res is Map ? res['reason'] : null;
                  _toast('切换设备类型失败：${reason ?? '未知错误'}');
                }
              } catch (e) {
                if (mounted) _toast('切换设备类型失败：$e');
              } finally {
                if (mounted) setState(() {});
                setDialogState(() => switching = false);
              }
            }

            Widget option(int type, String title, String subtitle) {
              final selected = deviceType == type;
              return InkWell(
                borderRadius: BorderRadius.circular(10),
                onTap: switching ? null : () => chooseDeviceType(type),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    vertical: 9,
                    horizontal: 4,
                  ),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Icon(
                        selected
                            ? Icons.radio_button_checked
                            : Icons.radio_button_unchecked,
                        size: 20,
                        color: selected ? cs.primary : cs.outline,
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              '$title（类型 $type）',
                              style: TextStyle(
                                fontSize: 14,
                                fontWeight: selected
                                    ? FontWeight.w600
                                    : FontWeight.w500,
                              ),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              subtitle,
                              style: TextStyle(
                                fontSize: 12,
                                color: cs.onSurfaceVariant,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              );
            }

            return AlertDialog(
              title: const Text('设备类型'),
              content: SizedBox(
                width: 380,
                child: SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '手机端显示的设备身份；切换会自动重新签发设备证书并重连。',
                        style: TextStyle(
                          fontSize: 12,
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                      const SizedBox(height: 6),
                      if (switching)
                        Padding(
                          padding: const EdgeInsets.symmetric(vertical: 6),
                          child: Row(
                            children: [
                              const SizedBox(
                                width: 16,
                                height: 16,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              ),
                              const SizedBox(width: 10),
                              Text(
                                '正在重新签发设备证书…',
                                style: TextStyle(
                                  fontSize: 12.5,
                                  color: cs.onSurfaceVariant,
                                ),
                              ),
                            ],
                          ),
                        ),
                      option(1, '手机', '手机图标，使用自定义设备名称'),
                      option(2, '平板', '平板图标，使用自定义设备名称'),
                      option(4, '电脑（Windows PC）', '普通电脑图标；手机上名称固定显示「我的小米笔记本」'),
                      option(14, 'Mac', 'MacBook 图标，保留自定义设备名称'),
                    ],
                  ),
                ),
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.of(ctx).pop(),
                  child: const Text('关闭'),
                ),
              ],
            );
          },
        );
      },
    );
  }

  Future<void> _showDiagnostics() async {
    await _refreshAll(silent: true);
    if (!mounted) return;
    final supervisor = _status?['supervisor'] is Map
        ? _status!['supervisor'] as Map
        : null;
    final account = _account;
    final lines = <String>[
      '后台服务: ${_connected ? '已连接' : '未连接'}',
      '软件版本: ${_status?['hostVersion'] ?? '未知'}',
      '设备名称: ${_status?['deviceName'] ?? widget.runtime.deviceName}',
      'Socket: ${widget.runtime.socketPath}',
      '账号: ${account?['loggedIn'] == true ? '已登录' : '未登录'} · '
          '证书${account?['certsReady'] == true ? '已就绪' : '未就绪'}',
      if (account?['certsError'] != null) '证书错误: ${account?['certsError']}',
      '剪贴板: ${_clipboardState?['enabled'] == true ? '开启' : '关闭'} '
          '(${_clipboardState?['backend'] ?? '?'})',
      '设备: ${_devices.length} 台 · 会话: ${supervisor?['sessions'] ?? 0} · '
          '发现端点: ${supervisor?['endpoints'] ?? 0}',
      '数据目录: ${_status?['dataDir'] ?? widget.runtime.dataDir}',
      '接收目录: ${_status?['receiveDirectory'] ?? widget.runtime.receiveDir}',
      '日志目录: ${AppLogger.instance.logDir ?? '未知'} (${AppLogger.instance.levelName})',
      '首选网卡: ${widget.runtime.preferredLanInterface ?? '自动'}',
      '',
      '最近事件:',
      if (_log.isEmpty) '  暂无事件' else ..._log.take(10).map((l) => '  $l'),
    ];
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
        title: const Text('诊断信息'),
        content: SizedBox(
          width: 420,
          child: SingleChildScrollView(
            child: SelectableText(
              lines.join('\n'),
              style: const TextStyle(fontSize: 12, height: 1.45),
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    _retryTimer?.cancel();
    _activateTimer?.cancel();
    _eventSub?.cancel();
    _client?.close();
    _userId.dispose();
    _passToken.dispose();
    _nickName.dispose();
    super.dispose();
  }

  Widget _field(
    TextEditingController controller,
    String label, {
    bool obscure = false,
    int maxLines = 1,
  }) {
    return TextField(
      controller: controller,
      obscureText: obscure,
      maxLines: maxLines,
      decoration: InputDecoration(
        labelText: label,
        border: const OutlineInputBorder(),
        isDense: true,
      ),
    );
  }

  Widget _card({required Widget child}) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: Colors.black.withValues(alpha: 0.06)),
      ),
      child: child,
    );
  }

  Widget _statusPill(String label, Color color) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(20),
      ),
      child: Text(
        label,
        style: TextStyle(
          fontSize: 11.5,
          fontWeight: FontWeight.w600,
          color: color,
        ),
      ),
    );
  }

  Widget _iconTile(IconData icon, {Color? background, Color? foreground}) {
    return Container(
      width: 40,
      height: 40,
      decoration: BoxDecoration(
        color: background ?? const Color(0xFFF1F3F5),
        borderRadius: BorderRadius.circular(11),
      ),
      child: Icon(icon, size: 20, color: foreground),
    );
  }

  Widget _buildAccountCard() {
    final cs = Theme.of(context).colorScheme;
    final account = _account;
    final loggedIn = account?['loggedIn'] == true;
    final certsReady = account?['certsReady'] == true;
    final certError = account?['certsError'];
    final displayName =
        account?['nickName'] ?? account?['displayName'] ?? account?['userId'];
    final showPending = loggedIn && !certsReady && certError == null;
    final showError = loggedIn && certError != null;
    return _card(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              _iconTile(
                loggedIn ? Icons.person : Icons.person_outline,
                background: cs.primaryContainer,
                foreground: cs.onPrimaryContainer,
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      loggedIn ? '${displayName ?? '已登录'}' : '未登录小米账号',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      showPending
                          ? '正在申请设备证书…'
                          : showError
                          ? '设备证书申请失败'
                          : loggedIn
                          ? '证书已就绪，互联服务运行中'
                          : '登录后即可同步剪贴板、发现附近设备',
                      style: TextStyle(
                        fontSize: 12.5,
                        color: showError ? cs.error : cs.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              _statusPill(
                showPending
                    ? '申请中'
                    : (loggedIn ? (showError ? '异常' : '已就绪') : '未登录'),
                showError
                    ? cs.error
                    : loggedIn
                    ? (certsReady ? Colors.green : Colors.orange)
                    : cs.outline,
              ),
            ],
          ),
          if (showError) ...[
            const SizedBox(height: 10),
            Text(
              '证书申请失败：$certError',
              style: TextStyle(fontSize: 12, color: cs.error),
            ),
          ],
          const SizedBox(height: 14),
          if (!loggedIn)
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                FilledButton.icon(
                  onPressed: _busy ? null : _openQrLogin,
                  icon: const Icon(Icons.qr_code_2, size: 18),
                  label: const Text('扫码登录'),
                ),
                OutlinedButton.icon(
                  onPressed: _busy ? null : _showManualLoginDialog,
                  icon: const Icon(Icons.key_outlined, size: 18),
                  label: const Text('账号令牌'),
                ),
              ],
            )
          else
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                TextButton.icon(
                  onPressed: _busy
                      ? null
                      : () => _call(
                          'account.refreshCertificates',
                          {},
                          successMessage: '已刷新设备证书',
                        ),
                  icon: const Icon(Icons.refresh, size: 16),
                  label: const Text('刷新证书'),
                ),
                TextButton.icon(
                  onPressed: _busy ? null : _logout,
                  icon: const Icon(Icons.logout, size: 16),
                  label: const Text('退出登录'),
                ),
              ],
            ),
        ],
      ),
    );
  }

  Widget _buildDevicesCard(List<Map<String, dynamic>> devices) {
    final cs = Theme.of(context).colorScheme;
    return _card(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Text(
                '附近设备',
                style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
              ),
              if (devices.isNotEmpty) ...[
                const SizedBox(width: 8),
                _statusPill('${devices.length}', cs.primary),
              ],
              const Spacer(),
              TextButton.icon(
                onPressed: _busy
                    ? null
                    : () => _call(
                        'device.refreshDiscovery',
                        {},
                        silentSuccess: true,
                      ),
                icon: const Icon(Icons.refresh, size: 16),
                label: const Text('刷新'),
              ),
            ],
          ),
          if (devices.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 14),
              child: Row(
                children: [
                  const SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      '正在查找同一局域网内的设备…',
                      style: TextStyle(
                        fontSize: 12.5,
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                  ),
                ],
              ),
            )
          else
            for (var i = 0; i < devices.length; i++) ...[
              if (i > 0)
                Divider(height: 1, color: Colors.black.withValues(alpha: 0.05)),
              _buildDeviceTile(devices[i]),
            ],
        ],
      ),
    );
  }

  Widget _buildDeviceTile(Map<String, dynamic> d) {
    final cs = Theme.of(context).colorScheme;
    final selected = d['selected'] == true;
    final online = d['online'] == true;
    final isPhone = d['type'] == 'phone';
    final name = '${d['name'] ?? '未知设备'}';
    final status = '${d['statusLabel'] ?? (online ? '在线' : '离线')}';
    final addr = '${d['addr'] ?? ''}';
    return InkWell(
      borderRadius: BorderRadius.circular(10),
      onTap: () =>
          _call('device.select', {'deviceId': d['id']}, silentSuccess: true),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 9, horizontal: 4),
        child: Row(
          children: [
            _iconTile(
              isPhone ? Icons.smartphone : Icons.laptop_mac,
              background: selected
                  ? cs.primaryContainer
                  : const Color(0xFFF1F3F5),
              foreground: selected
                  ? cs.onPrimaryContainer
                  : cs.onSurfaceVariant,
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Flexible(
                        child: Text(
                          name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 14.5,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      if (selected) ...[
                        const SizedBox(width: 6),
                        Icon(Icons.check_circle, size: 15, color: cs.primary),
                      ],
                    ],
                  ),
                  const SizedBox(height: 2),
                  Text(
                    '$status${addr.isEmpty ? '' : ' · $addr'}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12,
                      color: online ? cs.onSurfaceVariant : cs.outline,
                    ),
                  ),
                ],
              ),
            ),
            PopupMenuButton<String>(
              tooltip: '更多',
              icon: Icon(
                Icons.more_horiz,
                size: 20,
                color: cs.onSurfaceVariant,
              ),
              onSelected: (value) {
                if (value == 'remove') {
                  _call('device.remove', {
                    'deviceId': d['id'],
                  }, successMessage: '已移除设备');
                }
              },
              itemBuilder: (_) => const [
                PopupMenuItem(value: 'remove', child: Text('移除设备')),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildLanPeersCard(List<Map<String, dynamic>> peers) {
    final cs = Theme.of(context).colorScheme;
    final others = peers.where((peer) {
      final platform = '${peer['platform'] ?? ''}'.toLowerCase();
      return platform != 'phone' && platform != 'android' && platform != 'ios';
    }).toList();
    return _card(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Text(
                '互联电脑',
                style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
              ),
              if (others.isNotEmpty) ...[
                const SizedBox(width: 8),
                _statusPill('${others.length}', cs.primary),
              ],
              const Spacer(),
              Text(
                '同一局域网',
                style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant),
              ),
            ],
          ),
          if (others.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 12),
              child: Text(
                '暂未发现同一局域网内的其他 HyperConnect 电脑',
                style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant),
              ),
            )
          else
            for (var i = 0; i < others.length; i++) ...[
              if (i > 0)
                Divider(height: 1, color: Colors.black.withValues(alpha: 0.05)),
              _buildLanPeerTile(others[i]),
            ],
        ],
      ),
    );
  }

  Widget _buildLanPeerTile(Map<String, dynamic> peer) {
    final cs = Theme.of(context).colorScheme;
    final rawName = '${peer['name'] ?? ''}'.trim();
    final addr = '${peer['address'] ?? ''}';
    final name = rawName.isEmpty
        ? addr
        : rawName.replaceFirst(RegExp(r'\.local$'), '');
    final platform = '${peer['platform'] ?? ''}'.toLowerCase();
    final platformLabel = switch (platform) {
      'macos' => 'macOS',
      'windows' => 'Windows',
      'linux' => 'Linux',
      _ => '电脑',
    };
    final icon = switch (platform) {
      'macos' => Icons.laptop_mac,
      'windows' => Icons.desktop_windows,
      'linux' => Icons.computer,
      _ => Icons.computer,
    };
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 9, horizontal: 4),
      child: Row(
        children: [
          _iconTile(
            icon,
            background: cs.primaryContainer,
            foreground: cs.onPrimaryContainer,
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 14.5,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  '$platformLabel${addr.isEmpty ? '' : ' · $addr'}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                ),
              ],
            ),
          ),
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.circle, size: 8, color: Colors.green.shade600),
              const SizedBox(width: 5),
              Text(
                '已连接',
                style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildClipboardCard(bool enabled) {
    final cs = Theme.of(context).colorScheme;
    return _card(
      child: Row(
        children: [
          _iconTile(
            Icons.content_paste,
            background: enabled ? cs.primaryContainer : const Color(0xFFF1F3F5),
            foreground: enabled ? cs.onPrimaryContainer : cs.onSurfaceVariant,
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  '跨设备剪贴板',
                  style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
                ),
                const SizedBox(height: 2),
                Text(
                  enabled ? '复制文本或图片后，自动同步到已连接设备' : '已关闭同步',
                  style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant),
                ),
              ],
            ),
          ),
          Switch(
            value: enabled,
            onChanged: _busy
                ? null
                : (v) => _call('clipboard.setEnabled', {
                    'enabled': v,
                  }, silentSuccess: true),
          ),
        ],
      ),
    );
  }

  String _formatBytes(num bytes) {
    if (bytes < 1024) return '${bytes.toInt()} B';
    final kb = bytes / 1024;
    if (kb < 1024) return '${kb.toStringAsFixed(1)} KB';
    final mb = kb / 1024;
    if (mb < 1024) return '${mb.toStringAsFixed(1)} MB';
    return '${(mb / 1024).toStringAsFixed(2)} GB';
  }

  String _formatSpeed(num bytesPerSecond) {
    if (bytesPerSecond <= 0) return '';
    if (bytesPerSecond < 1024) return '${bytesPerSecond.round()} B/s';
    final kb = bytesPerSecond / 1024;
    if (kb < 1024) return '${kb.toStringAsFixed(1)} KB/s';
    final mb = kb / 1024;
    if (mb < 1024) return '${mb.toStringAsFixed(1)} MB/s';
    return '${(mb / 1024).toStringAsFixed(2)} GB/s';
  }

  Widget _buildTransferCard() {
    final cs = Theme.of(context).colorScheme;
    final transfer = _transfer!;
    final isReceive = transfer['direction'] == 'receive';
    final status = '${transfer['status'] ?? 'running'}';
    final speed = (transfer['speed'] as num?)?.toDouble() ?? 0;
    final currentSize = (transfer['currentSize'] as num?)?.toDouble() ?? 0;
    final totalSize = (transfer['totalSize'] as num?)?.toDouble() ?? 0;
    final fallbackProgress =
        ((transfer['progress'] as num?)?.toDouble() ?? 0).clamp(0, 100) / 100;
    final progress = totalSize > 0
        ? (currentSize / totalSize).clamp(0.0, 1.0)
        : fallbackProgress;
    final fileName = '${transfer['fileName'] ?? '文件'}';
    final fileCount = (transfer['fileCount'] as num?)?.toInt() ?? 1;
    final statusText = switch (status) {
      'running' => isReceive ? '接收中' : '发送中',
      'pending' => '等待连接',
      'waitingPeerConfirm' => '等待对方确认',
      _ => status,
    };
    final sizeText = totalSize > 0
        ? '${_formatBytes(currentSize)} / ${_formatBytes(totalSize)}'
        : (currentSize > 0 ? _formatBytes(currentSize) : '');
    final countText = fileCount > 1 ? ' · $fileCount 个文件' : '';
    final speedText = speed > 0 ? ' · ${_formatSpeed(speed)}' : '';
    return _card(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              _iconTile(
                isReceive ? Icons.download_rounded : Icons.upload_rounded,
                background: cs.primaryContainer,
                foreground: cs.onPrimaryContainer,
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '${isReceive ? '正在接收' : '正在发送'} · $fileName',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 14.5,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '$statusText · ${(progress * 100).round()}%$speedText$countText'
                      '${sizeText.isEmpty ? '' : ' · $sizeText'}',
                      style: TextStyle(
                        fontSize: 12,
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
              if (!isReceive)
                IconButton(
                  tooltip: '取消传输',
                  icon: const Icon(Icons.close, size: 18),
                  onPressed: _busy
                      ? null
                      : () => _call(
                          'transfer.cancel',
                          {},
                          successMessage: '已取消传输',
                        ),
                ),
            ],
          ),
          const SizedBox(height: 10),
          ClipRRect(
            borderRadius: BorderRadius.circular(4),
            child: LinearProgressIndicator(
              value: totalSize > 0 || fallbackProgress > 0 ? progress : null,
              minHeight: 6,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildActionsRow(Map<String, dynamic>? selected) {
    return Wrap(
      spacing: 8,
      runSpacing: 8,
      alignment: WrapAlignment.center,
      children: [
        OutlinedButton.icon(
          onPressed: _busy ? null : () => _showSendDialog(selected),
          icon: const Icon(Icons.send_outlined, size: 18),
          label: const Text('发送文件'),
        ),
        OutlinedButton.icon(
          onPressed: _busy ? null : _showDeviceNameDialog,
          icon: const Icon(Icons.edit_outlined, size: 18),
          label: const Text('设备名称'),
        ),
        OutlinedButton.icon(
          onPressed: _busy ? null : _showDeviceTypeDialog,
          icon: const Icon(Icons.devices_outlined, size: 18),
          label: const Text('设备类型'),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final selected = _devices.where((d) => d['selected'] == true).firstOrNull;
    final clipboardEnabled = _clipboardState?['enabled'] == true;
    final transferRunning =
        _transfer != null &&
        !const [
          'completed',
          'failed',
          'cancelled',
          'rejected',
        ].contains(_transfer!['status']);
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        elevation: 0,
        scrolledUnderElevation: 0,
        titleSpacing: 20,
        title: Row(
          children: [
            Container(
              width: 32,
              height: 32,
              decoration: BoxDecoration(
                color: cs.primary,
                borderRadius: BorderRadius.circular(9),
              ),
              child: Icon(
                Icons.devices_other_rounded,
                size: 19,
                color: cs.onPrimary,
              ),
            ),
            const SizedBox(width: 10),
            const Text(
              'HyperConnect',
              style: TextStyle(fontSize: 18, fontWeight: FontWeight.w600),
            ),
          ],
        ),
        actions: [
          IconButton(
            tooltip: '设置',
            icon: const Icon(Icons.settings_outlined),
            onPressed: _showSettingsDialog,
          ),
          IconButton(
            tooltip: _connected ? '诊断信息 · 后台服务已连接' : '诊断信息 · 后台服务未连接',
            onPressed: _showDiagnostics,
            icon: Stack(
              clipBehavior: Clip.none,
              children: [
                const Icon(Icons.monitor_heart_outlined),
                Positioned(
                  right: -1,
                  top: -1,
                  child: Container(
                    width: 9,
                    height: 9,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: _connected ? Colors.green : Colors.orange,
                      border: Border.all(
                        color: Theme.of(context).colorScheme.surface,
                        width: 1.5,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
        ],
      ),
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 680),
          child: ListView(
            padding: const EdgeInsets.fromLTRB(20, 8, 20, 28),
            children: [
              if (!_connected) ...[
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 10,
                  ),
                  decoration: BoxDecoration(
                    color: Colors.orange.withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: const Text(
                    '正在连接后台服务…',
                    style: TextStyle(fontSize: 12.5),
                  ),
                ),
                const SizedBox(height: 12),
              ],
              _buildAccountCard(),
              const SizedBox(height: 16),
              _buildDevicesCard(_devices),
              const SizedBox(height: 16),
              _buildLanPeersCard(_lanPeers),
              const SizedBox(height: 16),
              _buildClipboardCard(clipboardEnabled),
              if (transferRunning) ...[
                const SizedBox(height: 16),
                _buildTransferCard(),
              ],
              const SizedBox(height: 18),
              _buildActionsRow(selected),
            ],
          ),
        ),
      ),
    );
  }
}

class SendFilesDialog extends StatefulWidget {
  final String deviceName;
  const SendFilesDialog({super.key, required this.deviceName});

  @override
  State<SendFilesDialog> createState() => _SendFilesDialogState();
}

class _SendFilesDialogState extends State<SendFilesDialog> {
  static const MethodChannel _dropChannel = MethodChannel(
    'hyperconnect_flutter/drop',
  );
  final List<String> _paths = [];
  bool _dragging = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    if (Platform.isLinux) {
      _dropChannel.setMethodCallHandler(_onNativeDrop);
    }
  }

  @override
  void dispose() {
    if (Platform.isLinux) {
      _dropChannel.setMethodCallHandler(null);
    }
    super.dispose();
  }

  Future<void> _onNativeDrop(MethodCall call) async {
    if (!mounted) return;
    if (call.method == 'hover') {
      setState(() => _dragging = call.arguments == true);
    } else if (call.method == 'drop') {
      final list =
          (call.arguments as List?)?.whereType<String>().toList() ??
          const <String>[];
      if (!mounted) return;
      setState(() => _dragging = false);
      logLine('[hyperconnect] native drop paths: $list');
      _addPaths(list);
    }
  }

  String? _normalizeDropPath(String raw) {
    var value = raw.trim();
    if (value.isEmpty || value.startsWith('#')) return null;
    if (value == 'copy' || value == 'cut') return null;
    if (value.length >= 2 && value.startsWith('"') && value.endsWith('"')) {
      value = value.substring(1, value.length - 1).trim();
    }
    if (value.isEmpty) return null;
    if (value.startsWith('file://')) {
      try {
        final uri = Uri.parse(value);
        if (uri.host.isEmpty || uri.host == 'localhost') {
          return Uri.decodeComponent(uri.path);
        }
        return uri.toFilePath();
      } catch (_) {
        return null;
      }
    }
    if (value.startsWith('/') || RegExp(r'^[A-Za-z]:[\\/]').hasMatch(value)) {
      return value;
    }
    return null;
  }

  void _handleDrop(DropDoneDetails detail) {
    final candidates = <String>[];
    for (final item in detail.files) {
      final normalized = _normalizeDropPath(item.path);
      if (normalized != null) candidates.add(normalized);
    }
    final raw = detail.rawText;
    if (raw != null && raw.isNotEmpty) {
      for (final line in const LineSplitter().convert(raw)) {
        final normalized = _normalizeDropPath(line);
        if (normalized != null && !candidates.contains(normalized)) {
          candidates.add(normalized);
        }
      }
    }
    logLine(
      '[hyperconnect] drop candidates: ${detail.files.map((f) => f.path).toList()} raw=${raw ?? ''}',
    );
    _addPaths(candidates);
  }

  void _addPaths(Iterable<String> paths) {
    final added = <String>[];
    var sawDirectory = false;
    var sawInvalid = false;
    for (final raw in paths) {
      final path = _normalizeDropPath(raw);
      if (path == null || _paths.contains(path)) continue;
      try {
        final type = FileSystemEntity.typeSync(path, followLinks: true);
        if (type == FileSystemEntityType.file) {
          _paths.add(path);
          added.add(path);
        } else if (type == FileSystemEntityType.directory) {
          sawDirectory = true;
        } else {
          sawInvalid = true;
        }
      } catch (_) {
        sawInvalid = true;
      }
    }
    if (!mounted) return;
    setState(() {
      if (added.isNotEmpty) {
        _error = null;
      } else if (sawDirectory) {
        _error = '暂不支持发送文件夹，请拖入或选择文件';
      } else if (sawInvalid || paths.isNotEmpty) {
        _error = '无法识别拖入的内容，请点击方框选择文件';
      } else {
        _error = '未识别到文件，请点击方框选择';
      }
    });
  }

  Future<void> _pickFiles() async {
    try {
      final files = await openFiles();
      if (!mounted) return;
      _addPaths(files.map((f) => f.path));
    } catch (e) {
      if (mounted) setState(() => _error = '打开文件选择器失败：$e');
    }
  }

  void _removePath(String path) {
    setState(() {
      _paths.remove(path);
      if (_paths.isEmpty) _error = null;
    });
  }

  String _baseName(String path) {
    final parts = path.split(RegExp(r'[\\/]'));
    return parts.isEmpty || parts.last.isEmpty ? path : parts.last;
  }

  String _formatFileSize(int bytes) {
    if (bytes < 1024) return '$bytes B';
    final kb = bytes / 1024;
    if (kb < 1024) return '${kb.toStringAsFixed(1)} KB';
    final mb = kb / 1024;
    if (mb < 1024) return '${mb.toStringAsFixed(1)} MB';
    return '${(mb / 1024).toStringAsFixed(2)} GB';
  }

  String _fileMeta(String path) {
    try {
      final size = File(path).lengthSync();
      final parent = File(path).parent.path;
      return '${_formatFileSize(size)} · $parent';
    } catch (_) {
      return path;
    }
  }

  Widget _buildDropZone(ColorScheme cs) {
    final active = _dragging;
    final borderColor = active ? cs.primary : cs.outlineVariant;
    final background = active
        ? cs.primary.withValues(alpha: 0.06)
        : const Color(0xFFFAFBFC);
    final zone = GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: _pickFiles,
      child: CustomPaint(
        foregroundPainter: _DashedBorderPainter(
          color: borderColor,
          strokeWidth: active ? 2 : 1.5,
          radius: 14,
        ),
        child: Container(
          height: 170,
          width: double.infinity,
          decoration: BoxDecoration(
            color: background,
            borderRadius: BorderRadius.circular(14),
          ),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(
                active
                    ? Icons.file_download_outlined
                    : Icons.cloud_upload_outlined,
                size: 38,
                color: active ? cs.primary : cs.onSurfaceVariant,
              ),
              const SizedBox(height: 8),
              Text(
                active ? '松开以添加文件' : '拖入文件到这里，或点击选择文件',
                style: TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w500,
                  color: active ? cs.primary : cs.onSurface,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                '支持一次选择或拖入多个文件',
                style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
              ),
            ],
          ),
        ),
      ),
    );
    if (Platform.isLinux) return zone;
    return DropTarget(
      onDragEntered: (_) {
        if (mounted) setState(() => _dragging = true);
      },
      onDragExited: (_) {
        if (mounted) setState(() => _dragging = false);
      },
      onDragDone: (detail) {
        if (!mounted) return;
        setState(() => _dragging = false);
        _handleDrop(detail);
      },
      child: zone,
    );
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return AlertDialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
      title: const Text('发送文件'),
      content: SizedBox(
        width: 420,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '发送到 ${widget.deviceName}',
              style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant),
            ),
            const SizedBox(height: 10),
            _buildDropZone(cs),
            if (_error != null) ...[
              const SizedBox(height: 8),
              Text(_error!, style: TextStyle(fontSize: 12, color: cs.error)),
            ],
            if (_paths.isNotEmpty) ...[
              const SizedBox(height: 12),
              Row(
                children: [
                  Text(
                    '已选择 ${_paths.length} 个文件',
                    style: const TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const Spacer(),
                  TextButton(
                    onPressed: () => setState(() {
                      _paths.clear();
                      _error = null;
                    }),
                    child: const Text('清空'),
                  ),
                ],
              ),
              ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 170),
                child: SingleChildScrollView(
                  child: Column(
                    children: [
                      for (final path in _paths)
                        Row(
                          children: [
                            Icon(
                              Icons.insert_drive_file_outlined,
                              size: 20,
                              color: cs.onSurfaceVariant,
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    _baseName(path),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(fontSize: 13),
                                  ),
                                  Text(
                                    _fileMeta(path),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 11,
                                      color: cs.onSurfaceVariant,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            IconButton(
                              tooltip: '移除',
                              visualDensity: VisualDensity.compact,
                              icon: const Icon(Icons.close, size: 16),
                              onPressed: () => _removePath(path),
                            ),
                          ],
                        ),
                    ],
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton.icon(
          onPressed: _paths.isEmpty
              ? null
              : () => Navigator.of(context).pop(List<String>.from(_paths)),
          icon: const Icon(Icons.send_outlined, size: 18),
          label: Text(_paths.isEmpty ? '发送' : '发送 ${_paths.length} 个文件'),
        ),
      ],
    );
  }
}

class _DashedBorderPainter extends CustomPainter {
  final Color color;
  final double strokeWidth;
  final double radius;
  static const double dashLength = 6;
  static const double gapLength = 4;

  const _DashedBorderPainter({
    required this.color,
    this.strokeWidth = 1.5,
    this.radius = 14,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth
      ..strokeCap = StrokeCap.round;
    final rect = (Offset.zero & size).deflate(strokeWidth / 2);
    final path = Path()
      ..addRRect(RRect.fromRectAndRadius(rect, Radius.circular(radius)));
    for (final metric in path.computeMetrics()) {
      var distance = 0.0;
      while (distance < metric.length) {
        final end = math.min(distance + dashLength, metric.length);
        canvas.drawPath(metric.extractPath(distance, end), paint);
        distance = end + gapLength;
      }
    }
  }

  @override
  bool shouldRepaint(covariant _DashedBorderPainter oldDelegate) {
    return oldDelegate.color != color ||
        oldDelegate.strokeWidth != strokeWidth ||
        oldDelegate.radius != radius;
  }
}

class QrLoginDialog extends StatefulWidget {
  final RpcClient client;
  const QrLoginDialog({super.key, required this.client});

  @override
  State<QrLoginDialog> createState() => _QrLoginDialogState();
}

class _QrLoginDialogState extends State<QrLoginDialog> {
  String? _sessionId;
  Uint8List? _image;
  String? _loginUrl;
  String? _tips;
  String _status = '正在生成二维码…';
  String? _error;
  bool _expired = false;
  bool _busy = false;
  bool _cancelled = false;
  bool _polling = false;

  @override
  void initState() {
    super.initState();
    _start();
  }

  Future<void> _start() async {
    setState(() {
      _busy = true;
      _error = null;
      _expired = false;
      _image = null;
      _status = '正在生成二维码…';
    });
    try {
      final r = await widget.client.call('account.qrStart') as Map;
      if (!mounted) return;
      final sid = r['sessionId'] as String?;
      final b64 = r['qrImageBase64'] as String?;
      if (sid == null || b64 == null) {
        throw StateError('二维码响应不完整');
      }
      setState(() {
        _sessionId = sid;
        _image = base64Decode(b64);
        _loginUrl = r['loginUrl'] as String?;
        _tips = r['tips'] as String?;
        _status = '请使用小米手机或平板打开「设置 → 小米账号 → 扫一扫」扫描二维码并确认登录';
        _busy = false;
      });
      _poll(sid);
    } catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = '获取二维码失败: $e';
          _status = '';
        });
      }
    }
  }

  Future<void> _poll(String sid) async {
    if (_polling) return;
    _polling = true;
    while (mounted && !_cancelled && _sessionId == sid) {
      try {
        final r = await widget.client.call('account.qrPoll', {
          'sessionId': sid,
        });
        if (!mounted || _cancelled) break;
        final map = r is Map
            ? Map<String, dynamic>.from(r)
            : <String, dynamic>{};
        final status = map['status']?.toString();
        if (status == 'confirmed') {
          _polling = false;
          if (mounted) Navigator.of(context).pop(true);
          return;
        }
        if (status == 'expired') {
          if (mounted) {
            setState(() {
              _expired = true;
              _status = '二维码已过期，请刷新重新获取';
            });
          }
        } else if (status == 'cancelled') {
          break;
        } else if (status == 'error') {
          if (mounted) {
            setState(() {
              _error = map['message']?.toString() ?? '登录失败';
              _status = '';
            });
          }
        } else {
          if (mounted && _status != '等待扫码并确认…') {
            setState(() => _status = '等待扫码并确认…');
          }
        }
      } catch (e) {
        if (!mounted || _cancelled) break;
        setState(() => _error = '轮询失败: $e');
      }
      if (!mounted || _expired || _error != null) break;
      await Future<void>.delayed(const Duration(milliseconds: 300));
    }
    _polling = false;
  }

  void _cancel() {
    _cancelled = true;
    final sid = _sessionId;
    if (sid != null) {
      widget.client
          .call('account.qrCancel', {'sessionId': sid})
          .catchError((_) => null);
    }
  }

  @override
  void dispose() {
    _cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final canRefresh = _expired || _error != null;
    return AlertDialog(
      title: const Row(
        children: [Icon(Icons.qr_code_2), SizedBox(width: 8), Text('扫码登录小米账号')],
      ),
      content: SizedBox(
        width: 380,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (_image != null)
                Container(
                  color: Colors.white,
                  padding: const EdgeInsets.all(8),
                  child: Image.memory(
                    _image!,
                    width: 240,
                    height: 240,
                    gaplessPlayback: true,
                  ),
                ),
              if (_busy)
                const Padding(
                  padding: EdgeInsets.all(12),
                  child: LinearProgressIndicator(),
                ),
              if (_status.isNotEmpty) ...[
                const SizedBox(height: 10),
                Text(_status, textAlign: TextAlign.center),
              ],
              if (_error != null) ...[
                const SizedBox(height: 8),
                SelectableText(
                  _error!,
                  style: const TextStyle(color: Colors.red),
                ),
              ],
              if (_tips != null && _tips!.isNotEmpty) ...[
                const SizedBox(height: 8),
                Text(
                  _tips!,
                  style: const TextStyle(fontSize: 12, color: Colors.grey),
                ),
              ],
              if (_loginUrl != null && _loginUrl!.isNotEmpty) ...[
                const SizedBox(height: 8),
                Row(
                  children: [
                    const Text('备用链接: ', style: TextStyle(fontSize: 12)),
                    Expanded(
                      child: SelectableText(
                        _loginUrl!,
                        maxLines: 2,
                        style: const TextStyle(fontSize: 11),
                      ),
                    ),
                    IconButton(
                      tooltip: '复制链接',
                      icon: const Icon(Icons.copy, size: 16),
                      onPressed: () {
                        Clipboard.setData(ClipboardData(text: _loginUrl!));
                      },
                    ),
                  ],
                ),
              ],
            ],
          ),
        ),
      ),
      actions: [
        if (canRefresh)
          TextButton(
            onPressed: _busy ? null : _start,
            child: const Text('刷新二维码'),
          ),
        TextButton(
          onPressed: () {
            _cancel();
            Navigator.of(context).pop(false);
          },
          child: const Text('关闭'),
        ),
      ],
    );
  }
}
