#if os(macOS)
// macOS only: this uses AppKit / IOKit / IOBluetooth.
import AppKit
import IOKit.hid

/// Reads scans from a Zebra scanner in HID (keyboard) mode.
///
/// In keyboard mode the scanner "types" each barcode. This finds the scanner
/// among the Mac's keyboards and reads its keystrokes directly (needs Input
/// Monitoring). Taking exclusive control of a keyboard needs root, so the
/// keystrokes also reach the app as normal key events; those are swallowed
/// while a scan is coming in, so nothing is typed into fields and macOS
/// doesn't play its alert sound. A keyboard-mode scanner can't receive
/// anything back, so errors can't be beeped on it.
final class HIDScannerLink: ObservableObject {
    enum Access: Equatable {
        case granted
        case denied
        case unknown
    }

    @Published private(set) var deviceName: String?
    @Published private(set) var access: Access = .unknown
    @Published private(set) var lastError: String?

    /// Called with each complete scan.
    var onScan: (String) -> Void = { _ in }

    private let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
    private var device: IOHIDDevice?
    private var text = ""
    private var leftShift = false
    private var rightShift = false
    private var shift: Bool { leftShift || rightShift }
    /// Values from one keyboard report (they share a timestamp), applied together:
    /// Shift changes first, then key presses. Handling elements one at a time let a
    /// key in the same report as a Shift release pick up the old Shift state.
    private var batch: [IOHIDValue] = []
    private var batchTime: UInt64 = 0
    private var batchFlushScheduled = false
    private var flushWork: DispatchWorkItem?
    private var keyMonitor: Any?
    /// Key events from the scanner still expected to arrive through AppKit.
    private var pendingKeyEvents = 0
    /// Until when AppKit key events are treated as scanner input.
    private var swallowUntil = Date.distantPast

    /// Vendor IDs seen on Zebra / Symbol scanners (USB and Bluetooth).
    private static let zebraVendorIDs: Set<Int> = [0x05E0, 0x0A5F, 0x01F1]

    var isConnected: Bool { deviceName != nil }

