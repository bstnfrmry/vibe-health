import CoreLocation
import HealthKit

/// One kind of Apple Health sample.
struct HealthType: Identifiable {
    let id: String              // `type` in the database
    let name: String
    let sample: HKSampleType
    var batch = 5000
    var rows: ([HKSample]) async throws -> [Row] = { $0.map(Row.init) }

    /// The largest come last, so the rest doesn't wait for them.
    static let all: [HealthType] = {
        let big = ["StepCount", "DistanceWalkingRunning", "PhysicalEffort", "BasalEnergyBurned", "ActiveEnergyBurned", "HeartRate"]
        let quantities = AppleTypes.quantities.sorted { (big.firstIndex(of: $0.0) ?? -1, $0.0) < (big.firstIndex(of: $1.0) ?? -1, $1.0) }
        return [workouts] + AppleTypes.categories.map(category) + special + quantities.map(quantity)
    }()

    /// What the permission sheet asks for. Medications and prescriptions have their own, where you pick them one by one.
    static let reads: Set<HKObjectType> = Set(all.map(\.sample).filter { !($0 is HKCorrelationType) && !personal($0) } as [HKObjectType])
        .union([.activitySummaryType()]).union(Profile.types)

    private static func personal(_ t: HKSampleType) -> Bool {
        if #available(iOS 26, *), t is HKMedicationDoseEventType { return true }
        return t.requiresPerObjectAuthorization()
    }

    init(_ apple: String, _ sample: HKSampleType, batch: Int = 5000, rows: @escaping ([HKSample]) async throws -> [Row]) {
        let words = apple.replacing(/([a-z0-9])([A-Z])/) { "\($0.1) \($0.2)" }.replacing(/([A-Z])([A-Z][a-z])/) { "\($0.1) \($0.2)" }
        id = words.lowercased().replacing(" ", with: "_")
        name = words.hasPrefix("Apple ") ? String(words.dropFirst(6)) : words
        self.sample = sample; self.batch = batch; self.rows = rows
    }
    /// For types that need nothing more than their own details.
    private init<S: HKSample>(_ apple: String, _ sample: HKSampleType, batch: Int = 5000, _: S.Type, _ fill: @escaping (S, inout Row) async throws -> Void) {
        self.init(apple, sample, batch: batch) { samples in
            var out: [Row] = []
            for s in samples {
                var row = Row(s)
                if let s = s as? S { try await fill(s, &row) }
                out.append(row)
            }
            return out
        }
    }

    // MARK: Numbers

    private static func quantity(_ apple: String, _ unitName: String) -> HealthType {
        let type = HKQuantityType(HKQuantityTypeIdentifier(rawValue: "HKQuantityTypeIdentifier" + apple)), unit = Unit(unitName)
        return HealthType(apple, type) { samples in
            // Apple packs dense readings, like heart rate in a workout, into one sample. `value` is then their average.
            let packed = samples.filter { (($0 as? HKDiscreteQuantitySample)?.count ?? 1) > 1 }
            var readings: [UUID: [JSON]] = [:]
            if !packed.isEmpty {
                let these = HKQuery.predicateForObjects(with: Set(packed.map(\.uuid)))
                let q = HKQuantitySeriesSampleQueryDescriptor(predicate: .quantitySample(type: type, predicate: these), options: .includeSample)
                for try await r in q.results(for: Health.store) {
                    guard let s = r.sample else { continue }
                    readings[s.uuid, default: []].append(.list([.number(r.dateInterval.start.timeIntervalSince(s.startDate)), unit.json(r.quantity)]))
                }
            }
            return samples.map { s in
                var row = Row(s)
                row.unit = unit.name
                if let q = s as? HKQuantitySample { row.value = unit.value(q.quantity) }
                if let d = s as? HKDiscreteQuantitySample, d.count > 1 {
                    row.details["min"] = unit.json(d.minimumQuantity)
                    row.details["max"] = unit.json(d.maximumQuantity)
                    row.details["readings"] = .list(readings[s.uuid] ?? [])
                }
                return row
            }
        }
    }

    // MARK: Events

