import Foundation

/// Copies what Garmin Connect has. Each answer is stored as it comes, in `details`, without your name and ids.
@MainActor
struct GarminSync {
    /// Something Garmin gives for a range of days. {s} and {e} are the first and last day, {name} is your id at Garmin.
    struct Source {
        let id: String, path: String
        var value = "", unit = ""
        /// Can be there without a watch, such as weight.
        var always = false
    }

    private static let days = Source(id: "day", path: "/usersummary-service/v2/dailysummaries?startDate={s}&endDate={e}", value: "totalSteps", unit: "count")
    private static let ranges = [
        Source(id: "sleep", path: "/sleep-service/stats/sleep/daily/{s}/{e}"),
        Source(id: "hrv", path: "/hrv-service/hrv/daily/{s}/{e}", value: "lastNightAvg", unit: "ms"),
        Source(id: "training_readiness", path: "/metrics-service/metrics/trainingreadiness/{s}/{e}", value: "score"),
        Source(id: "body_battery", path: "/wellness-service/wellness/bodyBattery/reports/daily?startDate={s}&endDate={e}"),
        Source(id: "training_status", path: "/metrics-service/metrics/trainingstatus/weekly/{name}?fromCalendarDate={s}&toCalendarDate={e}"),
        Source(id: "vo2_max", path: "/metrics-service/metrics/maxmet/daily/{s}/{e}", value: "vo2MaxPreciseValue", unit: "ml/(kg*min)"),
        Source(id: "endurance_score", path: "/metrics-service/metrics/endurancescore/stats?startDate={s}&endDate={e}&aggregation=daily"),
        Source(id: "hill_score", path: "/metrics-service/metrics/hillscore/stats?startDate={s}&endDate={e}&aggregation=daily", value: "overallScore"),
        Source(id: "race_predictions", path: "/metrics-service/metrics/racepredictions/daily/{name}?fromCalendarDate={s}&toCalendarDate={e}"),
        Source(id: "running_tolerance", path: "/metrics-service/metrics/runningtolerance/stats?startDate={s}&endDate={e}&aggregation=daily"),
        Source(id: "running_economy", path: "/metrics-service/metrics/runningeconomy/daily?startDate={s}&endDate={e}"),
        Source(id: "cycling_ability", path: "/metrics-service/metrics/cycling-ability?startDate={s}&endDate={e}&aggregation=DAILY"),
        Source(id: "heat_altitude", path: "/metrics-service/metrics/heataltitudeacclimation/daily/{s}/{e}"),
        Source(id: "fitness_age", path: "/fitnessage-service/stats/daily/{s}/{e}"),
        Source(id: "breathing", path: "/usersummary-service/stats/respiration/daily/{s}/{e}"),
        Source(id: "health_status", path: "/healthstatus-service/healthstatus/summary/{s}/{e}"),
        Source(id: "health_snapshot", path: "/wellnessactivity-service/activity/summary/range/{s}/{e}"),
        Source(id: "biometrics", path: "/biometric-service/stats?aggregation=daily&userFirstDay=monday&startDate={s}&endDate={e}", always: true),
        Source(id: "weight", path: "/weight-service/weight/range/{s}/{e}?includeAll=true", always: true),
        Source(id: "blood_pressure", path: "/bloodpressure-service/bloodpressure/range/{s}/{e}?includeAll=true", always: true),
        Source(id: "glucose", path: "/biometric-service/biometric/glucose/{s}/{e}", always: true),
        Source(id: "hydration", path: "/usersummary-service/stats/hydration/daily/{s}/{e}", always: true),
        Source(id: "nutrition", path: "/nutrition-service/calorie/summary/daily?startDate={s}&endDate={e}&currentDate={e}&isDataForReport=true", always: true),
        Source(id: "lifestyle", path: "/lifestylelogging-service/behaviours/stats/{s}/{e}", always: true),
        Source(id: "menstrual_cycle", path: "/periodichealth-service/menstrualcycle/calendar/{s}/{e}", always: true),
    ]
    /// Minute by minute, one request per day.
    private static let details = [
        Source(id: "sleep_detail", path: "/sleep-service/sleep/dailySleepData?date={s}&nonSleepBufferMinutes=60", value: "sleepTimeSeconds", unit: "s"),
        Source(id: "hrv_detail", path: "/hrv-service/hrv/{s}", value: "lastNightAvg", unit: "ms"),
        Source(id: "heart_rate_detail", path: "/wellness-service/wellness/dailyHeartRate/{name}?date={s}", value: "restingHeartRate", unit: "count/min"),
        Source(id: "stress_detail", path: "/wellness-service/wellness/dailyStress/{s}", value: "avgStressLevel"),
        Source(id: "breathing_detail", path: "/wellness-service/wellness/daily/respiration/{s}"),
        Source(id: "oxygen_detail", path: "/wellness-service/wellness/daily/spo2/{s}", value: "averageSpO2", unit: "%"),
        Source(id: "steps_detail", path: "/wellness-service/wellness/dailySummaryChart/{name}?date={s}"),
    ]
    private static let span = 28            // days Garmin accepts at once
    private static let detailsPerSync = 500 // requests; the rest comes with the next syncs

