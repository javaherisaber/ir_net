import Cocoa
import FlutterMacOS

private final class NavigationViewController: FlutterViewController {
  private lazy var navigation = FlutterMethodChannel(
    name: "ir_net/desktop_navigation", binaryMessenger: engine.binaryMessenger)

  @IBAction func goBack(_ sender: Any?) { navigation.invokeMethod("back", arguments: nil) }
  @IBAction func goForward(_ sender: Any?) { navigation.invokeMethod("forward", arguments: nil) }

  // Mouse drivers can deliver a discrete AppKit swipe instead of a button.
  // Leave ordinary scroll-wheel and trackpad scrolling to Flutter.
  override func swipe(with event: NSEvent) {
    guard abs(event.deltaX) > abs(event.deltaY) else { return super.swipe(with: event) }
    if event.deltaX > 0 { goBack(nil) } else { goForward(nil) }
  }
}

class MainFlutterWindow: NSWindow {
  // Drivers may send a Command-bracket key equivalent directly to AppKit,
  // without the modifier key transitions Flutter normally receives.
  override func performKeyEquivalent(with event: NSEvent) -> Bool {
    let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
    if event.type == .keyDown, modifiers == .command,
       let navigation = contentViewController as? NavigationViewController {
      switch event.charactersIgnoringModifiers {
      case "[":
        if !event.isARepeat { navigation.goBack(nil) }
        return true
      case "]":
        if !event.isARepeat { navigation.goForward(nil) }
        return true
      default:
        break
      }
    }
    return super.performKeyEquivalent(with: event)
  }

  override func awakeFromNib() {
    // dart:io reports a child process's exit through a pipe; a late write to it
    // must not kill the app (the standalone Dart VM ignores SIGPIPE too).
    signal(SIGPIPE, SIG_IGN)
    let flutterViewController = NavigationViewController()
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    // No title bar: the app's own sidebar and header run to the top edge, with
    // the window buttons floating over the sidebar (the Dart side leaves them
    // room and makes the top strip draggable).
    self.titleVisibility = .hidden
    self.titlebarAppearsTransparent = true
    self.styleMask.insert(.fullSizeContentView)
    self.setFrame(windowFrame, display: true)

    RegisterGeneratedPlugins(registry: flutterViewController)

    Notifications.shared.register(messenger: flutterViewController.engine.binaryMessenger)

    // Call quality: camera previews and microphone / camera permissions.
    MediaAccess.shared.register(with: flutterViewController.registrar(forPlugin: "IRNetMediaAccess"))

    // Exported reports are saved to Downloads; these open or reveal them.
    // copyImage puts a screenshot on the clipboard.
    let share = FlutterMethodChannel(
      name: "ir_net/share", binaryMessenger: flutterViewController.engine.binaryMessenger)
    share.setMethodCallHandler { call, result in
      let args = call.arguments as? [String: Any]
      if call.method == "copyImage" {
        guard let png = args?["png"] as? FlutterStandardTypedData else {
          result(FlutterError(code: "BAD_ARGS", message: "png is required", details: nil))
          return
        }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        if pasteboard.setData(png.data, forType: .png) {
          result(nil)
        } else {
          result(FlutterError(code: "COPY_FAILED", message: "The clipboard refused the image", details: nil))
        }
        return
      }
      guard let path = args?["path"] as? String else {
        result(FlutterMethodNotImplemented)
        return
      }
      let url = URL(fileURLWithPath: path)
      switch call.method {
      case "openFile":
        result(NSWorkspace.shared.open(url))
      case "revealFile":
        NSWorkspace.shared.activateFileViewerSelecting([url])
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    }

    super.awakeFromNib()
  }
}
