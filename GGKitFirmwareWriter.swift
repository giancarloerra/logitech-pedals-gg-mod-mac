import CryptoKit
import Foundation

enum GGKitFirmwareProgress: Equatable, Sendable {
    case waitingForUSB
    case waitingForStartup
    case missedStartup
    case readingFlash
    case erasing
    case writing(current: Int, total: Int)
    case verifying

    var canCancel: Bool {
        switch self {
        case .waitingForUSB, .waitingForStartup, .missedStartup, .readingFlash: true
        case .erasing, .writing, .verifying: false
        }
    }
}

// The Rev C loader advertises "604" on USB. Only its chip ID identifies an individual board.
struct GGKitStartupWatch {
    let location: UInt32
    private var existing: Set<UInt64>
    private(set) var state = GGKitFirmwareProgress.waitingForUSB

    init(location: UInt32, connected: [GGKitDiscovery.Port]) {
        self.location = location
        existing = Set(connected.map(\.entryID))
    }

    mutating func candidate(
        in ports: [GGKitDiscovery.Port], pedalsConnected: Bool
    ) throws -> GGKitDiscovery.Port? {
        if pedalsConnected {
            existing.formUnion(ports.map(\.entryID))
            if state == .waitingForStartup { state = .missedStartup }
            return nil
        }
        state = .waitingForStartup
        let matches = ports.filter { port in
            !existing.contains(port.entryID) && port.location != nil &&
                (port.location == location || port.serialNumber == "604")
        }
        guard matches.count <= 1 else { throw StartupWriteError.multipleStartupPorts }
        return matches.first
    }
}

