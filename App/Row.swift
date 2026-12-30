import HealthKit

/// A row of the `samples` table.
struct Row: Encodable {
    var uuid: String, start: String, end: String
    var value: Double?, unit: String?
    var source: String?, device: String?
    var details: [String: JSON] = [:]

    init(uuid: String, start: Date, end: Date) {
        self.uuid = uuid
        self.start = start.formatted(Row.time)
        self.end = end.formatted(Row.time)
    }

    /// What every sample has: dates, where it came from, and its metadata.
    init(_ s: HKSample) {
        self.init(uuid: s.uuid.uuidString, start: s.startDate, end: s.endDate)
        source = s.sourceRevision.source.name
        device = s.device?.model ?? s.sourceRevision.productType
        for (k, v) in s.metadata ?? [:] { details[k] = JSON(v) }
    }

    static let time = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
}

enum JSON: Encodable {
    case text(String), number(Double), flag(Bool), list([JSON]), object([String: JSON]), null

    /// A metadata value.
    init(_ v: Any) {
        switch v {
        case let d as Date: self = .date(d)
        case let s as String: self = .text(s)
        case let n as NSNumber: self = .number(n.doubleValue)
        default: self = .text("\(v)")
        }
    }
    /// Something read from JSON.
    init(parsed v: Any) {
        switch v {
        case let n as NSNumber: self = CFGetTypeID(n) == CFBooleanGetTypeID() ? .flag(n.boolValue) : .number(n.doubleValue)
        case let s as String: self = .text(s)
        case let l as [Any]: self = .list(l.map(JSON.init(parsed:)))
        case let o as [String: Any]: self = .object(o.mapValues(JSON.init(parsed:)))
        default: self = .null
        }
    }
    var isEmpty: Bool {
        switch self {
        case .null: true
        case .list(let l): l.allSatisfy(\.isEmpty)
        case .object(let o): o.values.allSatisfy(\.isEmpty)
        default: false
        }
    }
    static func date(_ d: Date) -> JSON { .text(d.formatted(Row.time)) }

    func encode(to e: Encoder) throws {
        var c = e.singleValueContainer()
        switch self {
        case .text(let v): try c.encode(v)
        case .number(let v): v.isFinite ? try c.encode(v) : try c.encodeNil()
        case .flag(let v): try c.encode(v)
        case .list(let v): try c.encode(v)
        case .object(let v): try c.encode(v)
        case .null: try c.encodeNil()
        }
    }
}

/// A unit, and how it's written in the database.
struct Unit {
    let name: String, unit: HKUnit
    init(_ name: String) { self.name = name; unit = HKUnit(from: name) }

    /// Apple counts percentages from 0 to 1. The database has 0 to 100, as the Health app shows them.
    func value(_ q: HKQuantity) -> Double { q.doubleValue(for: unit) * (name == "%" ? 100 : 1) }
    func json(_ q: HKQuantity?) -> JSON { q.map { .number(value($0)) } ?? .null }
}
