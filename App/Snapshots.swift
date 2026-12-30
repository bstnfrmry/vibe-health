import HealthKit

// Apple keeps no history of changes for these, so they're read again on every sync.

/// The rings, one row per day.
enum Rings {
    static func rows(since: Date?) async throws -> [Row] {
        let cal = Calendar(identifier: .gregorian)
        func day(_ d: Date) -> DateComponents {
            var c = cal.dateComponents([.era, .year, .month, .day], from: d); c.calendar = cal; return c
        }
        // Apple Watch came out in 2015.
        let from = since ?? cal.date(from: DateComponents(year: 2014, month: 1, day: 1))!
        let days = HKQuery.predicate(forActivitySummariesBetweenStart: day(from), end: day(.now))
        let kcal = Unit("kcal"), min = Unit("min"), count = Unit("count")
        return try await HKActivitySummaryQueryDescriptor(predicate: days).result(for: Health.store).compactMap { s in
            let c = s.dateComponents(for: cal)
            guard let start = cal.date(from: c), let end = cal.date(byAdding: .day, value: 1, to: start) else { return nil }
            let date = String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
            var row = Row(uuid: "rings-\(date)", start: start, end: end)
            row.value = kcal.value(s.activeEnergyBurned)
            row.unit = "kcal"
            row.details = [
                "date": .text(date), "move_goal_kcal": kcal.json(s.activeEnergyBurnedGoal),
                "exercise_min": min.json(s.appleExerciseTime), "exercise_goal_min": min.json(s.exerciseTimeGoal),
                "stand_hours": count.json(s.appleStandHours), "stand_goal_hours": count.json(s.standHoursGoal),
                "move_min": min.json(s.appleMoveTime), "paused": .flag(s.isPaused),
            ]
            return row
        }
    }
}

/// Date of birth and the like, in a single row.
enum Profile {
    static let types: Set<HKObjectType> = [
        HKCharacteristicType(.dateOfBirth), HKCharacteristicType(.biologicalSex), HKCharacteristicType(.bloodType),
        HKCharacteristicType(.fitzpatrickSkinType), HKCharacteristicType(.wheelchairUse),
    ]
    static func rows() -> [Row] {
        let s = Health.store
        var d: [String: JSON] = [:]
        if let c = try? s.dateOfBirthComponents(), let y = c.year, let m = c.month, let day = c.day {
            d["date_of_birth"] = .text(String(format: "%04d-%02d-%02d", y, m, day))
        }
        func add(_ key: String, _ values: String, _ raw: Int?) { if let raw, raw != 0 { d[key] = HealthType.name(values, raw) } }
        add("biological_sex", "HKBiologicalSex", (try? s.biologicalSex())?.biologicalSex.rawValue)
        add("blood_type", "HKBloodType", (try? s.bloodType())?.bloodType.rawValue)
        add("skin_type", "HKFitzpatrickSkinType", (try? s.fitzpatrickSkinType())?.skinType.rawValue)
        add("wheelchair_use", "HKWheelchairUse", (try? s.wheelchairUse())?.wheelchairUse.rawValue)
        guard !d.isEmpty else { return [] }
        var row = Row(uuid: "profile", start: .now, end: .now)
        row.details = d
        return [row]
    }
}
