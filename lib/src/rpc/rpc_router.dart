import 'dart:io';

import 'package:path/path.dart' as p;

import '../core/app_logger.dart';
import '../runtime.dart';
import 'rpc_server.dart';

class RpcRouter {
  final AppRuntime runtime;
  RpcRouter(this.runtime);

  Future<dynamic> handle(String method, Map<String, dynamic> params) async {
    switch (method) {
      case 'system.ping':
        return {'ok': true};
      case 'system.getStatus':
        return runtime.statusSnapshot();
      case 'account.getStatus':
        return runtime.account.statusJson();
      case 'account.sync':
        return _accountSync(params);
      case 'account.logout':
        await runtime.account.syncAccount(loggedIn: false);
        return runtime.account.statusJson();
      case 'account.refreshCertificates':
        try {
          await runtime.account.refreshCertificates();
          return runtime.account.statusJson();
        } catch (e) {
          throw RpcError(-32000, e.toString());
        }
      case 'account.qrStart':
        try {
          return await runtime.qrLogin.start();
        } catch (e) {
          throw RpcError(-32000, e.toString());
        }
      case 'account.qrPoll':
        final sessionId = params['sessionId'];
        if (sessionId is! String || sessionId.isEmpty) {
          throw const RpcError(-32602, 'Missing sessionId');
        }
        try {
          return await runtime.qrLogin.poll(sessionId);
        } catch (e) {
          return {'status': 'error', 'message': e.toString()};
        }
      case 'account.qrCancel':
        final sessionId = params['sessionId'];
        if (sessionId is String && sessionId.isNotEmpty) {
          runtime.qrLogin.cancel(sessionId);
        }
        return {'accepted': true};
      case 'device.list':
        runtime.sessionManager.requestRefreshDiscovery();
        return {'devices': runtime.registry.deviceListJson()};
      case 'device.select':
        return _deviceSelect(params);
      case 'device.remove':
        return _deviceRemove(params);
      case 'device.refreshDiscovery':
        runtime.sessionManager.requestRefreshDiscovery(forceSubnetScan: true);
        return {'accepted': true};
      case 'device.probe':
        return _deviceProbe(params);
      case 'transfer.send':
        return _transferSend(params);
      case 'transfer.cancel':
        return _transferCancel(params);
      case 'transfer.getStatus':
        final active = runtime.activeTransfer;
        if (active == null) {
          return {'running': false, 'status': 'idle', 'progress': 0};
        }
        return {...active, 'running': true};
      case 'clipboard.getState':
        return _clipboardState();
      case 'clipboard.readLocal':
        final result = await runtime.clipboard.backend.read();
        return {
          'text': result.text,
          'files': result.files ?? const <String>[],
          'hasImage': result.imageRgba != null || result.imagePng != null,
          'backend': runtime.clipboard.backend.name,
        };
      case 'clipboard.writeLocal':
        final text = params['text'];
        if (text is! String) {
          throw const RpcError(-32602, 'Missing text');
        }
        await runtime.clipboard.backend.writeText(text);
        return {'accepted': true};
      case 'clipboard.setEnabled':
        return _clipboardSetEnabled(params);
      case 'settings.get':
        return {
          'deviceName': runtime.deviceName,
          'deviceType': runtime.account.deviceType,
          'receiveDirectory': runtime.receiveDir,
          'mitalkId': runtime.sessionManager.mitalkId,
          'clipboardEnabled': runtime.clipboard.enabled,
          'fileClipboardEnabled': runtime.fileClipboardEnabled,
          'lanInterface': runtime.preferredLanInterface ?? '',
          'lanInterfaces': await runtime.lanInterfacesJson(),
          'logLevel': AppLogger.instance.levelName,
          'logDir': AppLogger.instance.logDir ?? '',
          'dataDir': runtime.dataDir,
        };
      case 'settings.set':
        return _settingsSet(params);
      default:
        throw RpcError(-32601, 'Method not found: $method');
    }
  }

