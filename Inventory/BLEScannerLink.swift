#if os(macOS)
// macOS only: this uses AppKit / IOKit / IOBluetooth.
import AppKit
import CoreBluetooth
import Foundation

/// Bluetooth LE connection to a Zebra scanner in "SSI Bluetooth Low Energy" mode.
///
/// Zebra doesn't publish the GATT UUIDs for SSI over BLE, so after connecting
/// this discovers every vendor (128-bit UUID) service, subscribes to each
/// characteristic that notifies, and sends SSI commands to the writable one.
/// What it finds is listed in `gattSummary` for troubleshooting.
final class BLEScannerLink: NSObject, ObservableObject {
    struct Discovered: Identifiable, Equatable {
        let id: UUID
        let name: String
        var rssi: Int
        var looksLikeScanner: Bool
    }

    enum State: Equatable {
        case poweredOff
        case unauthorized
        case idle
        case connecting(String)
        case connected(String)
    }

    @Published private(set) var state: State = .idle
    @Published private(set) var isSearching = false
    @Published private(set) var discovered: [Discovered] = []
    @Published private(set) var gattSummary: [String] = []
    @Published private(set) var lastError: String?
    /// macOS still holds old pairing keys the scanner no longer has (e.g. after
    /// a factory reset). Only removing the device in Bluetooth settings fixes it.
    @Published private(set) var needsRepair = false

    /// Bytes received from the scanner.
    var onData: ([UInt8]) -> Void = { _ in }
    /// Called once the link can send and receive.
    var onReady: () -> Void = {}
    /// Called whenever `state` changes.
    var onStateChange: () -> Void = {}
    /// Diagnostic messages for the activity log.
    var onLog: (String) -> Void = { _ in }

    private var central: CBCentralManager!
    private var peripherals: [UUID: CBPeripheral] = [:]
    private var peripheral: CBPeripheral?
    private var writeCharacteristic: CBCharacteristic?
    /// The RS5100 has three write/notify channel pairs. Replies go out on the
    /// write channel paired with whichever notify channel the message came in on.
    private var replyChannel: [CBUUID: CBCharacteristic] = [:]
    private var lastWritable: CBCharacteristic?
    private var pendingServices = 0
    private var wantsSearch = false
    private var lastRSSIRefresh: [UUID: Date] = [:]

    private static let savedPeripheralKey = "ScannerBLEPeripheral"

    /// Standard services that never carry scan data.
    private static let ignoredServices: Set<CBUUID> = [
        CBUUID(string: "1800"), CBUUID(string: "1801"),   // GAP, GATT
        CBUUID(string: "180A"), CBUUID(string: "180F"),   // Device Information, Battery
    ]

