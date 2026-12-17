/// AVKit's Objective-C AVCaptureEventPhaseEnded is 1. Ignore unknown phases.
enum CaptureButton {
    static func ended(_ phase: Int?) -> Bool { phase == 1 }
}

#if os(iOS)
import AVFoundation
import AVKit
import ObjectiveC
import UIKit

func cameraControlLog(_ message: @autoclosure () -> String) {
    #if DEBUG
    print("[Camera Control] \(message())")
    #endif
}

enum CameraRuntime {
    #if compiler(<6.0)
    static func selector(_ name: String) -> Selector { NSSelectorFromString(name) }

    static func responds(_ target: NSObject, _ name: String) -> Bool { target.responds(to: selector(name)) }

    /// alloc plus an initializer that takes object arguments, keeping Objective-C
    /// ownership: alloc returns +1, init consumes it and returns +1.
    static func make(_ className: String, _ initializer: String, _ args: [AnyObject]) -> NSObject? {
        guard let cls = NSClassFromString(className) as? NSObject.Type else {
            cameraControlLog("Unavailable class \(className)")
            return nil
        }
        let initSelector = selector(initializer)
        let allocSelector = selector("alloc")
        guard cls.instancesRespond(to: initSelector),
              let meta = object_getClass(cls),
              let allocIMP = class_getMethodImplementation(meta, allocSelector),
              let initIMP = class_getMethodImplementation(cls, initSelector) else {
            cameraControlLog("Unavailable initializer \(className) \(initializer)")
            return nil
        }
        typealias Alloc = @convention(c) (AnyClass, Selector) -> UnsafeMutableRawPointer?
        guard let raw = unsafeBitCast(allocIMP, to: Alloc.self)(cls, allocSelector) else { return nil }
        let result: UnsafeMutableRawPointer?
        switch args.count {
        case 1:
            typealias Init1 = @convention(c) (UnsafeMutableRawPointer, Selector, AnyObject) -> UnsafeMutableRawPointer?
            result = unsafeBitCast(initIMP, to: Init1.self)(raw, initSelector, args[0])
        case 3:
            typealias Init3 = @convention(c) (UnsafeMutableRawPointer, Selector, AnyObject, AnyObject, AnyObject) -> UnsafeMutableRawPointer?
            result = unsafeBitCast(initIMP, to: Init3.self)(raw, initSelector, args[0], args[1], args[2])
        default:
            preconditionFailure("Unsupported initializer arity")
        }
        return result.map { Unmanaged<NSObject>.fromOpaque($0).takeRetainedValue() }
    }

    #endif

    @MainActor static func pressInteraction(_ action: @escaping () -> Void) -> UIInteraction? {
        guard #available(iOS 17.2, *) else {
            cameraControlLog("Capture buttons require iOS 17.2")
            return nil
        }
        #if compiler(>=5.10)
        let interaction = AVCaptureEventInteraction(handler: { event in
            cameraControlLog("Button phase \(event.phase.rawValue)")
            if event.phase == .ended { action() }
        })
        interaction.isEnabled = true
        return interaction
        #else
        // Reference an AVKit symbol known to the 16.2 SDK so the framework is
        // linked and loaded before looking up its newer Objective-C classes.
        guard Bundle(for: AVPlayerViewController.self).isLoaded else {
            cameraControlLog("AVKit unavailable")
            return nil
        }
        let handler: @convention(block) (NSObject) -> Void = { event in
            let phase = event.value(forKey: "phase") as? Int
            cameraControlLog("Button phase \(phase ?? -1)")
            if CaptureButton.ended(phase) { action() }
        }
        guard let object = make("AVCaptureEventInteraction", "initWithEventHandler:",
                                [unsafeBitCast(handler, to: AnyObject.self)]),
              let interaction = object as? UIInteraction else {
            cameraControlLog("Capture interaction unavailable")
            return nil
        }
        object.setValue(true, forKey: "enabled")
        return interaction
        #endif
    }
}

/// System zoom and exposure sliders plus the app's own pickers, on the Camera Control.
final class CameraControls {
    struct Picker {
        let title: String
        let symbol: String
        let options: [String]
        let selected: Int
        /// Called on main with the chosen index.
        let action: (Int) -> Void
    }

    private let session: AVCaptureSession
    private let delegate = ControlsDelegate()
    // Preserve original slots even if only some pickers are accepted.
    private var pickers: [Int: NSObject] = [:]

    #if compiler(<6.0)

    private static let conformance: Void = {
        if let proto = objc_getProtocol("AVCaptureSessionControlsDelegate") {
            class_addProtocol(ControlsDelegate.self, proto)
        }
    }()

    #endif

