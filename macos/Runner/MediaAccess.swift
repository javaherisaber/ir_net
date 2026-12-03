import AVFoundation
import Cocoa
import CoreAudio
import FlutterMacOS

/// The Call quality section's native side (channel "ir_net/media"):
/// microphone and camera permissions, their privacy settings, and camera
/// previews drawn through Flutter textures, with the frame rate and the delay
/// from the camera's sensor to IRNet (events on "ir_net/media/camera_stats").
/// The microphone and speaker themselves are opened by the miniaudio plugins;
/// "outputs" names the speakers miniaudio lists but SoLoud can't name.
final class MediaAccess: NSObject, FlutterStreamHandler {
  static let shared = MediaAccess()

  private weak var textures: FlutterTextureRegistry?
  private var previews: [Int64: CameraPreview] = [:]
  private var statsSink: FlutterEventSink?

  /// Privacy checks, CoreAudio and camera lookups run here: Flutter runs the
  /// app's Dart code on the main thread too, so any wait there (a cold
  /// CoreAudio or camera system, tccd busy with a permission prompt) would
  /// freeze IRNet's window.
  private let work = DispatchQueue(label: "ir_net.media", qos: .userInitiated)

  /// Runs [compute] on [work], then answers Flutter on the main thread.
  private func respond(_ result: @escaping FlutterResult, _ compute: @escaping () -> Any?) {
    work.async {
      let value = compute()
      DispatchQueue.main.async { result(value) }
    }
  }

  func register(with registrar: FlutterPluginRegistrar) {
    textures = registrar.textures
    let channel = FlutterMethodChannel(name: "ir_net/media", binaryMessenger: registrar.messenger)
    channel.setMethodCallHandler { [weak self] call, result in
      self?.handle(call, result: result)
    }
    FlutterEventChannel(name: "ir_net/media/camera_stats", binaryMessenger: registrar.messenger)
      .setStreamHandler(self)
  }