    init() {
        let match: [String: Any] = [
            kIOHIDDeviceUsagePageKey: kHIDPage_GenericDesktop,
            kIOHIDDeviceUsageKey: kHIDUsage_GD_Keyboard,
        ]
        IOHIDManagerSetDeviceMatching(manager, match as CFDictionary)

        let context = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterDeviceMatchingCallback(manager, { context, _, _, device in
            guard let context = context else { return }
            Unmanaged<HIDScannerLink>.fromOpaque(context).takeUnretainedValue().deviceAppeared(device)
        }, context)
        IOHIDManagerRegisterDeviceRemovalCallback(manager, { context, _, _, device in
            guard let context = context else { return }
            Unmanaged<HIDScannerLink>.fromOpaque(context).takeUnretainedValue().deviceRemoved(device)
        }, context)
        // Scheduling is enough to get matching callbacks; devices aren't opened here.
        IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        refreshAccess()
        DispatchQueue.main.async { [weak self] in self?.attachToConnectedScanner() }

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] event in
            guard let self = self, self.device != nil else { return event }
            return self.shouldSwallow(event) ? nil : event
        }
    }

    deinit {
        if let keyMonitor = keyMonitor { NSEvent.removeMonitor(keyMonitor) }
    }

    /// True for AppKit key events that are really the scanner typing.
    private func shouldSwallow(_ event: NSEvent) -> Bool {
        // Outside a scan burst everything is normal typing. (If the app was in the
        // background, the scanner's events never arrive here, so reset the count.)
        guard Date() < swallowUntil else {
            pendingKeyEvents = 0
            return false
        }
        if event.type == .keyDown, pendingKeyEvents > 0 { pendingKeyEvents -= 1 }
        return true
    }

    // MARK: - Permission

    /// Reading a keyboard needs the Input Monitoring permission.
    func requestAccess() {
        if IOHIDRequestAccess(kIOHIDRequestTypeListenEvent) {
            access = .granted
            attachToConnectedScanner()
        } else {
            refreshAccess()
        }
    }

    func openInputMonitoringSettings() {
        let link = "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent"
        guard let url = URL(string: link) else { return }
        NSWorkspace.shared.open(url, configuration: NSWorkspace.OpenConfiguration()) { _, error in
            guard error != nil else { return }
            // Launch Services sometimes refuses from inside the app; `open` works.
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            process.arguments = [link]
            try? process.run()
        }
    }

    private func refreshAccess() {
        switch IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) {
        case kIOHIDAccessTypeGranted: access = .granted
        case kIOHIDAccessTypeDenied: access = .denied
        default: access = .unknown
        }
    }

    /// Tries again with scanners that are already connected (e.g. after permission is granted).
    func attachToConnectedScanner() {
        refreshAccess()
        guard device == nil, let devices = IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice> else { return }
        devices.first(where: Self.isScanner).map(deviceAppeared)
    }

    // MARK: - Devices

    private static func property(_ device: IOHIDDevice, _ key: String) -> Any? {
        IOHIDDeviceGetProperty(device, key as NSString as CFString)
    }

    private static func isScanner(_ device: IOHIDDevice) -> Bool {
        let name = ((property(device, kIOHIDProductKey) as? String) ?? "").uppercased()
        let vendor = (property(device, kIOHIDVendorIDKey) as? Int) ?? 0
        return name.contains("RS5100") || name.contains("RS6000") || name.contains("ZEBRA")
            || name.contains("SYMBOL") || zebraVendorIDs.contains(vendor)
    }

    private func deviceAppeared(_ newDevice: IOHIDDevice) {
        guard device == nil, Self.isScanner(newDevice) else { return }

        if access != .granted {
            // Asking shows the system prompt the first time; after that it's a Settings toggle.
            access = IOHIDRequestAccess(kIOHIDRequestTypeListenEvent) ? .granted : .denied
        }
        guard access == .granted else {
            lastError = "Allow Inventory under Input Monitoring so it can read the scanner."
            return
        }

        // Seizing a keyboard needs root, so open it shared.
        let result = IOHIDDeviceOpen(newDevice, IOOptionBits(kIOHIDOptionsTypeNone))
        guard result == kIOReturnSuccess else {
            refreshAccess()
            lastError = result == kIOReturnNotPermitted
                ? "macOS blocked reading the scanner. Turn on Inventory under Input Monitoring, then quit and reopen the app."
                : "Couldn't read the scanner's keyboard input (error \(result))."
            return
        }

        let context = Unmanaged.passUnretained(self).toOpaque()
        IOHIDDeviceRegisterInputValueCallback(newDevice, { context, _, _, value in
            guard let context = context else { return }
            Unmanaged<HIDScannerLink>.fromOpaque(context).takeUnretainedValue().handle(value)
        }, context)
        IOHIDDeviceScheduleWithRunLoop(newDevice, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)

        device = newDevice
        text = ""
        leftShift = false
        rightShift = false
        batch.removeAll()
        lastError = nil
        let name = (Self.property(newDevice, kIOHIDProductKey) as? String) ?? "RS5100"
        deviceName = name.trimmingCharacters(in: .whitespaces)
    }

    private func deviceRemoved(_ removed: IOHIDDevice) {
        guard removed == device else { return }
        IOHIDDeviceUnscheduleFromRunLoop(removed, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        device = nil
        deviceName = nil
        text = ""
        pendingKeyEvents = 0
    }

    // MARK: - Keystrokes

    private func handle(_ value: IOHIDValue) {
        let element = IOHIDValueGetElement(value)
        guard IOHIDElementGetUsagePage(element) == kHIDPage_KeyboardOrKeypad else { return }

        let time = IOHIDValueGetTimeStamp(value)
        if !batch.isEmpty && time != batchTime { processBatch() }
        batchTime = time
        batch.append(value)
        // All values of one report are delivered back to back; finish the batch
        // once the current callbacks are done.
        if !batchFlushScheduled {
            batchFlushScheduled = true
            DispatchQueue.main.async { [weak self] in
                self?.batchFlushScheduled = false
                self?.processBatch()
            }
        }
    }

    private func processBatch() {
        let values = batch
        batch.removeAll()
        func usage(_ value: IOHIDValue) -> Int { Int(IOHIDElementGetUsage(IOHIDValueGetElement(value))) }
        func pressed(_ value: IOHIDValue) -> Bool { IOHIDValueGetIntegerValue(value) != 0 }

        // 1. Modifier state for this report.
        for value in values {
            switch usage(value) {
            case kHIDUsage_KeyboardLeftShift: leftShift = pressed(value)
            case kHIDUsage_KeyboardRightShift: rightShift = pressed(value)
            default: break
            }
        }
        // 2. Key presses, using that state.
        for value in values where pressed(value) {
            let key = usage(value)
            guard (0x04...0xDF).contains(key) else { continue }   // skip modifiers / rollover codes
            keyPressed(key)
        }
    }

    private func keyPressed(_ usage: Int) {
        // This keystroke will also arrive through AppKit: swallow it there.
        pendingKeyEvents = min(pendingKeyEvents + 1, 256)
        swallowUntil = Date().addingTimeInterval(0.25)

        if usage == kHIDUsage_KeyboardReturnOrEnter || usage == kHIDUsage_KeypadEnter
            || usage == kHIDUsage_KeyboardTab {
            flush()
            return
        }
        if let character = Self.character(for: usage, shift: shift) {
            text.append(character)
        }

        // Scans without an Enter suffix are flushed after a short pause.
        flushWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.flush() }
        flushWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
    }

    private func flush() {
        flushWork?.cancel()
        let code = text.trimmingCharacters(in: .whitespacesAndNewlines)
        text = ""
        if !code.isEmpty { onScan(code) }
    }

    /// US keyboard layout, which is what the scanner sends by default.
    private static func character(for usage: Int, shift: Bool) -> Character? {
        switch usage {
        case 0x04...0x1D:   // a-z
            let scalar = UnicodeScalar(UInt8(usage - 0x04) + (shift ? 65 : 97))
            return Character(scalar)
        case 0x1E...0x27:   // 1-9, 0
            let digits = Array("1234567890"), shifted = Array("!@#$%^&*()")
            return (shift ? shifted : digits)[usage - 0x1E]
        case 0x59...0x62:   // keypad 1-9, 0
            return Array("1234567890")[usage - 0x59]
        default:
            let table: [Int: (String, String)] = [
                0x2C: (" ", " "), 0x2D: ("-", "_"), 0x2E: ("=", "+"), 0x2F: ("[", "{"),
                0x30: ("]", "}"), 0x31: ("\\", "|"), 0x33: (";", ":"), 0x34: ("'", "\""),
                0x35: ("`", "~"), 0x36: (",", "<"), 0x37: (".", ">"), 0x38: ("/", "?"),
                0x54: ("/", "/"), 0x55: ("*", "*"), 0x56: ("-", "-"), 0x57: ("+", "+"),
                0x63: (".", "."),
            ]
            guard let pair = table[usage] else { return nil }
            return Character(shift ? pair.1 : pair.0)
        }
    }
}
#endif
