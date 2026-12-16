import AVFoundation
import CoreImage
import SwiftUI
import Vision
#if os(macOS)
import AppKit
import IOKit.graphics
#else
import UIKit
#endif

/// Capture runs separately from Vision so slow frames never block camera controls.
final class CameraManager: NSObject, ObservableObject {
    enum Status: Equatable {
        case starting
        case scanning
        case denied
        case failed(String)
    }

    @Published private(set) var status: Status = .starting
    /// Called once with the accepted code.
    var onCode: (ScannedCode) -> Void = { _ in }

    let session = AVCaptureSession()
    private let capture = DispatchQueue(label: "inventory.camera.session", qos: .userInitiated)
    private let analysis = DispatchQueue(label: "inventory.camera.vision", qos: .userInitiated)
    private let request = VNDetectBarcodesRequest()
    private var recovery = ScanRecovery()
    // Lower priority than barcode decoding, which must never wait on OCR.
    private let textQueue = DispatchQueue(label: "inventory.camera.digits", qos: .utility)
    private var reader = RetailTextReader() // textQueue only
    private var readingText = false // analysis queue only
    private var lastText = -Double.infinity // analysis queue: when the last OCR pass finished
    private var textGap = 0.32 // analysis queue: pause after each OCR pass, scaled to its cost
    private var lastContrast = -Double.infinity
    private var lastSymbol = -Double.infinity
    private var lastRecovery = -Double.infinity
    private var lastAnalysis = -Double.infinity
    private var previous: (value: String, time: Double)?
    private var active = false  // main thread only
    #if os(iOS)
    @Published private(set) var torchAvailable = false
    @Published private(set) var torchOn = false
    private var device: AVCaptureDevice?
    private var textOrientation: CGImagePropertyOrientation = .right // analysis queue only
    #else
    @Published private(set) var ringOpacity = 0.9
    let backlight = ScannerBacklight()
    #endif

