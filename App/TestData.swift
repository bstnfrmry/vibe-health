#if targetEnvironment(simulator)
import CoreLocation
import HealthKit

/// Fake samples for the simulator, controlled by TEST_ADD (how many), TEST_OTHERS (one of many types) and TEST_DELETE.
enum TestData {
    static let types: Set<HKSampleType> = [
        HKQuantityType(.heartRateVariabilitySDNN), HKQuantityType(.bodyMass), HKQuantityType(.oxygenSaturation), HKQuantityType(.heartRate),
        HKQuantityType(.distanceWalkingRunning), HKQuantityType(.activeEnergyBurned), HKQuantityType(.bloodPressureSystolic),
        HKQuantityType(.bloodPressureDiastolic), HKCategoryType(.sleepAnalysis), HKCategoryType(.headache), .workoutType(),
        HKSeriesType.workoutRoute(), HKObjectType.stateOfMindType(),
    ]
    private static let store = Health.store

    static func add() async throws {
        let env = ProcessInfo.processInfo.environment, hrv = HKQuantityType(.heartRateVariabilitySDNN)
        for (name, unit) in AppleTypes.quantities {
            let type = HKQuantityType(HKQuantityTypeIdentifier(rawValue: "HKQuantityTypeIdentifier" + name))
            precondition(type.is(compatibleWith: HKUnit(from: unit)), "\(name) can't be read in \(unit)")
        }
        precondition(Set(HealthType.all.map(\.id)).count == HealthType.all.count, "two types share a name")
        guard let n = env["TEST_ADD"].flatMap(Int.init) else { return }
        let samples = (0..<n).map { i in
            let t = Date.now.addingTimeInterval(-Double(i + 1) * 600)
            return HKQuantitySample(type: hrv, quantity: .init(unit: .secondUnit(with: .milli), doubleValue: 40 + Double(i % 30)),
                                    start: t, end: t.addingTimeInterval(60), metadata: [HKMetadataKeyTimeZone: "Europe/Paris"])
        }
        if n > 0 { try await store.save(samples) }
        if env["TEST_OTHERS"] != nil { try await addOthers() }
        if env["TEST_DELETE"] != nil {
            let q = HKSampleQueryDescriptor(predicates: [.sample(type: hrv)], sortDescriptors: [], limit: 1)
            try await store.delete(try await q.result(for: store))
        }
    }

    private static func addOthers() async throws {
        let start = Date.now.addingTimeInterval(-7200), end = start.addingTimeInterval(1800), bpm = HKUnit(from: "count/min")
        func q(_ t: HKQuantityTypeIdentifier, _ u: HKUnit, _ v: Double) -> HKQuantitySample {
            HKQuantitySample(type: HKQuantityType(t), quantity: .init(unit: u, doubleValue: v), start: start, end: end)
        }
        try await store.save([
            q(.bodyMass, .gramUnit(with: .kilo), 70), q(.oxygenSaturation, .percent(), 0.97),
            HKCategorySample(type: HKCategoryType(.sleepAnalysis), value: HKCategoryValueSleepAnalysis.asleepDeep.rawValue, start: start, end: end),
            HKCategorySample(type: HKCategoryType(.headache), value: HKCategoryValueSeverity.mild.rawValue, start: start, end: end),
            HKCorrelation(type: HKCorrelationType(.bloodPressure), start: start, end: end,
                          objects: [q(.bloodPressureSystolic, .millimeterOfMercury(), 120), q(.bloodPressureDiastolic, .millimeterOfMercury(), 80)]),
            HKStateOfMind(date: start, kind: .momentaryEmotion, valence: 0.5, labels: [.calm], associations: [.fitness]),
        ])
        let config = HKWorkoutConfiguration()
        config.activityType = .running
        let b = HKWorkoutBuilder(healthStore: store, configuration: config, device: nil)
        try await b.beginCollection(at: start)
        try await b.addSamples([q(.heartRate, bpm, 140), q(.distanceWalkingRunning, .meter(), 5000), q(.activeEnergyBurned, .kilocalorie(), 300)])
        try await b.endCollection(at: end)
        let workout = try await b.finishWorkout()!
        let route = HKWorkoutRouteBuilder(healthStore: store, device: nil)
        try await route.insertRouteData((0..<3).map {
            CLLocation(coordinate: .init(latitude: 48 + Double($0) / 1000, longitude: 2), altitude: 35, horizontalAccuracy: 5, verticalAccuracy: 5,
                       course: 0, speed: 3, timestamp: start.addingTimeInterval(Double($0)))
        })
        try await route.finishRoute(with: workout, metadata: nil)
        // Three readings in one sample, as the watch saves them.
        let late = end.addingTimeInterval(600)
        let series = HKQuantitySeriesSampleBuilder(healthStore: store, quantityType: HKQuantityType(.heartRate), startDate: late, device: nil)
        for (i, v) in [100.0, 110, 120].enumerated() {
            try series.insert(.init(unit: bpm, doubleValue: v), at: late.addingTimeInterval(Double(i) * 5))
        }
        _ = try await series.finishSeries(metadata: nil, endDate: late.addingTimeInterval(15))
    }
}
#endif
