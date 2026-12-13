import AVFoundation
import SwiftUI
import Vision
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Scans barcodes / QR codes with the device's built-in camera (Mac or iPhone).
///
/// Frames go to Vision's barcode detector; a code is accepted once the same
/// value is read in two consecutive passes, to avoid misreads.
final class CameraScanner: NSObject, ObservableObject {
    enum Status: Equatable {
        case starting
        case scanning
        case denied
        case noCamera
        case failed(String)
    }

    @Published private(set) var status: Status = .starting
    /// Called once with the accepted code.
    var onCode: (ScannedCode) -> Void = { _ in }

    let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "camera-scanner")
    private var lastValue: String?
    private var lastAnalysis = Date.distantPast
    private var finished = false

    func start() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            configure()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { granted in
                DispatchQueue.main.async { granted ? self.configure() : (self.status = .denied) }
            }
        default:
            status = .denied
        }
    }

    func stop() {
        queue.async { if self.session.isRunning { self.session.stopRunning() } }
    }

    private func configure() {
        #if os(iOS)
        let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
            ?? AVCaptureDevice.default(for: .video)
        #else
        let device = AVCaptureDevice.default(for: .video)
        #endif
        guard let camera = device else { status = .noCamera; return }

        queue.async {
            do {
                self.session.beginConfiguration()
                #if os(iOS)
                self.session.sessionPreset = .hd1920x1080
                #else
                self.session.sessionPreset = .high
                #endif
                let input = try AVCaptureDeviceInput(device: camera)
                if self.session.canAddInput(input) { self.session.addInput(input) }
                let output = AVCaptureVideoDataOutput()
                output.alwaysDiscardsLateVideoFrames = true
                output.setSampleBufferDelegate(self, queue: self.queue)
                if self.session.canAddOutput(output) { self.session.addOutput(output) }
                self.session.commitConfiguration()

                #if os(iOS)
                // Close-up codes need focus near the lens.
                if camera.isAutoFocusRangeRestrictionSupported {
                    try? camera.lockForConfiguration()
                    camera.autoFocusRangeRestriction = .near
                    camera.unlockForConfiguration()
                }
                #endif
                self.session.startRunning()
                DispatchQueue.main.async { self.status = .scanning }
            } catch {
                DispatchQueue.main.async { self.status = .failed(error.localizedDescription) }
            }
        }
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

extension CameraScanner: AVCaptureVideoDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard !finished, Date().timeIntervalSince(lastAnalysis) > 0.12,
              let pixels = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        lastAnalysis = Date()

        let request = VNDetectBarcodesRequest()
        try? VNImageRequestHandler(cvPixelBuffer: pixels, options: [:]).perform([request])
        guard let best = (request.results ?? [])
                .filter({ $0.payloadStringValue?.isEmpty == false })
                .max(by: { $0.confidence < $1.confidence }),
              let value = best.payloadStringValue
        else { lastValue = nil; return }

        if value == lastValue {
            finished = true
            let code = Self.normalize(value, best.symbology)
            queue.async { self.session.stopRunning() }   // after this callback returns
            DispatchQueue.main.async {
                Platform.successFeedback()
                self.onCode(code)
            }
        } else {
            lastValue = value
        }
    }
}

// MARK: - Views

/// Live camera preview with a scanning frame; calls `onCode` once and closes.
struct CameraScanView: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var scanner = CameraScanner()
    let onCode: (ScannedCode) -> Void

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            CameraPreview(session: scanner.session)
                .ignoresSafeArea()

            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(Color.white.opacity(0.9), lineWidth: 3)
                .frame(width: 280, height: 180)
                .shadow(radius: 6)

            VStack {
                HStack {
                    Spacer()
                    Button { dismiss() } label: {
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
        case .scanning: return "Point the camera at a barcode or QR code"
        case .denied:
            return Platform.isMac
                ? "Camera access is off. Allow Inventory in System Settings › Privacy & Security › Camera."
                : "Camera access is off. Allow Inventory in Settings › Privacy & Security › Camera."
        case .noCamera: return "No camera found."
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

    final class PreviewView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
    }

    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        view.previewLayer.session = session
        view.previewLayer.videoGravity = .resizeAspectFill
        return view
    }

    func updateUIView(_ uiView: PreviewView, context: Context) {}
}
#endif
