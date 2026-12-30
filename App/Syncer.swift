import HealthKit
import SwiftUI

@MainActor
final class Syncer: ObservableObject {
    static let shared = Syncer()
    struct Progress { var added = 0, deleted = 0 }

    #if targetEnvironment(simulator)
    static let writes = TestData.types
    #else
    static let writes: Set<HKSampleType> = []
    #endif
    @Published private(set) var running = false
    @Published private(set) var step = 0
    /// Now copying from Garmin.
    @Published private(set) var garmin = false
    @Published private(set) var finished = false
    /// Only types that had something to send.
    @Published private(set) var progress: [String: Progress] = [:]
    @Published private(set) var problems: [String] = []
    @Published private(set) var needsPermission = false
    @Published private(set) var lastSync = UserDefaults.standard.object(forKey: "lastSync") as? Date
    /// Whether to copy Apple Health, from Settings.
    @Published var apple = UserDefaults.standard.object(forKey: "apple") as? Bool ?? true {
        didSet { UserDefaults.standard.set(apple, forKey: "apple") }
    }
    let mac = Mac.saved()
    /// Opened again while a sync was still running, or stuck since the iPhone paused the app.
    private var reopened = false
    private var done: Date?

    func checkPermission() async {
        needsPermission = (try? await Health.store.statusForAuthorizationRequest(toShare: Syncer.writes, read: HealthType.reads)) == .shouldRequest
    }

    func allow() async {
        do { try await Health.store.requestAuthorization(toShare: Syncer.writes, read: HealthType.reads) } catch { problems = [error.localizedDescription] }
        await checkPermission()
    }

    /// Syncs when the app opens, which also picks up a sync that was cut off.
    func opened() async {
        await checkPermission()
        if running { reopened = true; return }
        // Not again right away, as when closing Control Center. The first time, you tap the button.
        if (apple && needsPermission) || done.map({ $0.timeIntervalSinceNow > -60 }) == true { return }
        await sync()
    }

    /// Asks iOS to wake the app when there's new data. It does so about once an hour at most, and each time everything is synced.
    func watch() {
        let types = [HKQuantityType(.stepCount), HKQuantityType(.heartRate), HKQuantityType(.bodyMass), HKCategoryType(.sleepAnalysis), .workoutType()]
        for type in types {
            Health.store.execute(HKObserverQuery(sampleType: type, predicate: nil) { _, completed, error in
                Task { @MainActor in
                    if error == nil { await self.woken() }
                    // iOS stops waking apps that don't answer.
                    completed()
                }
            })
            Health.store.enableBackgroundDelivery(for: type, frequency: .hourly) { _, error in
                if let error { NSLog("background: \(error.localizedDescription)") }
            }
        }
    }

    private func woken() async {
        guard UIApplication.shared.applicationState == .background, !running else { return }
        await checkPermission()
        if needsPermission || !apple { return }
        // iOS gives about 30 seconds. What's left goes next time.
        let work = Task { await sync() }
        let limit = Task { try await Task.sleep(for: .seconds(20)); work.cancel() }
        await work.value
        limit.cancel()
    }

    func sync() async {
        guard !running, let mac else { return }
        running = true; finished = false; reopened = false; problems = []; progress = [:]; step = 0
        // A little more time if you switch to another app.
        var extra = UIBackgroundTaskIdentifier.invalid
        extra = UIApplication.shared.beginBackgroundTask { UIApplication.shared.endBackgroundTask(extra); extra = .invalid }
        defer { if extra != .invalid { UIApplication.shared.endBackgroundTask(extra) } }
        // Health data can't be read once the iPhone locks, and the first sync can be long.
        UIApplication.shared.isIdleTimerDisabled = true
        defer { running = false; UIApplication.shared.isIdleTimerDisabled = false }
        if apple && needsPermission { await allow() }
        do {
            #if targetEnvironment(simulator)
            try await TestData.add()
            #endif
            let database = try await mac.hello().database
            for (i, type) in HealthType.all.enumerated() where apple {
                step = i
                try Task.checkCancellation()
                // A type Apple won't let us read shouldn't hold up the others.
                do { try await sync(type, to: mac, database) } catch let e as HKError {
                    if e.code == .errorDatabaseInaccessible { throw e }
                    if e.code != .errorAuthorizationNotDetermined { problems.append("\(type.name): \(e.localizedDescription)") }
                }
            }
            if apple { try await snapshots(to: mac, database) }
            if problems.isEmpty {
                lastSync = .now
                UserDefaults.standard.set(lastSync, forKey: "lastSync")
            }
            // Last, so trouble at Garmin doesn't hold up Apple Health. It needs a web page, so not in the background.
            if Garmin.shared.connected, UIApplication.shared.applicationState != .background {
                garmin = true; defer { garmin = false }
                do { try await Garmin.shared.sync(to: mac, database) } catch { if !reopened && !Task.isCancelled { problems.append(error.localizedDescription) } }
            }
            finished = true; done = .now
        } catch {
            if reopened { Task { await sync() } }
            else if !Task.isCancelled {
                problems.append((error as? HKError)?.code == .errorDatabaseInaccessible
                    ? "Unlock your iPhone and keep it unlocked while it syncs." : error.localizedDescription)
            }
        }
    }

    /// Everything the first time, then only what was added or deleted since.
    private func sync(_ type: HealthType, to mac: Mac, _ database: String) async throws {
        let place = Anchor(database: database, type: type.id)
        while true {
            try Task.checkCancellation()
            let q = HKAnchoredObjectQueryDescriptor(predicates: [.sample(type: type.sample)], anchor: place.load(), limit: type.batch)
            let r = try await q.result(for: Health.store)
            if r.addedSamples.isEmpty && r.deletedObjects.isEmpty { return }
            try await mac.save(.init(database: database, type: type.id, added: try await type.rows(r.addedSamples),
                                     deleted: r.deletedObjects.map(\.uuid.uuidString)))
            // Only now: if anything above fails, the same batch is sent again next time.
            try place.save(r.newAnchor)
            progress[type.id, default: Progress()].added += r.addedSamples.count
            progress[type.id, default: Progress()].deleted += r.deletedObjects.count
        }
    }

    private func snapshots(to mac: Mac, _ database: String) async throws {
        let profile = Profile.rows()
        if !profile.isEmpty { try await mac.save(.init(database: database, type: "profile", added: profile, deleted: [])) }
        // Recent days can still change while the watch catches up.
        let key = "rings.\(database)", last = UserDefaults.standard.object(forKey: key) as? Date
        let rings = try await Rings.rows(since: last?.addingTimeInterval(-14 * 86400))
        guard !rings.isEmpty else { return }
        try await mac.save(.init(database: database, type: "activity_rings", added: rings, deleted: []))
        UserDefaults.standard.set(Date.now, forKey: key)
    }
}

/// How far a type has been synced into a given database.
struct Anchor {
    let key: String
    init(database: String, type: String) { key = "anchor.\(database).\(type)" }

    func load() -> HKQueryAnchor? {
        UserDefaults.standard.data(forKey: key).flatMap { try? NSKeyedUnarchiver.unarchivedObject(ofClass: HKQueryAnchor.self, from: $0) }
    }
    func save(_ a: HKQueryAnchor) throws {
        UserDefaults.standard.set(try NSKeyedArchiver.archivedData(withRootObject: a, requiringSecureCoding: true), forKey: key)
    }
}
