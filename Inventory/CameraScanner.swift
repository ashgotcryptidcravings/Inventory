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

    /// What the analysis currently sees. Drives the status message and, on Mac, the dot.
    enum Signal: Equatable {
        case clear      // nothing barcode-like in view
        case anchor     // stripes or an unconfirmed read: analyzing frames
        case partial    // guard bars found but the digits did not resolve
        case stuck      // a barcode has been in view for a while without a read
    }

    @Published private(set) var status: Status = .starting
    @Published private(set) var signal: Signal = .clear
    /// Called once with the accepted code.
    var onCode: (ScannedCode) -> Void = { _ in }

    let session = AVCaptureSession()
    static let sessionQueue = DispatchQueue(label: "inventory.camera.session", qos: .userInitiated)
    private let capture = CameraManager.sessionQueue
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
    private var pacer = ScanPacer()
    private var lastAnalysis = -Double.infinity
    private var previous: (value: String, time: Double)?
    // Analysis queue: anchor tracking and the tall-bar reader.
    private var lastBars = -Double.infinity
    private var lastLocate = -Double.infinity
    private var locateGap = 0.0
    private var lastAnchor: BarcodeAnchor?
    private var barsGap = 0.08
    private var lastCrop = -Double.infinity
    private var anchorSeen = -Double.infinity
    private var anchorSince: Double?
    private var partialSeen = -Double.infinity
    private var published = Signal.clear
    private var active = false  // main thread only
    /// Experimental curved label scanning. Off unless the user turns it on.
    @Published private(set) var wrapGuide = WrapScan.Guide.idle
    /// Its own queue and decoder, below the direct one. It can be slow without
    /// ever delaying a normal scan.
    private let wrapQueue = DispatchQueue(label: "inventory.camera.wrap", qos: .utility)
    private let wrapRequest = VNDetectBarcodesRequest() // wrapQueue only
    /// Single frames of thin tubes. Apart from turning, which can't wait for it.
    private let tubeQueue = DispatchQueue(label: "inventory.camera.tube", qos: .utility)
    private let tubeRequest = VNDetectBarcodesRequest() // tubeQueue only
    private var wrap = WrapScan() // wrapQueue only
    private var lastFlat = -Double.infinity // wrapQueue only
    private var flatGap = 0.25 // wrapQueue only
    private var flatRevision = 0 // wrapQueue only
    private var publishedGuide = WrapScan.Guide.idle // wrapQueue only
    // Analysis queue only.
    private var wrapping = false
    private var wrapBusy = false
    private var tubeBusy = false
    private var lastWrap = -Double.infinity
    private var wrapGap = 1.0 / 30
    private var wrapSpot: CurvedQR.Spot?
    private var spotTime = -Double.infinity
    private var lastTube = -Double.infinity
    private var tubeGap = 0.2
    /// Goes up on every reset, so a result from before it is ignored.
    private var wrapRun = 0
    #if os(iOS)
    /// Back camera choices, offered only when this phone has them.
    enum Lens: String, CaseIterable, Identifiable {
        case auto, macro, wide, ultraWide
        var id: String { rawValue }
        var title: String {
            switch self {
            case .auto: return "Auto"
            case .macro: return "Macro"
            case .wide: return "1×"
            case .ultraWide: return "0.5×"
            }
        }
        var spoken: String {
            switch self {
            case .auto: return "Automatic lens"
            case .macro: return "Macro"
            case .wide: return "Wide lens"
            case .ultraWide: return "Ultra wide lens"
            }
        }
    }

    @Published private(set) var torchAvailable = false
    @Published private(set) var torchOn = false
    @Published private(set) var lenses: [Lens] = []
    @Published private(set) var lens: Lens = .auto
    /// Main thread, set before start. Falls back if this phone lacks the lens.
    var preferredLens: Lens = .auto
    private var device: AVCaptureDevice?
    // Capture queue only.
    private var input: AVCaptureDeviceInput?
    private var metadata: AVCaptureMetadataOutput?
    private var lensDevices: [Lens: AVCaptureDevice] = [:]
    private var controls: CameraControls?
    private var lensSlot: Int? // positions of our pickers on the Camera Control
    private var lightSlot: Int?
    /// The Camera Control's overlay is showing: hide the on-screen picker and message.
    @Published private(set) var controlsFullscreen = false
    private var macroZoom: CGFloat = 2
    private var textOrientation: CGImagePropertyOrientation = .right // analysis queue only
    #else
    private var webcamFilter = WebcamFilter()
    private var favorBars = false
    @Published private(set) var resolution = ""
    @Published private(set) var ringOpacity = 0.9
    let backlight = ScannerBacklight()
    #endif

    override init() {
        super.init()
        if #available(iOS 16.0, macOS 13.0, *) {
            request.revision = VNDetectBarcodesRequestRevision3
            wrapRequest.revision = VNDetectBarcodesRequestRevision3
            tubeRequest.revision = VNDetectBarcodesRequestRevision3
        }
    }

    func start() {
        guard !active else { return }
        active = true
        #if os(iOS)
        lensLock.lock(); lensRequest = preferredLens; lensLock.unlock()
        #endif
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

    /// Main thread. Turning it off, like every other reset, drops the stored crops.
    func setWrapping(_ on: Bool) {
        analysis.async {
            self.wrapping = on
            self.resetWrap()
        }
    }

    /// Analysis queue.
    private func resetWrap() {
        wrapRun += 1
        wrapSpot = nil
        wrapQueue.async {
            self.wrap.reset()
            self.flatRevision = 0
            self.showWrap(.idle)
        }
    }

    /// wrapQueue.
    private func showWrap(_ guide: WrapScan.Guide) {
        guard guide != publishedGuide else { return }
        publishedGuide = guide
        DispatchQueue.main.async { self.wrapGuide = self.active ? guide : .idle }
    }

    func stop() {
        guard active else { return }
        active = false
        setWrapping(false)
        #if os(macOS)
        backlight.restore()
        #else
        controlsFullscreen = false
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
                #if os(iOS)
                cameraControlLog("Scanner running \(self.session.isRunning)")
                #endif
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
        let available = discoverLenses()
        let chosen = resolve(preferredLensSnapshot(), in: available)
        let device = chosen.flatMap { lensDevices[$0] } ?? AVCaptureDevice.default(for: .video)
        DispatchQueue.main.async {
            self.lenses = available
            if let chosen = chosen { self.lens = chosen }
        }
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
        #if os(iOS)
        self.input = input
        #endif
        guard session.canAddOutput(output) else {
            session.removeInput(input)
            throw CameraError("Camera frames unavailable.")
        }
        output.alwaysDiscardsLateVideoFrames = true
        session.addOutput(output)
        #if os(iOS)
        // More pixels per bar for thin, tall barcodes. Late frames are still dropped.
        let presets: [AVCaptureSession.Preset] = [.hd4K3840x2160, .hd1920x1080, .hd1280x720]
        #else
        let presets: [AVCaptureSession.Preset] = [.hd1920x1080, .hd1280x720]
        #endif
        for preset in presets where session.canSetSessionPreset(preset) {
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
            self.metadata = metadata
        }
        installControls(camera, lens: chosen ?? .wide)
        self.device = camera
        DispatchQueue.main.async { self.torchAvailable = camera.hasTorch }
        #endif
        do {
            try camera.lockForConfiguration()
            defer { camera.unlockForConfiguration() }
            #if os(iOS)
            useFastestFormat(camera) // before zoom, which a format change resets
            #endif
            if camera.isExposureModeSupported(.continuousAutoExposure) { camera.exposureMode = .continuousAutoExposure }
            if camera.isFocusModeSupported(.continuousAutoFocus) { camera.focusMode = .continuousAutoFocus }
            #if os(iOS)
            if camera.isAutoFocusRangeRestrictionSupported { camera.autoFocusRangeRestriction = .near }
            if camera.isLowLightBoostSupported { camera.automaticallyEnablesLowLightBoostWhenAvailable = true }
            applyLens(chosen ?? .wide, to: camera)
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
    // MARK: Lenses

    private let lensLock = NSLock()
    private var lensRequest: Lens = .auto

    private func preferredLensSnapshot() -> Lens {
        lensLock.lock(); defer { lensLock.unlock() }
        return lensRequest
    }

    /// Capture queue. Records which back cameras exist and what they can do.
    private func discoverLenses() -> [Lens] {
        let back = AVCaptureDevice.Position.back
        var found = [Lens: AVCaptureDevice]()
        // Triple or dual-wide: the system switches to the ultra wide for close labels.
        if let virtual = AVCaptureDevice.default(.builtInTripleCamera, for: .video, position: back)
            ?? AVCaptureDevice.default(.builtInDualWideCamera, for: .video, position: back) {
            found[.auto] = virtual
            if let factor = virtual.virtualDeviceSwitchOverVideoZoomFactors.first {
                macroZoom = CGFloat(truncating: factor)
            }
        }
        if let wide = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: back) {
            found[.wide] = wide
        }
        if let ultra = AVCaptureDevice.default(.builtInUltraWideCamera, for: .video, position: back) {
            found[.ultraWide] = ultra
            // Non-Pro ultra wides are fixed focus and cannot focus close.
            if ultra.isFocusModeSupported(.continuousAutoFocus), (1..<100).contains(ultra.minimumFocusDistance) {
                found[.macro] = ultra
            }
        }
        lensDevices = found
        return Lens.allCases.filter { found[$0] != nil }
    }

    private func resolve(_ preferred: Lens, in available: [Lens]) -> Lens? {
        if available.contains(preferred) { return preferred }
        return [.auto, .wide].first(where: available.contains) ?? available.first
    }

    /// Caller holds the configuration lock.
    private func applyLens(_ lens: Lens, to camera: AVCaptureDevice) {
        switch lens {
        case .auto:
            // Zoom factor 1 is the ultra wide. Start at the familiar 1x wide view.
            if let wide = camera.virtualDeviceSwitchOverVideoZoomFactors.first {
                camera.videoZoomFactor = min(CGFloat(truncating: wide), camera.maxAvailableVideoZoomFactor)
            }
            if camera.isVirtualDevice && camera.primaryConstituentDeviceSwitchingBehavior != .unsupported {
                camera.setPrimaryConstituentDeviceSwitchingBehavior(.auto, restrictedSwitchingBehaviorConditions: [])
            }
        case .macro:
            // The ultra wide cropped to the 1x framing, like the Camera app's macro.
            camera.videoZoomFactor = max(1, min(macroZoom, camera.maxAvailableVideoZoomFactor))
        case .wide, .ultraWide:
            camera.videoZoomFactor = 1
        }
    }

    /// Capture queue, inside the session configuration.
    private func installControls(_ camera: AVCaptureDevice, lens: Lens) {
        if controls == nil {
            controls = CameraControls(session: session) { [weak self] full in
                guard let self = self, self.active else { return }
                self.controlsFullscreen = full
            }
        }
        guard let controls = controls else { return }
        var pickers = [CameraControls.Picker]()
        lensSlot = nil
        lightSlot = nil
        let options = Lens.allCases.filter { lensDevices[$0] != nil }
        if options.count > 1 {
            lensSlot = pickers.count
            pickers.append(.init(title: "Lens", symbol: "camera.aperture", options: options.map(\.title),
                                 selected: options.firstIndex(of: lens) ?? 0) { [weak self] index in
                guard index >= 0, index < options.count else { return }
                guard let self = self, self.active else { return }
                self.select(options[index])
            })
        }
        if camera.hasTorch {
            lightSlot = pickers.count
            pickers.append(.init(title: "Flashlight", symbol: "flashlight.on.fill", options: ["Off", "On"],
                                 selected: camera.torchMode == .on ? 1 : 0) { [weak self] index in
                guard let self = self, self.active else { return }
                self.capture.async {
                    guard self.device === camera else { return }
                    self.setTorch(index == 1)
                }
            })
        }
        controls.install(device: camera, pickers: pickers)
    }

    /// The highest frame rate in an 8-bit 4:2:0 format at least 1080p wide. 4K wins
    /// only if it also reaches 120 fps. 10-bit HDR modes are skipped: the scanner
    /// reads 8-bit luminance.
    private func fastestFormat(_ camera: AVCaptureDevice) -> AVCaptureDevice.Format? {
        func rate(_ format: AVCaptureDevice.Format) -> Double {
            format.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 0
        }
        func width(_ format: AVCaptureDevice.Format) -> Int32 {
            CMVideoFormatDescriptionGetDimensions(format.formatDescription).width
        }
        let usable = camera.formats.filter { format in
            let type = CMFormatDescriptionGetMediaSubType(format.formatDescription)
            return (type == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange ||
                    type == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange) && width(format) >= 1920
        }
        let fastUHD = usable.filter { width($0) >= 3840 && rate($0) >= 120 }
        let pool = fastUHD.isEmpty ? usable : fastUHD
        return pool.max { a, b in
            rate(a) != rate(b) ? rate(a) < rate(b) : width(a) < width(b)
        }
    }

    /// Caller holds the configuration lock.
    private func useFastestFormat(_ camera: AVCaptureDevice) {
        guard let format = fastestFormat(camera),
              let range = format.videoSupportedFrameRateRanges.max(by: { $0.maxFrameRate < $1.maxFrameRate }) else { return }
        camera.activeFormat = format
        camera.activeVideoMinFrameDuration = range.minFrameDuration
        // In dim light, let auto exposure slow to 30 fps rather than go dark.
        let floor = CMTime(value: 1, timescale: 30)
        camera.activeVideoMaxFrameDuration = range.minFrameRate <= 30 && range.maxFrameRate >= 30
            ? floor : range.maxFrameDuration
    }

    /// Main thread.
    func select(_ lens: Lens) {
        guard lens != self.lens || !active else { return }
        UserDefaults.standard.set(lens.rawValue, forKey: "scannerLens")
        preferredLens = lens
        lensLock.lock(); lensRequest = lens; lensLock.unlock()
        guard active else { return }
        capture.async { self.switchLens(to: lens) }
    }

    private func switchLens(to lens: Lens) {
        guard let camera = lensDevices[lens], let old = input, session.isRunning else { return }
        analysis.async { self.resetWrap() }
        if camera != old.device {
            guard let new = try? AVCaptureDeviceInput(device: camera) else { return }
            setTorch(false)
            session.beginConfiguration()
            session.removeInput(old)
            if !session.canAddInput(new) {
                for preset in [AVCaptureSession.Preset.hd1920x1080, .hd1280x720] where session.canSetSessionPreset(preset) {
                    session.sessionPreset = preset
                    if session.canAddInput(new) { break }
                }
            }
            guard session.canAddInput(new) else {
                if session.canAddInput(old) { session.addInput(old) }
                session.commitConfiguration()
                return
            }
            session.addInput(new)
            input = new
            device = camera
            // New connections can drop the requested symbologies.
            if let metadata = metadata {
                let types: [AVMetadataObject.ObjectType] = [.qr, .aztec, .pdf417, .ean8, .ean13, .code128]
                metadata.metadataObjectTypes = types.filter(metadata.availableMetadataObjectTypes.contains)
            }
            installControls(camera, lens: lens)
            session.commitConfiguration()
        } else if let slot = lensSlot {
            controls?.select(picker: slot, index: Lens.allCases.filter { lensDevices[$0] != nil }.firstIndex(of: lens) ?? 0)
        }
        do {
            try camera.lockForConfiguration()
            defer { camera.unlockForConfiguration() }
            if camera.activeFormat != fastestFormat(camera) { useFastestFormat(camera) }
            if camera.isExposureModeSupported(.continuousAutoExposure) { camera.exposureMode = .continuousAutoExposure }
            if camera.isFocusModeSupported(.continuousAutoFocus) { camera.focusMode = .continuousAutoFocus }
            if camera.isAutoFocusRangeRestrictionSupported { camera.autoFocusRangeRestriction = .near }
            if camera.isLowLightBoostSupported { camera.automaticallyEnablesLowLightBoostWhenAvailable = true }
            applyLens(lens, to: camera)
        } catch {}
        DispatchQueue.main.async {
            self.lens = lens
            self.torchAvailable = camera.hasTorch
        }
    }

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
        analysis.async { self.textOrientation = mapped; self.resetWrap() }
    }

    /// Tap to focus. Stays continuous so moving the phone refocuses.
    func focus(at point: CGPoint) {
        adjust { camera in
            if camera.isFocusPointOfInterestSupported && camera.isFocusModeSupported(.continuousAutoFocus) {
                camera.focusPointOfInterest = point
                camera.focusMode = .continuousAutoFocus
            }
            if camera.isExposurePointOfInterestSupported && camera.isExposureModeSupported(.continuousAutoExposure) {
                camera.exposurePointOfInterest = point
                camera.exposureMode = .continuousAutoExposure
            }
        }
    }

    func zoom(by scale: CGFloat) {
        analysis.async { self.resetWrap() }   // sizes no longer match
        adjust { camera in
            let wide = camera.virtualDeviceSwitchOverVideoZoomFactors.first.map { CGFloat(truncating: $0) } ?? 1
            let upper = min(camera.maxAvailableVideoZoomFactor, wide * 6)
            camera.videoZoomFactor = max(camera.minAvailableVideoZoomFactor, min(camera.videoZoomFactor * scale, upper))
        }
    }

    private func adjust(_ change: @escaping (AVCaptureDevice) -> Void) {
        capture.async {
            guard let camera = self.device, self.session.isRunning else { return }
            do {
                try camera.lockForConfiguration()
                defer { camera.unlockForConfiguration() }
                change(camera)
            } catch { return }
        }
    }

    func interruptionChanged(_ notification: Notification) {
        guard active, notification.object as? AVCaptureSession === session else { return }
        controlsFullscreen = false
        if notification.name == .AVCaptureSessionWasInterrupted {
            cameraControlLog("Scanner interrupted")
            analysis.async { self.resetWrap() }
            status = .starting
            capture.async { self.setTorch(false) }
            return
        }
        let current = lens
        capture.async {
            guard let camera = self.device else { return }
            self.session.beginConfiguration()
            self.installControls(camera, lens: current)
            self.session.commitConfiguration()
            if !self.session.isRunning { self.session.startRunning() }
            cameraControlLog("Scanner resumed \(self.session.isRunning)")
            DispatchQueue.main.async {
                guard self.active else { return }
                self.status = self.session.isRunning ? .scanning : .failed("Camera unavailable")
            }
        }
    }

    func toggleTorch() {
        guard active, status == .scanning else { return }
        capture.async { self.setTorch(self.device?.torchMode != .on) }
    }

    private func setTorch(_ enabled: Bool) {
        guard let camera = device, camera.hasTorch,
              !enabled || (session.isRunning && !session.isInterrupted) else { return }
        do {
            try camera.lockForConfiguration()
            defer { camera.unlockForConfiguration() }
            if enabled { try camera.setTorchModeOn(level: 0.35) } else { camera.torchMode = .off }
        } catch { cameraControlLog("Scanner torch adjustment failed") }
        let on = camera.torchMode == .on
        if let slot = lightSlot { controls?.select(picker: slot, index: on ? 1 : 0) }
        DispatchQueue.main.async { self.torchOn = on }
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
        #if os(iOS)
        let interval = 1.0 / 60 // the metadata reader still sees every frame
        #else
        let interval = 1.0 / 24
        #endif
        guard now - lastAnalysis >= interval, let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        #if os(macOS)
        if lastAnalysis == -Double.infinity {
            let dimensions = "\(CVPixelBufferGetWidth(buffer)) × \(CVPixelBufferGetHeight(buffer))"
            DispatchQueue.main.async { if self.active { self.resolution = dimensions } }
        }
        #endif
        lastAnalysis = now
        pacer.frame(at: now)
        defer { updateSignal(at: now) }
        if decode(VNImageRequestHandler(cvPixelBuffer: buffer, options: [:]), at: now, recovered: false) { return }
        let anchor = locate(buffer, at: now)
        if let anchor = anchor {
            anchorSeen = now
            if readTallBars(buffer, anchor, at: now) { return }
        }
        if wrapping { readWrapped(buffer, anchor, at: now) }
        let steps = pacer.steps(at: now)
        guard !steps.isEmpty else { return }
        let began = ProcessInfo.processInfo.systemUptime
        defer {
            let finished = ProcessInfo.processInfo.systemUptime
            pacer.finished(at: finished, cost: finished - began)
        }
        if steps.contains(.crop), let anchor = anchor, now - lastCrop >= 0.24 {
            lastCrop = now
            if decodeAnchor(buffer, anchor, at: now) { return }
        }
        if steps.contains(.contrast), now - lastContrast >= 0.32 {
            lastContrast = now
            if retryFullFrame(buffer, at: now) { return }
        }
        readPrintedDigits(buffer, at: now)
        guard steps.contains(.center), let frame = ScanFrame(buffer) else { return }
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

    /// Only frames the direct decoder couldn't read get here. This copies small
    /// crops and hands them over. One at a time, never a backlog. A turn decode
    /// needs views that are new since the last one, so two matching reads never
    /// come from the same pixels.
    private func readWrapped(_ buffer: CVPixelBuffer, _ anchor: BarcodeAnchor?, at now: Double) {
        guard !wrapBusy, now - lastWrap >= wrapGap else { return }
        let tubeTurn = !tubeBusy && now - lastTube >= tubeGap
        // Turning is measured from the can's own center, which the code's position
        // doesn't show. Assume the middle of the picture, as the message asks, unless
        // the item is clearly elsewhere. The spot stays put for a whole turn.
        let cut = LumaPlane.with(buffer) { luma -> (WrapScan.Crop?, [CurvedQR.Patch]) in
            let spots = tubeTurn || wrapSpot == nil ? CurvedQR.spots(luma, limit: 2) : []
            if wrapSpot == nil {
                if let box = anchor?.bounds() {
                    // Bars come into view a few at a time, so leave room for the rest.
                    let room = 320 * Double(max(1, min(luma.width, luma.height) / 900))
                    wrapSpot = .init(x: Double(box.midX), y: Double(box.midY), size: max(room, Double(max(box.width, box.height)) * 1.3))
                } else { wrapSpot = spots.first }
                let middle = 160 * Double(max(1, min(luma.width, luma.height) / 900))
                if let spot = wrapSpot, abs(spot.x - Double(luma.width) / 2) < middle, abs(spot.y - Double(luma.height) / 2) < middle {
                    wrapSpot = .init(x: Double(luma.width) / 2, y: Double(luma.height) / 2, size: middle * 2)
                }
                spotTime = now
            }
            let crop = wrapSpot.map { WrapScan.Crop(luma, x: $0.x, y: $0.y, size: $0.size) } ?? WrapScan.Crop(luma)
            return (crop, tubeTurn ? spots.compactMap { CurvedQR.cut(luma, $0.x, $0.y, $0.size) } : [])
        }
        guard let cut = cut, let crop = cut.0 else { return }
        if tubeTurn { readTube(cut.1, at: now) }
        wrapBusy = true
        lastWrap = now
        let run = wrapRun, pause = max(0.6, pacer.confirmation)
        wrapQueue.async {
            let began = ProcessInfo.processInfo.systemUptime
            let guide = self.wrap.add(crop, at: now, pause: pause)
            self.showWrap(guide)
            let cost = ProcessInfo.processInfo.systemUptime - began
            self.wrap.capacity = cost < 0.006 ? 50 : cost < 0.02 ? 30 : 15
            let found = self.decodeWrapped(at: began)
            self.analysis.async {
                self.wrapBusy = false
                self.wrapGap = max(1.0 / 30, cost)
                // Keep looking at one place long enough for a turn to show. If
                // nothing moves there, look again for the item.
                if guide != .idle { self.spotTime = now } else if now - self.spotTime > 2 { self.wrapSpot = nil }
                guard self.wrapping, run == self.wrapRun, let found = found else { return }
                // The same confirmation rules as every other read.
                _ = self.consider(found.value, found.symbology, confidence: found.confidence, at: now, recovered: true)
            }
        }
    }

    /// A thin tube often shows the whole code at once, so one frame can do.
    private func readTube(_ patches: [CurvedQR.Patch], at now: Double) {
        lastTube = now
        guard !patches.isEmpty else { return }
        tubeBusy = true
        let run = wrapRun
        tubeQueue.async {
            let began = ProcessInfo.processInfo.systemUptime
            var found: (value: String, symbology: VNBarcodeSymbology, confidence: Float)?
            for patch in patches where found == nil {
                for image in CurvedQR.flattened(patch) where found == nil { found = self.decodeFlat(image, self.tubeRequest) }
            }
            let finished = ProcessInfo.processInfo.systemUptime
            self.analysis.async {
                self.tubeBusy = false
                self.lastTube = finished
                self.tubeGap = max(0.2, finished - began)
                guard self.wrapping, run == self.wrapRun, let found = found else { return }
                _ = self.consider(found.value, found.symbology, confidence: found.confidence, at: now, recovered: true)
            }
        }
    }

    /// On the queue that owns `request`.
    private func decodeFlat(_ image: CGImage, _ request: VNDetectBarcodesRequest) -> (value: String, symbology: VNBarcodeSymbology, confidence: Float)? {
        do { try VNImageRequestHandler(cgImage: image, options: [:]).perform([request]) } catch { return nil }
        let reads = (request.results ?? []).filter { $0.payloadStringValue?.isEmpty == false }
        // Two different codes in one picture: leave it to a closer look.
        guard Set(reads.compactMap(\.payloadStringValue)).count == 1, let best = reads.max(by: { $0.confidence < $1.confidence }),
              let value = best.payloadStringValue else { return nil }
        return (value, best.symbology, best.confidence)
    }

    /// wrapQueue.
    private func decodeWrapped(at now: Double) -> (value: String, symbology: VNBarcodeSymbology, confidence: Float)? {
        guard wrap.revision != flatRevision, now - lastFlat >= flatGap, let flat = wrap.flattened(),
              let image = WrapScan.image(flat) else { return nil }
        flatRevision = wrap.revision
        defer {
            let finished = ProcessInfo.processInfo.systemUptime
            lastFlat = finished
            flatGap = max(0.2, finished - now)
        }
        return decodeFlat(image, wrapRequest)
    }

    /// About 1 ms optimized but about 50 ms in an unoptimized Debug build on the Intel
    /// Mac, so it is spaced by its own cost. Between runs the last anchor stands in.
    private func locate(_ buffer: CVPixelBuffer, at time: Double) -> BarcodeAnchor? {
        guard time - lastLocate >= locateGap else { return time - anchorSeen < 0.4 ? lastAnchor : nil }
        let began = ProcessInfo.processInfo.systemUptime
        lastAnchor = LumaPlane.with(buffer) { BarcodeLocator.find($0) } ?? nil
        let finished = ProcessInfo.processInfo.systemUptime
        lastLocate = finished
        locateGap = (finished - began) * 2
        return lastAnchor
    }

    /// Averages lines along the bars. Spaced by its own cost so a Debug build or an
    /// Intel Mac never spends more than about 30% of the analysis queue here.
    private func readTallBars(_ buffer: CVPixelBuffer, _ anchor: BarcodeAnchor, at time: Double) -> Bool {
        guard time - lastBars >= barsGap else { return false }
        let began = ProcessInfo.processInfo.systemUptime
        let read = LumaPlane.with(buffer) { RetailBarReader.read($0, anchor) } ?? .none
        let finished = ProcessInfo.processInfo.systemUptime
        lastBars = finished
        barsGap = max(0.08, (finished - began) * 2.5)
        switch read {
        case .code(let digits):
            return consider(digits, digits.count == 8 ? .ean8 : .ean13, confidence: 0, at: time, recovered: true)
        case .partial:
            partialSeen = time
            return false
        case .none:
            return false
        }
    }

    /// Vision on the anchor region alone, enlarged so thin bars span more pixels.
    private func decodeAnchor(_ buffer: CVPixelBuffer, _ anchor: BarcodeAnchor, at time: Double) -> Bool {
        let width = CGFloat(CVPixelBufferGetWidth(buffer)), height = CGFloat(CVPixelBufferGetHeight(buffer))
        let box = anchor.bounds().intersection(CGRect(x: 0, y: 0, width: width, height: height))
        guard box.width >= 32, box.height >= 16 else { return false }
        // CoreImage puts the origin at the bottom left.
        let region = CGRect(x: box.minX, y: height - box.maxY, width: box.width, height: box.height)
        let scale = max(1, min(3, 960 / max(box.width, box.height)))
        let image = CIImage(cvPixelBuffer: buffer)
            .cropped(to: region)
            .transformed(by: CGAffineTransform(translationX: -region.minX, y: -region.minY))
            .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            .applyingFilter("CIColorControls", parameters: ["inputSaturation": 0, "inputContrast": 1.3])
        return decode(VNImageRequestHandler(ciImage: image, options: [:]), at: time, recovered: true)
    }

    /// Hysteresis keeps the message and dot from flickering between frames.
    private func updateSignal(at now: Double) {
        let anchored = now - anchorSeen < 0.4
        if anchored { anchorSince = anchorSince ?? now } else { anchorSince = nil }
        let next: Signal
        if now - partialSeen < 1.2 { next = .partial }
        else if let since = anchorSince, now - since > 3.5 { next = .stuck }
        else if anchored { next = .anchor }
        else { next = .clear }
        guard next != published else { return }
        published = next
        DispatchQueue.main.async { if self.active { self.signal = next } }
    }

    private func retryFullFrame(_ buffer: CVPixelBuffer, at time: Double) -> Bool {
        #if os(macOS)
        if let image = webcamFilter.image(buffer, bars: favorBars) {
            let found = decode(VNImageRequestHandler(cgImage: image, options: [:]), at: time, recovered: true)
            // Keep the same filter for a second independent confirmation.
            if !found { favorBars.toggle() }
            return found
        }
        #endif
        let enhanced = CIImage(cvPixelBuffer: buffer)
            .applyingFilter("CIColorControls", parameters: ["inputSaturation": 0, "inputContrast": 1.6])
        return decode(VNImageRequestHandler(ciImage: enhanced, options: [:]), at: time, recovered: true)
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
        return consider(value, best.symbology, confidence: best.confidence, at: time, recovered: recovered)
    }

    /// Shared by Vision and the tall-bar reader, so two different decoders reading
    /// the same number in consecutive frames also confirm each other.
    private func consider(_ value: String, _ symbology: VNBarcodeSymbology, confidence: Float,
                          at time: Double, recovered: Bool) -> Bool {
        lastSymbol = time
        let code = Self.normalize(value, symbology)
        let reliable = code.kind == .qr || code.kind == .aztec || code.kind == .pdf417
        let repeated = previous.map { $0.value == value && time > $0.time && time - $0.time < pacer.confirmation } ?? false
        previous = (value, time)
        // A complementary pair may appear only once. Accept a fully decoded
        // error-corrected symbol at high confidence even from that single pair.
        let threshold: Float = recovered ? 0.98 : 0.9
        guard repeated || (reliable && confidence >= threshold) else {
            anchorSeen = time // a read is waiting for confirmation
            return true
        }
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
    #if os(iOS)
    @AppStorage("scannerLens") private var savedLens = CameraManager.Lens.auto.rawValue
    #endif
    @AppStorage("scanWrapping") private var wrapping = false
    /// The opening instruction shows briefly, then only status changes appear.
    @State private var introDone = false
    @State private var shownMessage = ""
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
            CameraPreview(session: scanner.session, onRotate: scanner.interfaceRotated,
                          onFocus: scanner.focus, onZoom: scanner.zoom,
                          onPress: scanner.status == .scanning ? { scanner.toggleTorch() } : nil)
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
                    #if os(macOS)
                    if scanner.status == .scanning {
                        Circle()
                            .fill(dotColor)
                            .frame(width: 12, height: 12)
                            .overlay(Circle().stroke(Color.black.opacity(0.45), lineWidth: 1))
                            .animation(.easeInOut(duration: 0.15), value: scanner.signal)
                            .help(dotHelp)
                            .accessibilityLabel(dotHelp)
                    }
                    #endif
                    Spacer()
                    Button { wrapping.toggle() } label: {
                        Image(systemName: wrapping ? "cylinder.fill" : "cylinder")
                            .font(.system(size: 19))
                            .foregroundColor(wrapping ? .yellow : .white)
                            .frame(width: 36, height: 36)
                            .background(Circle().fill(Color.black.opacity(0.6)))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(wrapping ? "Turn off curved label scanning" : "Turn on curved label scanning")
                    .help("Curved labels (experimental): hold the camera still and turn the item")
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
                    if scanner.torchAvailable && !scanner.controlsFullscreen {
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
                Text(shownMessage)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundColor(.white)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(Capsule().fill(Color.black.opacity(0.6)))
                    .opacity(message == nil || controlsHidden ? 0 : 1)
                    .animation(.easeInOut(duration: 0.35), value: message)
                    #if os(macOS)
                    .help(scanner.resolution.isEmpty ? "Camera scanner" : "Camera input: " + scanner.resolution)
                    #endif
                #if os(iOS)
                if scanner.lenses.count > 1 {
                    lensPicker.padding(.top, 10)
                        .disabled(scanner.controlsFullscreen)
                        .accessibilityHidden(scanner.controlsFullscreen)
                        .opacity(scanner.controlsFullscreen ? 0 : 1)
                        .animation(.easeInOut(duration: 0.2), value: scanner.controlsFullscreen)
                }
                #endif
            }
            .padding(20)
        }
        .onChange(of: message) { if let text = $0 { shownMessage = text } }
        .task(id: scanner.status == .scanning) {
            guard scanner.status == .scanning, !introDone else { return }
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            introDone = true
        }
        #if os(macOS)
        .frame(minWidth: 640, minHeight: 480)
        .onChange(of: illuminated) { enabled in
            if enabled { scanner.backlight.raise() } else { scanner.backlight.restore() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
            scanner.backlight.restore()
        }
        #else
        .onReceive(NotificationCenter.default.publisher(for: .AVCaptureSessionWasInterrupted, object: scanner.session)
            .receive(on: DispatchQueue.main), perform: scanner.interruptionChanged)
        .onReceive(NotificationCenter.default.publisher(for: .AVCaptureSessionInterruptionEnded, object: scanner.session)
            .receive(on: DispatchQueue.main), perform: scanner.interruptionChanged)
        #endif
        .onAppear {
            scanner.onCode = { code in
                onCode(code)
                dismiss()
            }
            shownMessage = message ?? ""
            #if os(iOS)
            scanner.preferredLens = CameraManager.Lens(rawValue: savedLens) ?? .auto
            #endif
            scanner.start()
            scanner.setWrapping(wrapping)
        }
        .onChange(of: wrapping) { scanner.setWrapping($0) }
        .onDisappear { scanner.stop() }
    }

    #if os(macOS)
    private var dotColor: Color {
        switch scanner.signal {
        case .clear: return .green
        case .anchor: return .yellow
        case .partial, .stuck: return .red
        }
    }

    private var dotHelp: String {
        switch scanner.signal {
        case .clear: return "Scanning, nothing found yet"
        case .anchor: return "Barcode found, analyzing frames"
        case .partial: return "Partial scan"
        case .stuck: return "Barcode found but not readable"
        }
    }
    #endif

    #if os(iOS)
    private var lensPicker: some View {
        HStack(spacing: 2) {
            ForEach(scanner.lenses) { option in
                let selected = option == scanner.lens
                Button {
                    scanner.select(option)
                } label: {
                    Text(option.title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(selected ? .yellow : .white)
                        .padding(.horizontal, 11)
                        .frame(minHeight: 32)
                        .background(Capsule().fill(Color.white.opacity(selected ? 0.2 : 0)))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(option.spoken)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(3)
        .background(Capsule().fill(Color.black.opacity(0.6)))
        .animation(.easeInOut(duration: 0.15), value: scanner.lens)
    }
    #endif

    private var controlsHidden: Bool {
        #if os(iOS)
        return scanner.controlsFullscreen
        #else
        return false
        #endif
    }

    /// Mac previews are mirrored, so never say left or right.
    private var wrapMessage: String? {
        guard wrapping else { return nil }
        switch scanner.wrapGuide {
        case .idle: return "Curved label mode: show the code, then turn the item slowly if it isn't read"
        case .turning(let progress): return "Keep turning the same way · \(Int(progress * 100))%"
        case .slower: return "Turn more slowly"
        case .steady: return "Hold steady and keep the item in the middle"
        }
    }

    /// nil hides the message bar.
    private var message: String? {
        switch scanner.status {
        case .starting: return "Starting camera…"
        case .scanning:
            if let text = wrapMessage { return text }
            switch scanner.signal {
            case .anchor: return "Barcode found, reading…"
            case .partial: return "Partial scan, try again"
            case .stuck: return Platform.isMac ? "Can't read it yet. Move closer or add light"
                : "Can't read it yet. Move back a little or tap to focus"
            case .clear: return introDone ? nil : "Show a barcode, QR code or printed UPC/EAN digits anywhere in view"
            }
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
struct CameraPreview: UIViewRepresentable {
    let session: AVCaptureSession
    let onRotate: (UIInterfaceOrientation) -> Void
    var gravity: AVLayerVideoGravity = .resizeAspectFill
    var onFocus: ((CGPoint) -> Void)?
    var onZoom: ((CGFloat) -> Void)?
    /// Camera Control click or volume button (iOS 17.2 and later).
    var onPress: (() -> Void)?

    final class PreviewView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
        var onRotate: (UIInterfaceOrientation) -> Void = { _ in }
        var onFocus: ((CGPoint) -> Void)?
        var onZoom: ((CGFloat) -> Void)?
        var onPress: (() -> Void)? {
            didSet { if (oldValue == nil) != (onPress == nil) { updateButtons() } }
        }
        private var buttons: UIInteraction?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            updateButtons()
        }

        private func updateButtons() {
            guard window != nil, onPress != nil else {
                if let interaction = buttons {
                    removeInteraction(interaction)
                    buttons = nil
                    cameraControlLog("Preview buttons detached")
                }
                return
            }
            guard buttons == nil else { return }
            guard let interaction = CameraRuntime.pressInteraction({ [weak self] in
                guard let self = self, self.window != nil, self.buttons != nil,
                      let session = self.previewLayer.session,
                      session.isRunning, !session.isInterrupted else { return }
                self.onPress?()
            }) else { return }
            buttons = interaction
            addInteraction(interaction)
            cameraControlLog("Preview buttons attached \(interaction.view === self)")
        }
        private var reported = UIInterfaceOrientation.unknown

        @objc func focus(_ gesture: UITapGestureRecognizer) {
            let point = previewLayer.captureDevicePointConverted(fromLayerPoint: gesture.location(in: self))
            guard (0...1).contains(point.x), (0...1).contains(point.y) else { return }
            onFocus?(point)
        }

        @objc func zoom(_ gesture: UIPinchGestureRecognizer) {
            guard gesture.state == .changed else { return }
            onZoom?(gesture.scale)
            gesture.scale = 1
        }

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
        view.previewLayer.videoGravity = gravity
        if onFocus != nil {
            view.addGestureRecognizer(UITapGestureRecognizer(target: view, action: #selector(PreviewView.focus(_:))))
        }
        if onZoom != nil {
            view.addGestureRecognizer(UIPinchGestureRecognizer(target: view, action: #selector(PreviewView.zoom(_:))))
        }
        view.onRotate = onRotate
        view.onPress = onPress
        return view
    }

    static func dismantleUIView(_ uiView: PreviewView, coordinator: ()) {
        uiView.onPress = nil
    }

    func updateUIView(_ uiView: PreviewView, context: Context) {
        uiView.onFocus = onFocus
        uiView.onZoom = onZoom
        uiView.onRotate = onRotate
        uiView.onPress = onPress
        uiView.followInterface()
    }
}

extension AVCaptureVideoOrientation {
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
