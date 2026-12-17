import Foundation

/// One attempt owns one session. Permission, shutter and timeout callbacks can
/// arrive after Cancel, Retry or a foreground transition.
struct PhotoAttempt {
    enum Phase: Equatable { case closed, starting, ready, taking, review, failed(String) }
    private(set) var phase = Phase.closed
    private(set) var id = UUID()

    mutating func begin() -> UUID {
        id = UUID()
        phase = .starting
        return id
    }

    @discardableResult
    mutating func advance(_ token: UUID, to next: Phase) -> Bool {
        guard token == id else { return false }
        switch (phase, next) {
        case (.starting, .ready), (.ready, .taking), (.taking, .review),
             (.starting, .failed), (.ready, .failed), (.taking, .failed):
            phase = next
            return true
        default: return false
        }
    }

    mutating func close() {
        id = UUID()
        phase = .closed
    }
}

#if os(iOS)
import AVFoundation
import SwiftUI

/// Owns the hardware for a single photo. The scanner uses the same serial queue
/// so the previous camera stops before another session starts.
private final class PhotoSession: NSObject, AVCapturePhotoCaptureDelegate {
    let session = AVCaptureSession()
    private let queue = CameraManager.sessionQueue
    private let output = AVCapturePhotoOutput()
    private var device: AVCaptureDevice?
    private var controls: CameraControls? // Camera Control zoom, light and exposure (iOS 18)
    /// Main thread: the Camera Control's Light picker. Set before start.
    var onLightPicker: (Bool) -> Void = { _ in }
    var onFullscreen: (Bool) -> Void = { _ in }
    private var stopped = false
    private let result: (UIImage?) -> Void
    private var capturedImage: UIImage? // Only accessed by the single shot's delegate callbacks.

    init(result: @escaping (UIImage?) -> Void) {
        self.result = result
    }

