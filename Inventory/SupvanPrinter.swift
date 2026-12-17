import CoreBluetooth
import SwiftUI

/// Single connection, single command in flight. CoreBluetooth callbacks and state
/// transitions share the main queue. Waits suspend instead of blocking that queue.
final class SupvanPrinter: NSObject, ObservableObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    private let service = CBUUID(string: "0000E0FF-3C17-D293-8E48-14FE2E4DA212")
    private let tx = CBUUID(string: "FFE9"), rx = CBUUID(string: "FFE1")
    private lazy var central = CBCentralManager(delegate: self, queue: .main)
    private var device: CBPeripheral?
    private var writer: CBCharacteristic?
    private var reader = SupvanProtocol.Reader()
    private var response: [UInt8]?
    private var expected: UInt8?
    private var sentCommand = Data()
    private var writing = false
    private var connecting: DispatchWorkItem?
    private var scanTimer: Timer?
    @Published var leadingEdge = SupvanProtocol.LeadingEdge(
        rawValue: UserDefaults.standard.integer(forKey: "supvanLeadingEdge")
    ) ?? .long {
        didSet { UserDefaults.standard.set(leadingEdge.rawValue, forKey: "supvanLeadingEdge") }
    }

    @Published private(set) var printers = [CBPeripheral]()
    @Published private(set) var scanning = false
    @Published private(set) var connectedName: String?
    @Published private(set) var status: SupvanProtocol.Status?
    @Published private(set) var busy = false
    @Published private(set) var message: String?
    @Published private(set) var signal: Int?

    func search() {
        guard !busy, device == nil else { return }
        scanning = true
        message = nil
        printers.removeAll()
        if central.state != .unknown { centralManagerDidUpdateState(central) }
    }

    func stopSearch() {
        guard scanning else { return }
        scanning = false
        scanTimer?.invalidate()
        central.stopScan()
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state != .poweredOn {
            disconnect("Enable Bluetooth and allow Inventory to use it.")
        } else if scanning {
            central.scanForPeripherals(withServices: nil)
            scanTimer?.invalidate()
            scanTimer = Timer.scheduledTimer(withTimeInterval: 15, repeats: false) { [weak self] _ in
                self?.stopSearch()
            }
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let name = ((advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? peripheral.name ?? "").uppercased()
        let services = advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? []
        guard scanning, name.hasPrefix("T0") || name.contains("T50") || name.contains("SUPVAN") || services.contains(service),
              !printers.contains(peripheral) else { return }
        printers.append(peripheral)
    }

    func connect(_ selected: CBPeripheral) {
        guard device == nil, !busy else { return }
        stopSearch()
        device = selected
        selected.delegate = self
        message = "Connecting…"
        central.connect(selected)
        let timeout = DispatchWorkItem { [weak self] in self?.disconnect("Printer connection timed out.") }
        connecting = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 12, execute: timeout)
    }

    func disconnect(_ reason: String? = nil) {
        stopSearch()
        connecting?.cancel()
        if let device = device {
            device.delegate = nil
            if central.state == .poweredOn { central.cancelPeripheralConnection(device) }
        }
        device = nil
        writer = nil
        connectedName = nil
        status = nil
        signal = nil
        reader = SupvanProtocol.Reader()
        writing = false
        message = reason
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        if peripheral === device { peripheral.discoverServices([service]) }
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        if peripheral === device { disconnect(error?.localizedDescription ?? "Could not connect.") }
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        if peripheral === device { disconnect("Printer disconnected.") }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard peripheral === device else { return }
        guard let found = peripheral.services?.first(where: { $0.uuid == service }) else {
            disconnect("No supported SUPVAN service found.")
            return
        }
        peripheral.discoverCharacteristics([tx, rx], for: found)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard peripheral === device else { return }
        guard let input = service.characteristics?.first(where: { $0.uuid == rx }),
              let output = service.characteristics?.first(where: { $0.uuid == tx }),
              output.properties.contains(.write) || output.properties.contains(.writeWithoutResponse) else {
            disconnect("Unsupported printer connection.")
            return
        }
        writer = output
        peripheral.setNotifyValue(true, for: input)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard peripheral === device else { return }
        guard characteristic.isNotifying else { disconnect("Cannot receive printer status."); return }
        connecting?.cancel()
        connectedName = peripheral.name ?? "SUPVAN"
        refresh()
    }

    func peripheral(_ peripheral: CBPeripheral, didReadRSSI RSSI: NSNumber, error: Error?) {
        if peripheral === device && error == nil { signal = RSSI.intValue }
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        guard peripheral === device else { return }
        writing = false
        if let error = error { disconnect(error.localizedDescription) }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard peripheral === device, characteristic.uuid == rx, let data = characteristic.value, error == nil else { return }
        for frame in reader.append(data) where frame[7] == expected {
            if !frame.elementsEqual(sentCommand) { response = frame }
        }
    }

    @MainActor private func wait(_ stage: String, until ready: () -> Bool) async throws {
        for _ in 0..<400 {
            guard connectedName != nil else { throw SharingProblem("Printer disconnected.") }
            if ready() { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        throw SharingProblem("Printer timed out during \(stage). Check the label before retrying.")
    }

    @MainActor private func write(_ data: Data) async throws {
        guard let device = device, let writer = writer else { throw SharingProblem("Connect the printer first.") }
        let type: CBCharacteristicWriteType = writer.properties.contains(.write) ? .withResponse : .withoutResponse
        let size = min(128, device.maximumWriteValueLength(for: type))
        guard size > 0 else { throw SharingProblem("Invalid Bluetooth packet size.") }
        for start in stride(from: 0, to: data.count, by: size) {
            try await wait("Bluetooth flow control") { type == .withResponse || device.canSendWriteWithoutResponse }
            writing = type == .withResponse
            device.writeValue(data.subdata(in: start..<min(start + size, data.count)), for: writer, type: type)
            try await wait("Bluetooth write") { !self.writing }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    @discardableResult
    @MainActor private func command(_ opcode: UInt8, _ a: Int = 0, _ b: Int = 0) async throws -> [UInt8] {
        expected = opcode
        reader = SupvanProtocol.Reader()
        response = nil
        defer { expected = nil }
        sentCommand = SupvanProtocol.frame(opcode, a, b)
        try await write(sentCommand)
        try await wait(String(format: "command 0x%02X", Int(opcode))) { self.response != nil }
        return response ?? []
    }

    @MainActor private func inquire() async throws -> SupvanProtocol.Status {
        guard let value = SupvanProtocol.Status(try await command(0x11)) else {
            throw SharingProblem("Incomplete status from printer.")
        }
        status = value
        if let error = value.fault { throw SharingProblem(error) }
        return value
    }

    // Notifications may take a moment to start. Only repeat read-only status requests.
    @MainActor private func handshake() async throws {
        for attempt in 0..<3 {
            do {
                _ = try await inquire()
                return
            } catch {
                guard attempt < 2, connectedName != nil, !writing, response == nil else { throw error }
                try await Task.sleep(nanoseconds: 200_000_000)
            }
        }
    }

    func refresh() {
        guard !busy, connectedName != nil else { return }
        busy = true
        message = nil
        device?.readRSSI()
        Task { @MainActor in
            do { try await handshake() } catch { message = error.localizedDescription }
            busy = false
        }
    }

    @MainActor private func poll(_ predicate: (SupvanProtocol.Status) -> Bool) async throws -> SupvanProtocol.Status {
        for _ in 0..<60 {
            try await Task.sleep(nanoseconds: 100_000_000)
            let value = try await inquire()
            if predicate(value) { return value }
        }
        throw SharingProblem("Printer did not confirm the job. Check the label before retrying.")
    }

    @MainActor func printPage(_ gray: [UInt8]) async throws {
        guard !busy, connectedName != nil else { throw SharingProblem("Connect an idle SUPVAN printer.") }
        busy = true
        message = nil
        defer { busy = false }
        if status == nil { try await handshake() }
        try await command(0x12)
        try await Task.sleep(nanoseconds: 100_000_000)
        let before = try await inquire()
        guard !before.busy && !before.printing else { throw SharingProblem("Printer is busy.") }
        let roll = try await command(0x30)
        guard SupvanProtocol.supportsRoll(roll) else {
            throw SharingProblem("Load a recognized 40 × 30 mm roll for this label.")
        }
        let blocks = SupvanProtocol.blocks(gray: gray, leadingEdge: leadingEdge, material: roll[39])
        let streams = blocks.map(SupvanProtocol.compress)
        guard streams.allSatisfy({ $0.count <= 4096 }) else { throw SharingProblem("Label too dense. Try system printing.") }
        try await command(0x13)
        do {
            _ = try await poll { $0.printing }
            for stream in streams {
                _ = try await poll { $0.printing && !$0.full }
                let packets = SupvanProtocol.packets(stream)
                try await command(0x5c, 512, packets.count)
                for packet in packets { try await write(packet) }
                try await Task.sleep(nanoseconds: 20_000_000)
                try await command(0x10, stream.count, 9)
            }
            // The start and every buffer transfer above succeeded. Wait for a clean idle status.
            _ = try await poll { $0.finishedPrinting }
        } catch {
            if connectedName != nil { _ = try? await command(0x14) }
            throw error
        }
    }
}
