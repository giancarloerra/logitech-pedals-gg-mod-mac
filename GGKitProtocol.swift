import Foundation

enum Pedal: String, CaseIterable, Sendable {
    case clutch = "Clutch"
    case brake = "Brake"
    case throttle = "Throttle"
}

struct PedalSetting: Identifiable, Sendable {
    let code: String
    let pedal: Pedal
    let name: String
    let range: ClosedRange<Int>
    let wireOffset: Int
    let defaultValue: Int

    var id: String { code }

    init(
        _ code: String,
        _ pedal: Pedal,
        _ name: String,
        _ range: ClosedRange<Int>,
        _ defaultValue: Int,
        wireOffset: Int = 0
    ) {
        self.code = code
        self.pedal = pedal
        self.name = name
        self.range = range
        self.defaultValue = defaultValue
        self.wireOffset = wireOffset
    }
}

struct PedalProfile: Equatable, Sendable {
    // The wire order is fixed. Gamma is displayed as -100…100 and sent as 000…200.
    static let settings: [PedalSetting] = [
        .init("CN", .clutch, "Min", 0...100, 5),
        .init("CX", .clutch, "Max", 0...100, 95),
        .init("CG", .clutch, "Gamma", -100...100, 0, wireOffset: 100),
        .init("CF", .clutch, "Filter", 0...100, 50),
        .init("BN", .brake, "Min", 0...100, 5),
        .init("BX", .brake, "Max", 0...100, 95),
        .init("BG", .brake, "Gamma", -100...100, 0, wireOffset: 100),
        .init("BF", .brake, "Filter", 0...100, 50),
        .init("BD", .brake, "Dynamics", 0...100, 0),
        .init("BL", .brake, "Limiter", 50...100, 100),
        .init("TN", .throttle, "Min", 0...100, 5),
        .init("TX", .throttle, "Max", 0...100, 95),
        .init("TG", .throttle, "Gamma", -100...100, 0, wireOffset: 100),
        .init("TF", .throttle, "Filter", 0...100, 50),
    ]

    let values: [Int]

    static var defaults: Self { Self(values: settings.map(\.defaultValue)) }
    static var wireLength: Int { settings.count * 5 }

    private init(values: [Int]) { self.values = values }

    init(inputs: [String]) throws {
        guard inputs.count == Self.settings.count else { throw GGKitError.invalidProfile }
        values = try zip(Self.settings, inputs).map { setting, input in
            guard let value = Int(input.trimmingCharacters(in: .whitespaces)),
                  setting.range.contains(value) else {
                throw GGKitError.invalidSetting(setting)
            }
            return value
        }
    }

    init(wireSettings: String) throws {
        let bytes = Array(wireSettings.utf8)
        guard bytes.count == Self.wireLength else { throw GGKitError.invalidProfile }
        let inputs = try Self.settings.enumerated().map { index, setting in
            let start = index * 5
            guard bytes[start..<start + 2].elementsEqual(setting.code.utf8),
                  let rawValue = GGKitProtocol.number(bytes[(start + 2)..<(start + 5)]) else {
                throw GGKitError.invalidProfile
            }
            return String(rawValue - setting.wireOffset)
        }
        try self.init(inputs: inputs)
    }

    var wireSettings: String {
        zip(Self.settings, values).map { setting, value in
            setting.code + String(format: "%03d", value + setting.wireOffset)
        }.joined()
    }

    init(profileData: Data) throws {
        let file = try JSONDecoder().decode(ProfileFile.self, from: profileData)
        try self.init(wireSettings: file.pedalsConfig)
    }

    func profileData() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(ProfileFile(pedalsConfig: wireSettings))
    }
}

private struct ProfileFile: Codable {
    let pedalsConfig: String
}

struct PedalPositions: Equatable, Sendable {
    let clutch: Int
    let brake: Int
    let throttle: Int

    func value(for pedal: Pedal) -> Int {
        switch pedal {
        case .clutch: return clutch
        case .brake: return brake
        case .throttle: return throttle
        }
    }
}

struct SettingsReply: Sendable {
    let profile: PedalProfile
    let recalibrated: Bool
    let firmwareVersion: String?
}

enum GGKitProtocol {
    static let valuesRequest = "VALUES\n"

    static func applyRequest(_ profile: PedalProfile) -> String {
        profile.wireSettings + "RA0\n"
    }

    static func positions(from line: String) throws -> PedalPositions {
        let bytes = Array(line.utf8)
        guard bytes.count == 13, bytes[0] == 67, bytes[4] == 66, bytes[8] == 84, bytes[12] == 86,
              let clutch = number(bytes[1..<4]), clutch <= 100,
              let brake = number(bytes[5..<8]), brake <= 100,
              let throttle = number(bytes[9..<12]), throttle <= 100 else {
            throw GGKitError.unexpectedReply(expected: "pedal values", actual: line)
        }
        return PedalPositions(clutch: clutch, brake: brake, throttle: throttle)
    }

    static func settings(from line: String) throws -> SettingsReply {
        let bytes = Array(line.utf8)
        let end = PedalProfile.wireLength
        guard (bytes.count == end + 4 || bytes.count == end + 10),
              bytes[end..<(end + 2)].elementsEqual("RA".utf8),
              bytes[end + 2] == 48 || bytes[end + 2] == 49, bytes.last == 82 else {
            throw GGKitError.unexpectedReply(expected: "configuration acknowledgement", actual: line)
        }
        var firmwareVersion: String?
        if bytes.count == end + 10 {
            let release = bytes[(end + 3)..<(end + 9)]
            guard let major = number(release.prefix(2)),
                  let minor = number(release.dropFirst(2).prefix(2)),
                  let patch = number(release.suffix(2)) else {
                throw GGKitError.unexpectedReply(expected: "firmware version", actual: line)
            }
            firmwareVersion = "\(major).\(minor).\(patch)"
        }
        let payload = String(decoding: bytes.prefix(end), as: UTF8.self)
        return try SettingsReply(
            profile: PedalProfile(wireSettings: payload),
            recalibrated: bytes[end + 2] == 49,
            firmwareVersion: firmwareVersion
        )
    }

    static func number(_ digits: ArraySlice<UInt8>) -> Int? {
        guard !digits.isEmpty, digits.allSatisfy({ (48...57).contains($0) }) else { return nil }
        return digits.reduce(0) { $0 * 10 + Int($1 - 48) }
    }
}

enum GGKitError: LocalizedError {
    case invalidSetting(PedalSetting)
    case invalidProfile
    case portUnavailable
    case disconnected
    case writeTimedOut
    case timedOut(String)
    case unexpectedReply(expected: String, actual: String)
    case replyTooLong

    var errorDescription: String? {
        switch self {
        case .invalidSetting(let setting):
            return "\(setting.pedal.rawValue) \(setting.name) must be a whole number from \(setting.range.lowerBound) to \(setting.range.upperBound)."
        case .invalidProfile:
            return "Expected a GGKit profile with all 14 settings in the correct order."
        case .portUnavailable:
            return "The selected GGKit serial port is no longer available. Refresh and reconnect."
        case .disconnected:
            return "The GGKit serial connection closed."
        case .writeTimedOut:
            return "The GGKit serial port timed out while sending a command."
        case .timedOut(let expected):
            return "Timed out waiting for \(expected) from the GGKit."
        case .unexpectedReply(let expected, let actual):
            return "Expected \(expected). The GGKit replied with \(String(actual.prefix(100)).debugDescription)."
        case .replyTooLong:
            return "The GGKit returned a serial line longer than 256 bytes."
        }
    }
}
