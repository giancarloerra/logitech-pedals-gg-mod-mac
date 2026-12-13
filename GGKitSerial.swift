import Darwin
import Foundation
import IOKit
import IOKit.serial

struct GGKitPortScan: Sendable {
    let paths: [String]
    let boardDetected: Bool
    var startupID: UInt64?
}

enum GGKitDiscovery {
    static let vendorID = 0x0cc1
    static let productID = 0x0007
    private static let bootloaderVendorID = 0x0483
    private static let bootloaderProductID = 0x5740

    static func scan() throws -> GGKitPortScan {
        let paths = try pedalPorts().map(\.path)
        if !paths.isEmpty {
            return GGKitPortScan(paths: paths.sorted(), boardDetected: true)
        }

        let usb = try services("IOUSBHostDevice")
        defer { IOObjectRelease(usb) }
        while case let device = IOIteratorNext(usb), device != 0 {
            defer { IOObjectRelease(device) }
            if isGGKit(device) {
                return GGKitPortScan(paths: [], boardDetected: true)
            }
        }
        let loader = try startupPorts().first { $0.serialNumber == "604" }
        return GGKitPortScan(paths: [], boardDetected: false, startupID: loader?.entryID)
    }

    static func physicalLocation(of path: String) throws -> UInt32 {
        let port = try pedalPorts().first { $0.path == path }
        guard let location = port?.location else { throw GGKitError.portUnavailable }
        return location
    }

    struct Port: Sendable {
        let path: String
        let location: UInt32?
        let entryID: UInt64
        let serialNumber: String?
    }

    static func startupPorts() throws -> [Port] {
        try ports(vendor: bootloaderVendorID, product: bootloaderProductID)
    }

    static func pedalPorts() throws -> [Port] {
        try ports(vendor: vendorID, product: productID)
    }

    private static func ports(vendor: Int, product: Int) throws -> [Port] {
        let serial = try services(kIOSerialBSDServiceValue)
        defer { IOObjectRelease(serial) }
        var matches: [Port] = []
        while case let service = IOIteratorNext(serial), service != 0 {
            defer { IOObjectRelease(service) }
            if let match = matchingUSBAncestor(of: service, vendor: vendor, product: product),
               let path = property(kIOCalloutDeviceKey, on: service) as? String,
               path.hasPrefix("/dev/cu.") {
                var entryID: UInt64 = 0
                let status = IORegistryEntryGetRegistryEntryID(service, &entryID)
                guard status == KERN_SUCCESS else { throw RegistryFailure(status: status) }
                matches.append(Port(
                    path: path, location: match.location, entryID: entryID, serialNumber: match.serialNumber
                ))
            }
        }
        return matches
    }

    private static func services(_ className: String) throws -> io_iterator_t {
        var iterator: io_iterator_t = 0
        let status = IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(className), &iterator)
        guard status == KERN_SUCCESS else { throw RegistryFailure(status: status) }
        return iterator
    }

    private static func property(_ key: String, on entry: io_registry_entry_t) -> CFTypeRef? {
        IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }

    private static func isGGKit(_ entry: io_registry_entry_t) -> Bool {
        (property("idVendor", on: entry) as? NSNumber)?.intValue == vendorID &&
        (property("idProduct", on: entry) as? NSNumber)?.intValue == productID
    }

    private struct USBMatch {
        let location: UInt32?
        let serialNumber: String?
    }

    private static func matchingUSBAncestor(
        of entry: io_registry_entry_t, vendor: Int, product: Int
    ) -> USBMatch? {
        IOObjectRetain(entry)
        var current = entry
        var match: USBMatch?
        while current != 0 {
            let candidate = current
            defer { IOObjectRelease(candidate) }
            if (property("idVendor", on: candidate) as? NSNumber)?.intValue == vendor,
               (property("idProduct", on: candidate) as? NSNumber)?.intValue == product {
                let location = (property("locationID", on: candidate) as? NSNumber)?.uint32Value
                let serialNumber = property("USB Serial Number", on: candidate) as? String
                if match == nil || location != nil {
                    match = USBMatch(location: location, serialNumber: serialNumber)
                }
                if location != nil && (serialNumber != nil || vendor == vendorID) { return match }
            }
            var parent: io_registry_entry_t = 0
            guard IORegistryEntryGetParentEntry(candidate, kIOServicePlane, &parent) == KERN_SUCCESS else {
                return match
            }
            current = parent
        }
        return match
    }
}

