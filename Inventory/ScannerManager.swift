import Combine
import Foundation

/// One scan: the value and, when the source knows it, the symbology.
struct ScannedCode {
    let value: String
    let kind: CodeKind?
}

#if os(macOS)
import AppKit
import IOBluetooth
import IOBluetoothUI

/// Talks to a Zebra RS5100 ring scanner over Bluetooth LE or Bluetooth Classic.
///
/// Bluetooth LE ("SSI Bluetooth Low Energy" mode) is handled by `BLEScannerLink`.
/// For Bluetooth Classic (SPP / SSI) there are two ways to connect:
/// * **Scan-to-connect** – put the scanner in "SSI BT Classic (Non-discoverable)"
///   mode (the factory default) and scan the pairing code shown in the app; the
///   scanner then connects to this Mac. macOS answers with its built-in serial
///   port (`/dev/cu.Bluetooth-Incoming-Port`), which `SerialPortLink` reads.
///   On Macs without that port the app publishes its own Serial Port service.
/// * **Connect to a discoverable scanner** – put the scanner in "SPP BT Classic
///   (Discoverable)" mode, pick it in the Bluetooth device picker and the app
///   opens the serial channel to it.
final class ScannerManager: NSObject, ObservableObject {
    enum State: Equatable {
        case bluetoothOff
        case waiting          // service published, no scanner connected
        case connecting(String)
        case connected(String)
    }

    @Published private(set) var state: State = .waiting
    @Published private(set) var hostAddress: String?
    @Published private(set) var lastError: String?
    /// Recent connection activity and raw traffic, for troubleshooting.
    @Published private(set) var log: [String] = []

    /// Every barcode the scanner reads.
    let scans = PassthroughSubject<ScannedCode, Never>()

    /// Sends a code into the app (from the ring scanner or the camera).
    func emit(_ value: String, kind: CodeKind? = nil) {
        scans.send(ScannedCode(value: value, kind: kind))
    }

    /// The Bluetooth LE connection (SSI BLE mode).
    let ble = BLEScannerLink()
    /// The scanner in HID (keyboard) mode, read directly from its keystrokes.
    let hid = HIDScannerLink()
    /// Battery level over Bluetooth LE, when the scanner reports it.
    let battery = ScannerBattery()
    private var linkChanges: [AnyCancellable] = []

    private var serviceRecord: IOBluetoothSDPServiceRecord?
    private var channelNotification: IOBluetoothUserNotification?
    private var channel: IOBluetoothRFCOMMChannel?
    private let serialPort = SerialPortLink()
    private var connectNotification: IOBluetoothUserNotification?
    private var disconnectNotifications: [IOBluetoothUserNotification] = []
    private let parser = SSIStreamParser()
    private var rawFlushWork: DispatchWorkItem?

    private static let savedDeviceKey = "ScannerDeviceAddress"