  String _requireString(Map<String, dynamic> params, String key) {
    final value = params[key];
    if (value is! String) throw RpcError(-32602, 'Missing $key');
    return value;
  }

  Future<dynamic> _accountSync(Map<String, dynamic> params) async {
    final loggedIn = params['loggedIn'];
    if (loggedIn is! bool) {
      throw const RpcError(-32602, 'Missing loggedIn boolean');
    }
    final userId = params['userId'];
    final cUserId = params['cUserId'];
    final passToken = params['passToken'];
    final nickName = params['nickName'];
    await runtime.account.syncAccount(
      loggedIn: loggedIn,
      userId: userId is String ? userId : null,
      cUserId: cUserId is String ? cUserId : null,
      passToken: passToken is String ? passToken : null,
      nickName: nickName is String ? nickName : null,
    );
    return {'accepted': true, ...runtime.account.statusJson()};
  }

  dynamic _deviceSelect(Map<String, dynamic> params) {
    final deviceId = _requireString(params, 'deviceId');
    final entry = runtime.registry.findByDeviceId(deviceId);
    if (entry == null) {
      return {'accepted': false, 'reason': 'Device not found'};
    }
    runtime.registry.select(deviceId);
    runtime.rpcServer?.emit('device.listChanged', {
      'devices': runtime.registry.deviceListJson(),
    });
    return {'accepted': true};
  }

  Future<dynamic> _deviceRemove(Map<String, dynamic> params) async {
    final deviceId = params['deviceId'];
    if (deviceId is String && deviceId.isNotEmpty) {
      await runtime.sessionManager.removeDevice(deviceId);
    }
    return {'accepted': true};
  }

  dynamic _deviceProbe(Map<String, dynamic> params) {
    final ip = _requireString(params, 'ip').trim();
    final parsed = InternetAddress.tryParse(ip);
    if (parsed == null || parsed.type != InternetAddressType.IPv4) {
      throw const RpcError(-32602, 'Invalid IPv4 address');
    }
    runtime.sessionManager.addManualProbeIp(parsed.address);
    return {'accepted': true};
  }

  dynamic _transferSend(Map<String, dynamic> params) {
    final deviceId = params['deviceId'];
    if (deviceId is! String || deviceId.isEmpty) {
      throw const RpcError(-32602, 'Missing deviceId');
    }
    final rawPaths = params['filePaths'];
    if (rawPaths is! List) {
      throw const RpcError(-32602, 'Missing filePaths');
    }
    final paths = <String>[];
    for (final item in rawPaths) {
      if (item is String && item.isNotEmpty) paths.add(item);
    }
    if (paths.isEmpty) {
      throw const RpcError(-32602, 'filePaths must not be empty');
    }
    final device = runtime.registry.findByDeviceId(deviceId);
    if (device == null || !device.online || !device.canShare) {
      throw const RpcError(-32000, 'Target device is not online or connected');
    }
    final opId = runtime.sessionManager.sendFiles(
      device: device,
      filePaths: paths,
    );
    return {'accepted': true, 'operationId': opId};
  }

  dynamic _transferCancel(Map<String, dynamic> params) {
    final rawId = params['operationId'];
    final active = runtime.activeTransfer;
    final opId = rawId is String && rawId.isNotEmpty
        ? rawId
        : active?['operationId'] as String?;
    if (opId == null) {
      return {'accepted': false, 'reason': 'No active transfer'};
    }
    runtime.shareQueue.cancel(opId);
    return {'accepted': true, 'operationId': opId};
  }

  Map<String, dynamic> _clipboardState() => {
    'enabled': runtime.clipboard.enabled,
    'fileClipboardEnabled': runtime.fileClipboardEnabled,
    'backend': runtime.clipboard.backend.name,
    'changeSeq': runtime.clipboard.changeSeq,
    'lastEvent': runtime.lastClipboardState,
    'lanPeers': runtime.lanPeerList.length,
    'lanPeerList': runtime.lanPeerList,
  };

