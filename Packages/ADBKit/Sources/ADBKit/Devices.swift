import Foundation

public enum ADBError: Error, Equatable, LocalizedError {
    case executableNotFound
    case invalidInput(String)
    case commandFailed(status: Int32, message: String)
    case invalidTrackingData(String)
    case trackingEnded
    case timedOut

    public var errorDescription: String? {
        switch self {
        case .executableNotFound: return "ADB not found. Install Android platform-tools or select an executable."
        case .invalidInput(let message), .invalidTrackingData(let message): return message
        case .commandFailed(let status, let message): return "ADB failed (\(status)): \(message)"
        case .trackingEnded: return "ADB device tracking ended. Restart tracking to reconnect to the ADB server."
        case .timedOut: return "ADB command timed out."
        }
    }
}

public enum ADBTransport: String, Sendable {
    case usb, wifi, emulator
}

public struct ADBDevice: Equatable, Sendable {
    /// ADB transport selector, not necessarily the phone's hardware serial.
    public let serial: String
    public let state: String
    public let properties: [String: String]

    public var isReady: Bool { state == "device" }
    public var transport: ADBTransport {
        if serial.hasPrefix("emulator-") { return .emulator }
        if serial.contains("._adb-tls-connect._tcp") || serial.contains("._adb._tcp") || serial.contains(":") {
            return .wifi
        }
        return .usb
    }
}

/// Incrementally decodes the four ASCII-hex length bytes retained by `adb track-devices -l`.
public struct DeviceTrackParser {
    private var buffer = Data()
    public init() {}

    public mutating func append(_ data: Data) throws -> [[ADBDevice]] {
        buffer.append(data)
        var snapshots: [[ADBDevice]] = []
        while buffer.count >= 4 {
            guard let header = String(data: buffer.prefix(4), encoding: .ascii),
                  header.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }),
                  let count = Int(header, radix: 16) else {
                throw ADBError.invalidTrackingData("Invalid ADB tracking length prefix.")
            }
            guard buffer.count >= count + 4 else { break }
            let payload = buffer.dropFirst(4).prefix(count)
            guard let text = String(data: payload, encoding: .utf8) else {
                throw ADBError.invalidTrackingData("Invalid UTF-8 in ADB device snapshot.")
            }
            snapshots.append(try Self.parseSnapshot(text))
            buffer.removeFirst(count + 4)
        }
        return snapshots
    }

    public func finish() throws {
        guard buffer.isEmpty else { throw ADBError.invalidTrackingData("Truncated ADB device snapshot.") }
    }

    public static func parseSnapshot(_ text: String) throws -> [ADBDevice] {
        try text.split(separator: "\n").map { line in
            let fields = line.split(whereSeparator: \.isWhitespace).map(String.init)
            guard fields.count >= 2 else {
                throw ADBError.invalidTrackingData("Malformed ADB device row.")
            }
            // "no permissions" is an ADB state containing a space.
            let state = fields[1] == "no" && fields.dropFirst(2).first == "permissions"
                ? "no permissions" : fields[1]
            var properties: [String: String] = [:]
            for field in fields.dropFirst(2) {
                let pair = field.split(separator: ":", maxSplits: 1).map(String.init)
                if pair.count == 2 { properties[pair[0]] = pair[1] }
            }
            return ADBDevice(serial: fields[0], state: state, properties: properties)
        }
    }
}

public struct IdentifiedDevice: Equatable, Sendable {
    public let device: ADBDevice
    /// Obtain from `ADBClient.hardwareSerial(for:)`; never infer from Bonjour names/model.
    public let hardwareSerial: String

    public init(device: ADBDevice, hardwareSerial: String) {
        self.device = device
        self.hardwareSerial = hardwareSerial
    }
}

public enum TransportSelector {
    /// Leaves the Wi-Fi connection intact when selecting USB.
    public static func preferred(for hardwareSerial: String, in devices: [IdentifiedDevice]) -> ADBDevice? {
        guard !hardwareSerial.isEmpty else { return nil }
        return devices.filter { $0.hardwareSerial == hardwareSerial && $0.device.isReady }
            .map(\.device).sorted {
                let lhs = $0.transport == .usb ? 0 : 1
                let rhs = $1.transport == .usb ? 0 : 1
                return lhs == rhs ? $0.serial < $1.serial : lhs < rhs
            }.first
    }
}
