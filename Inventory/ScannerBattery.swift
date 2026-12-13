import CoreBluetooth
import Foundation

/// Reads the scanner's battery level through the standard Bluetooth LE Battery
/// Service (0x180F / Battery Level 0x2A19).
///
/// Works whenever the RS5100 is connected over Bluetooth LE (HID or SSI). Over
/// Bluetooth Classic the scanner doesn't report its battery to the Mac, so
/// `level` stays nil.
final class ScannerBattery: NSObject, ObservableObject {
    /// 0…100, or nil when unknown.
    @Published private(set) var level: Int?

    private static let batteryService = CBUUID(string: "180F")
    private static let batteryLevel = CBUUID(string: "2A19")

    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var timer: Timer?

    override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: .main)
        // The link can come and go (sleep, mode changes): look again every 30 s.
        timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in self?.refresh() }
    }

    deinit { timer?.invalidate() }

    private static func isScanner(_ peripheral: CBPeripheral) -> Bool {
        let name = (peripheral.name ?? "").uppercased()
        return name.contains("RS5100") || name.contains("RS6000") || name.contains("ZEBRA")
    }

    /// Finds a connected scanner that offers the Battery Service and reads it.
    func refresh() {
        guard central.state == .poweredOn else { return }
        if let current = peripheral, current.state == .connected {
            readLevel(of: current)
            return
        }
        let connected = central.retrieveConnectedPeripherals(withServices: [Self.batteryService])
        guard let scanner = connected.first(where: Self.isScanner) else {
            peripheral = nil
            level = nil
            return
        }
        peripheral = scanner
        scanner.delegate = self
        // The system already holds the link; connecting here just gives this app access.
        central.connect(scanner, options: nil)
    }

    private func readLevel(of peripheral: CBPeripheral) {
        let characteristic = peripheral.services?
            .first { $0.uuid == Self.batteryService }?
            .characteristics?.first { $0.uuid == Self.batteryLevel }
        if let characteristic = characteristic {
            peripheral.readValue(for: characteristic)
        } else {
            peripheral.discoverServices([Self.batteryService])
        }
    }
}

extension ScannerBattery: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state == .poweredOn { refresh() } else { level = nil; peripheral = nil }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        peripheral.discoverServices([Self.batteryService])
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        guard peripheral == self.peripheral else { return }
        self.peripheral = nil
        level = nil
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard peripheral == self.peripheral else { return }
        self.peripheral = nil
    }
}

extension ScannerBattery: CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard let service = peripheral.services?.first(where: { $0.uuid == Self.batteryService }) else { return }
        peripheral.discoverCharacteristics([Self.batteryLevel], for: service)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard let characteristic = service.characteristics?.first(where: { $0.uuid == Self.batteryLevel }) else { return }
        peripheral.readValue(for: characteristic)
        if characteristic.properties.contains(.notify) {
            peripheral.setNotifyValue(true, for: characteristic)   // live updates as it drains/charges
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard characteristic.uuid == Self.batteryLevel, error == nil,
              let byte = characteristic.value?.first else { return }
        level = min(100, Int(byte))
    }
}
