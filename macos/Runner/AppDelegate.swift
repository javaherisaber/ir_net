import Cocoa
import FlutterMacOS
import ServiceManagement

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
      // Settings › Launch on startup (lib/utils/launch_at_login.dart).
      FlutterMethodChannel(name: "ir_net/login_item", binaryMessenger: controller.engine.binaryMessenger)
          .setMethodCallHandler { call, result in LoginItem.handle(call, result) }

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

/// IRNet as a login item: SMAppService.mainApp (macOS 13+), which System
/// Settings › General › Login Items lists as "Open at Login". The user can
/// turn it off there; IRNet then reads "requiresApproval" and can't turn it
/// back on by itself.
enum LoginItem {
  static func handle(_ call: FlutterMethodCall, _ result: @escaping FlutterResult) {
    guard #available(macOS 13.0, *) else {
      return result(call.method == "openSettings" ? nil : "unsupported")
    }
    switch call.method {
    case "status":
      result(describe(SMAppService.mainApp.status))
    case "setEnabled":
      let enable = call.arguments as? Bool ?? false
      // register() asks a system daemon; Dart shares the main thread.
      DispatchQueue.global(qos: .userInitiated).async {
        let service = SMAppService.mainApp
        do {
          if enable {
            if service.status != .enabled { try service.register() }
          } else if service.status == .enabled || service.status == .requiresApproval {
            try service.unregister()
          }
        } catch {
          NSLog("IRNet login item: \(error)")
        }
        let status = service.status
        DispatchQueue.main.async {
          // Turned off in System Settings: only the user can allow it again.
          if enable && status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
          result(describe(status))
        }
      }
    case "openSettings":
      SMAppService.openSystemSettingsLoginItems()
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  @available(macOS 13.0, *)
  private static func describe(_ status: SMAppService.Status) -> String {
    switch status {
    case .enabled: return "enabled"
    case .requiresApproval: return "requiresApproval"
    case .notFound: return "notFound"
    default: return "notRegistered"
    }
  }
}
