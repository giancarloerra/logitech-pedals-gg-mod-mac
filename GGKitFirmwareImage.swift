import CryptoKit
import Foundation

enum GGKitRevCFirmware {
    private static let stockHash = "7efa1b5b1b511e50dc35aba56a24d76810ad463e996c425215fb9e3d95a1b850"
    private static let fieldOffsets: [String: Int] = [
        "CN": 0x6164, "CX": 0x6160, "CG": 0x6150, "CF": 0x615c,
        "BN": 0x6140, "BX": 0x613c, "BG": 0x612c, "BF": 0x6134,
        "BD": 0x6138, "BL": 0x6130,
        "TN": 0x6188, "TX": 0x6184, "TG": 0x6174, "TF": 0x6180,
    ]

    static let imageLength = 26_100

    static func isSameApplication(_ installed: Data, as candidate: Data) -> Bool {
        guard installed.count >= imageLength, candidate.count == imageLength else { return false }
        var checked = Data(installed.prefix(imageLength))
        for offset in fieldOffsets.values {
            checked.replaceSubrange(offset..<offset + 4, with: candidate[offset..<offset + 4])
        }
        return checked == candidate
    }

    static func withStartupProfile(_ profile: PedalProfile, stock: Data) throws -> Data {
        let hash = SHA256.hash(data: stock).map { String(format: "%02x", $0) }.joined()
        guard stock.count == imageLength, hash == stockHash else {
            throw FirmwareImageError.unexpectedReference
        }

        var image = stock
        for (setting, enteredValue) in zip(PedalProfile.settings, profile.values) {
            guard let offset = fieldOffsets[setting.code] else {
                throw FirmwareImageError.unmappedField(setting.code)
            }

            let value = enteredValue + setting.wireOffset
            let number: Double
            switch setting.code {
            case "CX", "BX", "TX":
                number = Double(100 - value) / 100
            case "CF", "BF", "TF":
                let buckets = (500 - 4 * value) / 10
                number = Double(buckets) / 10_000
            case "BD":
                number = Double(500 - 4 * value)
            default:
                number = Double(value) / 100
            }

            // The Rev C startup routine copies the little-endian Float words into RAM.
            let word = Float(number).bitPattern.littleEndian
            withUnsafeBytes(of: word) { bytes in
                image.replaceSubrange(offset..<offset + 4, with: bytes)
            }
        }
        return image
    }
}

enum FirmwareImageError: LocalizedError {
    case unexpectedReference
    case unmappedField(String)

    var errorDescription: String? {
        switch self {
        case .unexpectedReference:
            return "The source image does not match 3DRap’s Rev C firmware 1.0.4."
        case .unmappedField(let code):
            return "There is no Rev C startup encoding for \(code)."
        }
    }
}