    override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: .main)
    }

    var savedPeripheralID: UUID? {
        UserDefaults.standard.string(forKey: Self.savedPeripheralKey).flatMap(UUID.init)
    }

    // MARK: - Searching

    func startSearching() {
        wantsSearch = true
        lastError = nil
        guard central.state == .poweredOn else { return }
        discovered.removeAll()
        central.scanForPeripherals(withServices: nil,
                                   options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
        isSearching = true
    }

    func stopSearching() {
        wantsSearch = false
        if central.state == .poweredOn { central.stopScan() }
        isSearching = false
    }

    // MARK: - Connecting

    func connect(_ id: UUID) {
        needsRepair = false
        guard let target = peripherals[id]
                ?? central.retrievePeripherals(withIdentifiers: [id]).first
        else { return }
        stopSearching()
        if let current = peripheral, current != target {
            central.cancelPeripheralConnection(current)
        }
        peripherals[id] = target
        peripheral = target
        target.delegate = self
        setState(.connecting(target.name ?? "Scanner"))
        lastError = nil
        gattSummary.removeAll()
        central.connect(target, options: nil)
    }

    func disconnect(forget: Bool) {
        if forget { UserDefaults.standard.removeObject(forKey: Self.savedPeripheralKey) }
        if let current = peripheral { central.cancelPeripheralConnection(current) }
        peripheral = nil
        writeCharacteristic = nil
        setState(.idle)
    }

    private func reconnectSaved() {
        guard peripheral == nil, let id = savedPeripheralID,
              let saved = central.retrievePeripherals(withIdentifiers: [id]).first
        else { return }
        peripherals[id] = saved
        peripheral = saved
        saved.delegate = self
        setState(.connecting(saved.name ?? "Scanner"))
        // No timeout: Core Bluetooth connects whenever the scanner comes into range.
        central.connect(saved, options: nil)
    }

    // MARK: - Sending

    var canSend: Bool { writeCharacteristic != nil && peripheral?.state == .connected }

    func send(_ data: Data) {
        guard let peripheral = peripheral, let characteristic = writeCharacteristic else { return }
        let type: CBCharacteristicWriteType =
            characteristic.properties.contains(.writeWithoutResponse) ? .withoutResponse : .withResponse
        let chunkSize = max(20, peripheral.maximumWriteValueLength(for: type))
        var offset = 0
        while offset < data.count {
            let end = min(offset + chunkSize, data.count)
            peripheral.writeValue(data.subdata(in: offset..<end), for: characteristic, type: type)
            offset = end
        }
    }

    private func setState(_ newState: State) {
        guard state != newState else { return }
        state = newState
        onStateChange()
    }

    /// Recognises "Peer removed pairing information": stop retrying (it can't
    /// succeed) and explain how to clear macOS's old pairing.
    private func handleStaleBond(_ error: Error?, for target: CBPeripheral) -> Bool {
        guard let error = error as? CBError, error.code == .peerRemovedPairingInformation else { return false }
        let name = target.name?.trimmingCharacters(in: .whitespaces) ?? "the scanner"
        UserDefaults.standard.removeObject(forKey: Self.savedPeripheralKey)
        central.cancelPeripheralConnection(target)
        peripheral = nil
        writeCharacteristic = nil
        needsRepair = true
        lastError = "\(name) was reset, but this Mac still has its old pairing. Open Bluetooth settings, remove \(name) (click ⓧ or right-click › Remove), then search and connect again."
        setState(.idle)
        return true
    }

    func openBluetoothSettings() {
        let link = "x-apple.systempreferences:com.apple.preferences.Bluetooth"
        guard let url = URL(string: link) else { return }
        NSWorkspace.shared.open(url, configuration: NSWorkspace.OpenConfiguration()) { _, error in
            guard error != nil else { return }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            process.arguments = [link]
            try? process.run()
        }
    }

    static func short(_ uuid: CBUUID) -> String {
        String(uuid.uuidString.prefix(8))
    }

    private func isVendor(_ uuid: CBUUID) -> Bool {
        uuid.data.count == 16 && !Self.ignoredServices.contains(uuid)
    }
}

// MARK: - CBCentralManagerDelegate

extension BLEScannerLink: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            if case .poweredOff = state { setState(.idle) }
            if case .unauthorized = state { setState(.idle) }
            reconnectSaved()
            if wantsSearch { startSearching() }
        case .unauthorized:
            setState(.unauthorized)
        default:
            peripheral = nil
            writeCharacteristic = nil
            isSearching = false
            setState(.poweredOff)
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let name = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? peripheral.name
        guard let name = name, !name.isEmpty else { return }   // skip anonymous beacons

        peripherals[peripheral.identifier] = peripheral
        let upper = name.uppercased()
        let looksLikeScanner = upper.contains("RS5100") || upper.contains("ZEBRA")
            || upper.hasPrefix("RS") || upper.contains("SCANNER")

        if let index = discovered.firstIndex(where: { $0.id == peripheral.identifier }) {
            // Only refresh signal strength occasionally; adverts arrive many times a second.
            let now = Date()
            guard now.timeIntervalSince(lastRSSIRefresh[peripheral.identifier] ?? .distantPast) > 2,
                  abs(discovered[index].rssi - RSSI.intValue) >= 3
            else { return }
            lastRSSIRefresh[peripheral.identifier] = now
            discovered[index].rssi = RSSI.intValue
        } else {
            discovered.append(Discovered(id: peripheral.identifier, name: name,
                                         rssi: RSSI.intValue, looksLikeScanner: looksLikeScanner))
            discovered.sort { ($0.looksLikeScanner ? 0 : 1, -$0.rssi) < ($1.looksLikeScanner ? 0 : 1, -$1.rssi) }
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        UserDefaults.standard.set(peripheral.identifier.uuidString, forKey: Self.savedPeripheralKey)
        peripheral.discoverServices(nil)
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral,
                        error: Error?) {
        guard peripheral == self.peripheral else { return }
        if handleStaleBond(error, for: peripheral) { return }
        self.peripheral = nil
        lastError = "Couldn't connect to \(peripheral.name ?? "the scanner"): \(error?.localizedDescription ?? "unknown error")."
        setState(.idle)
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral,
                        error: Error?) {
        guard peripheral == self.peripheral else { return }
        writeCharacteristic = nil
        if handleStaleBond(error, for: peripheral) { return }
        if savedPeripheralID == peripheral.identifier {
            // Out of range or asleep: reconnect automatically when it's back.
            setState(.connecting(peripheral.name ?? "Scanner"))
            central.connect(peripheral, options: nil)
        } else {
            self.peripheral = nil
            setState(.idle)
        }
    }
}