    func start(_ position: AVCaptureDevice.Position, completion: @escaping (Bool, Bool) -> Void) {
        queue.async {
            guard let camera = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: position),
                  let input = try? AVCaptureDeviceInput(device: camera),
                  self.configure(input) else {
                DispatchQueue.main.async { completion(false, false) }
                return
            }
            self.device = camera
            self.session.startRunning()
            let running = self.session.isRunning && self.output.connection(with: .video)?.isActive == true
            cameraControlLog("Photo camera running \(running)")
            let light = camera.hasTorch && camera.isTorchAvailable
            DispatchQueue.main.async { completion(running, light) }
        }
    }

    private func configure(_ input: AVCaptureDeviceInput) -> Bool {
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        guard session.canAddInput(input) else { return false }
        session.addInput(input)
        if session.canSetSessionPreset(.photo) { session.sessionPreset = .photo }
        guard session.canAddOutput(output) else { return false }
        session.addOutput(output)
        controls = CameraControls(session: session) { [weak self] full in self?.onFullscreen(full) }
        var pickers = [CameraControls.Picker]()
        if input.device.hasTorch {
            pickers.append(.init(title: "Light", symbol: "flashlight.on.fill", options: ["Off", "On"], selected: 0) { [weak self] index in
                self?.onLightPicker(index == 1)
            })
        }
        controls?.install(device: input.device, pickers: pickers)
        return true
    }

    func setLight(_ enabled: Bool, completion: @escaping (Bool) -> Void) {
        queue.async {
            guard !self.stopped else { return }
            self.changeLight(enabled)
            let on = self.device?.torchMode == .on
            self.controls?.select(picker: 0, index: on ? 1 : 0)
            DispatchQueue.main.async { completion(on) }
        }
    }

    private func changeLight(_ enabled: Bool) {
        guard let camera = device, camera.hasTorch,
              camera.isTorchModeSupported(enabled ? .on : .off) else { return }
        do {
            try camera.lockForConfiguration()
            defer { camera.unlockForConfiguration() }
            if enabled { try camera.setTorchModeOn(level: 0.35) }
            else { camera.torchMode = .off }
        } catch { return }
    }

    func focus(at point: CGPoint) {
        adjust { camera in
            if camera.isFocusPointOfInterestSupported && camera.isFocusModeSupported(.autoFocus) {
                camera.focusPointOfInterest = point
                camera.focusMode = .autoFocus
            }
            if camera.isExposurePointOfInterestSupported && camera.isExposureModeSupported(.continuousAutoExposure) {
                camera.exposurePointOfInterest = point
                camera.exposureMode = .continuousAutoExposure
            }
        }
    }

    func zoom(by scale: CGFloat) {
        adjust { camera in
            let upper = min(camera.maxAvailableVideoZoomFactor, 5)
            camera.videoZoomFactor = max(camera.minAvailableVideoZoomFactor, min(camera.videoZoomFactor * scale, upper))
        }
    }

    private func adjust(_ change: @escaping (AVCaptureDevice) -> Void) {
        queue.async {
            guard !self.stopped, let camera = self.device else { return }
            do {
                try camera.lockForConfiguration()
                defer { camera.unlockForConfiguration() }
                change(camera)
            } catch { return }
        }
    }

    func take(_ orientation: AVCaptureVideoOrientation) {
        queue.async {
            guard !self.stopped, self.session.isRunning,
                  let connection = self.output.connection(with: .video), connection.isActive else {
                DispatchQueue.main.async { self.result(nil) }
                return
            }
            if connection.isVideoOrientationSupported { connection.videoOrientation = orientation }
            let settings = AVCapturePhotoSettings()
            // Use only the user-controlled light. Avoid an automatic flash preflight.
            settings.flashMode = .off
            settings.photoQualityPrioritization = .speed
            self.output.capturePhoto(with: settings, delegate: self)
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didCapturePhotoFor resolvedSettings: AVCaptureResolvedPhotoSettings) {
        queue.async { if !self.stopped { self.changeLight(false) } }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        if error == nil, let data = photo.fileDataRepresentation() {
            capturedImage = UIImage(data: data)
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings,
                     error: Error?) {
        let image = error == nil ? capturedImage : nil
        capturedImage = nil
        DispatchQueue.main.async { self.result(image) }
    }

    func stop() {
        queue.async {
            guard !self.stopped else { return }
            self.stopped = true
            self.changeLight(false)
            if self.session.isRunning { self.session.stopRunning() }
        }
    }
}

private final class ItemPhotoCamera: ObservableObject {
    @Published private(set) var attempt = PhotoAttempt()
    @Published private(set) var lightAvailable = false
    @Published private(set) var lightOn = false
    @Published private(set) var controlsFullscreen = false
    @Published private(set) var image: UIImage?
    @Published private(set) var hardware: PhotoSession?
    private var position = AVCaptureDevice.Position.back
    private var timeout: DispatchWorkItem?
    var orientation = AVCaptureVideoOrientation.portrait

    func start() {
        releaseCamera()
        image = nil
        let token = attempt.begin()
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: open(token)
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                DispatchQueue.main.async {
                    if granted { self?.open(token) }
                    else { self?.fail(token, "Allow camera access in Settings to take a photo.") }
                }
            }
        default: fail(token, "Allow camera access in Settings to take a photo.")
        }
    }

    private func open(_ token: UUID) {
        guard attempt.id == token, attempt.phase == .starting else { return }
        let camera = PhotoSession { [weak self] image in self?.received(image, token: token) }
        camera.onLightPicker = { [weak self] enabled in
            guard self?.attempt.id == token else { return }
            self?.setLight(enabled)
        }
        camera.onFullscreen = { [weak self] full in
            guard self?.attempt.id == token, self?.hardware != nil else { return }
            self?.controlsFullscreen = full
        }
        hardware = camera
        limitWait(token, during: .starting)
        camera.start(position) { [weak self] running, light in
            guard let self = self else { return }
            guard running else { self.fail(token, "Camera unavailable. Try again."); return }
            guard self.attempt.advance(token, to: .ready) else { return }
            self.timeout?.cancel()
            self.lightAvailable = light
        }
    }

    func switchCamera() {
        guard attempt.phase == .ready else { return }
        position = position == .back ? .front : .back
        start()
    }

    func toggleLight() { setLight(!lightOn) }

    func setLight(_ wanted: Bool) {
        guard attempt.phase == .ready else { return }
        let token = attempt.id
        hardware?.setLight(wanted) { [weak self] enabled in
            guard self?.attempt.id == token, self?.attempt.phase == .ready else { return }
            self?.lightOn = enabled
        }
    }

    func take() {
        let token = attempt.id
        guard attempt.advance(token, to: .taking) else { return }
        limitWait(token, during: .taking)
        hardware?.take(orientation)
    }

    private func limitWait(_ token: UUID, during phase: PhotoAttempt.Phase) {
        timeout?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard self?.attempt.phase == phase else { return }
            self?.fail(token, "Camera timed out. Try again or choose a photo from your library.")
        }
        timeout = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 8, execute: work)
    }

    private func received(_ photo: UIImage?, token: UUID) {
        guard let photo = photo else { fail(token, "Could not take the photo. Try again."); return }
        guard attempt.advance(token, to: .review) else { return }
        releaseCamera()
        image = photo
    }

    func interrupted(_ notification: Notification) {
        guard let current = hardware, notification.object as? AVCaptureSession === current.session else { return }
        cameraControlLog("Photo camera interrupted or failed")
        fail(attempt.id, "Camera interrupted. Try again.")
    }

    private func fail(_ token: UUID, _ message: String) {
        guard attempt.advance(token, to: .failed(message)) else { return }
        releaseCamera()
    }

    func close() {
        attempt.close()
        releaseCamera()
    }

    private func releaseCamera() {
        timeout?.cancel()
        timeout = nil
        hardware?.stop()
        hardware = nil
        controlsFullscreen = false
        lightAvailable = false
        lightOn = false
    }
}

