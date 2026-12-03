import AVFoundation
import Flutter
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate {
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    GeneratedPluginRegistrant.register(with: self)
    if let registrar = registrar(forPlugin: "IrNetShare") {
      let channel = FlutterMethodChannel(name: "ir_net/share", binaryMessenger: registrar.messenger())
      channel.setMethodCallHandler { [weak self] call, result in
        self?.handleShare(call, result: result)
      }
    }
    if let registrar = registrar(forPlugin: "IrNetMedia") {
      MediaAccess.register(messenger: registrar.messenger())
    }
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  /// Opens the share sheet for an exported quality report, or puts a
  /// screenshot on the pasteboard.
  private func handleShare(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    if call.method == "copyImage" {
      guard let args = call.arguments as? [String: Any], let png = args["png"] as? FlutterStandardTypedData else {
        result(FlutterError(code: "BAD_ARGS", message: "png is required", details: nil))
        return
      }
      UIPasteboard.general.setData(png.data, forPasteboardType: "public.png")
      result(nil)
      return
    }
    guard call.method == "shareFile" else {
      result(FlutterMethodNotImplemented)
      return
    }
    guard let args = call.arguments as? [String: Any], let path = args["path"] as? String,
          let presenter = topViewController() else {
      result(FlutterError(code: "SHARE_FAILED", message: "Nothing to share from", details: nil))
      return
    }
    let sheet = UIActivityViewController(activityItems: [URL(fileURLWithPath: path)], applicationActivities: nil)
    // iPad shows the sheet as a popover, which needs an anchor.
    if let popover = sheet.popoverPresentationController {
      popover.sourceView = presenter.view
      popover.sourceRect = CGRect(x: presenter.view.bounds.midX, y: presenter.view.bounds.midY, width: 0, height: 0)
      popover.permittedArrowDirections = []
    }
    presenter.present(sheet, animated: true)
    result(nil)
  }

  private func topViewController() -> UIViewController? {
    var top = window?.rootViewController
    while let presented = top?.presentedViewController {
      top = presented
    }
    return top
  }
}

/// The Call quality section's native side ("ir_net/media"): microphone and
/// camera permissions, IRNet's page in Settings, the audio session the
/// microphone and speaker checks run in, and the current audio route.
enum MediaAccess {
  static func register(messenger: FlutterBinaryMessenger) {
    FlutterMethodChannel(name: "ir_net/media", binaryMessenger: messenger).setMethodCallHandler { call, result in
      handle(call, result: result)
    }
  }

  private static func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any]
    switch call.method {
    case "permission":
      permission(kind: args?["kind"] as? String, request: args?["request"] as? Bool ?? false, result: result)
    case "openSettings":
      guard let url = URL(string: UIApplication.openSettingsURLString) else {
        result(false)
        return
      }
      UIApplication.shared.open(url) { opened in result(opened) }
    case "prepareAudio":
      do {
        // Record and play at once, out of the loudspeaker rather than the
        // earpiece, with Bluetooth headsets as a call would use them. The
        // default mode adds no voice processing, which would cancel the
        // delay check's sweeps.
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(
          .playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetooth, .allowBluetoothA2DP])
        try session.setActive(true)
        result(nil)
      } catch {
        result(FlutterError(code: "audioSession", message: error.localizedDescription, details: nil))
      }
    case "releaseAudio":
      try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
      result(nil)
    case "audioRoute":
      let route = AVAudioSession.sharedInstance().currentRoute
      var names: [String: String] = [:]
      if let input = route.inputs.first { names["input"] = input.portName }
      if let output = route.outputs.first {
        switch output.portType {
        case .builtInSpeaker: names["output"] = "Phone speaker"
        case .builtInReceiver: names["output"] = "Earpiece"
        default: names["output"] = output.portName
        }
      }
      result(names)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  /// iOS asks once; later the answer stands until it's changed in Settings.
  private static func permission(kind: String?, request: Bool, result: @escaping FlutterResult) {
    let type: AVMediaType
    switch kind {
    case "microphone": type = .audio
    case "camera": type = .video
    default:
      result("granted")
      return
    }
    let status = AVCaptureDevice.authorizationStatus(for: type)
    if status == .notDetermined && request {
      AVCaptureDevice.requestAccess(for: type) { granted in
        DispatchQueue.main.async { result(granted ? "granted" : "denied") }
      }
      return
    }
    switch status {
    case .authorized: result("granted")
    case .denied: result("denied")
    case .restricted: result("restricted")
    case .notDetermined: result("notDetermined")
    @unknown default: result("granted")
    }
  }
}