  func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
    statsSink = events
    return nil
  }

  func onCancel(withArguments arguments: Any?) -> FlutterError? {
    statsSink = nil
    return nil
  }

  private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any]
    switch call.method {
    case "permission":
      let kind = args?["kind"] as? String
      let request = args?["request"] as? Bool ?? false
      work.async {
        MediaAccess.permission(kind: kind, request: request) { answer in
          DispatchQueue.main.async { result(answer) }
        }
      }
    case "openSettings":
      result(openSettings(kind: args?["kind"] as? String))
    case "outputs":
      respond(result) { MediaAccess.outputs() }
    case "outputLevel":
      let name = args?["name"] as? String
      respond(result) { MediaAccess.outputLevel(name: name) }
    case "cameras":
      respond(result) { MediaAccess.cameras() }
    case "openCamera":
      guard let id = args?["id"] as? String else {
        result(FlutterError(code: "BAD_ARGS", message: "id is required", details: nil))
        return
      }
      openCamera(id: id, result: result)
    case "closeCamera":
      if let texture = (args?["textureId"] as? NSNumber)?.int64Value { closeCamera(texture) }
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  // MARK: Permissions

  private static func mediaType(_ kind: String?) -> AVMediaType? {
    switch kind {
    case "microphone": return .audio
    case "camera": return .video
    default: return nil
    }
  }

  /// macOS asks once per app; later the answer stands until it's changed in
  /// System Settings > Privacy & Security. [answer] may run on any thread.
  private static func permission(kind: String?, request: Bool, answer: @escaping (String) -> Void) {
    guard let type = mediaType(kind) else {
      answer("granted")
      return
    }
    let status = AVCaptureDevice.authorizationStatus(for: type)
    if status == .notDetermined && request {
      AVCaptureDevice.requestAccess(for: type) { granted in answer(granted ? "granted" : "denied") }
      return
    }
    switch status {
    case .authorized: answer("granted")
    case .denied: answer("denied")
    case .restricted: answer("restricted")
    case .notDetermined: answer("notDetermined")
    @unknown default: answer("granted")
    }
  }

  private func openSettings(kind: String?) -> Bool {
    let page: String
    switch kind {
    case "camera": page = "com.apple.preference.security?Privacy_Camera"
    case "speaker": page = "com.apple.preference.sound"
    default: page = "com.apple.preference.security?Privacy_Microphone"
    }
    guard let url = URL(string: "x-apple.systempreferences:\(page)") else { return false }
    return NSWorkspace.shared.open(url)
  }

  // MARK: Speakers

  /// Every output in the order miniaudio numbers them (its CoreAudio
  /// enumeration: the system's device list, skipping devices without a UID or
  /// name, keeping those with an output stream), with its name and whether
  /// it's the default output.
  private static func outputs() -> [[String: Any]] {
    let defaultOutput = defaultOutputID()
    return outputDevices().map { ["name": $0.name, "isDefault": $0.id == defaultOutput] }
  }

  private static func outputDevices() -> [(id: AudioObjectID, name: String)] {
    let system = AudioObjectID(kAudioObjectSystemObject)
    var address = AudioObjectPropertyAddress(
      mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal, mElement: mainElement)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr else { return [] }
    var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
    guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &ids) == noErr else { return [] }
    return ids.compactMap { id in
      guard stringProperty(id, kAudioDevicePropertyDeviceUID) != nil,
        let name = stringProperty(id, kAudioDevicePropertyDeviceNameCFString),
        hasOutput(id)
      else { return nil }
      return (id, name)
    }
  }

  private static func defaultOutputID() -> AudioObjectID {
    var id = AudioObjectID(0)
    var size = UInt32(MemoryLayout<AudioObjectID>.size)
    var address = AudioObjectPropertyAddress(
      mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal,
      mElement: mainElement)
    _ = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &id)
    return id
  }

  /// The mute and volume (0–1) of the output named [name], or of the default
  /// output; a key is left out when the device doesn't have it (monitors
  /// often have neither).
  private static func outputLevel(name: String?) -> [String: Any] {
    let id = outputDevices().first(where: { $0.name == name })?.id ?? defaultOutputID()
    guard id != 0 else { return [:] }
    var level: [String: Any] = [:]
    if let muted: UInt32 = outputProperty(id, kAudioDevicePropertyMute, element: mainElement) {
      level["muted"] = muted != 0
    }
    if let volume: Float32 = outputProperty(id, kAudioDevicePropertyVolumeScalar, element: mainElement) {
      level["volume"] = Double(volume)
    } else {
      // No main volume: the mean of the first two channels'.
      let channels: [Float32] = [1, 2].compactMap { outputProperty(id, kAudioDevicePropertyVolumeScalar, element: $0) }
      if !channels.isEmpty { level["volume"] = Double(channels.reduce(0, +) / Float32(channels.count)) }
    }
    return level
  }

  private static func outputProperty<T>(
    _ id: AudioObjectID, _ selector: AudioObjectPropertySelector, element: AudioObjectPropertyElement
  ) -> T? where T: Numeric {
    var address = AudioObjectPropertyAddress(
      mSelector: selector, mScope: kAudioObjectPropertyScopeOutput, mElement: element)
    guard AudioObjectHasProperty(id, &address) else { return nil }
    var value: T = 0
    var size = UInt32(MemoryLayout<T>.size)
    let status = withUnsafeMutablePointer(to: &value) { pointer in
      AudioObjectGetPropertyData(id, &address, 0, nil, &size, pointer)
    }
    guard status == noErr else { return nil }
    return value
  }

  /// kAudioObjectPropertyElementMain (macOS 12+; Master before, also 0).
  private static let mainElement = AudioObjectPropertyElement(0)

  private static func stringProperty(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
    var address = AudioObjectPropertyAddress(
      mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: mainElement)
    var value: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    let status = withUnsafeMutablePointer(to: &value) { pointer in
      AudioObjectGetPropertyData(id, &address, 0, nil, &size, pointer)
    }
    guard status == noErr, let string = value?.takeRetainedValue() else { return nil }
    return string as String
  }

  private static func hasOutput(_ id: AudioObjectID) -> Bool {
    var address = AudioObjectPropertyAddress(
      mSelector: kAudioDevicePropertyStreamConfiguration, mScope: kAudioObjectPropertyScopeOutput,
      mElement: mainElement)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr, size > 0 else { return false }
    let buffers = UnsafeMutableRawPointer.allocate(
      byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
    defer { buffers.deallocate() }
    guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, buffers) == noErr else { return false }
    return buffers.assumingMemoryBound(to: AudioBufferList.self).pointee.mNumberBuffers > 0
  }

  // MARK: Cameras

  private static func discovery() -> AVCaptureDevice.DiscoverySession {
    var types: [AVCaptureDevice.DeviceType] = [.builtInWideAngleCamera]
    if #available(macOS 14.0, *) {
      types += [.external, .continuityCamera]
    } else {
      types.append(.externalUnknown)
    }
    if #available(macOS 13.0, *) { types.append(.deskViewCamera) }
    return AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: .video, position: .unspecified)
  }

  private static func cameras() -> [[String: Any]] {
    let defaultID = AVCaptureDevice.default(for: .video)?.uniqueID
    return discovery().devices.map { device in
      [
        "id": device.uniqueID,
        "name": device.localizedName,
        "isDefault": device.uniqueID == defaultID,
        "type": MediaAccess.kind(of: device),
      ]
    }
  }

  private static func kind(of device: AVCaptureDevice) -> String {
    if #available(macOS 14.0, *) {
      if device.deviceType == .continuityCamera { return "continuity" }
      if device.deviceType == .external { return "external" }
    } else if device.deviceType == .externalUnknown {
      return "external"
    }
    if #available(macOS 13.0, *), device.deviceType == .deskViewCamera { return "deskView" }
    return "builtIn"
  }

  /// Finds the camera on [work], then registers its texture on the main thread.
  private func openCamera(id: String, result: @escaping FlutterResult) {
    work.async {
      switch AVCaptureDevice.authorizationStatus(for: .video) {
      case .denied, .restricted:
        DispatchQueue.main.async {
          result(FlutterError(code: "blocked", message: "IRNet isn't allowed to use the camera", details: nil))
        }
        return
      default:
        break
      }
      let device =
        MediaAccess.discovery().devices.first(where: { $0.uniqueID == id }) ?? AVCaptureDevice(uniqueID: id)
      DispatchQueue.main.async { self.startPreview(device, result: result) }
    }
  }

  private func startPreview(_ device: AVCaptureDevice?, result: @escaping FlutterResult) {
    guard let textures = textures else {
      result(FlutterError(code: "failed", message: "The camera preview isn't available", details: nil))
      return
    }
    guard let device = device else {
      result(FlutterError(code: "missing", message: "This camera is no longer connected", details: nil))
      return
    }
    let preview = CameraPreview(device: device)
    let texture = textures.register(preview)
    preview.textureId = texture
    preview.textures = textures
    preview.owner = self
    previews[texture] = preview
    preview.start { [weak self] outcome in
      switch outcome {
      case .success(let info):
        var reply = info
        reply["textureId"] = texture
        result(reply)
      case .failure(let error):
        self?.closeCamera(texture)
        result(FlutterError(code: "failed", message: error.message, details: nil))
      }
    }
  }

  private func closeCamera(_ texture: Int64) {
    guard let preview = previews.removeValue(forKey: texture) else { return }
    preview.stop()
    textures?.unregisterTexture(texture)
  }

  fileprivate func send(stats: [String: Any]) {
    statsSink?(stats)
  }
}

