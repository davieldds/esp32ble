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

struct Item: Codable, Identifiable {
    let id: String
    let label: String
    let kind: String
    let type: String?
    let unit: String?
    let help: String?
    let min: Double?
    let max: Double?
    let step: Double?
    let maxLength: Int?
    let choices: [Value]?
    let refreshIntervalMs: Int?
    let symbol: String?
    let emphasis: String?
    let optional: Bool?
    let mark: String?
    let inputs: [ActionInput]?

    var isSupported: Bool {
        switch kind {
        case "action": true
        case "status":
            ["text", "integer", "decimal", "toggle", "choice", "metric",
             "badge", "gauge", "progress"].contains(type ?? "")
        case "setting":
            ["text", "multiline", "integer", "decimal", "toggle", "choice",
             "slider", "stepper"].contains(type ?? "")
        case "live": ["slider", "toggle", "choice"].contains(type ?? "")
        case "chart": ["line", "area", "point", "bar"].contains(mark ?? "")
        default: false
        }
    }

    var maySkip: Bool { optional == true && (kind == "status" || kind == "chart" || kind == "display") }
    var range: ClosedRange<Double>? {
        guard let min, let max, min.isFinite, max.isFinite, min < max else { return nil }
        return min...max
    }

    var valid: Bool {
        guard !label.isEmpty, maxLength.map({ $0 >= 0 }) != false,
              refreshIntervalMs.map({ $0 > 0 && $0 <= Int(Int32.max) }) != false,
              min.map({ $0.isFinite }) != false, max.map({ $0.isFinite }) != false,
              min == nil || max == nil || min! <= max! else { return false }
        if let inputs {
            guard kind == "action", inputs.allSatisfy(\.valid),
                  Set(inputs.map(\.id)).count == inputs.count else { return false }
        }
        switch type {
        case "slider", "stepper":
            guard let range, (range.upperBound - range.lowerBound).isFinite else { return false }
            if let step, !step.isFinite || step <= 0 || step > range.upperBound - range.lowerBound { return false }
            return type != "stepper" || step != nil
        case "gauge", "progress":
            return range != nil
        case "choice" where kind == "setting" || kind == "live":
            guard let choices, !choices.isEmpty, Set(choices).count == choices.count else { return false }
            return choices.allSatisfy { switch $0 { case .text, .integer: true; default: false } }
        default: return true
        }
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

    func numericValue(_ number: Double) -> Value {
        if let integer = Int64(exactly: number) { return .integer(integer) }
        return .decimal(number)
    }
}

struct ActionInput: Codable, Identifiable {
    let id: String
    let label: String
    let type: String
    let maxLength: Int?
    let required: Bool?

    var valid: Bool {
        !id.isEmpty && id.utf8.count <= 96 && !label.isEmpty &&
            (type == "text" || type == "multiline") &&
            maxLength.map { $0 > 0 } != false
    }

    func validationError(for value: String) -> String? {
        if required == true, value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "Required."
        }
        if let maxLength, value.utf8.count > maxLength {
            return "Use at most \(maxLength) bytes."
        }
        return nil
    }
}

struct Subsection: Codable, Identifiable {
    let id: String
    let label: String
    let collapsible: Bool?
    let items: [Item]
}

struct DeviceGroup: Codable, Identifiable {
    let id: String
    let label: String
    let items: [Item]?
    let subsections: [Subsection]?

    var allItems: [Item] { (items ?? []) + (subsections ?? []).flatMap(\.items) }
}

struct DeviceTab: Codable, Identifiable {
    let id: String
    let label: String
    let symbol: String?
    let kind: String
    let groups: [DeviceGroup]?
    let map: MapDefinition?

    var items: [Item] { (groups ?? []).flatMap(\.allItems) }
}

struct DescriptorHeader: Codable {
    let protocolMajor: Int
    let protocolMinor: Int
    let schemaMajor: Int
    let schemaMinor: Int
    let deviceType: String
    let name: String
    let revision: String?
    let tabs: [DeviceTab]?
    let nextCursor: String?

    var isSupported: Bool { protocolMajor == 1 && schemaMajor == 1 && (2...4).contains(schemaMinor) }
}

struct DescribeParameters: Encodable {
    let ifRevision: String

    enum CodingKeys: String, CodingKey { case ifRevision = "if_revision" }
}

enum DescribeResult: Decodable {
    case full(DescriptorHeader)
    case unchanged(revision: String)

