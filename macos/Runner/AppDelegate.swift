import Cocoa
import FlutterMacOS

@main
class AppDelegate: FlutterAppDelegate {
  var channel: FlutterMethodChannel?

  override func applicationDidFinishLaunching(_ aNotification: Notification) {
      let controller = mainFlutterWindow?.contentViewController as! FlutterViewController
      channel = FlutterMethodChannel(name: "ir_net/system_events",
                                     binaryMessenger: controller.engine.binaryMessenger)
      // The menu bar icon's click and its Show item.
      FlutterMethodChannel(name: "ir_net/window", binaryMessenger: controller.engine.binaryMessenger)
          .setMethodCallHandler { [weak self] call, result in
              guard call.method == "show" else { return result(FlutterMethodNotImplemented) }
              self?.showMainWindowFromMenuBar()
              result(nil)
          }

      NSWorkspace.shared.notificationCenter.addObserver(
          self,
          selector: #selector(didWake),
          name: NSWorkspace.didWakeNotification,
          object: nil
      )
      NSWorkspace.shared.notificationCenter.addObserver(
          self,
          selector: #selector(willSleep),
          name: NSWorkspace.willSleepNotification,
          object: nil
      )
      super.applicationDidFinishLaunching(aNotification)
  }

  @objc func didWake(_ notification: Notification) {
      channel?.invokeMethod("onMacOsWake", arguments: nil)
  }

  @objc func willSleep(_ notification: Notification) {
      channel?.invokeMethod("onMacOsSleep", arguments: nil)
  }

  override func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    return false
  }

  // The Dock icon. Closing the window only hides it, so AppKit finds no
  // window to reopen on its own.
  override func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
    showMainWindow()
    return false
  }

  /// The menu bar icon. A click on it isn't reason enough for activate() to
  /// bring IRNet in front of the app in use, while opening IRNet through
  /// Launch Services, as the Dock does, is; that open comes back as a reopen
  /// (applicationShouldHandleReopen).
  func showMainWindowFromMenuBar() {
    showMainWindow()
    let configuration = NSWorkspace.OpenConfiguration()
    configuration.activates = true
    NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration)
  }

  /// Brings the window up whatever state it is in: closed (hidden), minimised,
  /// behind other apps, IRNet hidden (Cmd-H), or on another Space.
  func showMainWindow() {
    guard let window = mainFlutterWindow else { return }
    if window.isMiniaturized { window.deminiaturize(nil) }
    // Come to the Space the user is on instead of switching away from it
    // (a full-screen window keeps its own Space).
    let behavior = window.collectionBehavior
    let move = !window.isOnActiveSpace && !window.styleMask.contains(.fullScreen)
    if move { window.collectionBehavior.insert(.moveToActiveSpace) }
    NSApp.unhide(nil)
    window.makeKeyAndOrderFront(nil)
    // Activation is cooperative since macOS 14 (activate(ignoringOtherApps:)
    // is deprecated): the click on IRNet's own icon lets it come forward.
    if #available(macOS 14.0, *) {
      NSApp.activate()
    } else {
      NSApp.activate(ignoringOtherApps: true)
    }
    if move {
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { window.collectionBehavior = behavior }
    }
  }

  override func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
    return true
  }
}
