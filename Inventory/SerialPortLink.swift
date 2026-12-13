#if os(macOS)
// macOS only: this uses AppKit / IOKit / IOBluetooth.
import Foundation

/// Reads and writes macOS's built-in Bluetooth serial port.
///
/// When a scanner in SSI Bluetooth Classic mode connects to the Mac (after
/// scanning the pairing code), macOS answers it with its own Serial Port
/// service and exposes the connection as `/dev/cu.Bluetooth-Incoming-Port`.
/// Keeping that port open lets the app receive scans and send beeps.
final class SerialPortLink {
    static let incomingPortPath = "/dev/cu.Bluetooth-Incoming-Port"

    static var isAvailable: Bool {
        FileManager.default.fileExists(atPath: incomingPortPath)
    }

    var onData: ([UInt8]) -> Void = { _ in }
    var onLog: (String) -> Void = { _ in }

    private let path: String
    private var fd: Int32 = -1
    private var source: DispatchSourceRead?
    private var reopenWork: DispatchWorkItem?
    /// Keep trying to reopen after a hang-up until `close()` is called.
    private var wantsOpen = false

    var isOpen: Bool { fd >= 0 }

    init(path: String = SerialPortLink.incomingPortPath) {
        self.path = path
    }

    deinit { close() }

    func open() {
        wantsOpen = true
        guard fd < 0 else { return }
        let descriptor = Darwin.open(path, O_RDWR | O_NOCTTY | O_NONBLOCK)
        guard descriptor >= 0 else {
            onLog("Couldn't open \(path): \(String(cString: strerror(errno)))")
            scheduleReopen()
            return
        }

        // Raw 8-bit bytes, ignore modem control lines.
        var settings = termios()
        tcgetattr(descriptor, &settings)
        cfmakeraw(&settings)
        settings.c_cflag |= tcflag_t(CLOCAL | CREAD)
        cfsetspeed(&settings, speed_t(B9600))
        tcsetattr(descriptor, TCSANOW, &settings)

        fd = descriptor
        let readSource = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: .main)
        readSource.setEventHandler { [weak self] in self?.readAvailable() }
        readSource.setCancelHandler { Darwin.close(descriptor) }
        source = readSource
        readSource.resume()
        onLog("Listening on \(path)")
    }

    func close() {
        wantsOpen = false
        reopenWork?.cancel()
        closeDescriptor()
    }

    private func closeDescriptor() {
        source?.cancel()   // closes the descriptor
        source = nil
        fd = -1
    }

    @discardableResult
    func write(_ data: Data) -> Bool {
        guard fd >= 0 else { return false }
        let written = data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, data.count) }
        return written == data.count
    }

    private func readAvailable() {
        var buffer = [UInt8](repeating: 0, count: 1024)
        let count = Darwin.read(fd, &buffer, buffer.count)
        if count > 0 {
            onData(Array(buffer[0..<count]))
        } else if count == 0 || (errno != EAGAIN && errno != EINTR) {
            // The scanner hung up: reopen so the next connection is picked up.
            onLog("Serial port closed (\(count == 0 ? "hang-up" : String(cString: strerror(errno)))); reopening")
            closeDescriptor()
            scheduleReopen()
        }
    }

    private func scheduleReopen() {
        guard wantsOpen else { return }
        reopenWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.open() }
        reopenWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: work)
    }
}
#endif