// MARK: - CBPeripheralDelegate

extension BLEScannerLink: CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        let services = peripheral.services ?? []
        gattSummary = services.map { "Service \($0.uuid.uuidString)" }

        let vendor = services.filter { isVendor($0.uuid) }
        guard !vendor.isEmpty else {
            // macOS hides the HID service from Core Bluetooth, so no vendor
            // service almost always means the scanner is in keyboard mode.
            lastError = "\(peripheral.name ?? "This scanner") is in HID (keyboard) mode, so it can't be connected here. Scans still work in keyboard mode (see above). For error beeps on the scanner, scan SSI Bluetooth Low Energy in the RS5100 guide, then connect here."
            disconnect(forget: true)
            return
        }
        pendingServices = vendor.count
        vendor.forEach { peripheral.discoverCharacteristics(nil, for: $0) }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService,
                    error: Error?) {
        for characteristic in service.characteristics ?? [] {
            let props = characteristic.properties
            var flags: [String] = []
            if props.contains(.notify) { flags.append("notify") }
            if props.contains(.indicate) { flags.append("indicate") }
            if props.contains(.write) { flags.append("write") }
            if props.contains(.writeWithoutResponse) { flags.append("writeNoResp") }
            if props.contains(.read) { flags.append("read") }
            gattSummary.append("  \(characteristic.uuid.uuidString) [\(flags.joined(separator: ", "))]")

            if props.contains(.write) || props.contains(.writeWithoutResponse) {
                lastWritable = characteristic
                // The RS5100's write-with-response channel only takes a fixed-length
                // control value, so send SSI packets on a write-without-response one.
                if writeCharacteristic == nil || (props.contains(.writeWithoutResponse)
                                                  && !(writeCharacteristic!.properties.contains(.writeWithoutResponse))) {
                    writeCharacteristic = characteristic
                }
            }
            if props.contains(.notify) || props.contains(.indicate) {
                if let writable = lastWritable { replyChannel[characteristic.uuid] = writable }
                peripheral.setNotifyValue(true, for: characteristic)
            }
        }

        pendingServices -= 1
        guard pendingServices <= 0 else { return }
        setState(.connected(peripheral.name ?? "RS5100"))
        if writeCharacteristic == nil {
            lastError = "Connected, but the scanner has no writable channel, so error beeps won't play."
        }
        onReady()
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic,
                    error: Error?) {
        if handleStaleBond(error, for: peripheral) { return }
        onLog("Subscribe \(Self.short(characteristic.uuid)): \(error?.localizedDescription ?? (characteristic.isNotifying ? "on" : "off"))")
        if let error = error {
            // Usually means pairing was declined or the bond is stale.
            lastError = "Couldn't subscribe to the scanner (\(error.localizedDescription)). Try removing it in System Settings › Bluetooth and pairing again."
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        if let error = error {
            onLog("BLE write to \(Self.short(characteristic.uuid)) failed: \(error.localizedDescription)")
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic,
                    error: Error?) {
        guard error == nil, let value = characteristic.value, !value.isEmpty else { return }
        if let reply = replyChannel[characteristic.uuid], reply != writeCharacteristic {
            writeCharacteristic = reply
            onLog("Replying on \(Self.short(reply.uuid)) (paired with \(Self.short(characteristic.uuid)))")
        }
        onLog("BLE RX on \(Self.short(characteristic.uuid))")
        onData([UInt8](value))
    }
}
#endif
