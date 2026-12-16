#if os(macOS)
// macOS only: this uses AppKit / IOKit / IOBluetooth.
import SwiftUI

struct ScannerPairingView: View {
    @EnvironmentObject var scanner: ScannerManager
    @Environment(\.dismiss) private var dismiss

    enum CodeKind: String, CaseIterable, Identifiable {
        case barcode = "Barcode"
        case qr = "QR Code"
        var id: Self { self }
    }

    enum Mode: String, CaseIterable, Identifiable {
        case ble = "Bluetooth LE"
        case classic = "Bluetooth Classic"
        var id: Self { self }
    }

    @State private var kind: CodeKind = .barcode
    @State private var mode: Mode = .classic
    @State private var showDetails = false
    @State private var showScanToConnect = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Fixed header
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text("Pair RS5100 Scanner")
                        .font(.system(size: 22, weight: .semibold))
                    Spacer()
                    statusBadge
                }
                Picker("", selection: $mode) {
                    ForEach(Mode.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }
            .padding([.horizontal, .top], 24)
            .padding(.bottom, 14)
            Divider()

            // Scrolling content
            ScrollView {
                content
                    .padding(24)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()

            // Fixed footer
            footer
                .padding(.horizontal, 24)
                .padding(.vertical, 14)
        }
        .frame(width: 640, height: Self.sheetHeight)
        .onAppear { if scanner.isBLEConnected { mode = .ble } }
        .onDisappear { scanner.ble.stopSearching() }
    }

    /// Fits the screen area the Dock and menu bar leave free.
    static var sheetHeight: CGFloat {
        let visible = NSScreen.main?.visibleFrame.height ?? 800
        return max(420, min(760, visible - 120))
    }

    @ViewBuilder
    private var content: some View {
        VStack(alignment: .leading, spacing: 18) {
            if scanner.hid.isConnected || scanner.hid.lastError != nil {
                KeyboardModeSection(link: scanner.hid)
            }

            switch mode {
            case .ble:
                BLEPairingSection(link: scanner.ble, showDetails: $showDetails)
            case .classic:
                if scanner.state == .bluetoothOff {
                    bluetoothOff
                } else {
                    discoverable
                    Divider()
                    DisclosureGroup("Or: the scanner connects to the Mac (scan to connect)",
                                    isExpanded: $showScanToConnect) {
                        pairingCode.padding(.top, 8)
                    }
                    .font(.headline)
                }
            }

            if scanner.isClassicConnected || scanner.isBLEConnected || !scanner.log.isEmpty {
                ActivityLogSection(scanner: scanner)
            }

            if mode == .classic, let error = scanner.lastError {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .foregroundColor(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var footer: some View {
            HStack {
                if mode == .classic, scanner.isClassicConnected {
                    Button("Disconnect") { scanner.disconnect() }
                    Button("Forget Scanner", role: .destructive) { scanner.disconnect(forget: true) }
                }
                if mode == .ble, scanner.ble.state != .idle, scanner.ble.savedPeripheralID != nil {
                    Button("Forget Scanner", role: .destructive) { scanner.ble.disconnect(forget: true) }
                }
                Spacer()
                Button("Configuration Barcodes…") {
                    NotificationCenter.default.post(name: .showScannerConfig, object: nil)
                }
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
    }

    // MARK: - Sections

    private var pairingCode: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("1. In System Preferences › Bluetooth, remove the RS5100 if it's listed.\n2. On the scanner, scan **SSI Bluetooth Classic (Non-discoverable)** (Configuration Barcodes › Common).\n3. Scan the barcode below, and click Connect on the macOS pairing prompt.\n4. Once connected, scan **Host Trigger Event Mode Disabled**. Do this after pairing: the pairing code switches it back on.")
                .fixedSize(horizontal: false, vertical: true)
                .foregroundColor(.secondary)

            Picker("", selection: $kind) {
                ForEach(CodeKind.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 240)

            HStack {
                Spacer()
                if let image = codeImage {
                    let size = displaySize(for: image)
                    Image(decorative: image, scale: 1)
                        .interpolation(.none)
                        .resizable()
                        .frame(width: size.width, height: size.height)
                        .padding(kind == .qr ? 20 : 16)
                        .background(Color.white)
                        .cornerRadius(10)
                } else {
                    Text("This Mac's Bluetooth address isn't available.")
                        .foregroundColor(.secondary)
                }
                Spacer()
            }

            if let address = scanner.hostAddress {
                Text("Mac Bluetooth address: \(formatted(address))")
                    .font(.system(.caption, design: .monospaced))
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity)
            }
        }
    }

    private var discoverable: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Recommended: the Mac connects to the scanner")
                .font(.headline)
            Text("1. Scan **SSI Bluetooth Classic (Discoverable)** (Configuration Barcodes › Common).\n2. Pair it: System Preferences › Bluetooth › RS5100 › Connect, or use Choose Scanner….\n3. Click Connect to Paired Scanner.\n4. Scan **Host Trigger Event Mode Disabled**, then try Test Beep.")
                .fixedSize(horizontal: false, vertical: true)
                .foregroundColor(.secondary)
            HStack {
                Button("Connect to Paired Scanner") { scanner.connectToPairedScanner() }
                    .disabled(scanner.isClassicConnected)
                Button("Choose Scanner…") { scanner.chooseDiscoverableScanner() }
            }
        }
    }

    private var bluetoothOff: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Bluetooth is turned off. Turn it on in System Settings, then try again.")
            Button("Try Again") { scanner.start() }
        }
    }

    private var statusBadge: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(statusColor)
                .frame(width: 10, height: 10)
            Text(statusText)
                .foregroundColor(.secondary)
        }
    }

    // MARK: - Helpers

    private var codeImage: CGImage? {
        guard let address = scanner.hostAddress, address.count == 12 else { return nil }
        switch kind {
        case .barcode: return PairingCode.barcodeImage(forAddress: address)
        case .qr: return PairingCode.qrImage(forAddress: address)
        }
    }

    private var statusText: String {
        if let name = scanner.hid.deviceName, !scanner.canSignalScanner {
            return "Keyboard mode: \(name)"
        }
        if case .connected(let name) = scanner.ble.state { return "Connected: \(name)" }
        if case .connecting(let name) = scanner.ble.state, !scanner.isClassicConnected {
            return "Waiting for \(name)…"
        }
        switch scanner.state {
        case .bluetoothOff: return "Bluetooth off"
        case .waiting: return "Not connected"
        case .connecting(let name): return "Connecting to \(name)…"
        case .connected(let name): return "Connected: \(name)"
        }
    }

    private var statusColor: Color {
        if scanner.isBLEConnected { return .green }
        if scanner.hid.isConnected && !scanner.isClassicConnected { return .yellow }
        switch scanner.state {
        case .connected: return .green
        case .connecting: return .yellow
        default: return .gray
        }
    }

    /// Scales each module to a whole number of screen pixels so bars stay
    /// crisp: big enough for the ring scanner to read off the screen.
    private func displaySize(for cgImage: CGImage) -> CGSize {
        let image = (size: CGSize(width: cgImage.width, height: cgImage.height), 0)
        let pixel = 1 / (NSScreen.main?.backingScaleFactor ?? 2)
        func snap(_ points: CGFloat) -> CGFloat { (points / pixel).rounded(.down) * pixel }
        switch kind {
        case .barcode:
            let module = snap(540 / image.size.width)   // fill ~540 pt wide
            return CGSize(width: module * image.size.width, height: 170)
        case .qr:
            let module = snap(300 / image.size.width)   // ~300 pt square
            return CGSize(width: module * image.size.width, height: module * image.size.height)
        }
    }

    private func formatted(_ address: String) -> String {
        stride(from: 0, to: address.count, by: 2).map { offset -> String in
            let start = address.index(address.startIndex, offsetBy: offset)
            return String(address[start..<address.index(start, offsetBy: 2)])
        }.joined(separator: ":")
    }
}