    private enum CodingKeys: String, CodingKey { case unchanged, revision }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        if try fields.decodeIfPresent(Bool.self, forKey: .unchanged) == true {
            self = .unchanged(revision: try fields.decode(String.self, forKey: .revision))
        } else {
            self = .full(try DescriptorHeader(from: decoder))
        }
    }

    func confirmedDescriptor(_ cache: DescriptorCache.Entry?) -> Descriptor? {
        guard case .unchanged(let revision) = self, let cache, revision == cache.revision else { return nil }
        return cache.descriptor
    }
}

struct DescriptorPage: Decodable {
    let revision: String
    let tabs: [DeviceTab]
    let nextCursor: String?
}

struct DescriptorPageParameters: Encodable {
    let revision: String
    let cursor: String
}

struct Descriptor {
    let name: String
    let schemaMinor: Int
    let tabs: [DeviceTab]
    let omissions: Int

    init(header: DescriptorHeader, fragments: [DeviceTab]) throws {
        guard header.isSupported else {
            throw LinkError.incompatible(header.protocolMajor, header.protocolMinor, header.schemaMajor, header.schemaMinor)
        }
        guard !header.name.isEmpty, !fragments.isEmpty else { throw LinkError.unsupportedContent("Missing required device tabs or name.") }
        schemaMinor = header.schemaMinor
        var tabs: [DeviceTab] = []
        for fragment in fragments {
            if let previous = tabs.last, previous.id == fragment.id {
                guard previous.kind == "content", fragment.kind == previous.kind,
                      previous.label == fragment.label, previous.symbol == fragment.symbol,
                      fragment.map == nil, let groups = fragment.groups, !groups.isEmpty else {
                    throw LinkError.unsupportedContent("A paged tab has inconsistent content.")
                }
                tabs[tabs.count - 1] = DeviceTab(id: previous.id, label: previous.label, symbol: previous.symbol,
                                                 kind: previous.kind, groups: (previous.groups ?? []) + groups, map: nil)
            } else {
                tabs.append(fragment)
            }
        }
        var ids = Set<String>()
        func register(_ id: String) throws {
            guard !id.isEmpty, id.utf8.count <= 96, ids.insert(id).inserted else {
                throw LinkError.unsupportedContent("A screen element has an invalid or duplicate ID.")
            }
        }
        var omissions = 0
        for tab in tabs {
            try register(tab.id)
            guard !tab.label.isEmpty else { throw LinkError.unsupportedContent("A tab is missing its label.") }
            switch tab.kind {
            case "map":
                guard tab.groups == nil, let map = tab.map, map.valid else {
                    throw LinkError.unsupportedContent("A map tab has invalid options.")
                }
            case "content":
                guard tab.map == nil, let groups = tab.groups else {
                    throw LinkError.unsupportedContent("A content tab is missing its sections.")
                }
                for group in groups {
                    try register(group.id)
                    guard !group.label.isEmpty else { throw LinkError.unsupportedContent("A section is missing its label.") }
                    for subsection in group.subsections ?? [] {
                        try register(subsection.id)
                        guard !subsection.label.isEmpty else { throw LinkError.unsupportedContent("A subsection is missing its label.") }
                    }
                    for item in group.allItems {
                        try register(item.id)
                        if item.kind == "live", header.schemaMinor < 4,
                           item.type == "toggle" || item.type == "choice" {
                            throw LinkError.unsupportedContent("Runtime toggles and choices require UI schema 1.4.")
                        }
                        if item.isSupported && item.valid { continue }
                        guard item.maySkip else {
                            throw LinkError.unsupportedContent("Unsupported or invalid control: \(item.label)")
                        }
                        omissions += 1
                    }
                }
            default:
                throw LinkError.unsupportedContent("Unsupported type of tab: \(tab.kind)")
            }
        }
        self.name = header.name
        self.tabs = tabs
        self.omissions = omissions
    }

    var items: [Item] { tabs.flatMap(\.items).filter { $0.isSupported && $0.valid } }

    func availability(of state: [String: ElementState]) -> Set<String> {
        var available = Set<String>()
        for tab in tabs {
            for group in tab.groups ?? [] where state[group.id]?.allowsUse != false {
                for item in group.items ?? [] where state[item.id]?.allowsUse != false {
                    available.insert(item.id)
                }
                for subsection in group.subsections ?? [] where state[subsection.id]?.allowsUse != false {
                    for item in subsection.items where state[item.id]?.allowsUse != false {
                        available.insert(item.id)
                    }
                }
            }
        }
        return available
    }
}

struct ElementState: Decodable, Equatable {
    let visible: Bool
    let enabled: Bool
    var allowsUse: Bool { visible && enabled }
}

struct UISnapshot: Decodable {
    let eventSequence: UInt32
    let states: [String: ElementState]
    let nextCursor: String?
}

