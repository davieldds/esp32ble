import Foundation

enum Value: Codable, Hashable {
    case text(String), integer(Int64), decimal(Double), toggle(Bool), null

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let v = try? c.decode(Bool.self) { self = .toggle(v) }
        else if let v = try? c.decode(Int64.self) { self = .integer(v) }
        else if let v = try? c.decode(Double.self) { self = .decimal(v) }
        else { self = .text(try c.decode(String.self)) }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .text(let v): try c.encode(v)
        case .integer(let v): try c.encode(v)
        case .decimal(let v): try c.encode(v)
        case .toggle(let v): try c.encode(v)
        case .null: try c.encodeNil()
        }
    }

    var label: String {
        switch self {
        case .text(let v): v
        case .integer(let v): v.formatted()
        case .decimal(let v): v.formatted()
        case .toggle(let v): v ? "Yes" : "No"
        case .null: "Unavailable"
        }
    }

    var number: Double? {
        switch self {
        case .integer(let v): Double(v)
        case .decimal(let v): v
        default: nil
        }
    }
}

struct Item: Decodable, Identifiable {
    let id: String
    let label: String
    let kind: String
    let type: String?
    let unit: String?
    let help: String?
    let min: Double?
    let max: Double?
    let maxLength: Int?
    let choices: [Value]?
    let refreshIntervalMs: Int?

    var isSupported: Bool {
        if kind == "action" { return true }
        return (kind == "status" || kind == "setting") &&
            ["text", "integer", "decimal", "toggle", "choice"].contains(type ?? "")
    }

    func validationError(_ value: Value) -> String? {
        if let number = value.number {
            if let min, number < min { return "Minimum: \(min.formatted())" }
            if let max, number > max { return "Maximum: \(max.formatted())" }
        }
        if case .text(let text) = value, let maxLength, text.count > maxLength {
            return "Use up to \(maxLength) characters."
        }
        return nil
    }
}

struct Group: Decodable, Identifiable {
    let id: String
    let label: String
    let items: [Item]
}

struct Descriptor: Decodable {
    let protocolMajor: Int
    let protocolMinor: Int
    let schemaMajor: Int
    let schemaMinor: Int
    let deviceType: String
    let name: String
    let groups: [Group]

    var isSupported: Bool { protocolMajor == 1 && schemaMajor == 1 && schemaMinor == 1 }
    var items: [Item] { groups.flatMap(\.items).filter(\.isSupported) }
}

struct Snapshot: Decodable { let values: [String: Value] }
struct Configuration: Decodable {
    let revision: String
    let values: [String: Value]
}

struct DeviceFailure: Decodable, LocalizedError {
    let code: String
    let message: String
    let fields: [String: String]?
    var errorDescription: String? { message }
}

enum LinkError: LocalizedError {
    case unavailable, malformed, timeout, requestIDsExhausted
    case incompatible(Int, Int, Int, Int)

    var errorDescription: String? {
        switch self {
        case .unavailable: "The device connection was lost."
        case .malformed: "The device sent an invalid BLE response."
        case .timeout: "The device did not finish responding."
        case .requestIDsExhausted: "The app has exhausted the device protocol’s request IDs."
        case let .incompatible(protocolMajor, protocolMinor, schemaMajor, schemaMinor):
            "Device reports BLE API \(protocolMajor).\(protocolMinor) and UI schema \(schemaMajor).\(schemaMinor). ESP32BLE supports BLE API 1 and UI schema 1.1."
        }
    }
}

struct Request<Parameters: Encodable>: Encodable {
    let v = 1
    let id: UInt32
    let method: String
    let params: Parameters?
}

struct Empty: Codable {}
struct ActionParameters: Encodable { let action: String }
struct SaveParameters: Encodable {
    let revision: String
    let values: [String: Value]
}
struct Response<Result: Decodable>: Decodable {
    let v: Int
    let id: UInt32?
    let result: Result?
    let error: DeviceFailure?
}

struct Frame {
    static let maximum = 4096
    private var bytes = Data()

    static func encode(_ body: Data) throws -> Data {
        guard (1...maximum).contains(body.count) else { throw LinkError.malformed }
        let size = UInt32(body.count).littleEndian
        return withUnsafeBytes(of: size) { Data($0) } + body
    }

    mutating func append(_ fragment: Data) throws -> Data? {
        guard fragment.count <= Self.maximum + 4 - bytes.count else { throw LinkError.malformed }
        bytes.append(fragment)
        guard bytes.count >= 4 else { return nil }
        let size = Int(bytes.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }.littleEndian)
        guard (1...Self.maximum).contains(size), bytes.count <= size + 4 else { throw LinkError.malformed }
        return bytes.count == size + 4 ? Data(bytes.dropFirst(4)) : nil
    }
}

// An iOS system profile can keep the physical BLE link open after the app's
// local connection closes. Reserve IDs across reconnects and app restarts so
// the device never mistakes a new request for one it already answered.
struct RequestIDs {
    private static let storageKey = "reservedBLERequestID"
    private let defaults: UserDefaults
    private var last: UInt32
    private var reservedThrough: UInt32

    init(defaults: UserDefaults = .standard, now: Date = Date()) {
        self.defaults = defaults
        let stored = UInt32(clamping: defaults.integer(forKey: Self.storageKey))
        // Start above IDs generated by earlier builds, which began at one.
        let initial = UInt32(clamping: Int64(now.timeIntervalSince1970))
        last = max(stored, initial)
        reservedThrough = last
    }

    mutating func next() throws -> UInt32 {
        guard last < UInt32.max else { throw LinkError.requestIDsExhausted }
        if last == reservedThrough {
            reservedThrough += min(256, UInt32.max - reservedThrough)
            defaults.set(Int(reservedThrough), forKey: Self.storageKey)
        }
        last += 1
        return last
    }
}