    func start() {
        guard !active else { return }
        active = true
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: configure()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                DispatchQueue.main.async {
                    guard let self = self, self.active else { return }
                    if granted { self.configure() } else { self.status = .denied }
                }
            }
        default: status = .denied
        }
    }

    func stop() {
        active = false
        #if os(macOS)
        backlight.restore()
        #endif
        capture.async {
            #if os(iOS)
            self.setTorch(false)
            #endif
            if self.session.isRunning { self.session.stopRunning() }
        }
    }

    private func configure() {
        capture.async {
            do {
                if self.session.inputs.isEmpty { try self.connect() }
                self.session.startRunning()
                DispatchQueue.main.async {
                    if self.active { self.status = self.session.isRunning ? .scanning : .failed("Camera unavailable") }
                }
            } catch {
                DispatchQueue.main.async { if self.active { self.status = .failed(error.localizedDescription) } }
            }
        }
    }

    private func connect() throws {
        #if os(iOS)
        let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
            ?? AVCaptureDevice.default(for: .video)
        #else
        let device = AVCaptureDevice.default(for: .video)
        #endif
        guard let camera = device else { throw CameraError("No camera found.") }
        let input = try AVCaptureDeviceInput(device: camera)
        let output = AVCaptureVideoDataOutput()
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        // An empty session can accept 1080p even when the selected webcam cannot.
        // Attach at the default quality first, with lower presets for limited webcams.
        if !session.canAddInput(input) {
            for preset in [AVCaptureSession.Preset.hd1280x720, .medium, .low] where session.canSetSessionPreset(preset) {
                session.sessionPreset = preset
                if session.canAddInput(input) { break }
            }
        }
        guard session.canAddInput(input) else {
            throw CameraError("Cannot connect to \(camera.localizedName). Check the camera connection and close other camera apps, then reopen the scanner.")
        }
        session.addInput(input)
        guard session.canAddOutput(output) else {
            session.removeInput(input)
            throw CameraError("Camera frames unavailable.")
        }
        output.alwaysDiscardsLateVideoFrames = true
        session.addOutput(output)
        for preset in [AVCaptureSession.Preset.hd1920x1080, .hd1280x720] where session.canSetSessionPreset(preset) {
            session.sessionPreset = preset
            break
        }
        let formats = output.availableVideoPixelFormatTypes
        if let format = [kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                         kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange].first(where: formats.contains) {
            output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: format]
        }
        output.setSampleBufferDelegate(self, queue: analysis)

        #if os(iOS)
        // AVFoundation keeps looking for common symbols while Vision works on difficult frames.
        let metadata = AVCaptureMetadataOutput()
        if session.canAddOutput(metadata) {
            session.addOutput(metadata)
            metadata.setMetadataObjectsDelegate(self, queue: .main)
            let types: [AVMetadataObject.ObjectType] = [.qr, .aztec, .pdf417, .ean8, .ean13, .code128]
            metadata.metadataObjectTypes = types.filter(metadata.availableMetadataObjectTypes.contains)
        }
        self.device = camera
        DispatchQueue.main.async { self.torchAvailable = camera.hasTorch }
        #endif
        do {
            try camera.lockForConfiguration()
            defer { camera.unlockForConfiguration() }
            if camera.isExposureModeSupported(.continuousAutoExposure) { camera.exposureMode = .continuousAutoExposure }
            if camera.isFocusModeSupported(.continuousAutoFocus) { camera.focusMode = .continuousAutoFocus }
            #if os(iOS)
            if camera.isAutoFocusRangeRestrictionSupported { camera.autoFocusRangeRestriction = .near }
            if camera.isLowLightBoostSupported { camera.automaticallyEnablesLowLightBoostWhenAvailable = true }
            #endif
        } catch {
            // A camera with locked controls can still provide usable frames.
        }
    }

    private struct CameraError: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    #if os(iOS)
    /// Main thread. Follows the interface rather than the device, so OCR keeps the
    /// last upright orientation while the phone lies flat over a label.
    func interfaceRotated(to orientation: UIInterfaceOrientation) {
        // Back-camera buffers arrive in the sensor's landscape orientation.
        let mapped: CGImagePropertyOrientation
        switch orientation {
        case .portrait: mapped = .right
        case .landscapeRight: mapped = .up
        case .landscapeLeft: mapped = .down
        case .portraitUpsideDown: mapped = .left
        default: return
        }
        analysis.async { self.textOrientation = mapped }
    }

    func toggleTorch() {
        let enabled = !torchOn
        capture.async { self.setTorch(enabled) }
    }

    private func setTorch(_ enabled: Bool) {
        guard let camera = device, camera.hasTorch else { return }
        do {
            try camera.lockForConfiguration()
            defer { camera.unlockForConfiguration() }
            if enabled { try camera.setTorchModeOn(level: 0.35) } else { camera.torchMode = .off }
            DispatchQueue.main.async { self.torchOn = enabled }
        } catch { DispatchQueue.main.async { self.torchOn = false } }
    }
    #endif

    /// All decoders deliver on main. Only one can finish this scan.
    private func accept(_ code: ScannedCode) {
        guard active else { return }
        stop()
        Platform.successFeedback()
        onCode(code)
    }

    /// Vision's symbology → the app's code types. UPC-A comes back from Vision as
    /// a 13-digit EAN with a leading 0; it's turned back into the 12-digit UPC the
    /// ring scanner sends, so both find the same item.
    static func normalize(_ value: String, _ symbology: VNBarcodeSymbology) -> ScannedCode {
        switch symbology {
        case .qr, .microQR: return ScannedCode(value: value, kind: .qr)
        case .aztec: return ScannedCode(value: value, kind: .aztec)
        case .pdf417, .microPDF417: return ScannedCode(value: value, kind: .pdf417)
        case .code128: return ScannedCode(value: value, kind: .code128)
        case .ean8: return ScannedCode(value: value, kind: .ean8)
        case .ean13:
            if value.count == 13, value.hasPrefix("0") {
                return ScannedCode(value: String(value.dropFirst()), kind: .upcA)
            }
            return ScannedCode(value: value, kind: .ean13)
        default:
            return ScannedCode(value: value, kind: nil)   // the app can't redraw these; it guesses
        }
    }
}

