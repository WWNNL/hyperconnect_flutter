import 'dart:async';
import 'dart:io';
import 'dart:ui' show Size;

import 'package:path/path.dart' as p;
import 'package:tray_manager/tray_manager.dart';
import 'package:window_manager/window_manager.dart' as wm;

import 'src/core/private_store.dart';

enum CloseChoice { tray, exit }

/// Manages the desktop window close interception, close preference and the
/// system tray icon/context menu.
class DesktopShell {
  final String dataDir;
  final Future<CloseChoice?> Function() askClose;

  wm.Window? _window;
  TrayIcon? _tray;
  Menu? _menu;
  final List<MenuItem> _menuItems = [];
  ListenerId? _windowListener;
  final List<ListenerId> _trayListeners = [];
  final List<ListenerId> _menuListeners = [];
  String? _preference; // 'tray' or 'exit'
  bool _exiting = false;
  bool _askingClose = false;
  bool _disposed = false;

  DesktopShell({required this.dataDir, required this.askClose});

  String get _preferencePath => p.join(dataDir, 'close-behavior.txt');

  Future<void> init() async {
    _window = wm.WindowManager.instance.getCurrent();
    final window = _window;
    if (window != null) {
      window.title = 'HyperConnect';
      window.minimumSize = const Size(400, 540).toNative();
      _windowListener = window.addListener(_onWindowEvent);
    }
    await _loadPreference();
    await _initTray();
  }

  Future<void> _loadPreference() async {
    try {
      final file = File(_preferencePath);
      if (!await file.exists()) return;
      final value = (await file.readAsString()).trim();
      if (value == 'tray' || value == 'exit') {
        _preference = value;
      }
    } catch (_) {}
  }

  Future<void> _savePreference(CloseChoice choice) async {
    _preference = choice == CloseChoice.tray ? 'tray' : 'exit';
    try {
      await privateSaveString(_preferencePath, _preference!);
    } catch (e) {
      stderr.writeln('[hyperconnect] save close preference failed: $e');
    }
  }

  Future<void> _resetPreference() async {
    _preference = null;
    try {
      final file = File(_preferencePath);
      if (await file.exists()) await file.delete();
    } catch (_) {}
  }

  Future<void> _initTray() async {
    try {
      final tray = TrayIcon.create();
      if (tray == null) return;
      _tray = tray;
      final icon = ImageAsset.fromAsset('assets/tray_icon.png');
      if (icon != null) {
        tray.icon = icon;
      }
      tray.setTooltip('HyperConnect');

      final menu = Menu.create();
      if (menu != null) {
        _menu = menu;
        _addMenuItem(menu, '显示主窗口', _showWindow);
        _addMenuItem(menu, '隐藏到托盘', _hideWindow);
        menu.addSeparator();
        _addMenuItem(menu, '恢复关闭时询问', _resetPreference);
        _addMenuItem(menu, '退出程序', _exitApp);
        tray.setContextMenu(menu);
      }

      tray.setContextMenuTrigger(ContextMenuTrigger.rightClicked);
      _trayListeners.add(
        tray.addListener((event) {
          if (event is TrayIconClickedEvent) {
            _showWindow();
          }
        }),
      );
      tray.setVisible(true);
    } catch (e) {
      stderr.writeln('[hyperconnect] tray init failed: $e');
    }
  }

  void _addMenuItem(Menu menu, String label, FutureOr<void> Function() action) {
    final item = MenuItem.createWithLabelAndType(label, MenuItemType.normal);
    if (item == null) return;
    _menuItems.add(item);
    _menuListeners.add(
      item.addListener((event) {
        if (event is MenuItemClickedEvent) {
          // Let the native menu finish closing before acting.
          Timer.run(() => action());
        }
      }),
    );
    menu.addItem(item);
  }

  Future<void> _showWindow() async {
    final window = _window;
    if (window == null) return;
    if (window.isMinimized) window.restore();
    window.show();
    window.focus();
  }

  Future<void> _hideWindow() async {
    _window?.hide();
  }

  Future<void> _exitApp() async {
    if (_exiting) return;
    _exiting = true;
    await _disposeTray();
    final window = _window;
    final closed = window?.close() ?? false;
    if (!closed) {
      exit(0);
    } else {
      Timer(const Duration(seconds: 1), () => exit(0));
    }
  }

  Future<void> _onWindowEvent(wm.WindowEvent event) async {
    if (event is! wm.WindowCloseRequestedEvent) return;
    if (_exiting || _disposed) return;
    final preference = _preference;
    if (preference == 'exit') {
      _exiting = true;
      await _disposeTray();
      return;
    }
    if (preference == 'tray') {
      event.request.cancel();
      await _hideWindow();
      return;
    }
    if (_askingClose) {
      event.request.cancel();
      return;
    }
    _askingClose = true;
    CloseChoice? choice;
    try {
      choice = await askClose();
    } catch (e) {
      stderr.writeln('[hyperconnect] close dialog failed: $e');
      choice = null;
    } finally {
      _askingClose = false;
    }
    if (_disposed) return;
    if (choice == null) {
      event.request.cancel();
      return;
    }
    await _savePreference(choice);
    if (choice == CloseChoice.tray) {
      event.request.cancel();
      await _hideWindow();
    } else {
      _exiting = true;
      await _disposeTray();
    }
  }

  Future<void> _disposeTray() async {
    final tray = _tray;
    _tray = null;
    if (tray != null) {
      try {
        for (final id in _trayListeners) {
          tray.removeListener(id);
        }
        _trayListeners.clear();
        tray.setVisible(false);
        tray.dispose();
      } catch (_) {}
    }
    for (final item in _menuItems) {
      try {
        for (final id in _menuListeners) {
          item.removeListener(id);
        }
        item.dispose();
      } catch (_) {}
    }
    _menuListeners.clear();
    _menuItems.clear();
    try {
      _menu?.dispose();
    } catch (_) {}
    _menu = null;
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    final window = _window;
    final listener = _windowListener;
    if (window != null && listener != null) {
      try {
        window.removeListener(listener);
      } catch (_) {}
    }
    _windowListener = null;
    await _disposeTray();
  }
}