private struct RegistryFailure: LocalizedError {
    let status: kern_return_t
    var errorDescription: String? { "macOS could not enumerate USB serial devices (IOKit \(status))." }
}

actor GGKitConnection {
    private var link: GGKitSerialLink?

    func open(path: String) throws {
        guard try GGKitDiscovery.scan().paths.contains(path) else { throw GGKitError.portUnavailable }
        link = try GGKitSerialLink(path: path)
    }

    func readPositions() throws -> PedalPositions {
        guard let link else { throw GGKitError.disconnected }
        return try link.readPositions()
    }

    func apply(_ profile: PedalProfile) throws -> SettingsReply {
        guard let link else { throw GGKitError.disconnected }
        return try link.apply(profile)
    }

    func close() {
        link = nil
    }
}

// The owner serializes requests so an acknowledgement cannot be confused with a live poll.
final class GGKitSerialLink {
    enum Mode {
        case pedals
        case startup
    }

    private let descriptor: Int32
    private var incoming: [UInt8] = []
    private static let maxLineLength = 256

    init(path: String, mode: Mode = .pedals) throws {
        let fd = Darwin.open(path, O_RDWR | O_NOCTTY | O_NONBLOCK)
        guard fd >= 0 else { throw SerialFailure("Open \(path)") }
        do {
            guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw SerialFailure("Lock \(path)") }
            try Self.configure(fd, mode: mode)
        } catch {
            Darwin.close(fd)
            throw error
        }
        descriptor = fd
    }

    deinit { Darwin.close(descriptor) }

    func readPositions(timeoutMilliseconds: UInt64 = 2_000) throws -> PedalPositions {
        let reply = try exchange(
            GGKitProtocol.valuesRequest,
            expected: "pedal values",
            timeoutMilliseconds: timeoutMilliseconds
        )
        return try GGKitProtocol.positions(from: reply)
    }

    func apply(_ profile: PedalProfile, timeoutMilliseconds: UInt64 = 2_000) throws -> SettingsReply {
        let reply = try exchange(
            GGKitProtocol.applyRequest(profile),
            expected: "a configuration acknowledgement",
            timeoutMilliseconds: timeoutMilliseconds
        )
        return try GGKitProtocol.settings(from: reply)
    }

    func writeBytes(_ bytes: [UInt8], timeoutMilliseconds: UInt64 = 2_500) throws {
        let deadline = DispatchTime.now().uptimeNanoseconds + timeoutMilliseconds * 1_000_000
        try send(bytes, deadline: deadline)
    }

    func readBytes(_ count: Int, expected: String, timeoutMilliseconds: UInt64 = 2_500) throws -> [UInt8] {
        let deadline = DispatchTime.now().uptimeNanoseconds + timeoutMilliseconds * 1_000_000
        var chunk = [UInt8](repeating: 0, count: 256)
        while incoming.count < count {
            try receive(into: &chunk, deadline: deadline, expected: expected)
        }
        let result = Array(incoming.prefix(count))
        incoming.removeFirst(count)
        return result
    }

    private static func configure(_ fd: Int32, mode: Mode) throws {
        var settings = termios()
        guard tcgetattr(fd, &settings) == 0 else { throw SerialFailure("Read serial settings") }
        cfmakeraw(&settings)
        settings.c_iflag &= ~tcflag_t(IXON | IXOFF | IXANY)
        settings.c_cflag &= ~tcflag_t(CSIZE | PARENB | PARODD | CSTOPB | CRTSCTS)
        settings.c_cflag |= tcflag_t(CREAD | CLOCAL | CS8)
        let speed: speed_t
        let description: String
        switch mode {
        case .pedals:
            speed = speed_t(B9600)
            description = "9600 baud, 8N1"
        case .startup:
            settings.c_cflag |= tcflag_t(PARENB)
            speed = speed_t(B115200)
            description = "115200 baud, 8E1"
        }
        guard cfsetspeed(&settings, speed) == 0, tcsetattr(fd, TCSANOW, &settings) == 0 else {
            throw SerialFailure("Set serial port to \(description)")
        }
        guard tcflush(fd, TCIFLUSH) == 0 else { throw SerialFailure("Clear serial input buffer") }
    }

    private func exchange(_ request: String, expected: String, timeoutMilliseconds: UInt64) throws -> String {
        let deadline = DispatchTime.now().uptimeNanoseconds + timeoutMilliseconds * 1_000_000
        try send(Array(request.utf8), deadline: deadline)
        return try nextLine(deadline: deadline, expected: expected)
    }

    private func send(_ bytes: [UInt8], deadline: UInt64) throws {
        var sent = 0
        while sent < bytes.count {
            try wait(for: Int16(POLLOUT), deadline: deadline, timeout: .writeTimedOut)
            let count = bytes.withUnsafeBytes { buffer in
                Darwin.write(descriptor, buffer.baseAddress?.advanced(by: sent), buffer.count - sent)
            }
            if count > 0 {
                sent += count
            } else if count == 0 {
                throw GGKitError.disconnected
            } else if errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR {
                throw SerialFailure("Write to GGKit")
            }
        }
    }

    private func nextLine(deadline: UInt64, expected: String) throws -> String {
        var chunk = [UInt8](repeating: 0, count: 256)
        while true {
            if let newline = incoming.firstIndex(of: 10) {
                guard newline <= Self.maxLineLength else { throw GGKitError.replyTooLong }
                let line = String(decoding: incoming[..<newline], as: UTF8.self)
                incoming.removeFirst(newline + 1)
                let content = line.hasSuffix("\r") ? String(line.dropLast()) : line
                if !content.isEmpty { return content }
                continue
            }
            guard incoming.count <= Self.maxLineLength else { throw GGKitError.replyTooLong }
            try receive(into: &chunk, deadline: deadline, expected: expected)
        }
    }

    private func receive(into chunk: inout [UInt8], deadline: UInt64, expected: String) throws {
        try wait(for: Int16(POLLIN), deadline: deadline, timeout: .timedOut(expected))
        let count = chunk.withUnsafeMutableBytes {
            Darwin.read(descriptor, $0.baseAddress, $0.count)
        }
        if count > 0 {
            incoming.append(contentsOf: chunk.prefix(count))
        } else if count == 0 {
            throw GGKitError.disconnected
        } else if errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR {
            throw SerialFailure("Read from GGKit")
        }
    }

    private func wait(for events: Int16, deadline: UInt64, timeout: GGKitError) throws {
        while true {
            let now = DispatchTime.now().uptimeNanoseconds
            guard now < deadline else { throw timeout }
            let milliseconds = Int32(clamping: (deadline - now + 999_999) / 1_000_000)
            var file = pollfd(fd: descriptor, events: events, revents: 0)
            let ready = poll(&file, 1, milliseconds)
            if ready == 0 { throw timeout }
            if ready < 0 {
                if errno == EINTR { continue }
                throw SerialFailure("Wait for GGKit serial port")
            }
            if file.revents & events != 0 { return }
            if file.revents & Int16(POLLHUP | POLLERR | POLLNVAL) != 0 { throw GGKitError.disconnected }
        }
    }
}

private struct SerialFailure: LocalizedError {
    let operation: String
    let code: Int32

    init(_ operation: String) {
        self.operation = operation
        self.code = errno
    }

    var errorDescription: String? {
        "\(operation) failed (\(code)): \(String(cString: strerror(code)))."
    }
}
