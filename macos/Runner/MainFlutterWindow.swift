import Cocoa
import FlutterMacOS

class MainFlutterWindow: NSWindow {
  private var appChannel: FlutterMethodChannel?

  private func activateApplication() {
    if #available(macOS 14.0, *) {
      NSApp.activate()
    } else {
      NSApp.activate(ignoringOtherApps: true)
    }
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
        if visible {
          NSApp.setActivationPolicy(.regular)
          self?.activateApplication()
        } else {
          NSApp.setActivationPolicy(.accessory)
        }
        result(true)
      case "activate":
        self?.activateApplication()
        result(true)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
    self.appChannel = channel

    super.awakeFromNib()
  }
}
