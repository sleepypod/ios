import BackgroundTasks
import Foundation
import HealthKit
import Observation
import UIKit

@MainActor
protocol HealthSyncStore {
    var available: Bool { get }
    func authorizationStatus(for type: HKObjectType) -> HKAuthorizationStatus
    func authorize(write: Set<HKSampleType>, read: Set<HKObjectType>) async throws
    func save(_ samples: [HKSample]) async throws
    func delete(types: Set<HKSampleType>, deviceID: String, start: Date, end: Date, olderThan version: Int?) async throws
    func deleteAll(types: Set<HKSampleType>, olderThan version: Int, since start: Date) async throws
    func sleepSamples(start: Date, end: Date) async throws -> [HKCategorySample]
    func quantitySamples(_ type: HKQuantityTypeIdentifier, start: Date, end: Date) async throws -> [HKQuantitySample]
    /// Whether the Health sheet has anything left to ask. iOS never says whether a read was allowed.
    func shouldRequestAuthorization(write: Set<HKSampleType>, read: Set<HKObjectType>) async -> Bool
}

@MainActor
final class SystemHealthSyncStore: HealthSyncStore {
    private let store = HKHealthStore()
    var available: Bool { HKHealthStore.isHealthDataAvailable() }
    func authorizationStatus(for type: HKObjectType) -> HKAuthorizationStatus { store.authorizationStatus(for: type) }
    func authorize(write: Set<HKSampleType>, read: Set<HKObjectType>) async throws {
        try await store.requestAuthorization(toShare: write, read: read)
    }
    func shouldRequestAuthorization(write: Set<HKSampleType>, read: Set<HKObjectType>) async -> Bool {
        (try? await store.statusForAuthorizationRequest(toShare: write, read: read)) == .shouldRequest
    }
    func save(_ samples: [HKSample]) async throws { try await store.save(samples) }
    // HealthKit only lets an app delete its own samples; the device match keeps other pods and sides out.
    func delete(types: Set<HKSampleType>, deviceID: String, start: Date, end: Date, olderThan version: Int?) async throws {
        var predicates = [
            HKQuery.predicateForObjects(from: .default()),
            HKQuery.predicateForObjects(withDeviceProperty: HKDevicePropertyKeyLocalIdentifier, allowedValues: [deviceID]),
            HKQuery.predicateForSamples(withStart: start, end: end, options: .strictStartDate)
        ]
        if let version {
            predicates.append(HKQuery.predicateForObjects(withMetadataKey: HKMetadataKeySyncVersion,
                                                          operatorType: .lessThan, value: version))
        }
        let predicate = NSCompoundPredicate(andPredicateWithSubpredicates: predicates)
        for type in types {
            _ = try await store.deleteObjects(of: type, predicate: predicate)
        }
    }
    // Every pod, side and night this app wrote before `version`, from `start` on.
    func deleteAll(types: Set<HKSampleType>, olderThan version: Int, since start: Date) async throws {
        let predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
            HKQuery.predicateForObjects(from: .default()),
            HKQuery.predicateForSamples(withStart: start, end: nil, options: .strictStartDate),
            HKQuery.predicateForObjects(withMetadataKey: HKMetadataKeySyncVersion, operatorType: .lessThan, value: version)
        ])
        for type in types {
            _ = try await store.deleteObjects(of: type, predicate: predicate)
        }
    }
    func sleepSamples(start: Date, end: Date) async throws -> [HKCategorySample] {
        try await HealthSyncService.querySamples(store: store, type: HKCategoryType(.sleepAnalysis), start: start, end: end)
    }
    func quantitySamples(_ type: HKQuantityTypeIdentifier, start: Date, end: Date) async throws -> [HKQuantitySample] {
        try await HealthSyncService.querySamples(store: store, type: HKQuantityType(type), start: start, end: end)
    }
}

@MainActor
@Observable
final class HealthSyncService {
    struct Preferences: Codable, Equatable {
        var sleep = true
        var heartRate = true
        var hrv = true
        var respiration = true
        var restingHeartRate = true
        var hrvFormat = HRVFormat.windows
        var readSleep = true
        var readVitals = true
        /// Opt-in: each morning sync also sends the Watch's own readings to the pod on the home network.
        var sendWatchToPod = false
        var signature: String { "\(sleep)-\(heartRate)-\(hrv)-\(respiration)-\(restingHeartRate)-\(hrvFormat.rawValue)" }

        enum HRVFormat: String, Codable, CaseIterable {
            /// One reading per 5 minutes asleep, the short-term HRV window the Watch also writes at night.
            case windows
            /// One reading for the night, the same average the Sleep screen shows.
            case nightly
        }