extension CameraManager: AVCaptureVideoDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastAnalysis >= 1.0 / 24, let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        lastAnalysis = now
        if decode(VNImageRequestHandler(cvPixelBuffer: buffer, options: [:]), at: now, recovered: false) { return }
        guard now - lastRecovery >= 0.16 else { return }
        lastRecovery = now
        // The overlay is only a guide. Give peripheral codes the same full-frame
        // field of view on the contrast pass as on the unmodified first pass.
        if now - lastContrast >= 0.32 {
            lastContrast = now
            let enhanced = CIImage(cvPixelBuffer: buffer)
                .applyingFilter("CIColorControls", parameters: ["inputSaturation": 0, "inputContrast": 1.6])
            if decode(VNImageRequestHandler(ciImage: enhanced, options: [:]), at: now, recovered: true) { return }
        }
        readPrintedDigits(buffer, at: now)
        guard let frame = ScanFrame(buffer) else { return }
        #if os(macOS)
        let samples = stride(from: 0, to: frame.pixels.count, by: 127)
        let mean = Double(samples.reduce(0) { $0 + Int(frame.pixels[$1]) }) / Double((frame.pixels.count + 126) / 127)
        let target = max(0.55, min(1, 1.2 - mean / 240))
        DispatchQueue.main.async {
            if self.active { self.ringOpacity += (target - self.ringOpacity) * 0.3 }
        }
        #endif
        if let image = recovery.enhance(frame, at: now).image {
            _ = decode(VNImageRequestHandler(cgImage: image, options: [:]), at: now, recovered: true)
        }
    }

    /// At most one full-frame OCR pass in flight. Never queue a backlog of camera frames.
    /// Each pass is followed by a pause of three times its duration, so OCR uses at
    /// most about a quarter of the time. An Intel Mac can take seconds per pass.
    private func readPrintedDigits(_ buffer: CVPixelBuffer, at time: Double) {
        guard !readingText, time - lastText >= textGap, time - lastSymbol > 0.5 else { return }
        readingText = true
        #if os(iOS)
        let orientation = textOrientation
        #else
        let orientation: CGImagePropertyOrientation = .up
        #endif
        textQueue.async {
            defer {
                let finished = ProcessInfo.processInfo.systemUptime
                self.analysis.async {
                    self.readingText = false
                    self.lastText = finished
                    self.textGap = max(0.32, (finished - time) * 3)
                }
            }
            let text = VNRecognizeTextRequest()
            text.recognitionLevel = .accurate
            text.usesLanguageCorrection = false
            text.minimumTextHeight = 0.009
            let handler = VNImageRequestHandler(cvPixelBuffer: buffer, orientation: orientation, options: [:])
            do { try handler.perform([text]) } catch { return }
            let fragments = (text.results ?? []).compactMap { observation -> RetailTextReader.Fragment? in
                guard let result = observation.topCandidates(1).first, result.confidence >= 0.65 else { return nil }
                return .init(text: result.string, bounds: observation.boundingBox)
            }
            guard let digits = self.reader.read(fragments, at: time) else { return }
            self.analysis.async {
                // Prefer a direct decode, including a symbol found during this OCR pass.
                guard time - self.lastSymbol > 0.5, ProcessInfo.processInfo.systemUptime - time < 1.5 else { return }
                let code = digits.count == 13 ? Self.normalize(digits, .ean13)
                    : ScannedCode(value: digits, kind: CodeKind.guess(for: digits))
                DispatchQueue.main.async { self.accept(code) }
            }
        }
    }

    private func decode(_ handler: VNImageRequestHandler, at time: Double, recovered: Bool) -> Bool {
        do { try handler.perform([request]) } catch { return false }
        let candidates = (request.results ?? []).filter { $0.payloadStringValue?.isEmpty == false }
        guard let best = candidates.min(by: { distance($0.boundingBox) < distance($1.boundingBox) }),
              let value = best.payloadStringValue else { return false }
        lastSymbol = time
        let code = Self.normalize(value, best.symbology)
        let reliable = code.kind == .qr || code.kind == .aztec || code.kind == .pdf417
        let repeated = previous.map { $0.value == value && time > $0.time && time - $0.time < 0.5 } ?? false
        previous = (value, time)
        // A complementary pair may appear only once. Accept a fully decoded
        // error-corrected symbol at high confidence even from that single pair.
        let threshold: Float = recovered ? 0.98 : 0.9
        guard repeated || (reliable && best.confidence >= threshold) else { return true }
        DispatchQueue.main.async { self.accept(code) }
        return true
    }

    private func distance(_ box: CGRect) -> CGFloat {
        hypot(box.midX - 0.5, box.midY - 0.5)
    }
}