    init?(session: AVCaptureSession, onFullscreen: @escaping (Bool) -> Void) {
        self.session = session
        delegate.onFullscreen = onFullscreen
        guard #available(iOS 18.0, *) else {
            cameraControlLog("Session controls require iOS 18")
            return nil
        }
        #if compiler(>=6.0)
        guard session.supportsControls else {
            cameraControlLog("Session controls unsupported")
            return nil
        }
        session.setControlsDelegate(delegate, queue: .main)
        let registered = session.controlsDelegate === delegate
        #else
        guard CameraRuntime.responds(session, "supportsControls"),
              CameraRuntime.responds(session, "setControlsDelegate:queue:"),
              session.value(forKey: "supportsControls") as? Bool == true else {
            cameraControlLog("Session controls unsupported or delegate API unavailable")
            return nil
        }
        _ = Self.conformance
        session.perform(CameraRuntime.selector("setControlsDelegate:queue:"), with: delegate, with: DispatchQueue.main)
        let registered = session.value(forKey: "controlsDelegate") as? ControlsDelegate === delegate
        #endif
        cameraControlLog("Session supports controls, delegate registered \(registered)")
        guard registered else { return nil }
    }

    /// Called on the capture queue within a session configuration.
    func install(device: AVCaptureDevice, pickers specs: [Picker] = []) {
        pickers.removeAll()
        #if compiler(>=6.0)
        guard #available(iOS 18.0, *) else { return }
        for control in session.controls { session.removeControl(control) }
        func add(_ control: AVCaptureControl, _ name: String) -> Bool {
            guard session.canAddControl(control) else {
                cameraControlLog("Rejected \(name)")
                return false
            }
            session.addControl(control)
            let installed = session.controls.contains { $0 === control }
            cameraControlLog("Accepted \(name), installed \(installed)")
            return installed
        }
        _ = add(AVCaptureSystemZoomSlider(device: device), "Zoom")
        for (slot, spec) in specs.enumerated() {
            let picker = AVCaptureIndexPicker(spec.title, symbolName: spec.symbol, localizedIndexTitles: spec.options)
            picker.setActionQueue(.main, action: spec.action)
            if add(picker, spec.title) { pickers[slot] = picker }
        }
        _ = add(AVCaptureSystemExposureBiasSlider(device: device), "Exposure")
        #else
        for control in (session.value(forKey: "controls") as? [NSObject]) ?? [] {
            session.perform(CameraRuntime.selector("removeControl:"), with: control)
        }
        var candidates = [Int: NSObject]()
        var controls = [NSObject]()
        if let zoom = CameraRuntime.make("AVCaptureSystemZoomSlider", "initWithDevice:", [device]) {
            controls.append(zoom)
        }
        for (slot, spec) in specs.enumerated() {
            guard let picker = CameraRuntime.make("AVCaptureIndexPicker", "initWithLocalizedTitle:symbolName:localizedIndexTitles:",
                                                  [spec.title as NSString, spec.symbol as NSString, spec.options as NSArray]),
                  CameraRuntime.responds(picker, "setActionQueue:action:") else { continue }
            let action: @convention(block) (Int) -> Void = { spec.action($0) }
            picker.perform(CameraRuntime.selector("setActionQueue:action:"), with: DispatchQueue.main,
                           with: unsafeBitCast(action, to: AnyObject.self))
            controls.append(picker)
            candidates[slot] = picker
        }
        if let bias = CameraRuntime.make("AVCaptureSystemExposureBiasSlider", "initWithDevice:", [device]) {
            controls.append(bias)
        }
        typealias CanAdd = @convention(c) (AnyObject, Selector, AnyObject) -> Bool
        let canSelector = CameraRuntime.selector("canAddControl:")
        guard session.responds(to: canSelector),
              let canIMP = class_getMethodImplementation(type(of: session), canSelector) else {
            cameraControlLog("canAddControl unavailable")
            return
        }
        let canAdd = unsafeBitCast(canIMP, to: CanAdd.self)
        for control in controls {
            guard canAdd(session, canSelector, control) else {
                cameraControlLog("Rejected \(type(of: control))")
                continue
            }
            session.perform(CameraRuntime.selector("addControl:"), with: control)
            let installed = (session.value(forKey: "controls") as? [NSObject])?.contains { $0 === control } == true
            cameraControlLog("Accepted \(type(of: control)), installed \(installed)")
            if installed, let slot = candidates.first(where: { $0.value === control })?.key {
                pickers[slot] = control
            }
        }
        #endif
        for (slot, spec) in specs.enumerated() {
            select(picker: slot, index: spec.selected)
        }
    }

    /// Keeps a picker in step with changes made elsewhere (a click, the screen).
    /// The value is set on its action queue (main). `picker` is the position in `install`.
    func select(picker: Int, index: Int) {
        guard let control = pickers[picker] else { return }
        DispatchQueue.main.async {
            #if compiler(>=6.0)
            if #available(iOS 18.0, *), let picker = control as? AVCaptureIndexPicker {
                picker.selectedIndex = index
            }
            #else
            control.setValue(index, forKey: "selectedIndex")
            #endif
        }
    }
}

/// AVCaptureSessionControlsDelegate. All four methods are required.
private final class ControlsDelegate: NSObject {
    var onFullscreen: (Bool) -> Void = { _ in }

    @objc func sessionControlsDidBecomeActive(_ session: AVCaptureSession) {
        cameraControlLog("Controls active")
    }

    @objc func sessionControlsWillEnterFullscreenAppearance(_ session: AVCaptureSession) {
        cameraControlLog("Overlay entered")
        onFullscreen(true)
    }

    @objc func sessionControlsWillExitFullscreenAppearance(_ session: AVCaptureSession) {
        cameraControlLog("Overlay exited")
        onFullscreen(false)
    }

    @objc func sessionControlsDidBecomeInactive(_ session: AVCaptureSession) {
        cameraControlLog("Controls inactive")
        onFullscreen(false)
    }
}

#if compiler(>=6.0)
@available(iOS 18.0, *)
extension ControlsDelegate: AVCaptureSessionControlsDelegate {}
#endif
#endif