    private static func category(_ apple: String, _ values: String) -> HealthType {
        HealthType(apple, HKCategoryType(HKCategoryTypeIdentifier(rawValue: "HKCategoryTypeIdentifier" + apple)), HKCategorySample.self) { s, row in
            guard let label = AppleTypes.names[values]?[s.value] else { return }
            row.value = Double(s.value)
            row.details["label"] = .text(label)
        }
    }

    // MARK: Workouts

    private static let units = Dictionary(uniqueKeysWithValues: AppleTypes.quantities.map { ("HKQuantityTypeIdentifier" + $0.0, $0) })

    private static let workouts = HealthType("Workout", .workoutType(), batch: 200, HKWorkout.self) { w, row in
        row.value = w.duration / 60
        row.unit = "min"
        row.details["activity"] = name("HKWorkoutActivityType", Int(w.workoutActivityType.rawValue))
        for (type, s) in w.allStatistics {
            guard let (apple, unitName) = units[type.identifier] else { continue }
            let unit = Unit(unitName)
            row.details[HealthType(apple, type, rows: { _ in [] }).id] = type.aggregationStyle == .cumulative
                ? .object(["total": unit.json(s.sumQuantity()), "unit": .text(unitName)])
                : .object(["average": unit.json(s.averageQuantity()), "min": unit.json(s.minimumQuantity()),
                           "max": unit.json(s.maximumQuantity()), "unit": .text(unitName)])
        }
        row.details["events"] = .list((w.workoutEvents ?? []).map {
            .object(["type": name("HKWorkoutEventType", $0.type.rawValue), "start": .date($0.dateInterval.start), "end": .date($0.dateInterval.end)])
        })
    }

    // MARK: Everything else