#if os(iOS)
extension CameraManager: AVCaptureMetadataOutputObjectsDelegate {
    func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput metadataObjects: [AVMetadataObject],
                        from connection: AVCaptureConnection) {
        let types: [AVMetadataObject.ObjectType: VNBarcodeSymbology] = [
            .qr: .qr, .aztec: .aztec, .pdf417: .pdf417, .ean8: .ean8, .ean13: .ean13, .code128: .code128
        ]
        let codes = metadataObjects.compactMap { $0 as? AVMetadataMachineReadableCodeObject }
        guard let best = codes.filter({ $0.stringValue?.isEmpty == false })
            .min(by: { distance($0.bounds) < distance($1.bounds) }),
              let value = best.stringValue, let type = types[best.type] else { return }
        accept(Self.normalize(value, type))
    }
}
#else
/// Use the public built-in backlight interface only if it supports reading and writing.
/// A manual brightness change during a scan takes precedence over restoration.
final class ScannerBacklight {
    private var original: Float?
    private var applied: Float?
    private var service: io_service_t = 0
    private let key = kIODisplayBrightnessKey as CFString

    func raise() {
        guard service == 0, NSApp.isActive,
              let screen = NSApp.keyWindow?.screen,
              let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
              CGDisplayIsBuiltin(number.uint32Value) != 0 else { return }
        service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleBacklightDisplay"))
        guard service != 0, let level = read(), level < 0.95 else { restore(); return }
        guard IODisplaySetFloatParameter(service, 0, key, 1) == kIOReturnSuccess else { restore(); return }
        original = level
        applied = read() ?? 1
    }

    private func read() -> Float? {
        var value: Float = 0
        guard IODisplayGetFloatParameter(service, 0, key, &value) == kIOReturnSuccess,
              (0...1).contains(value) else { return nil }
        return value
    }

    func restore() {
        guard service != 0 else { return }
        if let original = original, let applied = applied, abs((read() ?? applied) - applied) < 0.02 {
            IODisplaySetFloatParameter(service, 0, key, original)
        }
        IOObjectRelease(service)
        service = 0
        original = nil
        applied = nil
    }

    deinit { restore() }
}
#endif

// MARK: - Views