struct CameraPhotoPicker: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @StateObject private var camera = ItemPhotoCamera()
    let onImage: (UIImage) -> Void

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let image = camera.image {
                Image(uiImage: image).resizable().scaledToFit()
            } else if let hardware = camera.hardware {
                CameraPreview(session: hardware.session, onRotate: { interface in
                    if let video = AVCaptureVideoOrientation(interface) { camera.orientation = video }
                }, gravity: .resizeAspect, onFocus: hardware.focus, onZoom: hardware.zoom,
                onPress: camera.attempt.phase == .ready ? camera.take : nil)
                .id(camera.attempt.id)
                .allowsHitTesting(camera.attempt.phase == .ready)
            }
            if case .failed(let message) = camera.attempt.phase {
                VStack(spacing: 16) {
                    Text(message).multilineTextAlignment(.center)
                    Button("Retry") { camera.start() }.buttonStyle(.borderedProminent)
                }
                .padding()
            }
        }
        .safeAreaInset(edge: .top) {
            HStack {
                Button("Cancel") { camera.close(); dismiss() }
                Spacer()
                if camera.lightAvailable && !camera.controlsFullscreen {
                    Button(action: camera.toggleLight) {
                        Image(systemName: camera.lightOn ? "flashlight.on.fill" : "flashlight.off.fill")
                            .frame(width: 44, height: 44)
                    }
                    .accessibilityLabel(camera.lightOn ? "Turn off light" : "Turn on light")
                    .disabled(camera.attempt.phase != .ready)
                }
            }
            .frame(minHeight: 44).padding(.horizontal, 20)
        }
        .safeAreaInset(edge: .bottom) { controls.padding(.horizontal, 20).frame(height: 84) }
        .foregroundColor(.white)
        .onAppear { if phase == .active { camera.start() } }
        .onChange(of: phase) { value in
            if value == .active {
                if camera.attempt.phase == .closed { camera.start() }
            } else if camera.image == nil {
                camera.close()
            }
        }
        .onDisappear { camera.close() }
        .onReceive(NotificationCenter.default.publisher(for: .AVCaptureSessionWasInterrupted)
            .receive(on: DispatchQueue.main), perform: camera.interrupted)
        .onReceive(NotificationCenter.default.publisher(for: .AVCaptureSessionRuntimeError)
            .receive(on: DispatchQueue.main), perform: camera.interrupted)
    }

    @ViewBuilder private var controls: some View {
        if let image = camera.image {
            HStack {
                Button("Retake") { camera.start() }
                Spacer()
                Button("Use Photo") { camera.close(); onImage(image); dismiss() }
                    .buttonStyle(.borderedProminent)
            }
        } else if camera.attempt.phase == .ready {
            ZStack {
                Button(action: camera.take) {
                    Circle().fill(.white).frame(width: 60, height: 60)
                        .padding(4).overlay(Circle().stroke(.white, lineWidth: 3))
                }
                .accessibilityLabel("Take photo")
                if UIImagePickerController.isCameraDeviceAvailable(.front) {
                    HStack {
                        Spacer()
                        Button(action: camera.switchCamera) {
                            Image(systemName: "camera.rotate").font(.title2).frame(width: 44, height: 44)
                        }
                        .accessibilityLabel("Switch camera")
                    }
                }
            }
        } else if camera.attempt.phase == .taking || camera.attempt.phase == .starting {
            ProgressView(camera.attempt.phase == .taking ? "Taking photo…" : "Starting camera…")
        }
    }
}
#endif
