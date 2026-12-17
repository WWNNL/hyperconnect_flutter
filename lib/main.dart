import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform;
import 'dart:typed_data';

import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:material_ui/material_ui.dart';

import 'src/clipboard/gtk_clipboard_backend.dart';
import 'src/clipboard/macos_clipboard_backend.dart';
import 'src/clipboard/windows_clipboard_backend.dart';
import 'src/runtime.dart';
import 'src/rpc/rpc_client.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final runtime = AppRuntime(
    clipboardBackend: Platform.isMacOS
        ? MacClipboardBackend()
        : Platform.isWindows
        ? WindowsClipboardBackend()
        : GtkClipboardBackend(),
  );
  await runtime.start();
  runApp(HyperConnectApp(runtime: runtime));
}

class HyperConnectApp extends StatelessWidget {
  final AppRuntime runtime;
  const HyperConnectApp({super.key, required this.runtime});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'HyperConnect Flutter',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorSchemeSeed: const Color(0xFF2F6BFF),
        useMaterial3: true,
        scaffoldBackgroundColor: const Color(0xFFF6F7F9),
      ),
      home: RuntimePage(runtime: runtime),
    );
  }
}

class RuntimePage extends StatefulWidget {
  final AppRuntime runtime;
  const RuntimePage({super.key, required this.runtime});

  @override
  State<RuntimePage> createState() => _RuntimePageState();
}

class _RuntimePageState extends State<RuntimePage> {
  RpcClient? _client;
  StreamSubscription<Map<String, dynamic>>? _eventSub;
  Timer? _pollTimer;
  Timer? _retryTimer;
  final List<String> _log = [];

  Map<String, dynamic>? _status;
  Map<String, dynamic>? _account;
  List<Map<String, dynamic>> _devices = [];
  Map<String, dynamic>? _hints;
  Map<String, dynamic>? _clipboardState;
  Map<String, dynamic>? _transfer;
  bool _busy = false;
  bool _connected = false;

  final _userId = TextEditingController();
  final _passToken = TextEditingController();
  final _nickName = TextEditingController();
  final _filePaths = TextEditingController();
  final _pairTarget = TextEditingController();
  final _pairCode = TextEditingController();