actor GGKitFirmwareWriter {
    private struct InterruptedWrite {
        let chipID: [UInt8]
        let original: Data
        let image: Data
    }

    private var interrupted: InterruptedWrite?

    /// Remember the current update port so the UI can distinguish it from a fresh restart.
    func write(
        _ image: Data,
        at location: UInt32,
        backupFolder: URL,
        progress: @MainActor @Sendable (GGKitFirmwareProgress) -> Void
    ) async throws -> (written: Bool, startupID: UInt64) {
        let port = try await waitForBootloader(at: location, progress: progress)
        let written = try await program(
            image, using: port.path, moved: port.location != location,
            backupFolder: backupFolder, progress: progress
        )
        return (written, port.entryID)
    }

    func program(
        _ image: Data,
        using path: String,
        moved: Bool = false,
        backupFolder: URL,
        progress: @MainActor @Sendable (GGKitFirmwareProgress) -> Void
    ) async throws -> Bool {
        try Task.checkCancellation()
        let bootloader = GGKitRevCBootloader(link: try GGKitSerialLink(path: path, mode: .startup))
        try bootloader.synchronize()
        await progress(.readingFlash)
        let chipID = try bootloader.verifyChip()
        if moved && interrupted == nil {
            try verifyPairedBoard(chipID, in: backupFolder)
        }
        let current = try bootloader.readFlash()
        try bootloader.verifyLoader(in: current)
        try Task.checkCancellation()

        let original: Data
        if let interrupted {
            guard interrupted.chipID == chipID, interrupted.image == image else {
                throw StartupWriteError.differentRecoveryTarget
            }
            original = interrupted.original
        } else {
            let installed = current.dropFirst(GGKitRevCBootloader.loaderLength)
            guard GGKitRevCFirmware.isSameApplication(Data(installed), as: image) else {
                throw StartupWriteError.unexpectedApplication
            }
            original = current
        }

        var desired = original
        let start = GGKitRevCBootloader.loaderLength
        desired.replaceSubrange(start..<start + image.count, with: image)
        if current == desired {
            interrupted = nil
            return false
        }

        try saveBackup(original, in: backupFolder)
        await progress(.erasing)
        try Task.checkCancellation()
        interrupted = InterruptedWrite(chipID: chipID, original: original, image: image)
        try bootloader.eraseApplication()

        let application = Data(desired.dropFirst(start))
        for offset in stride(from: 0, to: application.count, by: GGKitRevCBootloader.blockSize) {
            let end = min(offset + GGKitRevCBootloader.blockSize, application.count)
            let bytes = application[offset..<end]
            if bytes.contains(where: { $0 != 0xff }) {
                try bootloader.write(Array(bytes), offset: offset)
            }
            await progress(.writing(current: end, total: application.count))
        }

        await progress(.verifying)
        let verified = try bootloader.readFlash()
        guard verified == desired else { throw StartupWriteError.verificationMismatch }
        interrupted = nil
        return true
    }

    private func waitForBootloader(
        at location: UInt32,
        progress: @MainActor @Sendable (GGKitFirmwareProgress) -> Void
    ) async throws -> GGKitDiscovery.Port {
        var watch = GGKitStartupWatch(location: location, connected: try GGKitDiscovery.startupPorts())
        let otherPedals = Set(try GGKitDiscovery.pedalPorts().filter { $0.location != location }.map(\.entryID))
        let deadline = ContinuousClock.now + .seconds(300)
        await progress(watch.state)
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            let connected = try GGKitDiscovery.pedalPorts().contains { !otherPedals.contains($0.entryID) }
            let ports = try GGKitDiscovery.startupPorts()
            let previous = watch.state
            if let port = try watch.candidate(in: ports, pedalsConnected: connected) { return port }
            if watch.state != previous { await progress(watch.state) }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw GGKitError.timedOut("the Rev C startup port after five minutes")
    }

    private func verifyPairedBoard(_ chipID: [UInt8], in folder: URL) throws {
        let file = folder.appendingPathComponent("GGKit Rev C controller.sha256")
        let expected = try String(contentsOf: file, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let actual = SHA256.hash(data: Data(chipID)).map { String(format: "%02x", $0) }.joined()
        guard actual == expected else { throw StartupWriteError.differentBoard }
    }

    private func saveBackup(_ flash: Data, in folder: URL) throws {
        let hash = SHA256.hash(data: flash).prefix(8).map { String(format: "%02x", $0) }.joined()
        let file = folder.appendingPathComponent("GGKit Rev C before \(hash).bin")
        if !FileManager.default.fileExists(atPath: file.path) {
            try flash.write(to: file, options: .withoutOverwriting)
        }
        guard try Data(contentsOf: file) == flash else { throw StartupWriteError.backupMismatch }
    }
}

enum StartupWriteError: LocalizedError {
    case multipleStartupPorts
    case differentBoard
    case unexpectedChip
    case unexpectedLoader
    case unexpectedApplication
    case differentRecoveryTarget
    case backupMismatch
    case verificationMismatch

    var errorDescription: String? {
        switch self {
        case .multipleStartupPorts:
            return "More than one startup device appeared. Connect only the intended GGKit and retry."
        case .differentBoard:
            return "The controller on the new socket does not match the paired GGKit. Reconnect the original board."
        case .unexpectedChip:
            return "The startup port did not report the verified Rev C controller and 64 KiB flash."
        case .unexpectedLoader:
            return "The installed bootloader differs from the verified Rev C loader."
        case .unexpectedApplication:
            return "The installed application differs from the verified Rev C 1.0.4 firmware outside the startup settings."
        case .differentRecoveryTarget:
            return "Retry requires the original controller and the profile from the interrupted write."
        case .backupMismatch:
            return "The saved flash backup does not match the controller."
        case .verificationMismatch:
            return "The controller’s flash readback differs from the intended firmware."
        }
    }
}

struct GGKitRevCBootloader {
    static let blockSize = 128
    static let loaderLength = 0x5000
    static let flashLength = 0x10000
    private static let ack: UInt8 = 0x79
    private static let memoryOrigin: UInt32 = 0x08000000
    private static let loaderHash = "ae5b783a05deb2a43f12b3dd4e25c9be74019cf2c451702f333ffef3b6d40d16"

    let link: GGKitSerialLink

    func synchronize() throws {
        try link.writeBytes([0x7f])
        var response = try nextByte("the startup handshake")
        if response == 0 { response = try nextByte("the startup handshake") }
        try requireAck(response, for: "Startup handshake")
    }

    func verifyChip() throws -> [UInt8] {
        let capabilities = try query([0x00, 0xff], step: "Bootloader commands")
        let identity = try query([0x02, 0xfd], step: "Controller type")
        guard capabilities.first == 0x22,
              Set([UInt8(0x02), 0x11, 0x31, 0x43]).isSubset(of: capabilities.dropFirst()),
              identity == [0x04, 0x10],
              try readMemory(address: 0x1ffff7e0, count: 2) == [64, 0] else {
            throw StartupWriteError.unexpectedChip
        }
        return try readMemory(address: 0x1ffff7e8, count: 12)
    }

    func readFlash() throws -> Data {
        var flash = Data()
        flash.reserveCapacity(Self.flashLength)
        for offset in stride(from: 0, to: Self.flashLength, by: 256) {
            let address = Self.memoryOrigin + UInt32(offset)
            flash.append(contentsOf: try readMemory(address: address, count: 256))
        }
        return flash
    }

    func verifyLoader(in flash: Data) throws {
        let digest = SHA256.hash(data: flash.prefix(Self.loaderLength))
            .map { String(format: "%02x", $0) }.joined()
        guard digest == Self.loaderHash else { throw StartupWriteError.unexpectedLoader }
    }

    func eraseApplication() throws {
        // The verified loader erases physical pages 20 through the end of flash.
        try acknowledged([0x43, 0xbc], for: "Erase command")
        try acknowledged([0xff, 0x00], for: "Application erase", timeoutMilliseconds: 15_000)
    }

    func write(_ bytes: [UInt8], offset: Int) throws {
        // The verified loader adds 0x5000 to write addresses. Reads use physical addresses.
        let wireAddress = Self.memoryOrigin + UInt32(offset)
        try acknowledged([0x31, 0xce], for: "Write command at offset \(offset)")
        try acknowledged(addressPacket(wireAddress), for: "Address at offset \(offset)")

        let count = UInt8(bytes.count - 1)
        try link.writeBytes([count])
        try link.writeBytes(bytes)
        try link.writeBytes([bytes.reduce(count, ^)])
        let response = try nextByte("programmed block at offset \(offset)")
        try requireAck(response, for: "Programmed block at offset \(offset)")
    }

    private func readMemory(address: UInt32, count: Int) throws -> [UInt8] {
        try acknowledged([0x11, 0xee], for: "Read Memory command")
        try acknowledged(addressPacket(address), for: "Read Memory address")
        let length = UInt8(count - 1)
        try acknowledged([length, length ^ 0xff], for: "Read Memory length")
        return try link.readBytes(count, expected: "flash readback")
    }

    private func query(_ bytes: [UInt8], step: String) throws -> [UInt8] {
        try acknowledged(bytes, for: step)
        let length = Int(try nextByte(step)) + 1
        let result = try link.readBytes(length, expected: step)
        try requireAck(try nextByte(step), for: step)
        return result
    }

    private func addressPacket(_ address: UInt32) -> [UInt8] {
        let addressBytes = withUnsafeBytes(of: address.bigEndian, Array.init)
        return addressBytes + [addressBytes.reduce(0, ^)]
    }

    private func acknowledged(
        _ bytes: [UInt8], for step: String, timeoutMilliseconds: UInt64 = 2_500
    ) throws {
        try link.writeBytes(bytes)
        let response = try link.readBytes(1, expected: step, timeoutMilliseconds: timeoutMilliseconds)[0]
        try requireAck(response, for: step)
    }

    private func nextByte(_ step: String) throws -> UInt8 {
        try link.readBytes(1, expected: step)[0]
    }

    private func requireAck(_ response: UInt8, for step: String) throws {
        guard response == Self.ack else {
            throw GGKitError.unexpectedReply(
                expected: "\(step) acknowledgement", actual: String(format: "0x%02X", response)
            )
        }
    }
}