struct UIStateParameters: Encodable {
    let eventSequence: UInt32
    let cursor: String

    enum CodingKeys: String, CodingKey {
        case eventSequence = "event_sequence"
        case cursor
    }
}

struct DeviceEvent: Decodable {
    let v: Int
    let sequence: UInt32
    let type: String
    let message: DeviceMessage?
    let states: [String: ElementState]?
    let url: String?

    var valid: Bool {
        guard v == 1, sequence > 0 else { return false }
        switch type {
        case "message": return message != nil
        case "ui_state": return states != nil
        case "agps_request": return url != nil
        case "agps_location_request": return true
        default: return false
        }
    }
}

struct AGPSChunk: Encodable {
    let sequence: UInt32
    let offset: Int
    let total: Int
    let data: Data
}

struct AGPSFailure: Encodable {
    let sequence: UInt32
    let code: String
}

struct AGPSLocation: Encodable {
    let sequence: UInt32
    let latitude: Double
    let longitude: Double
    let horizontalAccuracyM: Double
    let timestampMs: Int64

    enum CodingKeys: String, CodingKey {
        case sequence, latitude, longitude
        case horizontalAccuracyM = "horizontal_accuracy_m"
        case timestampMs = "timestamp_ms"
    }
}

struct DeviceMessage: Decodable {
    let text: String
    let severity: String?
    let dismiss: String?
}

struct OverlayMessage: Identifiable {
    enum Severity: String {
        case success, info, warning, error
    }

    let id = UUID()
    let text: String
    let severity: Severity
    let automatic: Bool
}

struct MapDefinition: Codable {
    let refreshIntervalMs: Int
    let followMarkerId: String?
    let center: Coordinate?
    let spanDegrees: Double?

    var valid: Bool {
        refreshIntervalMs > 0 && refreshIntervalMs <= Int(Int32.max) &&
            center.map(\.valid) != false &&
            spanDegrees.map { $0 > 0 && $0 <= 180 } != false
    }
}

struct Coordinate: Codable, Equatable {
    let latitude: Double
    let longitude: Double

    var valid: Bool { (-90...90).contains(latitude) && (-180...180).contains(longitude) }
}

struct MapObject: Decodable, Identifiable {
    let id: String
    let kind: String
    let label: String?
    let detail: String?
    let symbol: String?
    let emphasis: String?
    let coordinate: Coordinate?
    let coordinates: [Coordinate]?
    let radiusMeters: Double?
    let zIndex: Int?
    let geometryOffset: Int?
    let actions: [MapAction]?

    var valid: Bool {
        guard !id.isEmpty, id.utf8.count <= 96,
              (actions ?? []).allSatisfy({ !$0.id.isEmpty && !$0.label.isEmpty }),
              Set((actions ?? []).map(\.id)).count == (actions ?? []).count else { return false }
        switch kind {
        case "marker": return coordinate?.valid == true && label?.isEmpty == false
        case "trail", "polygon":
            guard let coordinates, coordinates.count >= (kind == "trail" ? 2 : 3),
                  coordinates.allSatisfy(\.valid) else { return false }
            return kind == "trail" || label?.isEmpty == false
        case "circle":
            return coordinate?.valid == true && radiusMeters.map({ $0.isFinite && $0 > 0 }) == true && label?.isEmpty == false
        default: return false
        }
    }
}

struct MapAction: Decodable, Identifiable {
    let id: String
    let label: String
}

struct MapParameters: Encodable {
    let tab: String
    let afterRevision: String?
    let cursor: String?
}

struct MapPage: Decodable {
    let revision: String
    let reset: Bool?
    let objects: [MapObject]
    let removed: [String]?
    let nextCursor: String?
}

struct HistoryParameters: Encodable {
    let chart: String
    let fromMs: Int64?
    let toMs: Int64?
    let revision: String?
    let cursor: String?
}

struct HistoryPage: Decodable {
    let revision: String
    let oldestMs: Int64
    let newestMs: Int64
    let fromMs: Int64
    let toMs: Int64
    let samples: [HistorySample]
    let nextCursor: String?
}

struct HistorySample: Decodable, Identifiable {
    let timeMs: Int64
    let value: Double
    var id: Int64 { timeMs }
    var date: Date { Date(timeIntervalSince1970: Double(timeMs) / 1000) }
}

struct LiveParameters: Encodable {
    let control: String
    let value: Value
}