    override init() {
        super.init()
        parser.sendAck = { [weak self] in self?.send(SSI.ack) }
        ble.onData = { [weak self] in self?.receive($0) }
        ble.onLog = { [weak self] in self?.note($0) }
        ble.onReady = { [weak self] in
            self?.parser.reset()
            self?.note("BLE link ready")
        }
        hid.onScan = { [weak self] in self?.emit($0) }
        serialPort.onData = { [weak self] in self?.receive($0) }
        serialPort.onLog = { [weak self] in self?.note($0) }
        // Re-render views that watch the scanner when either link changes.
        linkChanges = [
            ble.objectWillChange.sink { [weak self] _ in
                self?.objectWillChange.send()
                DispatchQueue.main.async { self?.battery.refresh() }   // after the change lands
            },
            hid.objectWillChange.sink { [weak self] _ in
                self?.objectWillChange.send()
                DispatchQueue.main.async { self?.battery.refresh() }
            },
            battery.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() },
        ]
        start()
    }

    var isConnected: Bool { isClassicConnected || isBLEConnected || hid.isConnected }

    /// False when the only connection is keyboard mode, which can't receive beeps.
    var canSignalScanner: Bool {
        ble.canSend || (channel?.isOpen() ?? false) || (serialPort.isOpen && isClassicConnected)
    }

    var isClassicConnected: Bool {
        if case .connected = state { return true }
        return false
    }

    var isBLEConnected: Bool {
        if case .connected = ble.state { return true }
        return false
    }

    // MARK: - Setup

    func start() {
        lastError = nil
        guard let host = IOBluetoothHostController.default(),
              host.powerState == kBluetoothHCIPowerStateON
        else {
            state = .bluetoothOff
            return
        }
        hostAddress = host.addressAsString()?
            .filter(\.isHexDigit)
            .uppercased()

        if SerialPortLink.isAvailable {
            watchClassicConnections()
            // Open the port only while a scanner is connected: holding it open
            // can stop macOS from setting it up for a new connection.
            if connectedClassicScanner != nil { serialPort.open() }
        } else {
            publishSerialService()
        }
        if channel == nil {
            refreshClassicState()
            reconnectSavedDevice()
        }
    }

    // MARK: - System serial port

    private static func isScannerName(_ name: String?) -> Bool {
        let upper = (name ?? "").uppercased()
        return upper.contains("RS5100") || upper.contains("RS6000")
            || upper.contains("ZEBRA") || upper.contains("SYMBOL")
    }

    /// The paired scanner that's currently connected over Bluetooth Classic, if any.
    private var connectedClassicScanner: IOBluetoothDevice? {
        let saved = UserDefaults.standard.string(forKey: Self.savedDeviceKey)
        let paired = (IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice]) ?? []
        return paired.first {
            $0.isConnected() && (Self.isScannerName($0.name) || $0.addressString == saved)
        }
    }

    private func watchClassicConnections() {
        guard connectNotification == nil else { return }
        connectNotification = IOBluetoothDevice.register(
            forConnectNotifications: self, selector: #selector(classicDeviceConnected(_:device:)))
        if let device = connectedClassicScanner { watchDisconnect(of: device) }
    }

    private func watchDisconnect(of device: IOBluetoothDevice) {
        if let notification = device.register(
            forDisconnectNotification: self, selector: #selector(classicDeviceDisconnected(_:device:))) {
            disconnectNotifications.append(notification)
        }
    }

    @objc private func classicDeviceConnected(_ notification: IOBluetoothUserNotification,
                                              device: IOBluetoothDevice) {
        guard Self.isScannerName(device.name) else { return }
        note("\(device.name ?? "Scanner") connected (\(device.addressString ?? "?"))")
        UserDefaults.standard.set(device.addressString, forKey: Self.savedDeviceKey)
        watchDisconnect(of: device)
        parser.reset()
        // Give macOS a moment to finish pairing and set up its serial port.
        serialPort.close()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self = self, self.connectedClassicScanner != nil else { return }
            self.serialPort.open()
            self.refreshClassicState()
        }
        refreshClassicState()
    }

    @objc private func classicDeviceDisconnected(_ notification: IOBluetoothUserNotification,
                                                 device: IOBluetoothDevice) {
        note("\(device.name ?? "Scanner") disconnected")
        notification.unregister()
        disconnectNotifications.removeAll { $0 === notification }
        if connectedClassicScanner == nil { serialPort.close() }
        refreshClassicState()
    }

    /// Shows the scanner as connected while it's linked and the serial port is open.
    private func refreshClassicState() {
        guard channel == nil, state != .bluetoothOff else { return }
        if serialPort.isOpen, let device = connectedClassicScanner {
            state = .connected(device.name?.trimmingCharacters(in: .whitespaces) ?? "RS5100")
        } else {
            state = .waiting
        }
    }

    /// Publishes an SPP service record so a scanner in SPP central mode can connect to us.
    private func publishSerialService() {
        guard serviceRecord == nil else { return }

        let rfcommChannel: [String: Any] = [
            "DataElementType": 1,   // unsigned integer
            "DataElementSize": 1,
            "DataElementValue": 1,  // a placeholder; the system assigns the real channel
        ]
        let record: [String: Any] = [
            "0001 - ServiceClassIDList": [IOBluetoothSDPUUID(uuid16: 0x1101)],      // Serial Port
            "0004 - ProtocolDescriptorList": [
                [IOBluetoothSDPUUID(uuid16: 0x0100)],                                // L2CAP
                [IOBluetoothSDPUUID(uuid16: 0x0003), rfcommChannel],                 // RFCOMM
            ],
            "0005 - BrowseGroupList*": [IOBluetoothSDPUUID(uuid16: 0x1002)],         // Public browse root
            "0100 - ServiceName*": "Inventory Scanner",
        ]

        guard let published = IOBluetoothSDPServiceRecord.publishedServiceRecord(with: record) else {
            lastError = "Couldn't publish the Bluetooth serial service."
            return
        }
        var channelID: BluetoothRFCOMMChannelID = 0
        guard published.getRFCOMMChannelID(&channelID) == kIOReturnSuccess else {
            published.remove()
            lastError = "Couldn't get an RFCOMM channel for the scanner."
            return
        }
        serviceRecord = published
        note("Serial port service published on RFCOMM channel \(channelID)")
        channelNotification = IOBluetoothRFCOMMChannel.register(
            forChannelOpenNotifications: self,
            selector: #selector(incomingChannelOpened(_:channel:)),
            withChannelID: channelID,
            direction: kIOBluetoothUserNotificationChannelDirectionIncoming)
    }

    @objc private func incomingChannelOpened(_ notification: IOBluetoothUserNotification,
                                             channel newChannel: IOBluetoothRFCOMMChannel) {
        note("Incoming connection from \(newChannel.getDevice()?.name ?? "?") (\(newChannel.getDevice()?.addressString ?? "?"))")
        // One scanner at a time: a new connection replaces the old one.
        if let existing = channel, existing !== newChannel { existing.close() }
        adopt(newChannel)
    }

    // MARK: - Outgoing connection (discoverable scanner)

    /// Shows the system Bluetooth picker, pairs if needed, and connects.
    func chooseDiscoverableScanner() {
        guard let selector = IOBluetoothDeviceSelectorController.deviceSelector() else { return }
        selector.setTitle("Connect Scanner")
        selector.setPrompt("Connect")
        selector.setDescriptionText("Put the RS5100 in SSI Bluetooth Classic (Discoverable) mode, then choose it below.")
        selector.addAllowedUUID(IOBluetoothSDPUUID(uuid16: 0x1101))   // Serial Port
        guard selector.runModal() == Int32(kIOBluetoothUISuccess),
              let device = selector.getResults()?.first as? IOBluetoothDevice
        else { return }
        connect(to: device)
    }

    /// Paired Bluetooth Classic devices that look like Zebra scanners.
    var pairedScanners: [IOBluetoothDevice] {
        ((IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice]) ?? []).filter { Self.isScannerName($0.name) }
    }

    /// Opens the serial connection to an already-paired scanner (SSI Classic Discoverable mode).
    func connectToPairedScanner() {
        guard let device = pairedScanners.first else {
            lastError = "No paired RS5100 found. Pair it in System Preferences › Bluetooth (or use Choose Scanner…) first."
            return
        }
        connect(to: device)
    }

    private var retryWork: DispatchWorkItem?

    /// After the connection drops, keep trying the saved scanner every 15 s
    /// (in Discoverable mode the scanner waits for the Mac to reconnect).
    private func scheduleReconnect() {
        retryWork?.cancel()
        guard UserDefaults.standard.string(forKey: Self.savedDeviceKey) != nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, self.channel == nil, !self.isBLEConnected else { return }
            guard !self.hid.isConnected else { self.scheduleReconnect(); return }   // keyboard mode: check later
            self.reconnectSavedDevice()
        }
        retryWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 15, execute: work)
    }

    private func reconnectSavedDevice() {
        guard let address = UserDefaults.standard.string(forKey: Self.savedDeviceKey),
              let device = IOBluetoothDevice(addressString: address),
              device.isPaired()
        else { return }
        connect(to: device, quietly: true)
    }

    private func connect(to device: IOBluetoothDevice, quietly: Bool = false) {
        let name = device.name?.trimmingCharacters(in: .whitespaces) ?? "Scanner"
        guard channel == nil else { return }
        state = .connecting(name)
        lastError = nil
        note("Connecting to \(name) (\(device.addressString ?? "?"))…")

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            // Finds the device's Serial Port service (and pairs if required).
            _ = device.performSDPQuery(nil)
            let sppUUID = IOBluetoothSDPUUID(uuid16: 0x1101)
            var channelID: BluetoothRFCOMMChannelID = 0
            let record = device.getServiceRecord(for: sppUUID)
            let found = record?.getRFCOMMChannelID(&channelID) == kIOReturnSuccess

            DispatchQueue.main.async {
                guard let self = self else { return }
                self.note(found ? "Found serial port service on RFCOMM channel \(channelID)"
                                : "No serial port service on \(name)")
                guard found else {
                    self.state = .waiting
                    if quietly { self.scheduleReconnect() }
                    if !quietly {
                        self.lastError = "\(name) has no serial port service. Make sure it's in SPP (Discoverable) mode."
                    }
                    return
                }
                var newChannel: IOBluetoothRFCOMMChannel?
                let result = device.openRFCOMMChannelAsync(&newChannel, withChannelID: channelID,
                                                           delegate: self)
                if result != kIOReturnSuccess {
                    self.state = .waiting
                    self.note("Open channel failed: \(result)")
                    self.scheduleReconnect()
                    if !quietly { self.lastError = "Couldn't connect to \(name) (error \(result))." }
                } else if let newChannel = newChannel {
                    self.channel = newChannel
                }
            }
        }
    }

    // MARK: - Channel

    private func adopt(_ newChannel: IOBluetoothRFCOMMChannel) {
        channel = newChannel
        newChannel.setDelegate(self)
        parser.reset()
        let device = newChannel.getDevice()
        state = .connected(device?.name ?? "RS5100")
        lastError = nil
        if let address = device?.addressString {
            UserDefaults.standard.set(address, forKey: Self.savedDeviceKey)
        }
        note("Connected to \(device?.name ?? "scanner"), MTU \(newChannel.getMTU())")
    }

    func disconnect(forget: Bool = false) {
        retryWork?.cancel()
        if forget {
            UserDefaults.standard.removeObject(forKey: Self.savedDeviceKey)
        }
        let device = channel?.getDevice() ?? connectedClassicScanner
        channel?.close()
        channel = nil
        device?.closeConnection()
        state = .waiting
    }

    private func send(_ data: Data) {
        if channel?.isOpen() != true, ble.canSend {
            ble.send(data)
            note("BLE TX \(Self.hex(data))")
            return
        }
        guard let channel = channel, channel.isOpen() else {
            if serialPort.isOpen {
                note(serialPort.write(data) ? "TX \(Self.hex(data))" : "TX failed (serial port): \(Self.hex(data))")
            } else {
                note("TX dropped (not connected): \(Self.hex(data))")
            }
            return
        }
        // writeSync: the packets are tiny, and writeAsync would need the buffer
        // to stay alive until the write completes.
        var bytes = [UInt8](data)
        let result = bytes.withUnsafeMutableBytes { buffer in
            channel.writeSync(buffer.baseAddress, length: UInt16(buffer.count))
        }
        note(result == kIOReturnSuccess ? "TX \(Self.hex(data))" : "TX failed (\(result)): \(Self.hex(data))")
    }

    private func receive(_ bytes: [UInt8]) {
        note("RX \(Self.hex(Data(bytes)))  \"\(Self.printable(bytes))\"")
        for event in parser.feed(bytes) {
            switch event {
            case .barcode(let code):
                note("Scan: \(code)")
                emit(code)
            case .ack: note("Scanner ACK")
            case .nak: note("Scanner NAK")
            }
        }
        // Raw scans with no CR/LF suffix are flushed after a short pause.
        rawFlushWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            if let code = self?.parser.flushPending() {
                self?.note("Scan: \(code)")
                self?.emit(code)
            }
        }
        rawFlushWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
    }

    // MARK: - Feedback

    /// Tells the scanner a scan was rejected (high-high-low-low error tone).
    func signalError() {
        if canSignalScanner {
            send(SSI.beep(.highHighLowLow))
        } else {
            NSSound.beep()   // keyboard mode: the scanner can't be reached, so alert on the Mac
        }
    }

    /// Tells the scanner a new, unknown item was scanned.
    func signalNewItem() {
        guard canSignalScanner else { return }   // keyboard mode can't receive beeps
        send(SSI.beep(.twoShortHigh))
    }

    /// Sends a beep, to check that commands reach the scanner.
    func testBeep() {
        note("Test beep")
        send(SSI.beep(.twoShortHigh))
    }

    // MARK: - Log

    func clearLog() { log.removeAll() }

    private func note(_ line: String) {
        let stamp = Self.timeFormatter.string(from: Date())
        log.append("\(stamp)  \(line)")
        if log.count > 300 { log.removeFirst(log.count - 300) }
        NSLog("[Scanner] %@", line)
    }

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        return formatter
    }()

    private static func hex(_ data: Data) -> String {
        data.map { String(format: "%02X", $0) }.joined(separator: " ")
    }

    private static func printable(_ bytes: [UInt8]) -> String {
        String(bytes.map { (32...126).contains($0) ? Character(UnicodeScalar($0)) : "." })
    }
}

