import SwiftUI

/// Wraps content in a NavigationStack on iOS (for titles and toolbars in sheets);
/// on macOS it's just the content.
struct NavigationStackIfNeeded<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        #if os(iOS)
        NavigationStack { content() }
        #else
        content()
        #endif
    }
}

#if os(iOS)
import UIKit

/// Catches typing from a Bluetooth scanner in keyboard (HID) mode.
///
/// iOS sends hardware-keyboard presses to the first responder. While active (no
/// editor open), this invisible view takes that role, collects characters and
/// turns them into scans on Return / Tab or after a short pause. iOS supplies
/// each character with Shift already applied, so codes arrive exactly as typed.
struct KeyboardScanCatcher: UIViewRepresentable {
    let isActive: Bool
    let onScan: (String) -> Void

    func makeUIView(context: Context) -> CatcherView {
        let view = CatcherView()
        view.onScan = onScan
        view.setActive(isActive)
        return view
    }

    func updateUIView(_ view: CatcherView, context: Context) {
        view.onScan = onScan
        view.setActive(isActive)
    }

    final class CatcherView: UIView {
        var onScan: (String) -> Void = { _ in }
        private var active = false
        private var buffer = ""
        private var flushWork: DispatchWorkItem?

        override var canBecomeFirstResponder: Bool { active }

        /// Only grabs focus when it becomes active, so it never steals it from a
        /// field the user tapped (e.g. Search).
        func setActive(_ newValue: Bool) {
            guard newValue != active else { return }
            active = newValue
            if active {
                DispatchQueue.main.async { if self.window != nil { self.becomeFirstResponder() } }
            } else if isFirstResponder {
                resignFirstResponder()
            }
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if active, window != nil { becomeFirstResponder() }
        }

        override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            var handled = false
            for press in presses {
                guard let key = press.key else { continue }
                handled = true
                switch key.keyCode {
                case .keyboardReturnOrEnter, .keypadEnter, .keyboardTab:
                    flush()
                default:
                    buffer += key.characters
                    scheduleFlush()
                }
            }
            if !handled { super.pressesBegan(presses, with: event) }
        }

        private func scheduleFlush() {
            flushWork?.cancel()
            let work = DispatchWorkItem { [weak self] in self?.flush() }
            flushWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
        }

        private func flush() {
            flushWork?.cancel()
            let code = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
            buffer = ""
            if !code.isEmpty { onScan(code) }
        }
    }
}

/// Takes a photo with the device camera (for an item's picture).
struct CameraPhotoPicker: UIViewControllerRepresentable {
    @Environment(\.dismiss) private var dismiss
    let onImage: (UIImage) -> Void

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: UIImagePickerController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let parent: CameraPhotoPicker
        init(_ parent: CameraPhotoPicker) { self.parent = parent }

        func imagePickerController(_ picker: UIImagePickerController,
                                   didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            if let image = info[.originalImage] as? UIImage { parent.onImage(image) }
            parent.dismiss()
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { parent.dismiss() }
    }
}

/// iPhone / iPad: how to use the RS5100 and the camera.
struct ScannerHelpView: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section("Zebra RS5100 ring scanner") {
                    Label("On the scanner, scan **HID Bluetooth Low Energy** (or HID Bluetooth Classic) from Configuration Barcodes › Bluetooth Host Type.", systemImage: "1.circle")
                    Label("On this device, open **Settings › Bluetooth** and tap the RS5100 to pair it. It connects as a keyboard.", systemImage: "2.circle")
                    Label("Come back here and scan. Codes arrive in the app whenever you're not typing in a field.", systemImage: "3.circle")
                    Button("Open Settings") {
                        if let url = URL(string: UIApplication.openSettingsURLString) { Platform.open(url) }
                    }
                }
                Section("Camera") {
                    Label("Tap the camera button in the toolbar to scan barcodes and QR codes with this device's camera.", systemImage: "camera.viewfinder")
                }
                Section("Scanner settings") {
                    Button("Configuration Barcodes…") {
                        dismiss()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                            NotificationCenter.default.post(name: .showScannerConfig, object: nil)
                        }
                    }
                    Text("The ring scanner can scan these barcodes straight off this screen.")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
                Section {
                    Text("Error beeps on the scanner itself need the Mac app: on iOS the scanner can only connect as a keyboard, so errors are shown and felt on this device instead.")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
            }
            .navigationTitle("Scanner")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }
}
#endif
