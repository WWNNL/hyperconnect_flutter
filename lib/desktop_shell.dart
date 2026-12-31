import 'dart:async';
import 'dart:io';
import 'dart:ui' show Size;

import 'package:flutter/foundation.dart' show ValueNotifier;
import 'package:flutter/services.dart' show MethodChannel;

import 'package:path/path.dart' as p;
import 'package:tray_manager/tray_manager.dart';
import 'package:window_manager/window_manager.dart' as wm;

import 'src/core/private_store.dart';
import 'src/core/app_logger.dart';

enum CloseChoice { tray, exit }

const MethodChannel _macWindowChannel = MethodChannel(
  'hyperconnect_flutter/macos',
);

/// Manages the desktop window close interception, close preference and the
/// system tray icon/context menu.
class DesktopShell {
  final String dataDir;
  final Future<CloseChoice?> Function() askClose;
  final void Function()? onWindowShown;

  wm.Window? _window;
  TrayIcon? _tray;
  Menu? _menu;
  final List<MenuItem> _menuItems = [];
  ListenerId? _windowListener;
  final List<ListenerId> _trayListeners = [];
  final List<ListenerId> _menuListeners = [];
  final ValueNotifier<CloseChoice?> preferenceNotifier = ValueNotifier(null);
  bool _exiting = false;
  bool _askingClose = false;
  bool _disposed = false;

  DesktopShell({
    required this.dataDir,
    required this.askClose,
    this.onWindowShown,
  });

  String get _preferencePath => p.join(dataDir, 'close-behavior.txt');

  CloseChoice? get preference => preferenceNotifier.value;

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
      if (value == 'tray') {
        preferenceNotifier.value = CloseChoice.tray;
      } else if (value == 'exit') {
        preferenceNotifier.value = CloseChoice.exit;
      } else {
        preferenceNotifier.value = null;
      }
    } catch (_) {}
  }

  Future<void> setPreference(CloseChoice? choice) async {
    preferenceNotifier.value = choice;
    try {
      if (choice == null) {
        final file = File(_preferencePath);
        if (await file.exists()) await file.delete();
      } else {
        await privateSaveString(
          _preferencePath,
          choice == CloseChoice.tray ? 'tray' : 'exit',
        );
      }
    } catch (e) {
      logLine('[hyperconnect] save close preference failed: $e');
    }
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
        _addMenuItem(menu, '显示主窗口', showWindow);
        _addMenuItem(menu, '隐藏到托盘', _hideWindow);
        menu.addSeparator();
        _addMenuItem(menu, '退出程序', _exitApp);
        tray.setContextMenu(menu);
      }

      tray.setContextMenuTrigger(ContextMenuTrigger.rightClicked);
      _trayListeners.add(
        tray.addListener((event) {
          if (event is TrayIconClickedEvent) {
            showWindow();
          }
        }),
      );
      tray.setVisible(true);
    } catch (e) {
      logLine('[hyperconnect] tray init failed: $e');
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

  Future<void> showWindow() async {
    final window = _window;
    if (window == null) {
      if (Platform.isMacOS) {
        // Keep the native fallback working even if window_manager could not
        // resolve the window handle (e.g. accessory apps after hiding).
        try {
          await _macWindowChannel.invokeMethod('activate');
        } catch (_) {}
        onWindowShown?.call();
      }
      return;
    }
    if (window.isMinimized) window.restore();
    final wasMaximized = window.isMaximized;
    window.show();
    window.focus();
    if (Platform.isMacOS) {
      try {
        await _macWindowChannel.invokeMethod('activate');
      } catch (_) {}
    }
    if (wasMaximized) {
      window.maximize();
      onWindowShown?.call();
      return;
    }
    if (Platform.isMacOS) {
      onWindowShown?.call();
      return;
    }
    // Flutter's GTK render surface can remain black after the window was
    // unmapped. Force a tiny resize round-trip so the engine rebuilds/redraws
    // its swapchain, then restore the original size.
    final current = window.size.toSize();
    window.setSize(Size(current.width, current.height - 1).toNative(), false);
    onWindowShown?.call();
    Timer(const Duration(milliseconds: 60), () {
      if (_disposed || _window == null) return;
      _window!.setSize(Size(current.width, current.height).toNative(), false);
      _window!.focus();
      onWindowShown?.call();
    });
  }

  Future<void> hideToTray() async {
    await _hideWindow();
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
    final preference = this.preference;
    if (preference == CloseChoice.exit) {
      _exiting = true;
      await _disposeTray();
      return;
    }
    if (preference == CloseChoice.tray) {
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
      logLine('[hyperconnect] close dialog failed: $e');
      choice = null;
    } finally {
      _askingClose = false;
    }
    if (_disposed) return;
    if (choice == null) {
      event.request.cancel();
      return;
    }
    await setPreference(choice);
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
    preferenceNotifier.dispose();
  }
}
