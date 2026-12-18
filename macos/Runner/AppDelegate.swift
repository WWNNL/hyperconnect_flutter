import Cocoa
import FlutterMacOS

@main
class AppDelegate: FlutterAppDelegate {
  private var backgroundActivity: NSObjectProtocol?

  override func applicationDidFinishLaunching(_ notification: Notification) {
    super.applicationDidFinishLaunching(notification)
    // Keep LAN discovery and clipboard sync responsive while hidden in tray;
    // otherwise macOS App Nap suspends timers and sockets after closing windows.
    backgroundActivity = ProcessInfo.processInfo.beginActivity(
      options: [
        .userInitiatedAllowingIdleSystemSleep,
        .automaticTerminationDisabled,
        .suddenTerminationDisabled,
      ],
      reason: "Keep LAN device discovery and clipboard sync running in background"
    )
  }

  override func applicationWillTerminate(_ notification: Notification) {
    if let activity = backgroundActivity {
      ProcessInfo.processInfo.endActivity(activity)
      backgroundActivity = nil
    }
    super.applicationWillTerminate(notification)
  }

  override func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    return false
  }

  override func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
    if !flag {
      for window in sender.windows {
        if window.isMiniaturized {
          window.deminiaturize(nil)
        }
        window.makeKeyAndOrderFront(nil)
      }
    }
    return true
  }

  override func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
    return true
  }
}
