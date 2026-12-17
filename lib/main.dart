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
      theme: ThemeData(colorSchemeSeed: Colors.blue, useMaterial3: true),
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
  final List<String> _log = [];

  Map<String, dynamic>? _status;
  Map<String, dynamic>? _account;
  List<Map<String, dynamic>> _devices = [];
  Map<String, dynamic>? _hints;
  Map<String, dynamic>? _clipboardState;
  Map<String, dynamic>? _transfer;
  String? _message;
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
    try {
      final client = await RpcClient.connect(widget.runtime.socketPath);
      _client = client;
      _connected = true;
      _eventSub = client.events.listen(_onEvent);
      await _refreshAll();
      _pollTimer = Timer.periodic(const Duration(seconds: 2), (_) => _refreshAll(silent: true));
    } catch (e) {
      if (mounted) setState(() => _message = 'RPC 连接失败: $e');
    }
  }

  void _onEvent(Map<String, dynamic> event) {
    final method = event['method'] as String? ?? '';
    final params = event['params'];
    if (!mounted) return;
    setState(() {
      _log.insert(0, '$method ${params is Map ? params.toString() : ''}');
      if (_log.length > 40) _log.removeLast();
      if (method == 'device.listChanged' && params is Map) {
        final list = params['devices'];
        if (list is List) {
          _devices = [for (final d in list) Map<String, dynamic>.from(d as Map)];
        }
      } else if (method == 'account.statusChanged' && params is Map) {
        _account = Map<String, dynamic>.from(params);
      } else if (method == 'clipboard.stateChanged' && params is Map) {
        _clipboardState = {...?_clipboardState, ...Map<String, dynamic>.from(params)};
      } else if (method == 'transfer.progress' && params is Map) {
        _transfer = Map<String, dynamic>.from(params);
        final status = _transfer?['status'];
        if (status == 'completed' || status == 'failed' || status == 'cancelled' || status == 'rejected') {
          _message = '传输${status == 'completed' ? '完成' : '结束'}：${_transfer?['fileName'] ?? ''} (${status})';
        }
      } else if (method == 'pairing.result' && params is Map) {
        _message = params['message']?.toString();
      }
    });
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
        _devices = [if (list is List) for (final d in list) Map<String, dynamic>.from(d as Map)];
        _clipboardState = Map<String, dynamic>.from(clipboard as Map);
        final t = Map<String, dynamic>.from(transfer as Map);
        if (t['running'] == true) {
          _transfer = {...?_transfer, ...t};
        } else if (_transfer?['status'] != 'completed' && _transfer?['status'] != 'failed') {
          _transfer = null;
        }
      });
    } catch (e) {
      if (!silent && mounted) setState(() => _message = '刷新状态失败: $e');
    }
  }

  Future<void> _call(String method, Map<String, dynamic> params) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final result = await _client?.call(method, params);
      if (mounted) setState(() => _message = '$method → $result');
      await _refreshAll();
    } catch (e) {
      if (mounted) setState(() => _message = '$method 失败: $e');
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
      await _refreshAll();
      final uid = _account?['userId'];
      if (uid is String) _userId.text = uid;
      if (mounted) {
        setState(() => _message = '扫码登录成功，证书状态：${_account?['certsReady'] == true ? '已就绪' : (_account?['certsError'] ?? '申请中/失败')}');
      }
    }
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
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

  Widget _section(String title, List<Widget> children) {
    return Card(
      margin: const EdgeInsets.only(bottom: 12),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(title, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
            const SizedBox(height: 8),
            ...children,
          ],
        ),
      ),
    );
  }

  Widget _field(TextEditingController controller, String label, {bool obscure = false, int maxLines = 1}) {
    return TextField(
      controller: controller,
      obscureText: obscure,
      maxLines: maxLines,
      decoration: InputDecoration(labelText: label, border: const OutlineInputBorder(), isDense: true),
    );
  }

  @override
  Widget build(BuildContext context) {
    final selected = _devices.where((d) => d['selected'] == true).firstOrNull;
    final account = _account;
    final supervisor = _status?['supervisor'] is Map ? _status!['supervisor'] as Map : null;
    final clipboardEnabled = _clipboardState?['enabled'] == true;
    final transferRunning = _transfer != null && _transfer!['status'] != 'completed' && _transfer!['status'] != 'failed';
    return Scaffold(
      appBar: AppBar(
        title: const Text('小米互联 · HyperConnect Flutter'),
        actions: [
          Padding(
            padding: const EdgeInsets.only(right: 12),
            child: Chip(
              label: Text(_connected ? 'RPC 已连接' : 'RPC 未连接'),
              visualDensity: VisualDensity.compact,
            ),
          ),
        ],
      ),
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 1100),
          child: ListView(
            padding: const EdgeInsets.all(12),
            children: [
              _section('概览', [
                SelectableText(
                  'Socket: ${widget.runtime.socketPath}\n'
                  '数据目录: ${_status?['dataDir'] ?? widget.runtime.dataDir}\n'
                  '接收目录: ${_status?['receiveDirectory'] ?? widget.runtime.receiveDir}\n'
                  '设备数: ${_devices.length}    ADB 就绪: ${supervisor?['adbReady'] ?? false}\n'
                  '剪贴板: ${_clipboardState?['backend'] ?? '?'} / ${clipboardEnabled ? '开启' : '关闭'}',
                ),
                if (_message != null) ...[
                  const SizedBox(height: 8),
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(8),
                    color: Colors.blue.withValues(alpha: 0.08),
                    child: SelectableText(_message!),
                  ),
                ],
              ]),
              _section('账号与证书', [
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    SizedBox(width: 220, child: _field(_userId, '小米 userId')),
                    SizedBox(width: 260, child: _field(_passToken, 'passToken', obscure: true)),
                    SizedBox(width: 180, child: _field(_nickName, '昵称（可选）')),
                  ],
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  children: [
                    ElevatedButton(
                      onPressed: _busy
                          ? null
                          : () => _call('account.sync', {
                                'loggedIn': true,
                                'userId': _userId.text.trim(),
                                'passToken': _passToken.text.trim(),
                                if (_nickName.text.trim().isNotEmpty) 'nickName': _nickName.text.trim(),
                              }),
                      child: const Text('同步账号 / 申请证书'),
                    ),
                    OutlinedButton(
                      onPressed: _busy ? null : () => _call('account.logout', {}),
                      child: const Text('退出登录'),
                    ),
                    OutlinedButton(
                      onPressed: _busy ? null : () => _call('account.refreshCertificates', {}),
                      child: const Text('刷新证书'),
                    ),
                    FilledButton.icon(
                      onPressed: _busy ? null : _openQrLogin,
                      icon: const Icon(Icons.qr_code_2),
                      label: const Text('扫码登录'),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Text(
                  account == null
                      ? '状态未知'
                      : '已登录: ${account['loggedIn']} | 证书就绪: ${account['certsReady']} | '
                          'userId: ${account['userId'] ?? '-'} | 错误: ${account['certsError'] ?? '无'}',
                ),
              ]),
              _section('设备', [
                Row(
                  children: [
                    Expanded(
                      child: Text(_devices.isEmpty
                          ? '暂无设备（确保手机与电脑同局域网、同一小米账号并开启互传/剪贴板）'
                          : '点击设备卡片选中目标设备'),
                    ),
                    TextButton(
                      onPressed: _busy ? null : () => _call('device.refreshDiscovery', {}),
                      child: const Text('刷新发现'),
                    ),
                  ],
                ),
                for (final d in _devices)
                  Card(
                    color: d['selected'] == true ? Colors.blue.withValues(alpha: 0.12) : null,
                    child: ListTile(
                      dense: true,
                      leading: Icon(d['type'] == 'phone' ? Icons.smartphone : Icons.computer),
                      title: Text('${d['name']}  (${d['type']})   ${d['selected'] == true ? '★ 已选中' : ''}'),
                      subtitle: Text(
                        '${d['statusLabel']}  |  adbReady=${d['adbReady']}  |  ${d['addr']}\n'
                        'id=${d['id']}  文件互传=${d['capabilities']?['fileTransfer']}  剪贴板=${d['capabilities']?['clipboard']}',
                      ),
                      isThreeLine: true,
                      onTap: () => _call('device.select', {'deviceId': d['id']}),
                      trailing: IconButton(
                        tooltip: '移除缓存设备',
                        icon: const Icon(Icons.delete_outline),
                        onPressed: () => _call('device.remove', {'deviceId': d['id']}),
                      ),
                    ),
                  ),
              ]),
              _section('小米互传', [
                Text('发送目标: ${selected == null ? '未选择（请先发现并选中设备）' : '${selected['name']} (${selected['id']})'}'),
                const SizedBox(height: 8),
                _field(_filePaths, '要发送的文件绝对路径（多个用逗号分隔）'),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  children: [
                    ElevatedButton(
                      onPressed: selected == null || _busy
                          ? null
                          : () => _call('transfer.send', {
                                'deviceId': selected['id'],
                                'filePaths': _filePaths.text
                                    .split(',')
                                    .map((s) => s.trim())
                                    .where((s) => s.isNotEmpty)
                                    .toList(),
                              }),
                      child: const Text('发送文件'),
                    ),
                    OutlinedButton(
                      onPressed: _busy ? null : () => _call('transfer.cancel', {}),
                      child: const Text('取消传输'),
                    ),
                  ],
                ),
                if (transferRunning) ...[
                  const SizedBox(height: 8),
                  LinearProgressIndicator(value: (_transfer!['progress'] as num? ?? 0) / 100),
                  const SizedBox(height: 4),
                  Text('传输中: ${_transfer!['fileName'] ?? ''}  ${_transfer!['direction']}  '
                      '${_transfer!['status']}  ${_transfer!['progress']}%  '
                      '${_transfer!['currentSize']}/${_transfer!['totalSize']}'),
                ] else if (_transfer != null) ...[
                  const SizedBox(height: 8),
                  Text('上次传输: ${_transfer!['fileName'] ?? ''}  状态=${_transfer!['status']}  '
                      '进度=${_transfer!['progress']}%  ${_transfer!['error'] ?? ''}'),
                ],
              ]),
              _section('无线 ADB 配对', [
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    SizedBox(width: 260, child: _field(_pairTarget, '手机 IP 或 IP:配对端口')),
                    SizedBox(width: 200, child: _field(_pairCode, '6 位配对码（可选）')),
                  ],
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  children: [
                    ElevatedButton(
                      onPressed: _busy
                          ? null
                          : () => _call('pairing.submit', {
                                'target': _pairTarget.text.trim(),
                                'pairCode': _pairCode.text.trim(),
                              }),
                      child: const Text('配对 / 探测'),
                    ),
                    OutlinedButton(
                      onPressed: _busy
                          ? null
                          : () async {
                              setState(() => _busy = true);
                              try {
                                final r = await _client?.call('pairing.getHints');
                                if (mounted && r is Map) {
                                  setState(() => _hints = Map<String, dynamic>.from(r));
                                }
                              } catch (e) {
                                if (mounted) setState(() => _message = '获取提示失败: $e');
                              } finally {
                                if (mounted) setState(() => _busy = false);
                              }
                            },
                      child: const Text('获取配对提示'),
                    ),
                  ],
                ),
                if (_hints != null) ...[
                  const SizedBox(height: 8),
                  Text('adbReady=${_hints!['adbReady']}  配对端口: ${(_hints!['pairingAddrs'] as List?)?.join(', ') ?? '无'}'),
                  Text('候选 IP（点击填入）:'),
                  Wrap(
                    spacing: 8,
                    children: [
                      for (final ip in (_hints!['candidateIps'] as List? ?? const []))
                        ActionChip(
                          label: Text(ip.toString()),
                          onPressed: () {
                            _pairTarget.text = ip.toString();
                          },
                        ),
                    ],
                  ),
                ],
              ]),
              _section('跨设备剪贴板', [
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('启用跨设备剪贴板同步'),
                  subtitle: Text('后端: ${_clipboardState?['backend'] ?? '?'}  '
                      'changeSeq: ${_clipboardState?['changeSeq'] ?? 0}  '
                      '最近事件: ${_clipboardState?['lastEvent'] ?? '-'}'),
                  value: clipboardEnabled,
                  onChanged: _busy ? null : (v) => _call('clipboard.setEnabled', {'enabled': v}),
                ),
              ]),
              _section('事件日志', [
                if (_log.isEmpty)
                  const Text('暂无事件')
                else
                  for (final line in _log)
                    Text(line, maxLines: 3, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 11)),
              ]),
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
        final r = await widget.client.call('account.qrPoll', {'sessionId': sid});
        if (!mounted || _cancelled) break;
        final map = r is Map ? Map<String, dynamic>.from(r) : <String, dynamic>{};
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
      widget.client.call('account.qrCancel', {'sessionId': sid}).catchError((_) => null);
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
        children: [
          Icon(Icons.qr_code_2),
          SizedBox(width: 8),
          Text('扫码登录小米账号'),
        ],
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
                  child: Image.memory(_image!, width: 240, height: 240, gaplessPlayback: true),
                ),
              if (_busy) const Padding(padding: EdgeInsets.all(12), child: LinearProgressIndicator()),
              if (_status.isNotEmpty) ...[
                const SizedBox(height: 10),
                Text(_status, textAlign: TextAlign.center),
              ],
              if (_error != null) ...[
                const SizedBox(height: 8),
                SelectableText(_error!, style: const TextStyle(color: Colors.red)),
              ],
              if (_tips != null && _tips!.isNotEmpty) ...[
                const SizedBox(height: 8),
                Text(_tips!, style: const TextStyle(fontSize: 12, color: Colors.grey)),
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