struct CameraFailure: Error {
  let message: String
}

/// One open camera, drawn as a Flutter texture.
final class CameraPreview: NSObject, FlutterTexture, AVCaptureVideoDataOutputSampleBufferDelegate {
  init(device: AVCaptureDevice) {
    self.device = device
  }

  private let device: AVCaptureDevice
  private let session = AVCaptureSession()
  private let sessionQueue = DispatchQueue(label: "ir_net.camera.session")
  private let frameQueue = DispatchQueue(label: "ir_net.camera.frames")
  private let lock = NSLock()

  // Set on the main thread before start.
  var textureId: Int64 = 0
  weak var textures: FlutterTextureRegistry?
  fileprivate weak var owner: MediaAccess?

  // Guarded by lock.
  private var latest: CVPixelBuffer?
  private var started: ((Result<[String: Any], CameraFailure>) -> Void)?

  // On frameQueue.
  private var openedAt: CFTimeInterval = 0
  private var windowStart: CFTimeInterval = 0
  private var frames = 0
  private var delays: [Double] = []

  func copyPixelBuffer() -> Unmanaged<CVPixelBuffer>? {
    lock.lock()
    defer { lock.unlock() }
    guard let buffer = latest else { return nil }
    return Unmanaged.passRetained(buffer)
  }