  @override
  void initState() {
    super.initState();
    _connect();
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
      } else if (method == 'transfer.progress' && params is Map) {
        _transfer = Map<String, dynamic>.from(params);
        final status = _transfer?['status'];
        if (status == 'completed' ||
            status == 'failed' ||
            status == 'cancelled' ||
            status == 'rejected') {
          final name = _transfer?['fileName']?.toString() ?? '';
          finishedMessage = status == 'completed'
              ? '传输完成${name.isEmpty ? '' : '：$name'}'
              : '传输结束${name.isEmpty ? '' : '：$name'}（$status）';
        }
      }
    });
    if (finishedMessage.isNotEmpty) _toast(finishedMessage);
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
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('发送文件'),
        content: SizedBox(
          width: 420,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('发送到 ${selected['name']}'),
              const SizedBox(height: 10),
              _field(_filePaths, '文件绝对路径（每行一个，或用逗号分隔）', maxLines: 3),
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
            child: const Text('发送'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    final paths = _filePaths.text
        .split(RegExp(r'[\n,]'))
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .toList();
    if (paths.isEmpty) {
      _toast('请输入至少一个文件路径');
      return;
    }
    await _call('transfer.send', {
      'deviceId': selected['id'],
      'filePaths': paths,
    }, successMessage: '已开始发送 ${paths.length} 个文件');
  }

  Future<void> _submitPairing(String target, String code) async {
    final result = await _call('pairing.submit', {
      'target': target,
      'pairCode': code,
    }, silentSuccess: true);
    if (result is Map) {
      final ok = result['ok'] == true;
      final message = result['message']?.toString();
      _toast(
        message != null && message.isNotEmpty
            ? message
            : (ok ? '配对成功' : '配对失败'),
      );
    }
  }

  Future<void> _showPairingDialog() async {
    await showDialog<void>(
      context: context,
      builder: (ctx) {
        return StatefulBuilder(
          builder: (ctx, setDialogState) {
            final cs = Theme.of(ctx).colorScheme;
            final hints = _hints;
            final pairingAddrs =
                (hints?['pairingAddrs'] as List?)
                    ?.whereType<Object>()
                    .toList() ??
                const [];
            final candidateIps =
                (hints?['candidateIps'] as List?)
                    ?.whereType<Object>()
                    .toList() ??
                const [];
            return AlertDialog(
              title: const Text('无线 ADB 配对'),
              content: SizedBox(
                width: 420,
                child: SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '在手机「开发者选项 → 无线调试」中查看 IP、端口和配对码',
                        style: TextStyle(
                          fontSize: 12.5,
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                      const SizedBox(height: 12),
                      _field(_pairTarget, '手机 IP 或 IP:配对端口'),
                      const SizedBox(height: 10),
                      _field(_pairCode, '6 位配对码（可选）'),
                      const SizedBox(height: 10),
                      OutlinedButton.icon(
                        onPressed: _busy
                            ? null
                            : () async {
                                final result = await _call(
                                  'pairing.getHints',
                                  {},
                                  silentSuccess: true,
                                );
                                if (result is Map && mounted) {
                                  setState(() {
                                    _hints = Map<String, dynamic>.from(result);
                                  });
                                  setDialogState(() {});
                                }
                              },
                        icon: const Icon(Icons.search, size: 16),
                        label: const Text('获取配对提示'),
                      ),
                      if (hints != null) ...[
                        const SizedBox(height: 10),
                        Text(
                          'ADB 状态：${hints['adbReady'] == true ? '已就绪' : '未就绪'}',
                          style: const TextStyle(fontSize: 12.5),
                        ),
                        if (pairingAddrs.isNotEmpty)
                          Padding(
                            padding: const EdgeInsets.only(top: 4),
                            child: Text(
                              '可用配对地址：${pairingAddrs.join('、')}',
                              style: const TextStyle(fontSize: 12.5),
                            ),
                          ),
                        if (candidateIps.isNotEmpty) ...[
                          const SizedBox(height: 8),
                          Wrap(
                            spacing: 6,
                            runSpacing: 6,
                            children: [
                              for (final ip in candidateIps)
                                ActionChip(
                                  label: Text('$ip'),
                                  onPressed: () {
                                    _pairTarget.text = ip.toString();
                                    setDialogState(() {});
                                  },
                                ),
                            ],
                          ),
                        ],
                      ],
                    ],
                  ),
                ),
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.of(ctx).pop(),
                  child: const Text('关闭'),
                ),
                FilledButton(
                  onPressed: _busy
                      ? null
                      : () {
                          final target = _pairTarget.text.trim();
                          if (target.isEmpty) {
                            _toast('请输入手机 IP 或地址');
                            return;
                          }
                          Navigator.of(ctx).pop();
                          _submitPairing(target, _pairCode.text.trim());
                        },
                  child: const Text('配对 / 探测'),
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
      'Socket: ${widget.runtime.socketPath}',
      '账号: ${account?['loggedIn'] == true ? '已登录' : '未登录'} · '
          '证书${account?['certsReady'] == true ? '已就绪' : '未就绪'}',
      if (account?['certsError'] != null) '证书错误: ${account?['certsError']}',
      '剪贴板: ${_clipboardState?['enabled'] == true ? '开启' : '关闭'} '
          '(${_clipboardState?['backend'] ?? '?'})',
      '设备: ${_devices.length} 台 · ADB 就绪: ${supervisor?['adbReady'] ?? false}',
      '数据目录: ${_status?['dataDir'] ?? widget.runtime.dataDir}',
      '接收目录: ${_status?['receiveDirectory'] ?? widget.runtime.receiveDir}',
      '',
      '最近事件:',
      if (_log.isEmpty) '  暂无事件' else ..._log.take(10).map((l) => '  $l'),
    ];
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('诊断信息'),
        content: SizedBox(
          width: 520,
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
    _eventSub?.cancel();
    _client?.close();
    _userId.dispose();
    _passToken.dispose();
    _nickName.dispose();
    _filePaths.dispose();
    _pairTarget.dispose();
    _pairCode.dispose();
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

  Widget _buildTransferCard() {
    final cs = Theme.of(context).colorScheme;
    final transfer = _transfer!;
    final progress =
        ((transfer['progress'] as num?)?.toDouble() ?? 0).clamp(0, 100) / 100;
    final fileName = '${transfer['fileName'] ?? '文件'}';
    final status = '${transfer['status'] ?? 'running'}';
    return _card(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              _iconTile(
                Icons.swap_horiz,
                background: cs.primaryContainer,
                foreground: cs.onPrimaryContainer,
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '正在传输 · $fileName',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 14.5,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '$status · ${(progress * 100).round()}%',
                      style: TextStyle(
                        fontSize: 12,
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
              IconButton(
                tooltip: '取消传输',
                icon: const Icon(Icons.close, size: 18),
                onPressed: _busy
                    ? null
                    : () =>
                          _call('transfer.cancel', {}, successMessage: '已取消传输'),
              ),
            ],
          ),
          const SizedBox(height: 10),
          ClipRRect(
            borderRadius: BorderRadius.circular(4),
            child: LinearProgressIndicator(
              value: progress <= 0 ? null : progress,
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
          onPressed: _busy ? null : _showPairingDialog,
          icon: const Icon(Icons.wifi_tethering, size: 18),
          label: const Text('无线 ADB 配对'),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final selected = _devices.where((d) => d['selected'] == true).firstOrNull;
    final clipboardEnabled = _clipboardState?['enabled'] == true;
    final transferRunning =
        _transfer != null && _transfer!['status'] != 'completed';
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
          Padding(
            padding: const EdgeInsets.only(right: 2),
            child: Tooltip(
              message: _connected ? '后台服务已连接' : '后台服务未连接',
              child: Container(
                width: 9,
                height: 9,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: _connected ? Colors.green : Colors.orange,
                ),
              ),
            ),
          ),
          IconButton(
            tooltip: '诊断信息',
            icon: const Icon(Icons.monitor_heart_outlined),
            onPressed: _showDiagnostics,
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
        width: 420,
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