    let garmin: Garmin, mac: Mac, database: String
    private var place: String { "garmin.\(database)." }
    private var saved: UserDefaults { .standard }

    /// Returns whether older details are still to come.
    func run() async throws -> Bool {
        var log: [String: JSON] = [:], failed: Error?, more = false
        do {
            var (first, name) = try await activities()
            if name == nil {
                do { name = (try await garmin.get("/userprofile-service/socialProfile") as? [String: Any])?["displayName"] as? String } catch let e as Garmin.Refused {
                    log["profile"] = .text("error \(e.code)")
                }
            }
            // Without it, only what's asked by name is missing.
            let id = name?.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(.init(charactersIn: "-_."))) ?? ""
            // Watches can be worn for a while before the first activity.
            let today = Day.today, oldest = Day.number(first ?? .now) - 365
            var worn = Set(saved.array(forKey: place + "worn") as? [Int] ?? [])
            let spans = stride(from: today / Self.span, through: oldest / Self.span, by: -1)
            log["day"] = try await copy(Self.days, name: id, over: Array(spans), today) { row in
                func n(_ k: String) -> Double { (row[k] as? NSNumber)?.doubleValue ?? 0 }
                guard n("totalSteps") > 0 || n("maxHeartRate") > 0 else { return false }
                if n("maxHeartRate") > 0, let d = (row["calendarDate"] as? String).flatMap(Day.number) { worn.insert(d) }
                return true
            }
            saved.set(Array(worn), forKey: place + "worn")
            let wornSpans = Set(worn.map { $0 / Self.span })
            for s in Self.ranges { log[s.id] = try await copy(s, name: id, over: spans.filter { s.always || wornSpans.contains($0) }, today) }
            log["personal_record"] = try await records(id)
            (log["details"], more) = try await moreDetail(id, worn, today)
        } catch { failed = error }
        log["session"] = .text(garmin.session)
        // What each source answered, to see from the Mac what changed at Garmin. No health values.
        if !log.isEmpty {
            var row = Row(uuid: "garmin-sources", start: .now, end: .now)
            row.source = "Garmin Connect"; row.details = log
            try? await mac.save(.init(database: database, type: "garmin_sources", added: [row], deleted: []))
        }
        if let failed { throw failed }
        return more
    }

    /// Reads the spans of days it doesn't have yet, newest first, and the last two weeks again: Garmin still changes those.
    private func copy(_ s: Source, name: String, over spans: [Int], _ today: Int, keep: ([String: Any]) -> Bool = { _ in true }) async throws -> JSON {
        if name.isEmpty && s.path.contains("{name}") { return .text("no profile") }
        let key = place + "2." + s.id
        var done = Set(saved.array(forKey: key) as? [Int] ?? []), count = 0, odd: String?
        for span in spans where !done.contains(span) {
            let first = span * Self.span, last = min(first + Self.span - 1, today)
            garmin.show("\(s.id.replacing("_", with: " ")), \(Day.date(first).formatted(.dateTime.month().year()))")
            let answer: Any?
            do { answer = try await garmin.get(fill(s.path, name, Day.text(first), Day.text(last))) } catch let e as Garmin.Refused {
                return .text("error \(e.code)")
            }
            let found = Self.entries(answer)
            let unknown = found.isEmpty ? Self.shape(answer) : nil
            if let unknown, !unknown.isEmpty { odd = unknown }
            let rows = found.filter { keep($0.1) }.compactMap { Self.row(s, day: $0.0, $0.1) }
            try await save(s.id, rows)
            count += rows.count
            if last < today - 14, unknown?.isEmpty ?? true { done.insert(span); saved.set(Array(done), forKey: key) }
        }
        return .text("\(count) rows" + (count == 0 ? odd.map { ", unknown answer: \($0)" } ?? "" : ""))
    }

    /// All activities the first time, then the most recent ones. Returns when the first one was, and your id at Garmin.
    private func activities() async throws -> (Date?, String?) {
        var name: String?
        let known = saved.object(forKey: place + "first") == nil ? nil : saved.string(forKey: place + "newest"), size = 100
        var newest: String?, sent = 0, first = saved.object(forKey: place + "first") as? Date
        var ids = saved.stringArray(forKey: place + "activities") ?? []
        while true {
            let answer = try await garmin.get("/activitylist-service/activities/search/activities?start=\(sent)&limit=\(size)") ?? [Any]()
            guard let page = answer as? [[String: Any]] else { throw Garmin.Problem(errorDescription: "Garmin: the list of activities has changed.") }
            let rows = page.compactMap(Self.activity)
            name = name ?? page.first?["ownerDisplayName"] as? String
            if !page.isEmpty && rows.isEmpty { throw Garmin.Problem(errorDescription: "Garmin: activities have changed.") }
            try await save("activity", rows.map(\.row))
            newest = newest ?? rows.first?.row.uuid
            for r in rows { first = min(first ?? r.start, r.start); if !ids.contains(r.id) { ids.append(r.id) } }
            sent += page.count
            garmin.show("\(sent) activities")
            if page.count < size || rows.contains(where: { $0.row.uuid == known }) { break }
        }
        saved.set(ids, forKey: place + "activities")
        if let newest { saved.set(newest, forKey: place + "newest"); saved.set(first, forKey: place + "first") }
        return (first, name)
    }

    private static func activity(_ a: [String: Any]) -> (id: String, start: Date, row: Row)? {
        guard let id = a["activityId"] as? NSNumber, let start = (a["startTimeGMT"] as? String).flatMap(Day.moment) else { return nil }
        let seconds = (a["duration"] as? NSNumber)?.doubleValue ?? 0
        var row = Row(uuid: "garmin-activity-\(id)", start: start, end: start.addingTimeInterval(seconds))
        row.value = seconds / 60; row.unit = "min"; row.source = "Garmin Connect"
        row.details = clean(a)
        if let kind = (a["activityType"] as? [String: Any])?["typeKey"] as? String { row.details["activity"] = .text(kind.replacing("_", with: " ")) }
        return (id.stringValue, start, row)
    }

    private func records(_ name: String) async throws -> JSON {
        do {
            let found = try await garmin.get("/personalrecord-service/personalrecord/prs/\(name)?includeHistory=true") as? [[String: Any]] ?? []
            let rows = found.compactMap { r -> Row? in
                guard let id = r["id"] as? NSNumber, let ms = r["prStartTimeGmt"] as? NSNumber else { return nil }
                let at = Date(timeIntervalSince1970: ms.doubleValue / 1000)
                var row = Row(uuid: "garmin-personal_record-\(id)", start: at, end: at)
                row.value = (r["value"] as? NSNumber)?.doubleValue; row.source = "Garmin Connect"; row.details = Self.clean(r)
                return row
            }
            try await save("personal_record", rows)
            return .text("\(rows.count) rows")
        } catch let e as Garmin.Refused { return .text("error \(e.code)") }
    }

    /// The track of each activity, then each day minute by minute. Newest first, a part at a time.
    private func moreDetail(_ name: String, _ worn: Set<Int>, _ today: Int) async throws -> (JSON, Bool) {
        var left = Self.detailsPerSync, refused: [String: JSON] = [:]
        let trackKey = place + "tracks"
        var tracks = Set(saved.stringArray(forKey: trackKey) ?? [])
        let ids = (saved.stringArray(forKey: place + "activities") ?? []).filter { !tracks.contains($0) }.sorted { (Int($0) ?? 0) > (Int($1) ?? 0) }
        for (i, id) in ids.enumerated() where left > 0 && refused["track"] == nil {
            garmin.show("activity \(i + 1) of \(ids.count)")
            left -= 1
            do {
                if let a = try await garmin.get("/activity-service/activity/\(id)/details?maxChartSize=10000&maxPolylineSize=10000") as? [String: Any] {
                    var row = Row(uuid: "garmin-activity_detail-\(id)", start: Self.start(of: a) ?? .now, end: Self.start(of: a) ?? .now)
                    row.source = "Garmin Connect"; row.details = Self.clean(a)
                    try await save("activity_detail", [row])
                }
                tracks.insert(id); saved.set(Array(tracks), forKey: trackKey)
            } catch let e as Garmin.Refused where e.code != 404 { refused["track"] = .text("error \(e.code)") } catch is Garmin.Refused {
                tracks.insert(id); saved.set(Array(tracks), forKey: trackKey)
            }
        }
        let dayKey = place + "details"
        var done = Set(saved.array(forKey: dayKey) as? [Int] ?? [])
        for day in worn.subtracting(done).sorted(by: >) where left > 0 {
            garmin.show("details, \(Day.date(day).formatted(.dateTime.day().month().year()))")
            for s in Self.details where refused[s.id] == nil && !(name.isEmpty && s.path.contains("{name}")) {
                left -= 1
                do {
                    guard let answer = try await garmin.get(fill(s.path, name, Day.text(day), Day.text(day))) else { continue }
                    let all = answer as? [String: Any] ?? ["entries": answer]
                    if let row = Self.row(s, day: day, all, whole: true) { try await save(s.id, [row]) }
                } catch let e as Garmin.Refused { if e.code != 404 { refused[s.id] = .text("error \(e.code)") } }
            }
            if day < today - 2 { done.insert(day); saved.set(Array(done), forKey: dayKey) }
        }
        refused["days_left"] = .number(Double(worn.subtracting(done).count))
        refused["activities_left"] = .number(Double(ids.filter { !tracks.contains($0) }.count))
        // The last few days are read again each time.
        return (.object(refused), left <= 0)
    }

    /// The columns of an activity's samples are named in the answer. This finds the first time in them.
    private static func start(of a: [String: Any]) -> Date? {
        guard let names = a["metricDescriptors"] as? [[String: Any]], let samples = a["activityDetailMetrics"] as? [[String: Any]],
              let at = names.first(where: { $0["key"] as? String == "directTimestamp" })?["metricsIndex"] as? Int,
              let metrics = samples.first?["metrics"] as? [Any], at < metrics.count, let ms = metrics[at] as? NSNumber else { return nil }
        return Date(timeIntervalSince1970: ms.doubleValue / 1000)
    }

    private func save(_ id: String, _ rows: [Row]) async throws {
        if !rows.isEmpty { try await mac.save(.init(database: database, type: "garmin_" + id, added: rows, deleted: [])) }
    }

    private func fill(_ path: String, _ name: String, _ s: String, _ e: String) -> String {
        path.replacing("{name}", with: name).replacing("{s}", with: s).replacing("{e}", with: e)
    }

    private static let dates = ["calendarDate", "summaryDate", "date", "startDate", "from", "weekStartDate", "updatedDate"]

    /// Garmin answers with a list, a list inside something, or a set of days. This finds the days in any of them.
    private static func entries(_ answer: Any?) -> [(Int, [String: Any])] {
        if let list = answer as? [Any] {
            return list.compactMap { ($0 as? [String: Any]).flatMap { o in day(o).map { ($0, o) } } }
        }
        guard let o = answer as? [String: Any] else { return [] }
        var best: [(Int, [String: Any])] = []
        for (_, v) in o {
            var here = v is [Any] ? entries(v) : []
            if let map = v as? [String: Any] {
                here = map.compactMap { k, v in Day.number(k).map { ($0, v as? [String: Any] ?? ["value": v]) } }
                if here.isEmpty { here = map.values.flatMap { $0 is [Any] || ($0 as? [String: Any])?.keys.contains { Day.number($0) != nil } == true ? entries(["": $0]) : [] } }
            }
            if here.count > best.count { best = here }
        }
        return best
    }
    private static func day(_ o: [String: Any], deeper: Bool = true) -> Int? {
        for k in dates { if let d = (o[k] as? String).flatMap(Day.number) { return d } }
        return deeper ? o.values.lazy.compactMap { ($0 as? [String: Any]).flatMap { day($0, deeper: false) } }.first : nil
    }
    /// The names in an answer that has something, but no days in it. No values.
    private static func shape(_ answer: Any?) -> String? {
        if let l = answer as? [Any] { return l.isEmpty ? nil : "[" + (shape(l[0]) ?? "values") + "]" }
        guard let o = answer as? [String: Any] else { return nil }
        // An empty list means there's nothing. The dates asked for come back too.
        let lists = o.filter { ($0.value as? [Any])?.isEmpty == false || ($0.value as? [String: Any])?.isEmpty == false }
        if lists.isEmpty { return o.values.contains { $0 is [Any] } ? nil : o.filter { !($0.value is NSNull) }.keys.sorted().prefix(12).joined(separator: " ") }
        return lists.sorted { $0.key < $1.key }.prefix(6).map { "\($0.key) \(shape($0.value) ?? "")" }.joined(separator: ", ")
    }

    private static func row(_ s: Source, day: Int, _ o: [String: Any], whole: Bool = false) -> Row? {
        let details = clean(o)
        // Only dates means Garmin has nothing for that day.
        guard details.contains(where: { k, v in !dates.contains(k) && !k.lowercased().contains("timestamp") && !v.isEmpty }) else { return nil }
        // Some come several times a day, or belong to something with its own id.
        let mark = whole ? "" : (o["timestamp"] as? String ?? (o["activityUuid"] as? [String: Any])?["uuid"] as? String).map { "-" + $0 } ?? ""
        let extra = ["sport", "biometricType", "metricType", "type"].compactMap { o[$0] as? String }.map { "-" + $0 }.joined()
        let at = o["timestamp"].flatMap { $0 as? String }.flatMap(Day.moment)
        var row = Row(uuid: "garmin-\(s.id)-\(Day.text(day))\(mark)\(extra)", start: at ?? Day.date(day), end: at ?? Day.date(day + 1))
        row.source = "Garmin Connect"; row.details = details
        if !s.value.isEmpty, let v = find(s.value, o) { row.value = v; row.unit = s.unit.isEmpty ? nil : s.unit }
        return row
    }
    private static func find(_ key: String, _ o: [String: Any]) -> Double? {
        (o[key] as? NSNumber)?.doubleValue ?? o.values.lazy.compactMap { (($0 as? [String: Any])?[key] as? NSNumber)?.doubleValue }.first
    }

    /// Without empty values, and without your name, picture and ids.
    private static func clean(_ o: [String: Any]) -> [String: JSON] {
        o.reduce(into: [:]) { out, e in
            let k = e.key.lowercased()
            if e.value is NSNull || k.hasPrefix("owner") || k.hasPrefix("userprofile") || ["userroles", "displayname", "fullname", "userid", "userpk"].contains(k) { return }
            out[e.key] = tidy(e.value)
        }
    }
    private static func tidy(_ v: Any) -> JSON {
        if let o = v as? [String: Any] { return .object(clean(o)) }
        if let l = v as? [Any] { return .list(l.map(tidy)) }
        return JSON(parsed: v)
    }
}