// MARK: - IOBluetoothRFCOMMChannelDelegate

extension ScannerManager: IOBluetoothRFCOMMChannelDelegate {
    func rfcommChannelOpenComplete(_ rfcommChannel: IOBluetoothRFCOMMChannel!, status error: IOReturn) {
        if error == kIOReturnSuccess {
            adopt(rfcommChannel)
        } else {
            if channel === rfcommChannel { channel = nil }
            state = .waiting
            lastError = "Couldn't open a connection to the scanner (error \(error))."
            note("Open failed: \(error)")
            scheduleReconnect()
        }
    }

    func rfcommChannelData(_ rfcommChannel: IOBluetoothRFCOMMChannel!,
                           data dataPointer: UnsafeMutableRawPointer!, length dataLength: Int) {
        let bytes = [UInt8](UnsafeRawBufferPointer(start: dataPointer, count: dataLength))
        receive(bytes)
    }

    func rfcommChannelClosed(_ rfcommChannel: IOBluetoothRFCOMMChannel!) {
        guard channel === rfcommChannel else { return }
        note("Connection closed")
        channel = nil
        state = .waiting
        refreshClassicState()
        scheduleReconnect()
    }
}
#else
import UIKit

/// iOS: there's no IOBluetooth / IOKit access, so the RS5100 connects as a
/// Bluetooth keyboard through Settings, and the camera can scan too. Scans flow
/// through the same `scans` stream as on the Mac.
final class ScannerManager: ObservableObject {
    let scans = PassthroughSubject<ScannedCode, Never>()
    /// Battery level over Bluetooth LE, when the scanner reports it.
    let battery = ScannerBattery()
    private var batteryChanges: AnyCancellable?

    init() {
        batteryChanges = battery.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
    }

    var isConnected: Bool { battery.level != nil }
    /// The iOS app can't send commands to the scanner.
    var canSignalScanner: Bool { false }

    func emit(_ value: String, kind: CodeKind? = nil) {
        scans.send(ScannedCode(value: value, kind: kind))
    }

    func signalError() { Platform.errorFeedback() }
    func signalNewItem() { Platform.successFeedback() }
}
#endif