    private static let special: [HealthType] = {
        var out = [
            HealthType("WorkoutRoute", HKSeriesType.workoutRoute(), batch: 10, HKWorkoutRoute.self) { r, row in
                var points: [JSON] = []
                for try await l in HKWorkoutRouteQueryDescriptor(r).results(for: Health.store) {
                    points.append(.list([.number(l.timestamp.timeIntervalSince(r.startDate)), .number(l.coordinate.latitude),
                                         .number(l.coordinate.longitude), .number(l.altitude), .number(l.speed)]))
                }
                row.value = Double(points.count)
                row.unit = "points"
                row.details["columns"] = .list(["seconds", "latitude", "longitude", "altitude_m", "speed_m_s"].map(JSON.text))
                row.details["points"] = .list(points)
            },
            HealthType("HeartbeatSeries", HKSeriesType.heartbeat(), batch: 100, HKHeartbeatSeriesSample.self) { h, row in
                var beats: [JSON] = []
                for try await b in HKHeartbeatSeriesQueryDescriptor(h).results(for: Health.store) {
                    beats.append(.list([.number(b.timeIntervalSinceStart), .flag(b.precededByGap)]))
                }
                row.value = Double(h.count)
                row.unit = "beats"
                row.details["columns"] = .list([.text("seconds"), .text("after_gap")])
                row.details["beats"] = .list(beats)
            },
            HealthType("Electrocardiogram", HKObjectType.electrocardiogramType(), batch: 10, HKElectrocardiogram.self) { e, row in
                var volts: [JSON] = []
                for try await v in HKElectrocardiogramQueryDescriptor(e).results(for: Health.store) {
                    volts.append(Unit("mcV").json(v.quantity(for: .appleWatchSimilarToLeadI)))
                }
                row.value = e.averageHeartRate.map(Unit("count/min").value)
                row.unit = "count/min"
                row.details["result"] = name("HKElectrocardiogramClassification", e.classification.rawValue)
                row.details["symptoms"] = name("HKElectrocardiogramSymptomsStatus", e.symptomsStatus.rawValue)
                row.details["sampling_hz"] = Unit("Hz").json(e.samplingFrequency)
                row.details["microvolts"] = .list(volts)
            },
            HealthType("StateOfMind", HKObjectType.stateOfMindType(), HKStateOfMind.self) { m, row in
                row.value = m.valence        // -1 very unpleasant, 1 very pleasant
                row.details["kind"] = name("HKStateOfMindKind", m.kind.rawValue)
                row.details["feelings"] = .list(m.labels.map { name("HKStateOfMindLabel", $0.rawValue) })
                row.details["about"] = .list(m.associations.map { name("HKStateOfMindAssociation", $0.rawValue) })
            },
            HealthType("GAD7", HKScoredAssessmentType(.GAD7), HKGAD7Assessment.self) { a, row in
                row.value = Double(a.score)
                row.details["answers"] = .list(a.answers.map { .number(Double($0.rawValue)) })
            },
            HealthType("PHQ9", HKScoredAssessmentType(.PHQ9), HKPHQ9Assessment.self) { a, row in
                row.value = Double(a.score)
                row.details["answers"] = .list(a.answers.map { .number(Double($0.rawValue)) })
            },
            HealthType("Audiogram", HKObjectType.audiogramSampleType(), HKAudiogramSample.self) { a, row in
                let db = Unit("dBHL")
                row.details["points"] = .list(a.sensitivityPoints.map { p in
                    .object(["hz": Unit("Hz").json(p.frequency), "left_db": db.json(p.leftEarSensitivity), "right_db": db.json(p.rightEarSensitivity)])
                })
            },
            HealthType("VisionPrescription", HKObjectType.visionPrescriptionType(), HKVisionPrescription.self) { p, row in
                row.details["issued"] = .date(p.dateIssued)
                if let d = p.expirationDate { row.details["expires"] = .date(d) }
                func eye(_ l: HKLensSpecification?) -> JSON {
                    guard let l else { return .null }
                    let d = Unit("D")
                    return .object(["sphere": d.json(l.sphere), "cylinder": d.json(l.cylinder), "axis_deg": Unit("deg").json(l.axis), "add": d.json(l.addPower)])
                }
                if let g = p as? HKGlassesPrescription {
                    row.details["kind"] = .text("glasses"); row.details["left"] = eye(g.leftEye); row.details["right"] = eye(g.rightEye)
                } else if let c = p as? HKContactsPrescription {
                    row.details["kind"] = .text("contacts"); row.details["left"] = eye(c.leftEye); row.details["right"] = eye(c.rightEye)
                    row.details["brand"] = .text(c.brand)
                }
            },
            correlation("BloodPressure", .bloodPressure), correlation("Food", .food),
        ]
        if #available(iOS 26, *) {
            out.append(HealthType("MedicationDose", HKObjectType.medicationDoseEventType()) { samples in
                let known = samples.isEmpty ? [] : try await HKUserAnnotatedMedicationQueryDescriptor().result(for: Health.store)
                return samples.map { s in
                    var row = Row(s)
                    guard let d = s as? HKMedicationDoseEvent else { return row }
                    let med = known.first { $0.medication.identifier == d.medicationConceptIdentifier }
                    row.value = d.doseQuantity
                    row.unit = d.unit.unitString
                    row.details["medication"] = med.map { .text($0.medication.displayText) } ?? .null
                    row.details["nickname"] = med?.nickname.map(JSON.text) ?? .null
                    row.details["status"] = name("HKMedicationDoseEventLogStatus", d.logStatus.rawValue)
                    row.details["scheduled"] = d.scheduledDate.map(JSON.date) ?? .null
                    row.details["scheduled_dose"] = d.scheduledDoseQuantity.map(JSON.number) ?? .null
                    return row
                }
            })
        }
        return out
    }()

    /// Samples that belong together. Each is also a row of its own, under its own type.
    private static func correlation(_ apple: String, _ id: HKCorrelationTypeIdentifier) -> HealthType {
        HealthType(apple, HKCorrelationType(id), HKCorrelation.self) { c, row in
            row.details["samples"] = .list(c.objects.map { .text($0.uuid.uuidString) })
        }
    }

    static func name(_ values: String, _ raw: Int) -> JSON { .text(AppleTypes.names[values]?[raw] ?? "unknown (\(raw))") }
}

enum Health { static let store = HKHealthStore() }
