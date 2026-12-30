import HealthKit
import SwiftUI

@MainActor
final class Syncer: ObservableObject {
    struct Progress { var added = 0, deleted = 0 }

    #if targetEnvironment(simulator)
    static let writes = TestData.types
    #else
    static let writes: Set<HKSampleType> = []
    #endif
    @Published private(set) var running = false
    @Published private(set) var step = 0
    @Published private(set) var finished = false
    /// Only types that had something to send.
    @Published private(set) var progress: [String: Progress] = [:]
    @Published private(set) var problems: [String] = []
    @Published private(set) var needsPermission = false
    @Published private(set) var lastSync = UserDefaults.standard.object(forKey: "lastSync") as? Date
    let mac = Mac.saved()

    func checkPermission() async {
        needsPermission = (try? await Health.store.statusForAuthorizationRequest(toShare: Syncer.writes, read: HealthType.reads)) == .shouldRequest
    }

    func allow() async {
        do { try await Health.store.requestAuthorization(toShare: Syncer.writes, read: HealthType.reads) } catch { problems = [error.localizedDescription] }
        await checkPermission()
    }

    /// Apple has you pick these one by one.
    func choosePersonal() async {
        problems = []
        do {
            if #available(iOS 26, *) { try await Health.store.requestPerObjectReadAuthorization(for: .userAnnotatedMedicationType(), predicate: nil) }
            try await Health.store.requestPerObjectReadAuthorization(for: .visionPrescriptionType(), predicate: nil)
        } catch { problems = [error.localizedDescription] }
    }

    func sync() async {
        guard !running, let mac else { return }
        running = true; finished = false; problems = []; progress = [:]; step = 0
        // Health data can't be read once the iPhone locks, and the first sync can be long.
        UIApplication.shared.isIdleTimerDisabled = true
        defer { running = false; UIApplication.shared.isIdleTimerDisabled = false }
        if needsPermission { await allow() }
        do {
            #if targetEnvironment(simulator)
            try await TestData.add()
            #endif
            let database = try await mac.hello().database
            for (i, type) in HealthType.all.enumerated() {
                step = i
                // A type Apple won't let us read shouldn't hold up the others.
                do { try await sync(type, to: mac, database) } catch let e as HKError {
                    if e.code == .errorDatabaseInaccessible { throw e }
                    if e.code != .errorAuthorizationNotDetermined { problems.append("\(type.name): \(e.localizedDescription)") }
                }
            }
            try await snapshots(to: mac, database)
            finished = true
            if problems.isEmpty {
                lastSync = .now
                UserDefaults.standard.set(lastSync, forKey: "lastSync")
            }
        } catch {
            problems.append((error as? HKError)?.code == .errorDatabaseInaccessible
                ? "Unlock your iPhone and keep it unlocked while it syncs." : error.localizedDescription)
        }
    }

    /// Everything the first time, then only what was added or deleted since.
    private func sync(_ type: HealthType, to mac: Mac, _ database: String) async throws {
        let place = Anchor(database: database, type: type.id)
        while true {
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