/// Finds and connects to an RS5100 in "SSI Bluetooth Low Energy" mode.
struct BLEPairingSection: View {
    @ObservedObject var link: BLEScannerLink
    @Binding var showDetails: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Experimental: in this mode the RS5100 uses Zebra's private Bluetooth LE protocol, which isn't documented. Bluetooth Classic is recommended.", systemImage: "testtube.2")
                .foregroundColor(.orange)
                .fixedSize(horizontal: false, vertical: true)
            Text("1. On the scanner, scan **SSI Bluetooth Low Energy** (Configuration Barcodes › Common).\n2. Click Search, then choose the scanner. Accept the pairing request if macOS shows one.\n3. Scan **Host Trigger Event Mode Disabled**.")
                .fixedSize(horizontal: false, vertical: true)
                .foregroundColor(.secondary)

            switch link.state {
            case .poweredOff:
                Text("Bluetooth is turned off. Turn it on in System Settings.")
            case .unauthorized:
                Text("Inventory isn't allowed to use Bluetooth. Allow it in System Settings › Privacy & Security › Bluetooth.")
            default:
                HStack {
                    Button(link.isSearching ? "Stop Searching" : "Search for Scanners") {
                        link.isSearching ? link.stopSearching() : link.startSearching()
                    }
                    if link.isSearching { ProgressView().controlSize(.small) }
                }
                deviceList
            }