  /// Starts the camera; [completion] runs on the main thread with the first
  /// frame's size and the startup time, or why it failed.
  func start(completion: @escaping (Result<[String: Any], CameraFailure>) -> Void) {
    lock.lock()
    started = completion
    lock.unlock()
    let openedAt = CACurrentMediaTime()
    frameQueue.async { self.openedAt = openedAt }
    sessionQueue.async { [self] in
      do {
        let input = try AVCaptureDeviceInput(device: device)
        session.beginConfiguration()
        guard session.canAddInput(input) else { throw CameraFailure(message: "The camera can't be opened") }
        session.addInput(input)
        // A call sends 720p: show what the camera gives at that size.
        session.sessionPreset = session.canSetSessionPreset(.hd1280x720) ? .hd1280x720 : .high
        let output = AVCaptureVideoDataOutput()
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: frameQueue)
        guard session.canAddOutput(output) else { throw CameraFailure(message: "The camera can't be opened") }
        session.addOutput(output)
        session.commitConfiguration()
        session.startRunning()
      } catch let failure as CameraFailure {
        finish(.failure(failure))
      } catch {
        finish(.failure(CameraFailure(message: "The camera didn't open: \(error.localizedDescription)")))
      }
    }
    sessionQueue.asyncAfter(deadline: .now() + 10) { [weak self] in
      self?.finish(.failure(CameraFailure(message: "The camera didn't start (another app may be using it)")))
    }
  }

  func stop() {
    finish(.failure(CameraFailure(message: "The camera was closed")))
    sessionQueue.async { [self] in
      if session.isRunning { session.stopRunning() }
      for output in session.outputs { session.removeOutput(output) }
      for input in session.inputs { session.removeInput(input) }
      lock.lock()
      latest = nil
      lock.unlock()
    }
  }

  private func finish(_ outcome: Result<[String: Any], CameraFailure>) {
    lock.lock()
    let completion = started
    started = nil
    lock.unlock()
    guard let completion = completion else { return }
    DispatchQueue.main.async { completion(outcome) }
  }

  /// The clock the session stamps frames with.
  private var sessionClock: CMClock {
    if #available(macOS 12.3, *) {
      return session.synchronizationClock ?? CMClockGetHostTimeClock()
    }
    return session.masterClock ?? CMClockGetHostTimeClock()
  }

  func captureOutput(
    _ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection
  ) {
    guard let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
    let host = CMClockGetHostTimeClock()
    let captured = CMSyncConvertTime(
      CMSampleBufferGetPresentationTimeStamp(sampleBuffer), from: sessionClock, to: host)
    let delayMs = CMTimeGetSeconds(CMTimeSubtract(CMClockGetTime(host), captured)) * 1000
    let width = CVPixelBufferGetWidth(buffer)
    let height = CVPixelBufferGetHeight(buffer)

    lock.lock()
    latest = buffer
    lock.unlock()
    let texture = textureId
    if let textures = textures {
      DispatchQueue.main.async { textures.textureFrameAvailable(texture) }
    }

    let now = CACurrentMediaTime()
    if frames == 0 && windowStart == 0 {
      finish(.success(["width": width, "height": height, "startupMs": (now - openedAt) * 1000]))
      windowStart = now
    }
    frames += 1
    if delayMs.isFinite && delayMs >= 0 && delayMs < 2000 { delays.append(delayMs) }
    let elapsed = now - windowStart
    guard elapsed >= 1 else { return }
    // Frames that arrived in the last second, and their typical delay.
    let fps = Double(frames - 1) / elapsed
    let sorted = delays.sorted()
    var stats: [String: Any] = ["textureId": texture, "fps": fps, "width": width, "height": height]
    if !sorted.isEmpty { stats["delayMs"] = sorted[sorted.count / 2] }
    frames = 1
    delays.removeAll(keepingCapacity: true)
    windowStart = now
    DispatchQueue.main.async { [weak self] in self?.owner?.send(stats: stats) }
  }
}
