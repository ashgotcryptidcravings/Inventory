#if os(iOS)
import AVFoundation
import ObjectiveC
import UIKit

/// Camera Control (iPhone 16 and later) and the hardware capture buttons.
///
/// The app builds with Xcode 14.2 and the iOS 16.2 SDK, which has no headers for
/// AVCaptureEventInteraction (iOS 17.2) or AVCaptureControl (iOS 18). Both are public
/// API, so they're looked up by name at run time. On an older system, or a phone
/// without the hardware, every lookup fails and nothing changes.
enum CameraRuntime {
    static func selector(_ name: String) -> Selector { NSSelectorFromString(name) }

    static func responds(_ target: NSObject, _ name: String) -> Bool { target.responds(to: selector(name)) }

    /// alloc plus an initializer that takes object arguments, keeping Objective-C
    /// ownership: alloc returns +1, init consumes it and returns +1.
    static func make(_ className: String, _ initializer: String, _ args: [AnyObject]) -> NSObject? {
        guard let cls = NSClassFromString(className) as? NSObject.Type else { return nil }
        let initSelector = selector(initializer)
        let allocSelector = selector("alloc")
        guard cls.instancesRespond(to: initSelector),
              let meta = object_getClass(cls),
              let allocIMP = class_getMethodImplementation(meta, allocSelector),
              let initIMP = class_getMethodImplementation(cls, initSelector) else { return nil }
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

    /// Camera Control clicks and the volume buttons, delivered on main when the
    /// press ends. Also keeps a Camera Control click from opening the Camera app.
    static func pressInteraction(_ action: @escaping () -> Void) -> UIInteraction? {
        let handler: @convention(block) (NSObject) -> Void = { event in
            // AVCaptureEventPhase: began 0, ended 1, cancelled 2.
            guard (event.value(forKey: "phase") as? Int) == 1 else { return }
            action()
        }
        let object = make("AVCaptureEventInteraction", "initWithHandler:", [unsafeBitCast(handler, to: AnyObject.self)])
        return object as? UIInteraction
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
    private var pickers: [NSObject] = []

    private static let conformance: Void = {
        if let proto = objc_getProtocol("AVCaptureSessionControlsDelegate") {
            class_addProtocol(ControlsDelegate.self, proto)
        }
    }()

    /// Nil unless this phone has a Camera Control and the system supports capture controls.
    init?(session: AVCaptureSession, onFullscreen: @escaping (Bool) -> Void) {
        guard CameraRuntime.responds(session, "supportsControls"),
              CameraRuntime.responds(session, "setControlsDelegate:queue:"),
              session.value(forKey: "supportsControls") as? Bool == true else { return nil }
        _ = Self.conformance
        self.session = session
        delegate.onFullscreen = onFullscreen
        session.perform(CameraRuntime.selector("setControlsDelegate:queue:"), with: delegate, with: DispatchQueue.main)
    }

    /// Call inside the session's configuration. Replaces every control, because
    /// the sliders are bound to one device. Order: zoom, the pickers, exposure.
    func install(device: AVCaptureDevice, pickers specs: [Picker] = []) {
        for control in (session.value(forKey: "controls") as? [NSObject]) ?? [] {
            session.perform(CameraRuntime.selector("removeControl:"), with: control)
        }
        pickers = []
        var controls = [NSObject]()
        if let zoom = CameraRuntime.make("AVCaptureSystemZoomSlider", "initWithDevice:", [device]) {
            controls.append(zoom)
        }
        for spec in specs {
            guard let picker = CameraRuntime.make("AVCaptureIndexPicker", "initWithLocalizedTitle:symbolName:localizedIndexTitles:",
                                                  [spec.title as NSString, spec.symbol as NSString, spec.options as NSArray]),
                  CameraRuntime.responds(picker, "setActionQueue:action:") else { continue }
            let action: @convention(block) (Int) -> Void = { spec.action($0) }
            picker.perform(CameraRuntime.selector("setActionQueue:action:"), with: DispatchQueue.main,
                           with: unsafeBitCast(action, to: AnyObject.self))
            controls.append(picker)
            pickers.append(picker)
            let selected = spec.selected
            DispatchQueue.main.async { picker.setValue(selected, forKey: "selectedIndex") }
        }
        if let bias = CameraRuntime.make("AVCaptureSystemExposureBiasSlider", "initWithDevice:", [device]) {
            controls.append(bias)
        }
        typealias CanAdd = @convention(c) (AnyObject, Selector, AnyObject) -> Bool
        let canSelector = CameraRuntime.selector("canAddControl:")
        guard session.responds(to: canSelector),
              let canIMP = class_getMethodImplementation(type(of: session), canSelector) else { return }
        let canAdd = unsafeBitCast(canIMP, to: CanAdd.self)
        for control in controls where canAdd(session, canSelector, control) {
            session.perform(CameraRuntime.selector("addControl:"), with: control)
        }
    }

    /// Keeps a picker in step with changes made elsewhere (a click, the screen).
    /// The value is set on its action queue (main). `picker` is the position in `install`.
    func select(picker: Int, index: Int) {
        guard picker >= 0, picker < pickers.count else { return }
        let control = pickers[picker]
        DispatchQueue.main.async { control.setValue(index, forKey: "selectedIndex") }
    }
}

/// AVCaptureSessionControlsDelegate. All four methods are required.
private final class ControlsDelegate: NSObject {
    var onFullscreen: (Bool) -> Void = { _ in }

    @objc(sessionControlsDidBecomeActive:)
    func controlsDidBecomeActive(_ session: AVCaptureSession) {}

    /// The system overlay is showing: Apple asks apps to hide their own controls.
    @objc(sessionControlsWillEnterFullscreenAppearance:)
    func controlsWillEnterFullscreen(_ session: AVCaptureSession) { onFullscreen(true) }

    @objc(sessionControlsWillExitFullscreenAppearance:)
    func controlsWillExitFullscreen(_ session: AVCaptureSession) { onFullscreen(false) }

    @objc(sessionControlsDidBecomeInactive:)
    func controlsDidBecomeInactive(_ session: AVCaptureSession) { onFullscreen(false) }
}
#endif
