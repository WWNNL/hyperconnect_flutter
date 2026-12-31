import Cocoa
import FlutterMacOS
import ServiceManagement

class MainFlutterWindow: NSWindow {
  private var appChannel: FlutterMethodChannel?

  private func activateApplication() {
    if NSApp.isHidden {
      NSApp.unhide(nil)
    }
    if #available(macOS 14.0, *) {
      NSApp.activate()
    } else {
      NSApp.activate(ignoringOtherApps: true)
    }
  }

  private func revealMainWindow() {
    if NSApp.isHidden {
      NSApp.unhide(nil)
    }
    if isMiniaturized {
      deminiaturize(nil)
    }
    // Order the window front even when the app is running with the
    // .accessory activation policy (Dock icon hidden) or another app owns
    // the foreground.
    orderFrontRegardless()
    makeKeyAndOrderFront(nil)
    activateApplication()
  }

  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    self.contentViewController = flutterViewController
    self.setContentSize(NSSize(width: 520, height: 720))
    self.contentMinSize = NSSize(width: 400, height: 540)
    self.center()

    RegisterGeneratedPlugins(registry: flutterViewController)

    let channel = FlutterMethodChannel(
      name: "hyperconnect_flutter/macos",
      binaryMessenger: flutterViewController.engine.binaryMessenger
    )
    channel.setMethodCallHandler { [weak self] call, result in
      switch call.method {
      case "setDockVisible":
        let args = call.arguments as? [String: Any]
        let visible = (args?["visible"] as? Bool) ?? true
        let wasVisible = self?.isVisible ?? false
        if visible {
          NSApp.setActivationPolicy(.regular)
        } else {
          NSApp.setActivationPolicy(.accessory)
        }
        // Changing the activation policy (especially to .accessory) can hide
        // the app and order out its windows. Keep the main window on screen
        // when it was visible before the toggle.
        if wasVisible {
          if NSApp.isHidden {
            NSApp.unhide(nil)
          }
          self?.orderFrontRegardless()
          self?.makeKeyAndOrderFront(nil)
          self?.activateApplication()
        } else if visible {
          self?.activateApplication()
        }
        result(true)
      case "activate":
        self?.revealMainWindow()
        result(true)
      case "setAutostart":
        if #available(macOS 13.0, *) {
          let enabled = ((call.arguments as? [String: Any])?["enabled"] as? Bool) ?? false
          let service = SMAppService.agent(plistName: "com.hyperconnect.flutter.autostart.plist")
          do {
            if enabled {
              if service.status == .notRegistered || service.status == .notFound {
                try service.register()
              }
            } else if service.status != .notRegistered && service.status != .notFound {
              try service.unregister()
            }
            result(true)
          } catch {
            NSLog("[hyperconnect] setAutostart failed: \(error)")
            result(FlutterError(code: "autostart_failed", message: error.localizedDescription, details: nil))
          }
        } else {
          result(FlutterMethodNotImplemented)
        }
      case "getAutostartEnabled":
        if #available(macOS 13.0, *) {
          let service = SMAppService.agent(plistName: "com.hyperconnect.flutter.autostart.plist")
          result(service.status == .enabled || service.status == .requiresApproval)
        } else {
          result(FlutterMethodNotImplemented)
        }
      default:
        result(FlutterMethodNotImplemented)
      }
    }
    self.appChannel = channel

    super.awakeFromNib()
  }
}