/// Live full-frame camera preview; calls `onCode` once and closes.
struct CameraScanView: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var scanner = CameraManager()
    #if os(macOS)
    @AppStorage("scannerRingLight") private var light = true
    @Environment(\.scenePhase) private var phase
    private var illuminated: Bool { light && scanner.status == .scanning && phase == .active }
    #endif
    let onCode: (ScannedCode) -> Void

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            #if os(macOS)
            // Mirrored like a video call. Display only: Vision reads unmirrored frames.
            CameraPreview(session: scanner.session)
                .scaleEffect(x: -1, y: 1)
                .ignoresSafeArea()
            #else
            CameraPreview(session: scanner.session, onRotate: scanner.interfaceRotated)
                .ignoresSafeArea()
            #endif

            #if os(macOS)
            if illuminated {
                // Square outer edge: the sheet's own corners clip it, so no dark
                // background shows through at the corners.
                Rectangle()
                    .strokeBorder(Color.white.opacity(scanner.ringOpacity), lineWidth: 44)
                    .ignoresSafeArea()
                    .animation(.easeInOut(duration: 0.2), value: scanner.ringOpacity)
                    .allowsHitTesting(false)
            }
            #endif

            VStack {
                HStack {
                    Spacer()
                    #if os(macOS)
                    Button { light.toggle() } label: {
                        Image(systemName: light ? "sun.max.fill" : "sun.max")
                            .font(.system(size: 21))
                            .foregroundColor(.white)
                            .frame(width: 34, height: 34)
                            .background(Circle().fill(Color.black.opacity(0.65)))
                    }
                    .buttonStyle(.plain)
                    .help(light ? "Turn off screen light" : "Turn on screen light")
                    #else
                    if scanner.torchAvailable {
                        Button { scanner.toggleTorch() } label: {
                            Image(systemName: scanner.torchOn ? "flashlight.on.fill" : "flashlight.off.fill")
                                .font(.system(size: 22))
                                .foregroundColor(.white)
                                .frame(width: 36, height: 36)
                                .background(Circle().fill(Color.black.opacity(0.6)))
                        }
                        .accessibilityLabel(scanner.torchOn ? "Turn off flashlight" : "Turn on flashlight")
                    }
                    #endif
                    Button { scanner.stop(); dismiss() } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 30))
                            .symbolRenderingMode(.palette)
                            .foregroundStyle(.white, .black.opacity(0.5))
                    }
                    .buttonStyle(.plain)
                    .keyboardShortcut(.cancelAction)
                }
                Spacer()
                Text(message)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundColor(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(Capsule().fill(Color.black.opacity(0.6)))
            }
            .padding(20)
        }
        #if os(macOS)
        .frame(minWidth: 640, minHeight: 480)
        .onChange(of: illuminated) { enabled in
            if enabled { scanner.backlight.raise() } else { scanner.backlight.restore() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
            scanner.backlight.restore()
        }
        #endif
        .onAppear {
            scanner.onCode = { code in
                onCode(code)
                dismiss()
            }
            scanner.start()
        }
        .onDisappear { scanner.stop() }
    }

    private var message: String {
        switch scanner.status {
        case .starting: return "Starting camera…"
        case .scanning: return "Show a barcode, QR code or printed UPC/EAN digits anywhere in view"
        case .denied:
            return Platform.isMac
                ? "Camera access is off. Allow Inventory in System Settings › Privacy & Security › Camera."
                : "Camera access is off. Allow Inventory in Settings › Privacy & Security › Camera."
        case .failed(let reason): return "Camera error: \(reason)"
        }
    }
}

#if os(macOS)
private struct CameraPreview: NSViewRepresentable {
    let session: AVCaptureSession

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        let layer = AVCaptureVideoPreviewLayer(session: session)
        layer.videoGravity = .resizeAspectFill
        view.layer = layer
        view.wantsLayer = true
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}
#else
private struct CameraPreview: UIViewRepresentable {
    let session: AVCaptureSession
    let onRotate: (UIInterfaceOrientation) -> Void

    final class PreviewView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
        var onRotate: (UIInterfaceOrientation) -> Void = { _ in }
        private var reported = UIInterfaceOrientation.unknown

        override func layoutSubviews() {
            super.layoutSubviews()
            followInterface()
        }

        /// Main thread. Rotation relayouts the view; the preview connection may
        /// appear later, once the capture queue has attached the camera.
        func followInterface() {
            guard let orientation = window?.windowScene?.interfaceOrientation,
                  let video = AVCaptureVideoOrientation(orientation) else { return }
            if let connection = previewLayer.connection, connection.isVideoOrientationSupported,
               connection.videoOrientation != video {
                connection.videoOrientation = video
            }
            if orientation != reported {
                reported = orientation
                onRotate(orientation)
            }
        }
    }

    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        view.previewLayer.session = session
        view.previewLayer.videoGravity = .resizeAspectFill
        view.onRotate = onRotate
        return view
    }

    func updateUIView(_ uiView: PreviewView, context: Context) {
        uiView.onRotate = onRotate
        uiView.followInterface()
    }
}

private extension AVCaptureVideoOrientation {
    init?(_ interface: UIInterfaceOrientation) {
        switch interface {
        case .portrait: self = .portrait
        case .portraitUpsideDown: self = .portraitUpsideDown
        case .landscapeLeft: self = .landscapeLeft
        case .landscapeRight: self = .landscapeRight
        default: return nil
        }
    }
}
#endif