        init() {}
        // Keys added after a build shipped decode as their defaults rather than resetting every preference.
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            sleep = try c.decodeIfPresent(Bool.self, forKey: .sleep) ?? true
            heartRate = try c.decodeIfPresent(Bool.self, forKey: .heartRate) ?? true
            hrv = try c.decodeIfPresent(Bool.self, forKey: .hrv) ?? true
            respiration = try c.decodeIfPresent(Bool.self, forKey: .respiration) ?? true
            // Off for anyone who set up sync before it existed: its write access was never granted, and every night would fail.
            restingHeartRate = try c.decodeIfPresent(Bool.self, forKey: .restingHeartRate) ?? false
            hrvFormat = try c.decodeIfPresent(HRVFormat.self, forKey: .hrvFormat) ?? .windows
            readSleep = try c.decodeIfPresent(Bool.self, forKey: .readSleep) ?? true
            readVitals = try c.decodeIfPresent(Bool.self, forKey: .readVitals) ?? true
            sendWatchToPod = try c.decodeIfPresent(Bool.self, forKey: .sendWatchToPod) ?? false
        }
    }
    struct Receipt: Codable {
        let date: Date
        let signature: String
        let closedAt: Date
        let enteredAt: Date?
    }
    var preferences: Preferences {
        didSet { persistence.set(try? JSONEncoder().encode(preferences), forKey: "healthSyncPreferences") }
    }
    var enabled: Bool {
        didSet { persistence.set(enabled, forKey: "healthSyncEnabled") }
    }
    private(set) var receipts: [String: Receipt]
    private(set) var failures: [String: String] = [:]
    private(set) var isSyncing = false
    private(set) var rebuildProgress: (done: Int, total: Int)?
    private(set) var isSendingToPod = false
    private(set) var lastPodUpload: (date: Date, report: PodWatchUpload.Report)?
    private(set) var podUploadError: String?
    var authorizationError: String?
    /// Personal stage models; when one is active, synced nights are staged by it and its version is in the receipt.
    weak var stageModels: StageModelStore?
    /// The last HealthKit read failure, so the Watch page can say why it is empty instead of showing a generic message.
    private(set) var readError: String?
    private(set) var moreHealthAccess = false
    /// The wearable whose readings go to the pod.
    var device: any ReferenceDevice = AppleWatchDevice()
    private let store: any HealthSyncStore
    private let persistence: UserDefaults

    init(store: any HealthSyncStore = SystemHealthSyncStore(), defaults: UserDefaults = .standard) {
        self.store = store
        persistence = defaults
        preferences = defaults.data(forKey: "healthSyncPreferences").flatMap { try? JSONDecoder().decode(Preferences.self, from: $0) } ?? Preferences()
        receipts = defaults.data(forKey: "healthSyncReceipts").flatMap { try? JSONDecoder().decode([String: Receipt].self, from: $0) } ?? [:]
        enabled = defaults.bool(forKey: "healthSyncEnabled")
    }

    static let allWriteTypes: [HKSampleType] = [HKCategoryType(.sleepAnalysis), HKQuantityType(.heartRate),
                                                HKQuantityType(.heartRateVariabilitySDNN), HKQuantityType(.respiratoryRate),
                                                HKQuantityType(.restingHeartRate)]

    var writeTypes: Set<HKSampleType> {
        var types: Set<HKSampleType> = []
        if preferences.sleep { types.insert(HKCategoryType(.sleepAnalysis)) }
        if preferences.heartRate { types.insert(HKQuantityType(.heartRate)) }
        if preferences.hrv { types.insert(HKQuantityType(.heartRateVariabilitySDNN)) }
        if preferences.respiration { types.insert(HKQuantityType(.respiratoryRate)) }
        if preferences.restingHeartRate { types.insert(HKQuantityType(.restingHeartRate)) }
        return types
    }

    static var vitalsReadTypes: [HKQuantityTypeIdentifier] {
        [.heartRate, .heartRateVariabilitySDNN, .respiratoryRate] + [PodWatchUpload.Metric.hrvRMSSD.healthType].compactMap { $0 }
    }

    var readTypes: Set<HKObjectType> {
        var types: Set<HKObjectType> = []
        if preferences.readSleep { types.insert(HKCategoryType(.sleepAnalysis)) }
        if preferences.readVitals { types.formUnion(Self.vitalsReadTypes.map { HKQuantityType($0) }) }
        // Only the send to the pod uses these, so they aren't asked for without it.
        if preferences.sendWatchToPod { types.formUnion(device.metrics.compactMap(\.healthType).map { HKQuantityType($0) }) }
        return types
    }

    /// Checks for readings added since the Health sheet was last shown; iOS only asks about those when requested.
    func refreshMoreHealthAccess() async {
        guard enabled, store.available else {
            moreHealthAccess = false
            return
        }
        moreHealthAccess = await store.shouldRequestAuthorization(write: writeTypes, read: readTypes)
    }

    var hasWriteAuthorization: Bool {
        enabled && writeTypes.contains { store.authorizationStatus(for: $0) == .sharingAuthorized }
    }

    /// The user refused every write type on the Health sheet; iOS will not show it again.
    var authorizationDenied: Bool {
        store.available && !writeTypes.isEmpty && writeTypes.allSatisfy { store.authorizationStatus(for: $0) == .sharingDenied }
    }

    func requestAuthorization() async -> Bool {
        guard store.available else {
            authorizationError = "Apple Health is unavailable on this device."
            Log.health.info("HealthKit is unavailable on this device")
            return false
        }
        do {
            try await store.authorize(write: writeTypes, read: readTypes)
            // Completing the sheet does not prove access was granted. Each write is checked separately.
            enabled = true
            authorizationError = nil
            await refreshMoreHealthAccess()
            return true
        } catch {
            authorizationError = error.localizedDescription
            Log.health.error("Health authorization failed: \(error.localizedDescription, privacy: .private)")
            return false
        }
    }

    static func recordKey(podID: String, record: SleepRecord) -> String { "\(podID)-\(record.side)-\(record.id)" }
    static func deviceID(podID: String, record: SleepRecord) -> String { "\(podID)-\(record.side)" }

    /// Bump when the samples written for a night change, so every synced night is rewritten once.
    /// v2: full-night vitals (previously truncated to the last 288 rows), capped and fragment records dropped.
    /// v3: HRV averaged into 5-minute windows (previously one sample per vitals row).
    static let syncVersion = 3
    static func receiptSignature(_ preferences: Preferences, model: String? = nil) -> String {
        "v\(syncVersion)-a\(SleepAnalyzer.version)-m\(model ?? "rules")-\(preferences.signature)"
    }
    func receiptSignature(_ preferences: Preferences) -> String {
        Self.receiptSignature(preferences, model: stageModels?.activeVersion)
    }

    /// The pod force-closes a session after 16 h (MAX_SESSION_S in sleep-detector); those are stuck presence, not sleep.
    static let maxSessionDuration: TimeInterval = 16 * 3600
    static let minSessionDuration: TimeInterval = 20 * 60
    static func isSyncable(_ record: SleepRecord) -> Bool {
        let duration = record.leftBedDate.timeIntervalSince(record.enteredBedDate)
        return duration >= minSessionDuration && duration < maxSessionDuration
    }

    func receipt(podID: String, record: SleepRecord) -> Receipt? {
        guard enabled, !writeTypes.isEmpty,
              writeTypes.allSatisfy({ store.authorizationStatus(for: $0) == .sharingAuthorized }),
              let receipt = receipts[Self.recordKey(podID: podID, record: record)],
              receipt.signature == receiptSignature(preferences), receipt.closedAt == record.leftBedDate, receipt.enteredAt == record.enteredBedDate else { return nil }
        return receipt
    }

    /// BGTaskScheduler identifier; must match BGTaskSchedulerPermittedIdentifiers in Info.plist.
    nonisolated static let backgroundTaskID = "com.jonathanng.sleepypod.health-sync"

    /// Ask iOS to wake the app later to sync finished nights. iOS picks the actual time,
    /// usually around when the phone is in use, so this is a floor, not a schedule.
    nonisolated static func scheduleBackgroundSync(after interval: TimeInterval = 60 * 60) {
        let request = BGAppRefreshTaskRequest(identifier: backgroundTaskID)
        request.earliestBeginDate = Date(timeIntervalSinceNow: interval)
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            Log.health.error("Couldn't schedule background Health sync: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Background refresh entry point. Rebuilds the pod and side from saved settings, since
    /// no UI is running. Skips while the phone is locked: Health data is encrypted then and
    /// writes fail, so the next wake-up retries instead of recording a failure.
    func syncInBackground() async {
        guard enabled, UIApplication.shared.isProtectedDataAvailable else { return }
        let backend = APIBackend.current
        guard !backend.isDemo,
              let address = UserDefaults.standard.string(forKey: "podIPAddress"), !address.isEmpty else { return }
        let side = Side(rawValue: UserDefaults.standard.string(forKey: "userDefaultSide") ?? "") ?? .left
        await syncRecent(api: backend.createClient(), podID: SettingsManager.registerPodIdentity(address: address),
                         side: side, demo: false)
        Log.health.info("Background Health sync finished")
    }

    static let recentDays = 7
    static let rebuildDays = 90

    func syncRecent(api: SleepypodProtocol, podID: String, side: Side, demo: Bool) async {
        guard enabled, !demo, !isSyncing, !podID.isEmpty, store.available else { return }
        isSyncing = true
        defer { isSyncing = false }
        // Writing to Health and sending the Watch's readings to the pod are independent choices.
        if !writeTypes.isEmpty {
            _ = await sync(api: api, podID: podID, side: side, start: Date().addingTimeInterval(-Double(Self.recentDays) * 86400))
        }
        if preferences.sendWatchToPod, APIBackend.current.supportsWatchUpload {
            await sendWatchData(api: api, side: side, days: Self.podUploadRecentDays)
        }
    }

    static let podUploadRecentDays = 2
    static let podUploadDays = 30

    /// Sends what the Watch itself recorded over the last `days` (stages, heart rate, HRV, breathing) to the
    /// pod's reference tables for `side`. Safe to repeat: the pod skips rows it already holds. A failure keeps the
    /// counts already stored and sets `podUploadError`; a failed Health read sends nothing.
    @discardableResult
    func sendWatchData(api: SleepypodProtocol, side: Side, days: Int, now: Date = Date()) async -> PodWatchUpload.Report? {
        guard enabled, store.available, !isSendingToPod else { return nil }
        isSendingToPod = true
        defer { isSendingToPod = false }
        podUploadError = nil
        let start = now.addingTimeInterval(-Double(days) * 86400)
        // A pod that can't answer takes what it always took.
        let capabilities = (try? await api.referenceCapabilities()) ?? .baseline
        func samples(_ metric: PodWatchUpload.Metric) async throws -> [PodWatchUpload.Sample] {
            guard let type = metric.healthType else { return [] }
            return capabilities.prepared(device.samples(try await store.quantitySamples(type, start: start, end: now), of: metric), of: metric)
        }
        let stages: [PodWatchUpload.Segment], heartRate: [PodWatchUpload.Sample]
        let breathing: [PodWatchUpload.Sample], hrv: [PodWatchUpload.Sample]
        do {
            // Read directly: `read` turns a failed query into no samples, which would look like an empty upload.
            stages = PodWatchUpload.segments(Self.watchStages(try await store.sleepSamples(start: start, end: now), device: device))
            heartRate = PodWatchUpload.samples(Self.watchReadings(try await store.quantitySamples(.heartRate, start: start, end: now),
                                                                  unit: .count().unitDivided(by: .minute()), device: device),
                                               in: PodWatchUpload.heartRateRange)
            breathing = try await samples(.breathingRate)
            hrv = try await samples(.hrvSDNN)
        } catch {
            podUploadError = "Apple Health couldn't be read: \(error.localizedDescription)"
            Log.health.error("Reading Watch data for the pod failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
        var report = PodWatchUpload.Report(matchedStages: stages.count, matchedHeartRate: heartRate.count,
                                           matchedBreathing: breathing.count, matchedHRV: hrv.count)
        do {
            for night in PodWatchUpload.nights(stages) {
                do {
                    report.stages += try await api.importReferenceStages(side: side, segments: night)
                } catch APIError.serverError(let message) where PodWatchUpload.isBoundaryConflict(message) {
                    // A night the pod holds with other boundaries (an older export import) is skipped, not fatal.
                    report.rejectedNights += 1
                    Log.health.notice("Pod refused a Watch night: \(message, privacy: .private)")
                }
            }
            for batch in PodWatchUpload.chunks(heartRate) {
                report.heartRate += try await api.importReferenceVitals(side: side, heartRate: batch)
            }
            for batch in PodWatchUpload.chunks(breathing) {
                report.breathing += try await api.importReferenceSamples(side: side, metric: .breathingRate, samples: batch)
            }
            for batch in PodWatchUpload.chunks(hrv) {
                report.hrv += try await api.importReferenceSamples(side: side, metric: .hrvSDNN, samples: batch)
            }
        } catch {
            podUploadError = error.localizedDescription
            Log.health.error("Sending Watch data to the pod failed: \(error.localizedDescription, privacy: .public)")
        }
        // Each is extra: one the device lacks, Health won't share or the pod refuses costs only itself.
        for metric in device.metrics where !metric.isBaseline && capabilities.accepts(metric) {
            do {
                let readings = try await samples(metric)
                report.matchedOptional += readings.count
                for batch in PodWatchUpload.chunks(readings) {
                    report.optional += try await api.importReferenceSamples(side: side, metric: metric, samples: batch)
                }
            } catch {
                Log.health.notice("Skipped \(metric.rawValue, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
        lastPodUpload = (now, report)
        Log.health.info("Sent Watch data to the pod: \(report.written) new rows, \(report.rejectedNights) nights refused")
        return report
    }

    /// Rewrites every night since `start` (default: the last `rebuildDays`) with the current analysis, then deletes
    /// everything else sleepypod wrote to Health in that period; earlier nights are left alone. Each night is saved
    /// before its older samples go, and the final sweep runs only once every night was handled, so a rebuild that
    /// stops partway (pod offline, phone locked) leaves the earlier data in place instead of emptying Health.
    func rebuild(api: SleepypodProtocol, podID: String, side: Side, since start: Date? = nil, demo: Bool) async -> Bool {
        guard enabled, !demo, !isSyncing, !podID.isEmpty, store.available, !writeTypes.isEmpty else { return false }
        isSyncing = true
        rebuildProgress = (0, 0)
        defer { isSyncing = false; rebuildProgress = nil }
        let version = Int(Date().timeIntervalSince1970 * 1000)
        receipts = [:]
        failures = [:]
        persistence.removeObject(forKey: "healthSyncReceipts")
        let start = start ?? Date().addingTimeInterval(-Double(Self.rebuildDays) * 86400)
        guard await sync(api: api, podID: podID, side: side, start: start) else { return false }
        // Types switched off since an earlier sync may still hold samples; only granted types can be deleted.
        let types = Set(Self.allWriteTypes.filter { store.authorizationStatus(for: $0) == .sharingAuthorized })
        do {
            try await store.deleteAll(types: types, olderThan: version, since: start)
            Log.health.info("Rebuilt Health data")
            return true
        } catch {
            authorizationError = error.localizedDescription
            Log.health.error("Health rebuild cleanup failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    /// The core returns at most 30 records per request by default, so long windows are fetched a week at a time,
    /// and a week that hits the cap (fragmented nights) is fetched again a day at a time.
    nonisolated static let recordsPageLimit = 30
    static func sleepRecords(api: SleepypodProtocol, side: Side, start: Date, end: Date, chunk: TimeInterval = 7 * 86400) async throws -> [SleepRecord] {
        var seen = Set<Int>()
        var records: [SleepRecord] = []
        var chunkStart = start
        while chunkStart < end {
            let chunkEnd = min(end, chunkStart.addingTimeInterval(chunk))
            var batch = try await api.getSleepRecords(side: side, start: chunkStart, end: chunkEnd)
            if batch.count >= recordsPageLimit && chunk > 86400 {
                batch = try await sleepRecords(api: api, side: side, start: chunkStart, end: chunkEnd, chunk: 86400)
            }
            for record in batch where seen.insert(record.id).inserted {
                records.append(record)
            }
            chunkStart = chunkEnd
        }
        return records
    }

    /// Returns false if the sync stopped early or any night failed to write, so a rebuild knows not to sweep.
    private func sync(api: SleepypodProtocol, podID: String, side: Side, start: Date) async -> Bool {
        let requestedPreferences = preferences
        let end = Date()
        var complete = true
        do {
            let records = try await Self.sleepRecords(api: api, side: side, start: start, end: end).filter {
                $0.side == side.rawValue && $0.enteredBedDate.timeIntervalSince1970 > 0 && $0.leftBedDate > $0.enteredBedDate && $0.leftBedDate <= end
            }
            if rebuildProgress != nil { rebuildProgress = (0, records.count) }
            for record in records {
                if let progress = rebuildProgress { rebuildProgress = (progress.done + 1, progress.total) }
                let key = Self.recordKey(podID: podID, record: record)
                let syncable = Self.isSyncable(record)
                // An excluded record with a receipt was written by an earlier version; only those need cleanup.
                guard syncable ? receipt(podID: podID, record: record) == nil : receipts[key] != nil else { continue }
                do {
                    guard !Task.isCancelled, enabled, preferences == requestedPreferences else { return false }
                    guard writeTypes.allSatisfy({ store.authorizationStatus(for: $0) == .sharingAuthorized }) else {
                        failures[key] = "Allow the selected write types in Apple Health."
                        complete = false
                        continue
                    }
                    let deviceID = Self.deviceID(podID: podID, record: record)
                    // Cover the interval an earlier sync wrote too, in case the pod has since moved the record's bounds.
                    let previous = receipts[key]
                    let clearStart = min(record.enteredBedDate, previous?.enteredAt ?? record.enteredBedDate)
                    let clearEnd = max(record.leftBedDate, previous?.closedAt ?? record.leftBedDate)
                    guard syncable else {
                        try await store.delete(types: writeTypes, deviceID: deviceID, start: clearStart, end: clearEnd, olderThan: nil)
                        receipts[key] = nil
                        failures[key] = nil
                        persistence.set(try JSONEncoder().encode(receipts), forKey: "healthSyncReceipts")
                        continue
                    }
                    let vitals = try await api.getVitals(side: side, start: record.enteredBedDate, end: record.leftBedDate)
                    let movement = try await api.getMovement(side: side, start: record.enteredBedDate, end: record.leftBedDate)
                    let calibration = try? await api.getCalibrationStatus(side: side)
                    let analyzer = SleepAnalyzer()
                    // One snapshot of the active model per night: it stages the night and names the receipt. If the
                    // analyzer fell back to the rules, the receipt says so, and the night is retried next sync.
                    let activeModel = stageModels?.active
                    let staging = activeModel.map {
                        SleepAnalyzer.ModelStaging(classifier: $0.classifier, contract: $0.contract, enteredBed: record.enteredBedDate, leftBed: record.leftBedDate)
                    }
                    analyzer.analyze(vitals: vitals.filter { $0.side == side.rawValue && $0.date >= record.enteredBedDate && $0.date < record.leftBedDate },
                                     movement: movement, calibrationQuality: calibration?.piezo?.qualityScore ?? 0, model: staging)
                    let stagedBy = analyzer.source == .model ? activeModel?.version : nil
                    let filtered = analyzer.filterOutliers(vitals: vitals.filter { $0.side == side.rawValue && $0.date >= record.enteredBedDate && $0.date < record.leftBedDate })
                    guard !Task.isCancelled, enabled, preferences == requestedPreferences else { return false }
                    guard !filtered.isEmpty, !preferences.sleep || !analyzer.stages.isEmpty else {
                        failures[key] = "Waiting for enough vitals to analyze this night."
                        continue
                    }
                    let version = Int(Date().timeIntervalSince1970 * 1000)
                    let samples = Self.samples(record: record, epochs: analyzer.stages, podID: podID, preferences: requestedPreferences,
                                               vitals: filtered, version: version)
                    guard !samples.isEmpty else { continue }
                    try await store.save(samples)
                    // Save first, then drop whatever this write didn't replace, so a failed save never empties the night.
                    try await store.delete(types: writeTypes, deviceID: deviceID, start: clearStart, end: clearEnd, olderThan: version)
                    Log.health.info("Saved \(samples.count, privacy: .private) samples to Health")
                    receipts[key] = Receipt(date: Date(), signature: Self.receiptSignature(requestedPreferences, model: stagedBy),
                                            closedAt: record.leftBedDate, enteredAt: record.enteredBedDate)
                    failures[key] = nil
                    persistence.set(try JSONEncoder().encode(receipts), forKey: "healthSyncReceipts")
                } catch {
                    // A cancelled sync (scene change, backgrounding) retries next time; it isn't a failed night.
                    if Self.isCancellation(error) { return false }
                    failures[key] = error.localizedDescription
                    complete = false
                    Log.health.error("Health sync failed: \(error.localizedDescription, privacy: .public)")
                }
            }
        } catch {
            if Self.isCancellation(error) { return false }
            authorizationError = error.localizedDescription
            Log.health.error("Health sync fetch failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
        return complete
    }

    nonisolated static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if case APIError.networkError(let underlying) = error {
            return (underlying as? URLError)?.code == .cancelled || underlying is CancellationError
        }
        return (error as? URLError)?.code == .cancelled
    }

    // Sync identifiers, unlike ExternalUUID alone, make retries idempotent in HealthKit.
    // Incrementing the version permits a corrected record to replace earlier samples.
    static func samples(record: SleepRecord, epochs: [SleepAnalyzer.SleepEpoch], podID: String, preferences: Preferences, vitals: [VitalsRecord]? = nil,
                        version: Int = Int(Date().timeIntervalSince1970 * 1000)) -> [HKSample] {
        guard record.enteredBedDate.timeIntervalSince1970 > 0, record.leftBedDate > record.enteredBedDate else { return [] }
        let key = recordKey(podID: podID, record: record)
        let device = HKDevice(name: "sleepypod", manufacturer: nil, model: "Pod",
                              hardwareVersion: nil, firmwareVersion: nil, softwareVersion: nil,
                              localIdentifier: deviceID(podID: podID, record: record), udiDeviceIdentifier: nil)
        func metadata(_ epoch: String, type: String) -> [String: Any] {
            [HKMetadataKeyExternalUUID: "\(key)-\(epoch)", HKMetadataKeyWasUserEntered: false,
             HKMetadataKeySyncIdentifier: "\(key)-\(epoch)-\(type)", HKMetadataKeySyncVersion: version,
             "sleepypod_side": record.side]
        }
        var result: [HKSample] = []
        if preferences.sleep {
            result.append(HKCategorySample(type: HKCategoryType(.sleepAnalysis), value: HKCategoryValueSleepAnalysis.inBed.rawValue,
                start: record.enteredBedDate, end: record.leftBedDate, device: device, metadata: metadata("inBed", type: "sleep")))
        }
        for epoch in epochs where epoch.start >= record.enteredBedDate && epoch.start < record.leftBedDate {
            let end = min(record.leftBedDate, epoch.start.addingTimeInterval(epoch.duration))
            guard end > epoch.start else { continue }
            let id = String(Int(epoch.start.timeIntervalSince1970))
            if preferences.sleep {
                result.append(HKCategorySample(type: HKCategoryType(.sleepAnalysis), value: stageValue(epoch.stage),
                    start: epoch.start, end: end, device: device, metadata: metadata(id, type: "sleep")))
            }
        }
        let values = vitals ?? epochs.map {
            VitalsRecord(id: Int($0.start.timeIntervalSince1970), side: record.side, heartRate: $0.heartRate,
                         hrv: $0.hrv, breathingRate: $0.breathingRate, date: $0.start)
        }
        let night = values.filter { $0.side == record.side && $0.date >= record.enteredBedDate && $0.date < record.leftBedDate }
        let bpm = HKUnit.count().unitDivided(by: .minute())
        func quantity(_ type: HKQuantityTypeIdentifier, _ value: Double, _ unit: HKUnit, start: Date, end: Date, id: String) -> HKQuantitySample {
            HKQuantitySample(type: HKQuantityType(type), quantity: HKQuantity(unit: unit, doubleValue: value),
                             start: start, end: end, device: device, metadata: metadata(id, type: type.rawValue))
        }
        for vital in night {
            let end = min(record.leftBedDate, vital.date.addingTimeInterval(60))
            let id = String(Int(vital.date.timeIntervalSince1970))
            let quantities: [(Bool, HKQuantityTypeIdentifier, Double?, ClosedRange<Double>)] = [
                (preferences.heartRate, .heartRate, vital.heartRate, 45...130),
                (preferences.respiration, .respiratoryRate, vital.breathingRate, 8...25)
            ]
            for (enabled, type, value, range) in quantities {
                if enabled, let value, value.isFinite, range.contains(value) {
                    result.append(quantity(type, value, bpm, start: vital.date, end: end, id: id))
                }
            }
        }
        if preferences.hrv {
            for window in hrvWindows(night, record: record, format: preferences.hrvFormat) {
                result.append(quantity(.heartRateVariabilitySDNN, window.value, .secondUnit(with: .milli),
                                       start: window.start, end: window.end, id: window.id))
            }
        }
        if preferences.restingHeartRate, let resting = restingHeartRate(night) {
            result.append(quantity(.restingHeartRate, resting.value, bpm, start: resting.start,
                                   end: min(resting.end, record.leftBedDate), id: "resting"))
        }
        return result
    }

    static let hrvWindow: TimeInterval = 5 * 60

    /// HRV for Health: the mean of each 5-minute window on the clock (stable when the pod moves a night's bounds),
    /// or one mean for the whole night.
    static func hrvWindows(_ vitals: [VitalsRecord], record: SleepRecord, format: Preferences.HRVFormat)
        -> [(start: Date, end: Date, value: Double, id: String)] {
        let readings = vitals.compactMap { vital in vital.hrv.flatMap { $0.isFinite && (0.001...300).contains($0) ? (vital.date, $0) : nil } }
        guard !readings.isEmpty else { return [] }
        func mean(_ values: [Double]) -> Double { values.reduce(0, +) / Double(values.count) }
        if format == .nightly {
            return [(record.enteredBedDate, record.leftBedDate, mean(readings.map(\.1)), "night")]
        }
        let windows = Dictionary(grouping: readings) { floor($0.0.timeIntervalSince1970 / hrvWindow) }
        return windows.keys.sorted().map { key in
            let start = Date(timeIntervalSince1970: key * hrvWindow)
            return (max(start, record.enteredBedDate), min(record.leftBedDate, start.addingTimeInterval(hrvWindow)),
                    mean(windows[key]!.map(\.1)), String(Int(key * hrvWindow)))
        }
    }

    static let restingWindow: TimeInterval = 30 * 60
    /// A window counts only if at least half its minutes have a heart rate, so a few readings can't set the night's rest.
    static let restingMinReadings = 15

    /// Resting heart rate for the night: the lowest 30-minute average heart rate in bed.
    static func restingHeartRate(_ vitals: [VitalsRecord]) -> (start: Date, end: Date, value: Double)? {
        let readings = vitals.compactMap { vital in vital.heartRate.flatMap { $0.isFinite && (30...130).contains($0) ? (vital.date, $0) : nil } }
            .sorted { $0.0 < $1.0 }
        var best: (start: Date, end: Date, value: Double)?
        var upper = 0
        var sum = 0.0
        for lower in readings.indices {
            while upper < readings.count && readings[upper].0 < readings[lower].0.addingTimeInterval(restingWindow) {
                sum += readings[upper].1
                upper += 1
            }
            let count = upper - lower
            if count >= restingMinReadings {
                let value = sum / Double(count)
                if value < best?.value ?? .infinity {
                    best = (readings[lower].0, readings[lower].0.addingTimeInterval(restingWindow), value)
                }
            }
            sum -= readings[lower].1
        }
        return best
    }

    static func stageValue(_ stage: SleepAnalyzer.SleepStage) -> Int {
        switch stage {
        case .wake: HKCategoryValueSleepAnalysis.awake.rawValue
        case .rem: HKCategoryValueSleepAnalysis.asleepREM.rawValue
        case .light: HKCategoryValueSleepAnalysis.asleepCore.rawValue
        case .deep: HKCategoryValueSleepAnalysis.asleepDeep.rawValue
        }
    }

    static func stage(for value: Int) -> SleepAnalyzer.SleepStage? {
        switch HKCategoryValueSleepAnalysis(rawValue: value) {
        case .awake: .wake
        case .asleepREM: .rem
        case .asleepCore: .light
        case .asleepDeep: .deep
        default: nil
        }
    }

    static func isWatch(_ sample: HKSample) -> Bool { AppleWatchDevice().recorded(sample) }

    static func describeSources(_ samples: [HKSample]) -> String {
        let keys = Set(samples.map {
            "\($0.sourceRevision.source.name)/\($0.sourceRevision.productType ?? "-")/\($0.device?.model ?? "-")"
        })
        return keys.sorted().joined(separator: ", ")
    }

    static func watchStages(_ samples: [HKCategorySample], device: any ReferenceDevice = AppleWatchDevice()) -> [WatchComparison.StageSample] {
        samples.filter(device.recorded).compactMap { sample in
            stage(for: sample.value).map { WatchComparison.StageSample(start: sample.startDate, end: sample.endDate, stage: $0) }
        }
    }

    static func watchReadings(_ samples: [HKQuantitySample], unit: HKUnit, device: any ReferenceDevice = AppleWatchDevice()) -> [WatchComparison.Reading] {
        samples.filter(device.recorded).map { WatchComparison.Reading(date: $0.startDate, value: $0.quantity.doubleValue(for: unit)) }
    }

    /// Agreement for the whole week plus one value per night, from a single Health read.
    func weekAgreement(nights: [[SleepAnalyzer.SleepEpoch]]) async -> (overall: Double?, nightly: [Double?]) {
        let all = nights.flatMap { $0 }
        guard enabled, preferences.readSleep, let start = all.map(\.start).min(),
              let end = all.map({ $0.start.addingTimeInterval($0.duration) }).max() else { return (nil, nights.map { _ in nil }) }
        let watch = Self.watchStages(await read("sleep") { try await store.sleepSamples(start: start, end: end) })
        return (WatchComparison.stageAgreement(epochs: all, watch: watch).percent,
                nights.map { WatchComparison.stageAgreement(epochs: $0, watch: watch).percent })
    }

    /// How far either side of the bed record the Watch's night may sit and still count as the same night.
    static let watchSearchMargin: TimeInterval = 12 * 3600

    func watchComparison(record: SleepRecord, epochs: [SleepAnalyzer.SleepEpoch], vitals: [VitalsRecord]) async -> WatchComparison? {
        guard enabled, preferences.readSleep || preferences.readVitals, store.available,
              record.leftBedDate > record.enteredBedDate else { return nil }
        readError = nil
        Log.health.notice("Watch comparison for night \(record.id) \(record.enteredBedDate.formatted(.iso8601), privacy: .private) to \(record.leftBedDate.formatted(.iso8601), privacy: .private)")
        // The bed session is the window: the Watch's night is found on its own terms, then clipped to the time
        // the pod saw someone in bed, so a Watch night that only partly overlaps never stretches the view.
        var stages: [WatchComparison.StageSample] = []
        let start = record.enteredBedDate, end = record.leftBedDate
        if preferences.readSleep {
            let all = Self.watchStages(await read("sleep") {
                try await store.sleepSamples(start: start.addingTimeInterval(-Self.watchSearchMargin), end: end.addingTimeInterval(Self.watchSearchMargin))
            })
            if let session = WatchComparison.session(for: start, end: end, in: WatchComparison.sessions(all)) {
                stages = WatchComparison.clipped(session.samples, start: start, end: end)
                Log.health.notice("Watch night \(session.start.formatted(.iso8601), privacy: .private) to \(session.end.formatted(.iso8601), privacy: .private), \(stages.count) of \(session.samples.count) samples in bed")
            }
        }
        var heartRate: [WatchComparison.Reading] = [], hrv: [WatchComparison.Reading] = [], breathing: [WatchComparison.Reading] = []
        var rmssd: [WatchComparison.Reading] = []
        if preferences.readVitals {
            heartRate = Self.watchReadings(await read("heart rate") { try await store.quantitySamples(.heartRate, start: start, end: end) },
                                           unit: .count().unitDivided(by: .minute()))
            hrv = Self.watchReadings(await read("HRV") { try await store.quantitySamples(.heartRateVariabilitySDNN, start: start, end: end) },
                                     unit: .secondUnit(with: .milli))
            // Optional and newer than most Health grants: a refused read leaves the series out and is not an error.
            if let type = PodWatchUpload.Metric.hrvRMSSD.healthType {
                rmssd = Self.watchReadings((try? await store.quantitySamples(type, start: start, end: end)) ?? [], unit: .secondUnit(with: .milli))
            }
            breathing = Self.watchReadings(await read("breathing") { try await store.quantitySamples(.respiratoryRate, start: start, end: end) },
                                           unit: .count().unitDivided(by: .minute()))
        }
        Log.health.notice("Watch samples kept: \(stages.count) stages, \(heartRate.count) HR, \(hrv.count) HRV, \(breathing.count) breathing")
        return WatchComparison.build(epochs: epochs, vitals: vitals, watchStages: stages,
                                     watchHeartRate: heartRate, watchHRV: hrv, watchBreathing: breathing, watchRMSSD: rmssd)
    }

    func sleepSamples(start: Date, end: Date) async -> [HKCategorySample] {
        guard enabled, preferences.readSleep else { return [] }
        return await read("sleep") { try await store.sleepSamples(start: start, end: end) }
    }

    /// Runs one Health read, logging what came back and keeping the first failure for the UI.
    private func read<S: HKSample>(_ label: String, _ query: () async throws -> [S]) async -> [S] {
        do {
            let samples = try await query()
            let watch = samples.filter(Self.isWatch)
            let span = watch.isEmpty ? "none" : "\(watch.map(\.startDate).min()!.formatted(.iso8601)) to \(watch.map(\.endDate).max()!.formatted(.iso8601))"
            Log.health.notice("Health read \(label, privacy: .public): \(samples.count) samples, \(watch.count) from Watch spanning \(span, privacy: .private); sources: \(Self.describeSources(samples), privacy: .private)")
            return samples
        } catch {
            Log.health.error("Health read \(label) failed: \(error.localizedDescription, privacy: .private)")
            if readError == nil { readError = error.localizedDescription }
            return []
        }
    }

    static func queryScheduleTimes(store: HKHealthStore, start: Date, end: Date) async -> (bed: Date, wake: Date)? {
        let samples = (try? await querySleepSamples(store: store, start: start, end: end)) ?? []
        return scheduleTimes(from: samples)
    }

    static func scheduleTimes(from samples: [HKCategorySample]) -> (bed: Date, wake: Date)? {
        let external = samples.filter { $0.sourceRevision.source.bundleIdentifier != Bundle.main.bundleIdentifier }
        if let inBed = external.first(where: { $0.value == HKCategoryValueSleepAnalysis.inBed.rawValue }) {
            return (inBed.startDate, inBed.endDate)
        }
        let asleepValues = [HKCategoryValueSleepAnalysis.asleepUnspecified.rawValue, HKCategoryValueSleepAnalysis.asleepCore.rawValue,
                            HKCategoryValueSleepAnalysis.asleepDeep.rawValue, HKCategoryValueSleepAnalysis.asleepREM.rawValue]
        let asleep = external.filter { asleepValues.contains($0.value) }.sorted { $0.startDate > $1.startDate }
        guard let latest = asleep.first else { return nil }
        var bed = latest.startDate
        let wake = latest.endDate
        for sample in asleep.dropFirst() {
            guard bed.timeIntervalSince(sample.endDate) <= 3600 else { break }
            bed = min(bed, sample.startDate)
        }
        return (bed, wake)
    }

    func inferredSchedule() async -> (bed: Date, wake: Date)? {
        guard enabled, preferences.readSleep else { return nil }
        let samples = await read("sleep") { try await store.sleepSamples(start: Date().addingTimeInterval(-7 * 86400), end: Date()) }
        return Self.scheduleTimes(from: samples)
    }

    static func querySleepSamples(store: HKHealthStore, start: Date, end: Date) async throws -> [HKCategorySample] {
        try await querySamples(store: store, type: HKCategoryType(.sleepAnalysis), start: start, end: end)
    }

    static func querySamples<S: HKSample>(store: HKHealthStore, type: HKSampleType, start: Date, end: Date) async throws -> [S] {
        try await withCheckedThrowingContinuation { continuation in
            let query = HKSampleQuery(sampleType: type, predicate: HKQuery.predicateForSamples(withStart: start, end: end),
                limit: HKObjectQueryNoLimit, sortDescriptors: [NSSortDescriptor(key: HKSampleSortIdentifierStartDate, ascending: false)]) { _, samples, error in
                    if let error { continuation.resume(throwing: error) } else { continuation.resume(returning: samples as? [S] ?? []) }
                }
            store.execute(query)
        }
    }
}