/// Calendar days as numbers, so spans always start on the same day.
enum Day {
    private static let utc: Calendar = { var c = Calendar(identifier: .gregorian); c.timeZone = .gmt; return c }()
    static var today: Int { number(.now) }
    static func number(_ d: Date) -> Int {
        let c = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day], from: d)
        return Int(utc.date(from: c)!.timeIntervalSince1970 / 86400)
    }
    /// 2026-01-31, or something that starts like it.
    static func number(_ text: String) -> Int? {
        let p = text.prefix(10).split(separator: "-", omittingEmptySubsequences: false)
        guard text.count == 10 || text.dropFirst(10).first.map({ "T ".contains($0) }) == true, p.count == 3, p[0].count == 4,
              let y = Int(p[0]), let m = Int(p[1]), let d = Int(p[2]) else { return nil }
        return utc.date(from: DateComponents(year: y, month: m, day: d)).map { Int($0.timeIntervalSince1970 / 86400) }
    }
    static func text(_ n: Int) -> String {
        let c = utc.dateComponents([.year, .month, .day], from: Date(timeIntervalSince1970: Double(n) * 86400))
        return String(format: "%04d-%02d-%02d", c.year!, c.month!, c.day!)
    }
    /// Midnight where the iPhone is.
    static func date(_ n: Int) -> Date {
        Calendar(identifier: .gregorian).date(from: utc.dateComponents([.year, .month, .day], from: Date(timeIntervalSince1970: Double(n) * 86400)))!
    }
    /// Garmin writes UTC times without saying so.
    static func moment(_ text: String) -> Date? { try? Date(text.replacing(" ", with: "T").prefix(19) + "Z", strategy: .iso8601) }
}