struct Snapshot: Decodable {
    let values: [String: Value]
    let stale: [String]?
}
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
    case unavailable, malformed, timeout, setupDeadline, requestTimeout(String), requestIDsExhausted
    case incompatible(Int, Int, Int, Int)
    case unsupportedContent(String)

    var errorDescription: String? {
        switch self {
        case .unavailable: "The device connection was lost."
        case .malformed: "The device sent an invalid BLE response."
        case .timeout: "The device did not finish responding."
        case .setupDeadline: "Connection setup exceeded its overall time limit."
        case .requestTimeout(let method): "The device did not finish responding to \(method)."
        case .requestIDsExhausted: "The app has exhausted the device protocol’s request IDs."
        case .unsupportedContent(let message): message
        case let .incompatible(protocolMajor, protocolMinor, schemaMajor, schemaMinor):
            "Device reports BLE API \(protocolMajor).\(protocolMinor) and UI schema \(schemaMajor).\(schemaMinor). ESP32BLE supports BLE API 1 and UI schemas 1.2 through 1.4."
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
struct ActionParameters: Encodable {
    let action: String
    var tab: String? = nil
    var object: String? = nil
    var inputs: [String: String]? = nil
}

enum ActionOutcome {
    case completed
    case invalidInputs([String: String])
    case failed
}

struct SaveParameters: Encodable {
    let revision: String
    let values: [String: Value]
}
struct Response<Result: Decodable>: Decodable {
    let v: Int
    let id: UInt32?
    let result: Result?
    let error: DeviceFailure?
    let message: DeviceMessage?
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

struct RPCFailure: LocalizedError {
    let error: DeviceFailure
    let message: DeviceMessage?
    var errorDescription: String? { error.message }
}

struct LiveResult: Decodable { let value: Value }

struct PageCursor {
    var cursor: String?
    private var visited = Set<String>()

    init(_ cursor: String?) { self.cursor = cursor }

    mutating func next() throws -> String? {
        guard let cursor else { return nil }
        guard !cursor.isEmpty, cursor.utf8.count <= 256,
              visited.count < 128, visited.insert(cursor).inserted else { throw LinkError.malformed }
        return cursor
    }
}

struct MapData {
    var revision: String?
    private(set) var objects: [MapObject] = []

    mutating func apply(revision: String, objects upserts: [MapObject], removed: [String], reset: Bool) throws {
        guard !revision.isEmpty else { throw LinkError.malformed }
        struct Geometry {
            let base: MapObject
            var coordinates: [Coordinate]
        }
        var assembled: [String: Geometry] = [:]
        var order: [String] = []
        var pointCount = 0
        for object in upserts {
            pointCount += object.coordinates?.count ?? 0
            guard pointCount <= 30_000 else { throw LinkError.malformed }
            let offset = object.geometryOffset ?? 0
            if offset == 0 {
                guard assembled[object.id] == nil else { throw LinkError.malformed }
                order.append(object.id)
                assembled[object.id] = Geometry(base: object, coordinates: object.coordinates ?? [])
            } else {
                guard var existing = assembled.removeValue(forKey: object.id), offset == existing.coordinates.count,
                      (object.kind == "trail" || object.kind == "polygon"), object.kind == existing.base.kind,
                      let coordinates = object.coordinates, !coordinates.isEmpty else { throw LinkError.malformed }
                existing.coordinates.append(contentsOf: coordinates)
                assembled[object.id] = existing
            }
        }
        let removedIDs = Set(removed)
        guard removedIDs.isDisjoint(with: order) else { throw LinkError.malformed }
        var next = reset ? [] : objects.filter { !removedIDs.contains($0.id) }
        for id in order {
            guard let geometry = assembled[id] else { throw LinkError.malformed }
            let base = geometry.base
            let shape = MapObject(id: base.id, kind: base.kind, label: base.label, detail: base.detail,
                                  symbol: base.symbol, emphasis: base.emphasis, coordinate: base.coordinate,
                                  coordinates: geometry.coordinates.isEmpty ? nil : geometry.coordinates,
                                  radiusMeters: base.radiusMeters, zIndex: base.zIndex, geometryOffset: nil,
                                  actions: base.actions)
            guard shape.valid else { throw LinkError.malformed }
            if let index = next.firstIndex(where: { $0.id == id }) { next[index] = shape }
            else { next.append(shape) }
        }
        guard next.count <= 512, next.reduce(0, { $0 + ($1.coordinates?.count ?? 0) }) <= 30_000 else {
            throw LinkError.malformed
        }
        self.objects = next
        self.revision = revision
    }

    var drawingOrder: [MapObject] {
        objects.enumerated().sorted {
            let left = $0.element.zIndex ?? 0
            let right = $1.element.zIndex ?? 0
            return left == right ? $0.offset < $1.offset : left < right
        }.map(\.element)
    }
}