  dynamic _clipboardSetEnabled(Map<String, dynamic> params) {
    final enabled = params['enabled'];
    if (enabled is! bool) {
      throw const RpcError(-32602, 'Missing enabled boolean');
    }
    runtime.clipboard.enabled = enabled;
    runtime.rpcServer?.emit('clipboard.stateChanged', {
      'event': 'enabledChanged',
      'enabled': enabled,
    });
    return _clipboardState();
  }

  Future<dynamic> _settingsSet(Map<String, dynamic> params) async {
    final key = params['key'];
    final value = params['value'];
    if (key is! String) {
      throw const RpcError(-32602, 'Missing key');
    }
    if (key == 'receiveDirectory' || key == 'downloadPath') {
      if (value is! String || !p.isAbsolute(value)) {
        return {'accepted': false, 'reason': 'Invalid directory path'};
      }
      await Directory(value).create(recursive: true);
      runtime.receiveDir = value;
      runtime.sessionManager.receiveDir = value;
      return {'accepted': true};
    }
    if (key == 'deviceType') {
      final raw = value;
      final type = raw is int ? raw : (raw is num ? raw.toInt() : null);
      if (type == null) {
        return {'accepted': false, 'reason': 'Invalid deviceType value'};
      }
      try {
        await runtime.setDeviceType(type);
      } catch (e) {
        return {'accepted': false, 'reason': e.toString()};
      }
      return {'accepted': true, 'deviceType': runtime.account.deviceType};
    }
    if (key == 'deviceName') {
      if (value is! String) {
        return {'accepted': false, 'reason': 'Missing deviceName value'};
      }
      try {
        await runtime.setDeviceName(value);
      } catch (e) {
        return {'accepted': false, 'reason': e.toString()};
      }
      return {'accepted': true, 'deviceName': runtime.deviceName};
    }
    if (key == 'mitalkId') {
      if (value is! String) {
        return {'accepted': false, 'reason': 'Missing mitalkId value'};
      }
      try {
        await runtime.sessionManager.setMitalkId(value);
      } catch (e) {
        return {'accepted': false, 'reason': e.toString()};
      }
      return {'accepted': true};
    }
    if (key == 'clipboardEnabled') {
      if (value is! bool) {
        return {'accepted': false, 'reason': 'Invalid clipboardEnabled value'};
      }
      runtime.clipboard.enabled = value;
      runtime.rpcServer?.emit('clipboard.stateChanged', {
        'event': 'enabledChanged',
        'enabled': value,
      });
      return {'accepted': true};
    }
    if (key == 'fileClipboardEnabled') {
      if (value is! bool) {
        return {
          'accepted': false,
          'reason': 'Invalid fileClipboardEnabled value',
        };
      }
      await runtime.setFileClipboardEnabled(value);
      return {'accepted': true};
    }
    if (key == 'lanInterface') {
      if (value is! String) {
        return {'accepted': false, 'reason': 'Invalid lanInterface value'};
      }
      final name = value.trim();
      if (name.isNotEmpty) {
        final ifaces = await runtime.lanInterfacesJson();
        if (!ifaces.any((i) => i['name'] == name)) {
          return {'accepted': false, 'reason': 'Unknown lanInterface'};
        }
      }
      await runtime.setPreferredLanInterface(name);
      return {
        'accepted': true,
        'lanInterface': runtime.preferredLanInterface ?? '',
      };
    }
    if (key == 'logLevel') {
      if (value is! String || AppLogger.parseLevel(value) == null) {
        return {'accepted': false, 'reason': 'Invalid logLevel value'};
      }
      await runtime.setLogLevel(value);
      return {'accepted': true, 'logLevel': AppLogger.instance.levelName};
    }
    return {'accepted': true};
  }
}