            if let error = link.lastError {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .foregroundColor(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if link.needsRepair {
                Button("Open Bluetooth Settings") { link.openBluetoothSettings() }
            }

            if !link.gattSummary.isEmpty {
                DisclosureGroup("Connection details", isExpanded: $showDetails) {
                    ScrollView {
                        Text(link.gattSummary.joined(separator: "\n"))
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 120)
                }
            }
        }
    }

    @ViewBuilder
    private var deviceList: some View {
        if link.isSearching || !link.discovered.isEmpty {
            List(link.discovered) { device in
                HStack {
                    Image(systemName: device.looksLikeScanner ? "barcode.viewfinder" : "dot.radiowaves.left.and.right")
                        .foregroundColor(device.looksLikeScanner ? .green : .secondary)
                    Text(device.name)
                    Spacer()
                    Text("\(device.rssi) dBm")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Button(isCurrent(device) ? "Connected" : "Connect") { link.connect(device.id) }
                        .disabled(isCurrent(device))
                }
            }
            .frame(height: 170)
        }
    }

    private func isCurrent(_ device: BLEScannerLink.Discovered) -> Bool {
        if case .connected = link.state { return link.savedPeripheralID == device.id }
        return false
    }
}

/// Shown while the scanner is connected in HID (keyboard) mode.
struct KeyboardModeSection: View {
    @ObservedObject var link: HIDScannerLink

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let name = link.deviceName {
                Label("\(name) is connected in keyboard mode. Scans work, but errors can only sound on the Mac. For error beeps on the scanner, switch it to SSI Bluetooth Low Energy below.",
                      systemImage: "keyboard")
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let error = link.lastError {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .foregroundColor(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("Open Input Monitoring Settings") { link.openInputMonitoringSettings() }
                    Button("Try Again") { link.attachToConnectedScanner() }
                }
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.white.opacity(0.08)))
    }
}

/// Raw scanner traffic, to see whether scans and beeps get through.
struct ActivityLogSection: View {
    @ObservedObject var scanner: ScannerManager
    @State private var expanded = false

    var body: some View {
        DisclosureGroup("Activity log", isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Button("Test Beep") { scanner.testBeep() }
                        .disabled(!scanner.canSignalScanner)
                    Button("Copy Log") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(scanner.log.joined(separator: "\n"), forType: .string)
                    }
                    Button("Clear") { scanner.clearLog() }
                }
                ScrollView {
                    Text(scanner.log.suffix(80).joined(separator: "\n"))
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: 140)
            }
        }
    }
}
#endif
