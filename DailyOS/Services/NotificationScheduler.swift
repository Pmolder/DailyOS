import Foundation
import UserNotifications
import Combine
import SwiftData
#if canImport(AlarmKit)
import AlarmKit
import ActivityKit
import AppIntents
import SwiftUI

@available(iOS 26.0, *)
struct DailyOSAlarmMetadata: AlarmMetadata {}

@available(iOS 26.0, *)
struct OpenMorningAlarmIntent: LiveActivityIntent {
    static var title: LocalizedStringResource = "Wake Up"
    static var description = IntentDescription("Opens DailyOS straight into the Solar-Orange Wake Challenge.")
    static var openAppWhenRun: Bool = true

    @Parameter(title: "Alarm ID")
    var alarmID: String

    init(alarmID: String) {
        self.alarmID = alarmID
    }

    init() {
        self.alarmID = ""
    }

    func perform() async throws -> some IntentResult {
        let targetID = alarmID.trimmingCharacters(in: .whitespacesAndNewlines)
        if !targetID.isEmpty {
            UserDefaults.standard.set(targetID, forKey: AlarmEngine.pendingAlarmKitTriggerIDKey)
            UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: AlarmEngine.pendingAlarmKitTriggerTimestampKey)
        }
        await MainActor.run {
            NotificationCenter.default.post(
                name: .dailyOSAlarmKitHandoff,
                object: nil,
                userInfo: ["alarmID": targetID]
            )
            AlarmEngine.shared.handleAlarmKitHandoff(alarmID: targetID)
        }
        return .result()
    }
}

@available(iOS 26.0, *)
struct StartWakeChallengeIntent: LiveActivityIntent {
    static var title: LocalizedStringResource = "Start Challenge"
    static var description = IntentDescription("Opens DailyOS straight into the Solar-Orange Wake Challenge.")
    static var openAppWhenRun: Bool = true

    @Parameter(title: "Alarm ID")
    var alarmID: String

    init(alarmID: String) {
        self.alarmID = alarmID
    }

    init() {
        self.alarmID = ""
    }

    func perform() async throws -> some IntentResult {
        let targetID = alarmID.trimmingCharacters(in: .whitespacesAndNewlines)
        if !targetID.isEmpty {
            UserDefaults.standard.set(targetID, forKey: AlarmEngine.pendingAlarmKitTriggerIDKey)
            UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: AlarmEngine.pendingAlarmKitTriggerTimestampKey)
        }
        await MainActor.run {
            NotificationCenter.default.post(
                name: .dailyOSAlarmKitHandoff,
                object: nil,
                userInfo: ["alarmID": targetID]
            )
            AlarmEngine.shared.handleAlarmKitHandoff(alarmID: targetID)
        }
        return .result()
    }
}

@available(iOS 26.0, *)
struct StartWorkSessionIntent: LiveActivityIntent {
    static var title: LocalizedStringResource = "Start Work"
    static var description = IntentDescription("Opens DailyOS straight into the scheduled Work session.")
    static var openAppWhenRun: Bool = true

    @Parameter(title: "Task ID")
    var taskID: String

    init(taskID: String) {
        self.taskID = taskID
    }

    init() {
        self.taskID = ""
    }

    func perform() async throws -> some IntentResult {
        let targetID = taskID.trimmingCharacters(in: .whitespacesAndNewlines)
        await MainActor.run {
            FocusAutoSessionEngine.shared.handleWorkAlarmKitLaunch(taskID: targetID)
        }
        return .result()
    }
}
#endif

extension Notification.Name {
    static let dailyOSAlarmKitHandoff = Notification.Name("com.patrik.dailyos.alarmKitHandoff")
}

// MARK: - Single Shared Weekday Conversion Helper (AlarmKit + UNCalendarNotificationTrigger + AlarmEngine)

/// Canonical weekday mapping used identically across AlarmKit (`Locale.Weekday`),
/// `UNCalendarNotificationTrigger` (`DateComponents.weekday`), and `AlarmEngine` firing checks.
/// `AlarmItem.repeatDays` stores Apple calendar weekday integers: `1 = Sunday, 2 = Monday, ..., 7 = Saturday`.
enum AlarmWeekdayMapper {
    static let validWeekdayRange = 1...7

    /// Returns validated, sorted Apple Calendar weekday integers (`1 = Sun ... 7 = Sat`).
    static func calendarWeekdays(from repeatDays: Set<Int>) -> [Int] {
        repeatDays.filter { validWeekdayRange.contains($0) }.sorted()
    }

    /// True if `alarm` is enabled and scheduled to fire on `date`'s weekday (or is a one-shot with empty `repeatDays`).
    static func isAlarmScheduled(_ alarm: AlarmItem, on date: Date) -> Bool {
        guard alarm.isEnabled else { return false }
        let days = calendarWeekdays(from: alarm.repeatDays)
        if days.isEmpty {
            return true // One-shot alarm (auto-disabled after firing/dismissal)
        }
        let weekday = Calendar.current.component(.weekday, from: date) // 1 = Sun ... 7 = Sat
        return days.contains(weekday)
    }

    /// Computes the exact next future `Date` (`> referenceDate + 5s`) for a one-shot alarm (`repeatDays.isEmpty`).
    static func nextFutureOneShotDate(hour: Int, minute: Int, after referenceDate: Date = Date()) -> Date? {
        let cal = Calendar.current
        let minFire = referenceDate.addingTimeInterval(5.0)
        for dayOffset in 0...1 {
            guard let candidateDay = cal.date(byAdding: .day, value: dayOffset, to: referenceDate) else { continue }
            var comps = cal.dateComponents([.year, .month, .day], from: candidateDay)
            comps.hour = hour
            comps.minute = minute
            comps.second = 0
            if let candidate = cal.date(from: comps), candidate > minFire {
                return candidate
            }
        }
        return nil
    }

    /// Computes the most recent valid firing `Date` at or before `referenceDate` using the canonical weekday mapping.
    /// Returns `nil` immediately if `alarm.isEnabled == false` or if the day is not in `alarm.repeatDays`.
    static func mostRecentValidTriggerDate(for alarm: AlarmItem, at referenceDate: Date = Date()) -> Date? {
        guard alarm.isEnabled else { return nil }
        let cal = Calendar.current
        let days = calendarWeekdays(from: alarm.repeatDays)

        for dayOffset in [0, -1] {
            guard let candidateDay = cal.date(byAdding: .day, value: dayOffset, to: referenceDate) else { continue }
            var comps = cal.dateComponents([.year, .month, .day], from: candidateDay)
            comps.hour = alarm.hour
            comps.minute = alarm.minute
            comps.second = 0

            guard let candidateDate = cal.date(from: comps), candidateDate <= referenceDate else { continue }

            if days.isEmpty {
                return candidateDate
            }
            let weekday = cal.component(.weekday, from: candidateDate) // 1 = Sun ... 7 = Sat
            if days.contains(weekday) {
                return candidateDate
            }
        }
        return nil
    }

    #if canImport(AlarmKit)
    @available(iOS 26.0, *)
    static func localeWeekdays(from repeatDays: Set<Int>) -> [Locale.Weekday] {
        calendarWeekdays(from: repeatDays).compactMap { raw in
            switch raw {
            case 1: return .sunday
            case 2: return .monday
            case 3: return .tuesday
            case 4: return .wednesday
            case 5: return .thursday
            case 6: return .friday
            case 7: return .saturday
            default: return nil
            }
        }
    }
    #endif
}

// MARK: - Centralized AlarmKit Bridge & Morning Alarm Scheduler (Single Owner of ALL AlarmManager.shared Operations)

struct AlarmKitHealthSnapshot: Equatable {
    let isAvailable: Bool
    let authorizationLabel: String
    let isAuthorized: Bool
    let isDenied: Bool
    let isNotDetermined: Bool
    let armedMorningCount: Int
    let armedMorningSummary: String
    let totalSystemDaemonCount: Int
    let lastSyncStatus: String
    let didRecoverAfterReinstall: Bool

    static let initial = AlarmKitHealthSnapshot(
        isAvailable: false,
        authorizationLabel: "Checking…",
        isAuthorized: false,
        isDenied: false,
        isNotDetermined: false,
        armedMorningCount: 0,
        armedMorningSummary: "0 armed",
        totalSystemDaemonCount: 0,
        lastSyncStatus: "Ready",
        didRecoverAfterReinstall: false
    )
}

struct EditorTestAlarmConfig: Codable {
    let testID: String
    let label: String
    let soundID: String
    let missionTypeRaw: String
    let repGoal: Int
    let stepGoal: Int
    let stepsTimeLimitSeconds: Int
    let qrGraceSeconds: Int
    let secondaryMissionEnabled: Bool
    let secondaryBarcodeValue: String?
    let secondaryBarcodeLabel: String?
    let brainGameModeRaw: String
    let reflexThresholdMs: Int
    let stage3Enabled: Bool
    let stage3TimeLimitSeconds: Int
    let stage3ChecklistItems: [String]
}

typealias AlarmScheduler = AlarmKitBridge

/// Routes 100% of iOS 26+ `AlarmManager.shared` scheduling, reconciliation, `iLoader` reinstall auto-recovery,
/// and cancellation through strictly isolated morning vs. work UUID registries.
@MainActor
final class AlarmKitBridge: ObservableObject {
    static let shared = AlarmKitBridge()

    struct WorkAlarmSpec {
        let taskID: String
        let title: String
        let startDate: Date
        let fireDate: Date
        let endDate: Date
        let isWorkSession: Bool
        let isCompleted: Bool
        let wasStarted: Bool
    }

    static let editorTestPrefix = "editor_test:"

    // Strictly separate persisted UUID registries (Morning vs Work vs 5s Editor Test)
    private static let morningIDMapKey = "morningAlarmKitIDsByAlarmID"
    private static let morningSignatureMapKey = "morningAlarmSignaturesByAlarmID"
    private static let workIDMapKey = "workAlarmKitIDsByTaskKey"
    private static let legacyMorningIDsKey = "com.patrik.dailyos.alarmkit.morningIDs"
    private static let legacyWorkIDMapKey = "com.patrik.dailyos.alarmkit.workIDMap"
    private static let activeEditorTestUUIDKey = "com.patrik.dailyos.alarmkit.editorTestUUID"
    private static let editorTestConfigPrefix = "com.patrik.dailyos.alarmkit.editorTestConfig."
    private static let lastSyncStatusKey = "lastAlarmKitSyncStatus"
    private static let installFingerprintKey = "com.patrik.dailyos.alarmkit.installFingerprint"

    @Published private(set) var lastSyncStatus: String
    @Published private(set) var healthSnapshot: AlarmKitHealthSnapshot = .initial
    @Published private(set) var activeEditorTestUUID: UUID?

    private var didRecoverAfterReinstallThisLaunch: Bool = false
    private var editorTestCleanupTask: Task<Void, Never>?

    private init() {
        self.lastSyncStatus = UserDefaults.standard.string(forKey: Self.lastSyncStatusKey) ?? "Not synced yet"
        if let rawTest = UserDefaults.standard.string(forKey: Self.activeEditorTestUUIDKey) {
            self.activeEditorTestUUID = UUID(uuidString: rawTest)
        }
        migrateLegacyRegistriesIfNeeded()
    }

    /// True on iOS 26+ when Apple's native `AlarmKit` framework is linked and available.
    static var isNativeAlarmKitActive: Bool {
        #if canImport(AlarmKit)
        if #available(iOS 26.0, *) {
            return true
        }
        #endif
        return false
    }

    // MARK: - Persisted UUID Registries (Strictly Isolated)

    /// Owned EXCLUSIVELY by Morning Alarms (`AlarmItem.id.uuidString -> AlarmKit UUID`).
    private var morningAlarmKitIDsByAlarmID: [String: UUID] {
        get {
            let raw = UserDefaults.standard.dictionary(forKey: Self.morningIDMapKey) as? [String: String] ?? [:]
            var result: [String: UUID] = [:]
            for (k, v) in raw {
                if let uuid = UUID(uuidString: v) { result[k] = uuid }
            }
            return result
        }
        set {
            UserDefaults.standard.set(newValue.mapValues(\.uuidString), forKey: Self.morningIDMapKey)
        }
    }

    private var morningAlarmSignaturesByAlarmID: [String: String] {
        get {
            UserDefaults.standard.dictionary(forKey: Self.morningSignatureMapKey) as? [String: String] ?? [:]
        }
        set {
            UserDefaults.standard.set(newValue, forKey: Self.morningSignatureMapKey)
        }
    }

    /// Owned EXCLUSIVELY by `FocusNudgeScheduler` Work-task escalations (`taskKey -> [AlarmKit UUID]`).
    private var workAlarmKitIDsByTaskKey: [String: [UUID]] {
        get {
            let raw = UserDefaults.standard.dictionary(forKey: Self.workIDMapKey) as? [String: [String]] ?? [:]
            var result: [String: [UUID]] = [:]
            for (k, vals) in raw {
                let uuids = vals.compactMap(UUID.init(uuidString:))
                if !uuids.isEmpty { result[k] = uuids }
            }
            return result
        }
        set {
            let encoded = newValue.mapValues { $0.map(\.uuidString) }
            UserDefaults.standard.set(encoded, forKey: Self.workIDMapKey)
        }
    }

    private func migrateLegacyRegistriesIfNeeded() {
        if let legacyMorning = UserDefaults.standard.stringArray(forKey: Self.legacyMorningIDsKey), !legacyMorning.isEmpty {
            var current = morningAlarmKitIDsByAlarmID
            for idStr in legacyMorning {
                if let uuid = UUID(uuidString: idStr), current[idStr] == nil {
                    current[idStr] = uuid
                }
            }
            morningAlarmKitIDsByAlarmID = current
            UserDefaults.standard.removeObject(forKey: Self.legacyMorningIDsKey)
        }
        if let legacyWork = UserDefaults.standard.dictionary(forKey: Self.legacyWorkIDMapKey) as? [String: String], !legacyWork.isEmpty {
            var current = workAlarmKitIDsByTaskKey
            for (k, v) in legacyWork {
                if let uuid = UUID(uuidString: v), current[k] == nil {
                    current[k] = [uuid]
                }
            }
            workAlarmKitIDsByTaskKey = current
            UserDefaults.standard.removeObject(forKey: Self.legacyWorkIDMapKey)
        }
    }

    private func recordSyncStatus(_ message: String) {
        lastSyncStatus = message
        UserDefaults.standard.set(message, forKey: Self.lastSyncStatusKey)
    }

    private func signature(for alarm: AlarmItem) -> String {
        let sortedDays = AlarmWeekdayMapper.calendarWeekdays(from: alarm.repeatDays).map(String.init).joined(separator: ",")
        return "\(alarm.hour):\(alarm.minute)|\(sortedDays)|\(alarm.soundscape.rawValue)|\(alarm.displayLabel)|\(alarm.isEnabled)"
    }

    // MARK: - iLoader 7-Day Sideloading Re-Install Fingerprint Detection

    private static func currentBinaryInstallFingerprint() -> String {
        let short = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "0"
        var mtimeStamp = "0"
        if let execURL = Bundle.main.executableURL,
           let attrs = try? FileManager.default.attributesOfItem(atPath: execURL.path),
           let modDate = attrs[.modificationDate] as? Date {
            mtimeStamp = String(Int64(modDate.timeIntervalSince1970))
        }
        return "\(short)-\(build)-\(mtimeStamp)"
    }

    /// Detects whenever DailyOS has been freshly re-signed / re-installed via `iLoader` (every 7 days).
    private func consumeFreshReinstallIfDetected() -> Bool {
        let current = Self.currentBinaryInstallFingerprint()
        let previous = UserDefaults.standard.string(forKey: Self.installFingerprintKey)
        if previous != current {
            UserDefaults.standard.set(current, forKey: Self.installFingerprintKey)
            return previous != nil
        }
        return false
    }

    // MARK: - Morning Alarm Verification, Repair & iLoader Auto-Recovery

    /// Backward-compatible entry point delegating to `verifyAndRepairMorningAlarms`.
    func reconcileMorningAlarms(enabledAlarms: [AlarmItem]) async {
        await verifyAndRepairMorningAlarms(alarms: enabledAlarms, forceFullRepair: false)
    }

    /// Queries the REAL live `AlarmManager.shared.alarms` from iOS (never trusting cached `UserDefaults` UUIDs alone),
    /// auto-recovers after `iLoader` 7-day reinstalls, preserves unchanged armed alarms without cancel/re-create churn,
    /// verifies `.wav` files in `Library/Sounds/` (with `.default` fallback), and strictly isolates Work-task UUIDs.
    func verifyAndRepairMorningAlarms(alarms: [AlarmItem], forceFullRepair: Bool = false) async {
        let reinstalled = consumeFreshReinstallIfDetected()
        let shouldForceRepair = forceFullRepair || reinstalled
        if reinstalled {
            didRecoverAfterReinstallThisLaunch = true
            WavFileSynthesizer.ensureCustomSoundsInstalled(forceRegenerate: true)
            morningAlarmSignaturesByAlarmID = [:]
        } else {
            WavFileSynthesizer.ensureCustomSoundsInstalled(forceRegenerate: false)
        }

        #if canImport(AlarmKit)
        if #available(iOS 26.0, *) {
            let manager = AlarmManager.shared
            let enabledAlarms = alarms.filter { $0.isEnabled }

            if manager.authorizationState == .notDetermined && !enabledAlarms.isEmpty {
                do {
                    _ = try await manager.requestAuthorization()
                } catch {
                    recordSyncStatus("Auth error: \(error.localizedDescription)")
                }
            }

            guard manager.authorizationState == .authorized else {
                let authMsg = manager.authorizationState == .denied
                    ? "AlarmKit permission denied in iOS Settings"
                    : "AlarmKit authorization not determined"
                recordSyncStatus(authMsg)
                _ = await refreshHealthSnapshot(usingAlarms: alarms)
                return
            }

            // 1. Query REAL live daemon alarms directly from iOS
            let systemAlarms: [Alarm]
            do {
                systemAlarms = try manager.alarms
            } catch {
                recordSyncStatus("Failed reading system alarms: \(error.localizedDescription)")
                _ = await refreshHealthSnapshot(usingAlarms: alarms)
                return
            }

            let systemByID = Dictionary(uniqueKeysWithValues: systemAlarms.map { ($0.id, $0) })
            let validWorkUUIDs = Set(workAlarmKitIDsByTaskKey.values.flatMap { $0 })
            let protectedTestUUID = activeEditorTestUUID
            let enabledKeySet = Set(enabledAlarms.map { $0.id.uuidString })

            var morningMap = morningAlarmKitIDsByAlarmID
            var sigMap = morningAlarmSignaturesByAlarmID

            // 2. Cancel ONLY disabled/deleted morning alarms owned by our morning registry
            for (alarmKey, registeredUUID) in morningMap where !enabledKeySet.contains(alarmKey) {
                try? manager.cancel(id: registeredUUID)
                try? manager.stop(id: registeredUUID)
                morningMap.removeValue(forKey: alarmKey)
                sigMap.removeValue(forKey: alarmKey)
            }

            // 3. Cancel unknown orphan daemon alarms ONLY if they do NOT belong to any enabled morning alarm,
            //    any active Work-task alarm, or the active 5s Editor test alarm.
            let knownEnabledMorningUUIDs = Set(morningMap.values).union(Set(enabledAlarms.map(\.id)))
            for sysAlarm in systemAlarms {
                let isKnownMorning = knownEnabledMorningUUIDs.contains(sysAlarm.id)
                let isKnownWork = validWorkUUIDs.contains(sysAlarm.id)
                let isTest = (protectedTestUUID == sysAlarm.id)
                if !isKnownMorning && !isKnownWork && !isTest {
                    try? manager.cancel(id: sysAlarm.id)
                }
            }

            // 4. Verify & repair EVERY enabled morning alarm (avoid cancel/re-create churn if already healthy!)
            let now = Date()
            var repairedCount = 0
            var untouchedCount = 0
            var lastErrorMessage: String? = nil

            for alarm in enabledAlarms {
                let alarmKey = alarm.id.uuidString
                let expectedSig = signature(for: alarm)

                // Verify .wav file exists and is non-empty (> 44 bytes); regenerate automatically if missing!
                let soundURL = WavFileSynthesizer.librarySoundsDirectory.appendingPathComponent(alarm.soundscape.fileName)
                let soundWasMissing = !WavFileSynthesizer.isValidNonEmptyWav(at: soundURL)
                let verifiedSoundName = WavFileSynthesizer.verifyOrRegenerateSoundscapeWav(
                    for: alarm.soundscape,
                    force: shouldForceRepair || soundWasMissing
                )

                // Check if registered UUID is ALREADY live & armed in iOS's daemon with the exact same signature
                if !shouldForceRepair,
                   !soundWasMissing,
                   let registeredUUID = morningMap[alarmKey],
                   sigMap[alarmKey] == expectedSig,
                   let liveSystemAlarm = systemByID[registeredUUID],
                   isAlarmActiveInDaemon(liveSystemAlarm) {
                    untouchedCount += 1
                    continue
                }

                // Needs (re-)scheduling: build deterministic schedule first BEFORE cancelling old entry
                let weekdays = AlarmWeekdayMapper.localeWeekdays(from: alarm.repeatDays)
                let schedule: Alarm.Schedule
                if !weekdays.isEmpty {
                    let time = Alarm.Schedule.Relative.Time(hour: alarm.hour, minute: alarm.minute)
                    schedule = .relative(.init(time: time, repeats: .weekly(weekdays)))
                } else {
                    guard let nextFireDate = AlarmWeekdayMapper.nextFutureOneShotDate(
                        hour: alarm.hour,
                        minute: alarm.minute,
                        after: now
                    ) else {
                        lastErrorMessage = "Could not compute future fire time for \(alarm.formattedTime)"
                        continue
                    }
                    schedule = .fixed(nextFireDate)
                }

                // Cancel prior daemon entry for this alarm ONLY right before replacing it
                if let priorUUID = morningMap[alarmKey] {
                    try? manager.cancel(id: priorUUID)
                }
                if systemByID[alarm.id] != nil {
                    try? manager.cancel(id: alarm.id)
                }

                let handoffIntent = OpenMorningAlarmIntent(alarmID: alarmKey)
                let alert = AlarmPresentation.Alert(
                    title: LocalizedStringResource(stringLiteral: alarm.displayLabel),
                    stopButton: AlarmButton(text: "Start Challenge", textColor: .white, systemImageName: "sun.max.fill"),
                    secondaryButton: AlarmButton(text: "Wake Up", textColor: .white, systemImageName: "alarm.waves.left.and.right.fill"),
                    secondaryButtonBehavior: .custom
                )
                let attributes = AlarmAttributes(
                    presentation: AlarmPresentation(alert: alert),
                    metadata: DailyOSAlarmMetadata(),
                    tintColor: .orange
                )

                let targetUUID = alarm.id
                let scheduledOK = await scheduleMorningWithSoundFallback(
                    manager: manager,
                    id: targetUUID,
                    schedule: schedule,
                    attributes: attributes,
                    intent: handoffIntent,
                    verifiedSoundName: verifiedSoundName,
                    errorCapture: &lastErrorMessage
                )

                if scheduledOK {
                    morningMap[alarmKey] = targetUUID
                    sigMap[alarmKey] = expectedSig
                    repairedCount += 1
                }
            }

            morningAlarmKitIDsByAlarmID = morningMap
            morningAlarmSignaturesByAlarmID = sigMap

            let timeTag = Self.shortNowTimestamp()
            if let err = lastErrorMessage {
                recordSyncStatus("Partial error (\(timeTag)): \(err)")
            } else if enabledAlarms.isEmpty {
                recordSyncStatus("Synced \(timeTag) • 0 enabled alarms")
            } else if reinstalled {
                recordSyncStatus("Auto-repaired after reinstall (\(timeTag)) • \(repairedCount) armed")
            } else if repairedCount > 0 {
                recordSyncStatus("Armed \(repairedCount) / verified \(untouchedCount) (\(timeTag))")
            } else {
                recordSyncStatus("Verified \(untouchedCount) armed (\(timeTag))")
            }

            _ = await refreshHealthSnapshot(usingAlarms: alarms)
        }
        #endif
    }

    #if canImport(AlarmKit)
    @available(iOS 26.0, *)
    private func isAlarmActiveInDaemon(_ alarm: Alarm) -> Bool {
        switch alarm.state {
        case .scheduled, .alerting:
            return true
        default:
            return false
        }
    }

    @available(iOS 26.0, *)
    private func scheduleMorningWithSoundFallback(
        manager: AlarmManager,
        id: UUID,
        schedule: Alarm.Schedule,
        attributes: AlarmAttributes<DailyOSAlarmMetadata>,
        intent: OpenMorningAlarmIntent,
        verifiedSoundName: String?,
        errorCapture: inout String?
    ) async -> Bool {
        if let soundName = verifiedSoundName {
            let customConfig = AlarmManager.AlarmConfiguration(
                countdownDuration: nil,
                schedule: schedule,
                attributes: attributes,
                stopIntent: intent,
                secondaryIntent: intent,
                sound: .named(soundName)
            )
            do {
                _ = try await manager.schedule(id: id, configuration: customConfig)
                return true
            } catch {
                print("[AlarmKitBridge] Custom sound '\(soundName)' schedule failed (\(error.localizedDescription)) — retrying with .default")
            }
        }

        let defaultConfig = AlarmManager.AlarmConfiguration(
            countdownDuration: nil,
            schedule: schedule,
            attributes: attributes,
            stopIntent: intent,
            secondaryIntent: intent,
            sound: .default
        )
        do {
            _ = try await manager.schedule(id: id, configuration: defaultConfig)
            return true
        } catch {
            errorCapture = error.localizedDescription
            print("[AlarmKitBridge] Morning alarm schedule FAILED: \(error.localizedDescription)")
            return false
        }
    }
    #endif

    /// Completely removes a morning alarm from iOS's AlarmKit daemon (used on toggle OFF, delete, edit, or one-shot completion).
    func cancelMorningAlarm(id: UUID) {
        let key = id.uuidString
        let registeredUUID = morningAlarmKitIDsByAlarmID[key] ?? id
        #if canImport(AlarmKit)
        if #available(iOS 26.0, *) {
            try? AlarmManager.shared.cancel(id: registeredUUID)
            try? AlarmManager.shared.stop(id: registeredUUID)
            if registeredUUID != id {
                try? AlarmManager.shared.cancel(id: id)
                try? AlarmManager.shared.stop(id: id)
            }
        }
        #endif
        var map = morningAlarmKitIDsByAlarmID
        map.removeValue(forKey: key)
        morningAlarmKitIDsByAlarmID = map
        var sigs = morningAlarmSignaturesByAlarmID
        sigs.removeValue(forKey: key)
        morningAlarmSignaturesByAlarmID = sigs
    }

    /// Stops an actively alerting repeating morning alarm without deleting tomorrow's repeat.
    func stopMorningAlarmIfAlerting(id: UUID) {
        let registeredUUID = morningAlarmKitIDsByAlarmID[id.uuidString] ?? id
        #if canImport(AlarmKit)
        if #available(iOS 26.0, *) {
            try? AlarmManager.shared.stop(id: registeredUUID)
        }
        #endif
    }

    /// Post-completion re-arm check for repeating morning alarms: calls `stop(id:)` (NEVER `cancel(id:)`),
    /// then queries live `AlarmManager.shared.alarms` to guarantee tomorrow's weekly repeat remains `.scheduled`.
    func stopMorningAlarmAndVerifyRepeat(for alarm: AlarmItem) async {
        stopMorningAlarmIfAlerting(id: alarm.id)
        #if canImport(AlarmKit)
        if #available(iOS 26.0, *) {
            guard alarm.isEnabled, !AlarmWeekdayMapper.calendarWeekdays(from: alarm.repeatDays).isEmpty else {
                return
            }
            let registeredUUID = morningAlarmKitIDsByAlarmID[alarm.id.uuidString] ?? alarm.id
            let daemonAlarms = (try? AlarmManager.shared.alarms) ?? []
            let stillScheduled = daemonAlarms.contains { $0.id == registeredUUID && isAlarmActiveInDaemon($0) }
            if !stillScheduled {
                await verifyAndRepairMorningAlarms(
                    alarms: SharedModelContainer.shared.fetchAlarms(),
                    forceFullRepair: false
                )
            } else {
                _ = await refreshHealthSnapshot()
            }
        }
        #endif
    }

    // MARK: - 5-Second Native AlarmKit Editor Test Alarm

    func scheduleFiveSecondTestAlarm(config: EditorTestAlarmConfig) async -> Result<UUID, Error> {
        #if canImport(AlarmKit)
        if #available(iOS 26.0, *) {
            let manager = AlarmManager.shared
            if manager.authorizationState == .notDetermined {
                do {
                    _ = try await manager.requestAuthorization()
                } catch {
                    return .failure(error)
                }
            }
            guard manager.authorizationState == .authorized else {
                let err = NSError(
                    domain: "DailyOSAlarmKit",
                    code: 403,
                    userInfo: [NSLocalizedDescriptionKey: "AlarmKit permission denied. Enable Alarms in iOS Settings."]
                )
                return .failure(err)
            }

            cancelFiveSecondTestAlarm()

            let soundscape = AlarmSoundscape.resolve(legacyOrID: config.soundID)
            let verifiedSound = WavFileSynthesizer.verifyOrRegenerateSoundscapeWav(for: soundscape, force: false)
            let testUUID = UUID()
            let updatedConfig = EditorTestAlarmConfig(
                testID: testUUID.uuidString,
                label: config.label.isEmpty ? "5s Native Test" : config.label,
                soundID: soundscape.rawValue,
                missionTypeRaw: config.missionTypeRaw,
                repGoal: config.repGoal,
                stepGoal: config.stepGoal,
                stepsTimeLimitSeconds: config.stepsTimeLimitSeconds,
                qrGraceSeconds: config.qrGraceSeconds,
                secondaryMissionEnabled: config.secondaryMissionEnabled,
                secondaryBarcodeValue: config.secondaryBarcodeValue,
                secondaryBarcodeLabel: config.secondaryBarcodeLabel,
                brainGameModeRaw: config.brainGameModeRaw,
                reflexThresholdMs: config.reflexThresholdMs,
                stage3Enabled: config.stage3Enabled,
                stage3TimeLimitSeconds: config.stage3TimeLimitSeconds,
                stage3ChecklistItems: config.stage3ChecklistItems
            )
            if let data = try? JSONEncoder().encode(updatedConfig) {
                UserDefaults.standard.set(data, forKey: Self.editorTestConfigPrefix + testUUID.uuidString)
            }
            activeEditorTestUUID = testUUID
            UserDefaults.standard.set(testUUID.uuidString, forKey: Self.activeEditorTestUUIDKey)

            let fireDate = Date().addingTimeInterval(5.0)
            let intent = OpenMorningAlarmIntent(alarmID: Self.editorTestPrefix + testUUID.uuidString)
            let alert = AlarmPresentation.Alert(
                title: LocalizedStringResource(stringLiteral: updatedConfig.label),
                stopButton: AlarmButton(text: "Start Challenge", textColor: .white, systemImageName: "sun.max.fill"),
                secondaryButton: AlarmButton(text: "Wake Up", textColor: .white, systemImageName: "alarm.waves.left.and.right.fill"),
                secondaryButtonBehavior: .custom
            )
            let attributes = AlarmAttributes(
                presentation: AlarmPresentation(alert: alert),
                metadata: DailyOSAlarmMetadata(),
                tintColor: .orange
            )

            var errorMsg: String? = nil
            let ok = await scheduleMorningWithSoundFallback(
                manager: manager,
                id: testUUID,
                schedule: .fixed(fireDate),
                attributes: attributes,
                intent: intent,
                verifiedSoundName: verifiedSound,
                errorCapture: &errorMsg
            )

            if ok {
                // Auto-cleanup task so test UUID can NEVER linger as a ghost alarm
                editorTestCleanupTask?.cancel()
                editorTestCleanupTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 65_000_000_000)
                    guard let self, self.activeEditorTestUUID == testUUID else { return }
                    self.cleanupEditorTestAlarm(testID: testUUID.uuidString)
                }
                return .success(testUUID)
            } else {
                cleanupEditorTestAlarm(testID: testUUID.uuidString)
                let err = NSError(
                    domain: "DailyOSAlarmKit",
                    code: 500,
                    userInfo: [NSLocalizedDescriptionKey: errorMsg ?? "Could not schedule 5s test alarm."]
                )
                return .failure(err)
            }
        }
        #endif
        return .failure(NSError(
            domain: "DailyOSAlarmKit",
            code: 501,
            userInfo: [NSLocalizedDescriptionKey: "Native AlarmKit requires iOS 26+."]
        ))
    }

    func cancelFiveSecondTestAlarm() {
        editorTestCleanupTask?.cancel()
        editorTestCleanupTask = nil
        if let uuid = activeEditorTestUUID {
            cleanupEditorTestAlarm(testID: uuid.uuidString)
        }
    }

    func consumeEditorTestConfig(testID: String) -> EditorTestAlarmConfig? {
        let key = Self.editorTestConfigPrefix + testID
        let data = UserDefaults.standard.data(forKey: key)
        cleanupEditorTestAlarm(testID: testID)
        guard let data else { return nil }
        return try? JSONDecoder().decode(EditorTestAlarmConfig.self, from: data)
    }

    func cleanupEditorTestAlarm(testID: String) {
        UserDefaults.standard.removeObject(forKey: Self.editorTestConfigPrefix + testID)
        if let uuid = UUID(uuidString: testID) {
            #if canImport(AlarmKit)
            if #available(iOS 26.0, *) {
                try? AlarmManager.shared.stop(id: uuid)
                try? AlarmManager.shared.cancel(id: uuid)
            }
            #endif
            if activeEditorTestUUID == uuid {
                activeEditorTestUUID = nil
                UserDefaults.standard.removeObject(forKey: Self.activeEditorTestUUIDKey)
            }
        }
    }

    // MARK: - Live Settings Diagnostic Health Snapshot

    @discardableResult
    func refreshHealthSnapshot(usingAlarms providedAlarms: [AlarmItem]? = nil) async -> AlarmKitHealthSnapshot {
        #if canImport(AlarmKit)
        if #available(iOS 26.0, *) {
            let manager = AlarmManager.shared
            let state = manager.authorizationState
            let authLabel: String
            switch state {
            case .authorized: authLabel = "Authorized"
            case .denied: authLabel = "Denied"
            case .notDetermined: authLabel = "Not Determined"
            @unknown default: authLabel = "Unknown"
            }

            let daemonAlarms = (try? manager.alarms) ?? []
            let activeDaemonIDs = Set(daemonAlarms.filter { isAlarmActiveInDaemon($0) }.map(\.id))
            let alarms = providedAlarms ?? SharedModelContainer.shared.fetchAlarms()
            let morningMap = morningAlarmKitIDsByAlarmID

            var armedTimes: [String] = []
            for alarm in alarms where alarm.isEnabled {
                let registeredUUID = morningMap[alarm.id.uuidString] ?? alarm.id
                if activeDaemonIDs.contains(registeredUUID) {
                    armedTimes.append(alarm.formattedTime)
                }
            }
            armedTimes.sort()

            let summary: String
            if armedTimes.isEmpty {
                summary = "0 armed"
            } else {
                summary = "\(armedTimes.count) armed • \(armedTimes.joined(separator: ", "))"
            }

            let snap = AlarmKitHealthSnapshot(
                isAvailable: true,
                authorizationLabel: authLabel,
                isAuthorized: state == .authorized,
                isDenied: state == .denied,
                isNotDetermined: state == .notDetermined,
                armedMorningCount: armedTimes.count,
                armedMorningSummary: summary,
                totalSystemDaemonCount: daemonAlarms.count,
                lastSyncStatus: lastSyncStatus,
                didRecoverAfterReinstall: didRecoverAfterReinstallThisLaunch
            )
            healthSnapshot = snap
            return snap
        }
        #endif
        let unavailable = AlarmKitHealthSnapshot(
            isAvailable: false,
            authorizationLabel: "Requires iOS 26+",
            isAuthorized: false,
            isDenied: false,
            isNotDetermined: false,
            armedMorningCount: 0,
            armedMorningSummary: "Fallback Mode",
            totalSystemDaemonCount: 0,
            lastSyncStatus: lastSyncStatus,
            didRecoverAfterReinstall: false
        )
        healthSnapshot = unavailable
        return unavailable
    }

    func requestAuthorizationFromSettings() async -> Bool {
        #if canImport(AlarmKit)
        if #available(iOS 26.0, *) {
            let manager = AlarmManager.shared
            if manager.authorizationState == .notDetermined {
                do {
                    let result = try await manager.requestAuthorization()
                    if result == .authorized {
                        await verifyAndRepairMorningAlarms(alarms: SharedModelContainer.shared.fetchAlarms(), forceFullRepair: true)
                    } else {
                        _ = await refreshHealthSnapshot()
                    }
                    return result == .authorized
                } catch {
                    recordSyncStatus("Auth error: \(error.localizedDescription)")
                    _ = await refreshHealthSnapshot()
                    return false
                }
            }
            _ = await refreshHealthSnapshot()
            return manager.authorizationState == .authorized
        }
        #endif
        return false
    }

    // MARK: - Work Task Escalation Reconciliation (STRICTLY Isolated from Morning Alarm UUIDs!)

    func reconcileWorkEscalation(soonestTask: WorkAlarmSpec?, enabledMorningAlarmIDs: Set<UUID>) async {
        await reconcileWorkEscalations(
            tasks: soonestTask.map { [$0] } ?? [],
            enabledMorningAlarmIDs: enabledMorningAlarmIDs
        )
    }

    /// Reconciles daytime Work `AlarmKit` alerts across ALL qualifying imminent un-started Work tasks today.
    /// STRICT ISOLATION: ONLY reads/cancels UUIDs from `workAlarmKitIDsByTaskKey` — NEVER touches morning or test alarms!
    func reconcileWorkEscalations(tasks: [WorkAlarmSpec], enabledMorningAlarmIDs: Set<UUID>) async {
        #if canImport(AlarmKit)
        if #available(iOS 26.0, *) {
            let manager = AlarmManager.shared
            let now = Date()
            let cal = Calendar.current

            let qualifying = tasks.filter { spec in
                spec.isWorkSession
                && !spec.isCompleted
                && !spec.wasStarted
                && spec.fireDate > now.addingTimeInterval(10.0)
                && spec.fireDate < spec.endDate
                && cal.isDateInToday(spec.startDate)
                && cal.isDateInToday(spec.fireDate)
            }
            let qualifyingByKey = Dictionary(uniqueKeysWithValues: qualifying.map { ($0.taskID, $0) })

            // Protect morning & test UUIDs unconditionally (Work reconciliation NEVER cancels them!)
            let protectedMorningUUIDs = Set(morningAlarmKitIDsByAlarmID.values).union(enabledMorningAlarmIDs)
            var existingMap = workAlarmKitIDsByTaskKey

            // 1. Cancel ONLY stale Work-task UUIDs owned by `workAlarmKitIDsByTaskKey`
            for (oldKey, oldUUIDs) in existingMap where qualifyingByKey[oldKey] == nil {
                for uuid in oldUUIDs where !protectedMorningUUIDs.contains(uuid) && uuid != activeEditorTestUUID {
                    try? manager.cancel(id: uuid)
                }
                existingMap.removeValue(forKey: oldKey)
            }

            guard manager.authorizationState == .authorized else {
                workAlarmKitIDsByTaskKey = [:]
                return
            }

            // 2. Schedule or refresh each qualifying Work task with its own scoped UUID & StartWorkSessionIntent
            var updatedMap: [String: [UUID]] = [:]
            for spec in qualifying.prefix(4) {
                if let priorUUIDs = existingMap[spec.taskID] {
                    for priorUUID in priorUUIDs where !protectedMorningUUIDs.contains(priorUUID) {
                        try? manager.cancel(id: priorUUID)
                    }
                }
                let newUUID = UUID()
                updatedMap[spec.taskID] = [newUUID]
                workAlarmKitIDsByTaskKey = updatedMap

                let alert = AlarmPresentation.Alert(
                    title: LocalizedStringResource(stringLiteral: spec.title),
                    stopButton: AlarmButton(text: "Start Work", textColor: .white, systemImageName: "play.fill")
                )
                let attributes = AlarmAttributes(
                    presentation: AlarmPresentation(alert: alert),
                    metadata: DailyOSAlarmMetadata(),
                    tintColor: .indigo
                )
                let config = AlarmManager.AlarmConfiguration(
                    countdownDuration: nil,
                    schedule: .fixed(spec.fireDate),
                    attributes: attributes,
                    stopIntent: StartWorkSessionIntent(taskID: spec.taskID),
                    secondaryIntent: nil,
                    sound: .default
                )
                do {
                    _ = try await manager.schedule(id: newUUID, configuration: config)
                } catch {
                    updatedMap.removeValue(forKey: spec.taskID)
                    workAlarmKitIDsByTaskKey = updatedMap
                    print("[AlarmKitBridge] Work escalation schedule notice: \(error.localizedDescription)")
                }
            }
            workAlarmKitIDsByTaskKey = updatedMap
        }
        #endif
    }

    func cancelWorkAlarm(taskID: String) {
        var map = workAlarmKitIDsByTaskKey
        guard let uuids = map.removeValue(forKey: taskID) else { return }
        workAlarmKitIDsByTaskKey = map
        let protectedMorning = Set(morningAlarmKitIDsByAlarmID.values)
        #if canImport(AlarmKit)
        if #available(iOS 26.0, *) {
            for uuid in uuids where !protectedMorning.contains(uuid) {
                try? AlarmManager.shared.cancel(id: uuid)
                try? AlarmManager.shared.stop(id: uuid)
            }
        }
        #endif
    }

    func cancelAllWorkAlarms() {
        let uuids = workAlarmKitIDsByTaskKey.values.flatMap { $0 }
        workAlarmKitIDsByTaskKey = [:]
        let protectedMorning = Set(morningAlarmKitIDsByAlarmID.values)
        #if canImport(AlarmKit)
        if #available(iOS 26.0, *) {
            for uuid in uuids where !protectedMorning.contains(uuid) {
                try? AlarmManager.shared.cancel(id: uuid)
                try? AlarmManager.shared.stop(id: uuid)
            }
        }
        #endif
    }

    // MARK: - One-Tap Settings Safety Nuke ("Clear Ghost System Alarms")

    /// Cancels 100% of iOS daemon AlarmKit alarms + all pending/delivered wake alarm notifications,
    /// then immediately re-syncs ONLY currently enabled morning alarms and valid today Work tasks.
    func clearAllGhostSystemAlarms() async -> Int {
        var clearedIDs = Set<UUID>()
        #if canImport(AlarmKit)
        if #available(iOS 26.0, *) {
            let manager = AlarmManager.shared
            let daemonAlarms = (try? manager.alarms) ?? []
            for sysAlarm in daemonAlarms {
                clearedIDs.insert(sysAlarm.id)
            }
            clearedIDs.formUnion(morningAlarmKitIDsByAlarmID.values)
            clearedIDs.formUnion(workAlarmKitIDsByTaskKey.values.flatMap { $0 })
            if let testUUID = activeEditorTestUUID {
                clearedIDs.insert(testUUID)
            }
            for id in clearedIDs {
                try? manager.cancel(id: id)
                try? manager.stop(id: id)
            }
        }
        #endif
        morningAlarmKitIDsByAlarmID = [:]
        morningAlarmSignaturesByAlarmID = [:]
        workAlarmKitIDsByTaskKey = [:]
        cancelFiveSecondTestAlarm()

        let clearedNotifCount = await NotificationScheduler.shared.cancelAllWakeAlarmNotifications()
        let alarms = SharedModelContainer.shared.fetchAlarms()
        await verifyAndRepairMorningAlarms(alarms: alarms, forceFullRepair: true)
        await NotificationScheduler.shared.rescheduleAll()
        FocusNudgeScheduler.shared.rescheduleFromStore()

        return clearedIDs.count > 0 ? clearedIDs.count : clearedNotifCount
    }

    private static func shortNowTimestamp() -> String {
        let f = DateFormatter()
        f.calendar = ISOWeekCalendar.current
        f.timeZone = TimeZone.current
        f.dateFormat = "HH:mm:ss"
        return f.string(from: Date())
    }
}

struct QueuedNotificationSummary: Identifiable {
    let id: String
    let title: String
    let subtitle: String
    let fireDate: Date
    let isAlarmBurst: Bool
}

@MainActor
final class NotificationScheduler: ObservableObject {
    static let shared = NotificationScheduler()

    static let maxPendingLimit: Int = 64
    static let alarmBurstCount: Int = 20
    static let alarmBurstSpacingSeconds: TimeInterval = 5.0
    static let focusCascadeCount: Int = 36

    static let habitCategoryIdentifier = "HABIT_REMINDER_CATEGORY"
    static let alarmCategoryIdentifier = "ALARM_BURST_CATEGORY"
    static let focusTaskAlarmCategoryIdentifier = "FOCUS_TASK_ALARM_CATEGORY"
    static let actionMarkDoneIdentifier = "ACTION_MARK_DONE"
    static let actionSnooze15mIdentifier = "ACTION_SNOOZE_15M"

    @Published private(set) var authorizationStatus: UNAuthorizationStatus = .notDetermined
    @Published private(set) var totalPendingCount: Int = 0
    @Published private(set) var pendingHabitCount: Int = 0
    @Published private(set) var pendingAlarmBurstCount: Int = 0
    @Published private(set) var queuedSummaries: [QueuedNotificationSummary] = []

    private let center = UNUserNotificationCenter.current()

    private init() {
        registerNotificationCategories()
        Task {
            await refreshAuthorizationStatus()
        }
    }

    // MARK: - Setup & Permissions

    func registerNotificationCategories() {
        let markDoneAction = UNNotificationAction(
            identifier: Self.actionMarkDoneIdentifier,
            title: "Mark Done",
            options: []
        )
        let snoozeAction = UNNotificationAction(
            identifier: Self.actionSnooze15mIdentifier,
            title: "Snooze 15m",
            options: []
        )

        let habitCategory = UNNotificationCategory(
            identifier: Self.habitCategoryIdentifier,
            actions: [markDoneAction, snoozeAction],
            intentIdentifiers: [],
            options: [.customDismissAction]
        )

        let alarmCategory = UNNotificationCategory(
            identifier: Self.alarmCategoryIdentifier,
            actions: [],
            intentIdentifiers: [],
            options: [.customDismissAction]
        )

        // Registered with .customDismissAction so iOS reports UNNotificationDismissActionIdentifier
        // if the user swipes/clears a Focus Task Alarm notification to dodge it!
        let focusTaskAlarmCategory = UNNotificationCategory(
            identifier: Self.focusTaskAlarmCategoryIdentifier,
            actions: [],
            intentIdentifiers: [],
            options: [.customDismissAction]
        )

        center.setNotificationCategories([habitCategory, alarmCategory, focusTaskAlarmCategory])
    }

    func requestAuthorizationIfNeeded() async -> Bool {
        WavFileSynthesizer.ensureCustomSoundsInstalled()
        do {
            let granted = try await center.requestAuthorization(options: [.alert, .sound, .badge])
            await refreshAuthorizationStatus()
            if granted {
                await rescheduleAll()
            }
            return granted
        } catch {
            print("[NotificationScheduler] Authorization error: \(error.localizedDescription)")
            await refreshAuthorizationStatus()
            return false
        }
    }

    func refreshAuthorizationStatus() async {
        let settings = await center.notificationSettings()
        authorizationStatus = settings.authorizationStatus
    }

    // MARK: - Focus Task Alarm Anti-Force-Close Cascade & Evasion Burst

    /// Schedules a dense cascade of `.timeSensitive` local notifications (spaced every 6s)
    /// so force-closing or backgrounding DailyOS during an active Task Check-In Alarm cannot silence alerts.
    func scheduleFocusTaskAlarmCascade(
        taskID: String,
        taskTitle: String,
        taskNotes: String,
        taskSource: String,
        isEvasionBurst: Bool
    ) {
        WavFileSynthesizer.ensureCustomSoundsInstalled()
        cancelFocusTaskAlarmCascade()

        let count = isEvasionBurst ? 24 : Self.focusCascadeCount
        let spacing: TimeInterval = isEvasionBurst ? 5.0 : 6.0

        for idx in 0..<count {
            let fireDelay: TimeInterval
            if isEvasionBurst {
                fireDelay = idx == 0 ? 1.0 : TimeInterval(idx) * spacing
            } else {
                fireDelay = TimeInterval(idx + 1) * spacing
            }

            let content = UNMutableNotificationContent()
            if isEvasionBurst {
                content.title = "Photo check-in"
                content.body = taskTitle
            } else {
                content.title = "Photo check-in"
                content.body = taskTitle
            }
            content.categoryIdentifier = Self.focusTaskAlarmCategoryIdentifier
            content.interruptionLevel = .timeSensitive
            content.sound = UNNotificationSound(named: UNNotificationSoundName("focus_warning.wav"))
            content.userInfo = [
                "type": "focus_task_alarm",
                "taskID": taskID,
                "taskTitle": taskTitle,
                "taskNotes": taskNotes,
                "taskSource": taskSource,
                "evasionBurst": isEvasionBurst
            ]

            let trigger = UNTimeIntervalNotificationTrigger(timeInterval: max(1.0, fireDelay), repeats: false)
            let requestID = "focus_cascade_\(idx)"
            let request = UNNotificationRequest(identifier: requestID, content: content, trigger: trigger)
            center.add(request)
        }
    }

    /// Pre-schedules a cascade starting exactly when an upcoming check-in deadline expires.
    func scheduleUpcomingCheckInDeadlineCascade(
        deadlineDate: Date,
        taskID: String,
        taskTitle: String,
        taskNotes: String,
        taskSource: String
    ) {
        WavFileSynthesizer.ensureCustomSoundsInstalled()
        cancelFocusTaskAlarmCascade()

        let baseDelay = deadlineDate.timeIntervalSinceNow
        guard baseDelay > 1.0 else {
            scheduleFocusTaskAlarmCascade(
                taskID: taskID,
                taskTitle: taskTitle,
                taskNotes: taskNotes,
                taskSource: taskSource,
                isEvasionBurst: false
            )
            return
        }

        // Schedule 20 alerts starting at the exact check-in deadline, spaced 6s apart
        for idx in 0..<20 {
            let fireDelay = baseDelay + TimeInterval(idx) * 6.0
            let content = UNMutableNotificationContent()
            content.title = "Photo check-in"
            content.body = taskTitle
            content.categoryIdentifier = Self.focusTaskAlarmCategoryIdentifier
            content.interruptionLevel = .timeSensitive
            content.sound = UNNotificationSound(named: UNNotificationSoundName("focus_warning.wav"))
            content.userInfo = [
                "type": "focus_task_alarm",
                "taskID": taskID,
                "taskTitle": taskTitle,
                "taskNotes": taskNotes,
                "taskSource": taskSource
            ]

            let trigger = UNTimeIntervalNotificationTrigger(timeInterval: fireDelay, repeats: false)
            let request = UNNotificationRequest(identifier: "focus_cascade_\(idx)", content: content, trigger: trigger)
            center.add(request)
        }
    }

    /// Cancels all pending & delivered focus task alarm cascade notifications (only called once proof is verified).
    func cancelFocusTaskAlarmCascade() {
        let ids = (0..<Self.focusCascadeCount).map { "focus_cascade_\($0)" }
        center.removePendingNotificationRequests(withIdentifiers: ids)
        center.removeDeliveredNotifications(withIdentifiers: ids)
    }

    // MARK: - Master 64-Notification Queue Scheduler

    func rescheduleAll() async {
        WavFileSynthesizer.ensureCustomSoundsInstalled()
        await refreshAuthorizationStatus()

        let alarms = SharedModelContainer.shared.fetchAlarms()
        let habits = SharedModelContainer.shared.fetchHabits()

        // Preserve independently managed notifications (Focus cascades, Notification Studio, Photo Proof, Focus Nudges)
        let preservedPrefixes = [
            "focus_cascade_",
            DailyNotificationManager.requestIdentifierPrefix,
            PhotoProofScheduler.identifierPrefix,
            "focus_nudge_"
        ]
        let existing = await center.pendingNotificationRequests()
        let preservedCount = existing.filter { req in
            preservedPrefixes.contains { req.identifier.hasPrefix($0) }
        }.count
        let toRemove = existing
            .map(\.identifier)
            .filter { id in !preservedPrefixes.contains { id.hasPrefix($0) } || id.hasPrefix("bedtime_lockin_") }
        if !toRemove.isEmpty {
            center.removePendingNotificationRequests(withIdentifiers: toRemove)
        }
        // Explicitly purge any legacy delivered bedtime/wind-down notifications from prior builds
        let deliveredNow = await center.deliveredNotifications()
        let legacyBedtimeIDs = deliveredNow
            .map(\.request.identifier)
            .filter { $0.hasPrefix("bedtime_lockin_") }
        if !legacyBedtimeIDs.isEmpty {
            center.removeDeliveredNotifications(withIdentifiers: legacyBedtimeIDs)
        }

        let now = Date()
        var totalScheduled = preservedCount
        var alarmBurstScheduled = 0
        var habitScheduled = 0
        var summaries: [QueuedNotificationSummary] = []

        // 1. Pure Native AlarmKit on iOS 26+ (ZERO UNUserNotificationCenter morning alarm notifications!)
        let enabledAlarms = alarms.filter { $0.isEnabled }
        if AlarmKitBridge.isNativeAlarmKitActive {
            // Actively purge any leftover legacy pending & delivered `alarm_*` notifications (leaving daily_notif_* & focus_* untouched)
            _ = await cancelAllWakeAlarmNotifications()
            await AlarmKitBridge.shared.verifyAndRepairMorningAlarms(alarms: alarms)
        } else {
            // Pre-iOS 26 fallback ONLY: UNCalendarNotificationTrigger morning wake bursts
            let alarmBudgetCap = max(totalScheduled, min(Self.maxPendingLimit - 12, totalScheduled + 30))

            for alarm in enabledAlarms {
                guard alarm.isEnabled, totalScheduled < alarmBudgetCap else { continue }

                let soundFileName = WavFileSynthesizer.ensureSoundscapeWavInstalled(for: alarm.soundscape)
                let activeDays = AlarmWeekdayMapper.calendarWeekdays(from: alarm.repeatDays)
                let isOneShot = activeDays.isEmpty
                let isEveryDay = activeDays.count == 7
                let staggerOffsets: [Int] = {
                    let neededPerOffset = (isOneShot || isEveryDay) ? 1 : activeDays.count
                    let slotsLeft = max(0, alarmBudgetCap - totalScheduled)
                    if slotsLeft >= neededPerOffset * 3 { return [0, 30, 60] }
                    if slotsLeft >= neededPerOffset * 2 { return [0, 30] }
                    return [0]
                }()

                let nextPreviewDate = alarm.nextTriggerDate(after: now) ?? now

                if isOneShot {
                    guard let oneShotDate = AlarmWeekdayMapper.nextFutureOneShotDate(
                        hour: alarm.hour,
                        minute: alarm.minute,
                        after: now
                    ) else {
                        continue
                    }
                    let cal = Calendar.current
                    for (burstIdx, secOffset) in staggerOffsets.enumerated() {
                        guard totalScheduled < alarmBudgetCap else { break }
                        let burstDate = oneShotDate.addingTimeInterval(TimeInterval(secOffset))
                        var comps = cal.dateComponents([.year, .month, .day, .hour, .minute, .second], from: burstDate)
                        comps.calendar = cal

                        let content = makeWakeAlarmContent(alarm: alarm, soundFileName: soundFileName, burstIndex: burstIdx)
                        let trigger = UNCalendarNotificationTrigger(dateMatching: comps, repeats: false)
                        let requestID = "alarm_wake_\(alarm.id.uuidString)_once_\(secOffset)"
                        let request = UNNotificationRequest(identifier: requestID, content: content, trigger: trigger)

                        do {
                            try await center.add(request)
                            totalScheduled += 1
                            alarmBurstScheduled += 1
                            if burstIdx == 0 {
                                summaries.append(
                                    QueuedNotificationSummary(
                                        id: requestID,
                                        title: alarm.displayLabel,
                                        subtitle: "One-time \(alarm.formattedTime)",
                                        fireDate: oneShotDate,
                                        isAlarmBurst: true
                                    )
                                )
                            }
                        } catch {
                            print("[NotificationScheduler] Failed scheduling one-shot alarm: \(error.localizedDescription)")
                        }
                    }
                } else if isEveryDay {
                    for (burstIdx, secOffset) in staggerOffsets.enumerated() {
                        guard totalScheduled < alarmBudgetCap else { break }
                        let shifted = shiftedHourMinuteSecond(
                            hour: alarm.hour,
                            minute: alarm.minute,
                            weekday: nil,
                            addingSeconds: secOffset
                        )

                        var comps = DateComponents()
                        comps.calendar = Calendar.current
                        comps.hour = shifted.hour
                        comps.minute = shifted.minute
                        comps.second = shifted.second

                        let content = makeWakeAlarmContent(alarm: alarm, soundFileName: soundFileName, burstIndex: burstIdx)
                        let trigger = UNCalendarNotificationTrigger(dateMatching: comps, repeats: true)
                        let requestID = "alarm_wake_\(alarm.id.uuidString)_daily_\(secOffset)"
                        let request = UNNotificationRequest(identifier: requestID, content: content, trigger: trigger)

                        do {
                            try await center.add(request)
                            totalScheduled += 1
                            alarmBurstScheduled += 1
                            if burstIdx == 0 {
                                summaries.append(
                                    QueuedNotificationSummary(
                                        id: requestID,
                                        title: alarm.displayLabel,
                                        subtitle: "Daily \(alarm.formattedTime)",
                                        fireDate: nextPreviewDate,
                                        isAlarmBurst: true
                                    )
                                )
                            }
                        } catch {
                            print("[NotificationScheduler] Failed scheduling daily repeating alarm: \(error.localizedDescription)")
                        }
                    }
                } else {
                    for weekday in activeDays {
                        for (burstIdx, secOffset) in staggerOffsets.enumerated() {
                            guard totalScheduled < alarmBudgetCap else { break }
                            let shifted = shiftedHourMinuteSecond(
                                hour: alarm.hour,
                                minute: alarm.minute,
                                weekday: weekday,
                                addingSeconds: secOffset
                            )

                            var comps = DateComponents()
                            comps.calendar = Calendar.current
                            comps.weekday = shifted.weekday
                            comps.hour = shifted.hour
                            comps.minute = shifted.minute
                            comps.second = shifted.second

                            let content = makeWakeAlarmContent(alarm: alarm, soundFileName: soundFileName, burstIndex: burstIdx)
                            let trigger = UNCalendarNotificationTrigger(dateMatching: comps, repeats: true)
                            let requestID = "alarm_wake_\(alarm.id.uuidString)_w\(weekday)_\(secOffset)"
                            let request = UNNotificationRequest(identifier: requestID, content: content, trigger: trigger)

                            do {
                                try await center.add(request)
                                totalScheduled += 1
                                alarmBurstScheduled += 1
                            } catch {
                                print("[NotificationScheduler] Failed scheduling weekday repeating alarm: \(error.localizedDescription)")
                            }
                        }
                    }
                    summaries.append(
                        QueuedNotificationSummary(
                            id: "alarm_wake_summary_\(alarm.id.uuidString)",
                            title: alarm.displayLabel,
                            subtitle: "Repeating \(alarm.formattedTime)",
                            fireDate: nextPreviewDate,
                            isAlarmBurst: true
                        )
                    )
                }
            }
        }

        // 2. Fill remaining queue slots up to 64 with upcoming habit reminders
        struct UpcomingHabitEvent {
            let habit: HabitItem
            let fireDate: Date
            let isSnoozed: Bool
        }

        var upcomingHabitEvents: [UpcomingHabitEvent] = []
        for habit in habits where habit.reminderEnabled {
            let dates = habit.upcomingReminderDates(from: now, daysAhead: 30)
            for d in dates {
                let isSnoozeMatch = habit.snoozedUntil.map { abs($0.timeIntervalSince(d)) < 2.0 } ?? false
                upcomingHabitEvents.append(UpcomingHabitEvent(habit: habit, fireDate: d, isSnoozed: isSnoozeMatch))
            }
        }

        upcomingHabitEvents.sort { $0.fireDate < $1.fireDate }

        let remainingHabitSlots = max(0, Self.maxPendingLimit - totalScheduled)
        let eventsToSchedule = upcomingHabitEvents.prefix(remainingHabitSlots)
        let calendar = ISOWeekCalendar.current

        for (idx, event) in eventsToSchedule.enumerated() {
            guard totalScheduled < Self.maxPendingLimit else { break }

            let habit = event.habit
            let fireDate = event.fireDate
            let dateKey = HabitItem.dateKey(for: fireDate)

            let content = UNMutableNotificationContent()
            content.title = event.isSnoozed ? "Snoozed • \(habit.title)" : habit.title
            content.body = habit.notes.isEmpty ? habit.timeOfDay.displayName : habit.notes
            content.categoryIdentifier = Self.habitCategoryIdentifier
            content.interruptionLevel = .timeSensitive
            content.userInfo = [
                "type": "habit_reminder",
                "habitID": habit.id.uuidString,
                "dateKey": dateKey
            ]

            if let customSoundFile = habit.soundOption.soundFileName {
                content.sound = UNNotificationSound(named: UNNotificationSoundName(customSoundFile))
            } else {
                content.sound = .default
            }

            let comps = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: fireDate)
            let trigger = UNCalendarNotificationTrigger(dateMatching: comps, repeats: false)
            let timestampToken = Int(fireDate.timeIntervalSince1970)
            let requestID = "habit_\(habit.id.uuidString)_\(timestampToken)_\(idx)"
            let request = UNNotificationRequest(identifier: requestID, content: content, trigger: trigger)

            do {
                try await center.add(request)
                totalScheduled += 1
                habitScheduled += 1
                summaries.append(
                    QueuedNotificationSummary(
                        id: requestID,
                        title: habit.title,
                        subtitle: "\(habit.timeOfDay.displayName) • \(habit.soundOption.displayName)",
                        fireDate: fireDate,
                        isAlarmBurst: false
                    )
                )
            } catch {
                print("[NotificationScheduler] Failed scheduling habit notification: \(error.localizedDescription)")
            }
        }

        summaries.sort { $0.fireDate < $1.fireDate }
        self.totalPendingCount = totalScheduled
        self.pendingAlarmBurstCount = alarmBurstScheduled
        self.pendingHabitCount = habitScheduled
        self.queuedSummaries = summaries
    }

    // MARK: - Repeating Wake Alarm Helpers + Optional iOS 26 AlarmKit Hook

    private func makeWakeAlarmContent(
        alarm: AlarmItem,
        soundFileName: String,
        burstIndex: Int
    ) -> UNMutableNotificationContent {
        let content = UNMutableNotificationContent()
        content.title = "\(alarm.formattedTime) • \(alarm.displayLabel)"
        content.body = alarm.missionSummary
        content.categoryIdentifier = Self.alarmCategoryIdentifier
        content.interruptionLevel = .timeSensitive
        content.threadIdentifier = "alarm_wake_\(alarm.id.uuidString)"
        content.sound = UNNotificationSound(named: UNNotificationSoundName(soundFileName))
        content.userInfo = [
            "type": "alarm_burst",
            "alarmID": alarm.id.uuidString,
            "burstIndex": burstIndex
        ]
        return content
    }

    private func shiftedHourMinuteSecond(
        hour: Int,
        minute: Int,
        weekday: Int?,
        addingSeconds: Int
    ) -> (hour: Int, minute: Int, second: Int, weekday: Int?) {
        let totalSecs = (hour * 3600) + (minute * 60) + addingSeconds
        let dayOverflow = totalSecs / 86400
        let modSecs = totalSecs % 86400
        let newHour = modSecs / 3600
        let newMinute = (modSecs % 3600) / 60
        let newSecond = modSecs % 60
        let newWeekday: Int? = weekday.map { w in
            if dayOverflow == 0 { return w }
            return ((w - 1 + dayOverflow) % 7) + 1
        }
        return (newHour, newMinute, newSecond, newWeekday)
    }

    /// Stops any actively alerting iOS 26 AlarmKit alert for `alarmID` without deleting tomorrow's repeat.
    func stopNativeAlarmKitIfActive(for alarmID: UUID) {
        AlarmKitBridge.shared.stopMorningAlarmIfAlerting(id: alarmID)
    }

    /// Clears delivered wake alerts for today without cancelling tomorrow's repeating triggers.
    func clearDeliveredAlarmNotifications(for alarmID: UUID) {
        let wakePrefix = "alarm_wake_\(alarmID.uuidString)_"
        let legacyPrefix = "alarm_burst_\(alarmID.uuidString)_"
        let genericPrefix = "alarm_\(alarmID.uuidString)"
        Task { @MainActor [weak self] in
            guard let self else { return }
            let notifications = await self.center.deliveredNotifications()
            let ids = notifications
                .map(\.request.identifier)
                .filter { $0.hasPrefix(wakePrefix) || $0.hasPrefix(legacyPrefix) || $0.hasPrefix(genericPrefix) }
            if !ids.isEmpty {
                self.center.removeDeliveredNotifications(withIdentifiers: ids)
            }
        }
    }

    /// Cancels ALL pending AND delivered morning wake alarm (`alarm_*`) notifications across every alarm ID
    /// without touching `daily_notif_*`, `focus_*`, `photo_proof_*`, or `habit_*`.
    func cancelAllWakeAlarmNotifications() async -> Int {
        let pending = await center.pendingNotificationRequests()
        let pendingIDs = pending
            .map(\.identifier)
            .filter { $0.hasPrefix("alarm_") }
        if !pendingIDs.isEmpty {
            center.removePendingNotificationRequests(withIdentifiers: pendingIDs)
        }
        let delivered = await center.deliveredNotifications()
        let deliveredIDs = delivered
            .map(\.request.identifier)
            .filter { $0.hasPrefix("alarm_") }
        if !deliveredIDs.isEmpty {
            center.removeDeliveredNotifications(withIdentifiers: deliveredIDs)
        }
        return pendingIDs.count + deliveredIDs.count
    }

    /// Cancels both pending repeating/one-shot requests, delivered alerts, AND AlarmKit daemon schedules
    /// (used immediately when disabling, deleting, or editing an alarm).
    func cancelAlarmBurstNotifications(for alarmID: UUID) {
        let wakePrefix = "alarm_wake_\(alarmID.uuidString)_"
        let legacyPrefix = "alarm_burst_\(alarmID.uuidString)_"
        let genericPrefix = "alarm_\(alarmID.uuidString)"
        Task { @MainActor [weak self] in
            guard let self else { return }
            let requests = await self.center.pendingNotificationRequests()
            let ids = requests
                .map(\.identifier)
                .filter { $0.hasPrefix(wakePrefix) || $0.hasPrefix(legacyPrefix) || $0.hasPrefix(genericPrefix) }
            if !ids.isEmpty {
                self.center.removePendingNotificationRequests(withIdentifiers: ids)
            }
        }
        clearDeliveredAlarmNotifications(for: alarmID)
        AlarmKitBridge.shared.cancelMorningAlarm(id: alarmID)
    }

    // MARK: - Interactive Notification & Dismissal Handling

    func handleNotificationResponse(_ response: UNNotificationResponse) async {
        let userInfo = response.notification.request.content.userInfo
        let actionID = response.actionIdentifier

        // 1. Focus Task Alarm — detect swipe dismissal (evasion) vs tap!
        if let type = userInfo["type"] as? String, type == "focus_task_alarm" {
            let taskID = (userInfo["taskID"] as? String) ?? "active_focus_task"
            let taskTitle = (userInfo["taskTitle"] as? String) ?? "Scheduled Focus Task"
            let taskNotes = (userInfo["taskNotes"] as? String) ?? ""
            let taskSource = (userInfo["taskSource"] as? String) ?? "Focus"

            if actionID == UNNotificationDismissActionIdentifier {
                // User swiped away the Focus Task Alarm notification -> activate Evasion Penalty + immediate burst!
                FocusAccountabilityManager.shared.handleNotificationDismissedEvasion(
                    taskID: taskID,
                    taskTitle: taskTitle,
                    taskNotes: taskNotes,
                    taskSource: taskSource
                )
            } else {
                // User tapped the notification -> open full-screen Task Check-In Alarm immediately
                FocusAccountabilityManager.shared.handleTaskAlarmNotificationTap(
                    taskID: taskID,
                    taskTitle: taskTitle,
                    taskNotes: taskNotes,
                    taskSource: taskSource
                )
            }
            return
        }

        // 2. Wake Alarm Notification Tap (launch AlarmRingingView ONLY for a valid, enabled, undismissed today alarm)
        if let alarmIDString = userInfo["alarmID"] as? String,
           let alarmUUID = UUID(uuidString: alarmIDString) {
            let now = Date()
            let alarms = SharedModelContainer.shared.fetchAlarms()
            if let matchingAlarm = alarms.first(where: { $0.id == alarmUUID }) {
                guard matchingAlarm.isEnabled,
                      let fireDate = AlarmWeekdayMapper.mostRecentValidTriggerDate(for: matchingAlarm, at: now),
                      now.timeIntervalSince(fireDate) <= 900 else {
                    clearDeliveredAlarmNotifications(for: matchingAlarm.id)
                    if !matchingAlarm.isEnabled {
                        cancelAlarmBurstNotifications(for: matchingAlarm.id)
                    }
                    return
                }
                let fireDayKey = HabitItem.dateKey(for: fireDate)
                if AlarmEngine.shared.isAlarmDismissed(alarmID: matchingAlarm.id, dayKey: fireDayKey) {
                    clearDeliveredAlarmNotifications(for: matchingAlarm.id)
                    return
                }
                if AlarmEngine.shared.activeRingingAlarm == nil {
                    AlarmEngine.shared.triggerAlarm(matchingAlarm, forcePresent: true, fireDayKey: fireDayKey)
                }
            } else {
                AlarmEngine.shared.checkForFiredUndismissedAlarm(triggeredByUserInteraction: true)
            }
            return
        }

        // 3. Habit Interactive Actions ("Mark Done" & "Snooze 15m")
        guard let habitIDString = userInfo["habitID"] as? String,
              let habitUUID = UUID(uuidString: habitIDString) else {
            return
        }

        let habits = SharedModelContainer.shared.fetchHabits()
        guard let habit = habits.first(where: { $0.id == habitUUID }) else {
            return
        }

        switch actionID {
        case Self.actionMarkDoneIdentifier:
            habit.markCompleted(on: Date())
            SharedModelContainer.shared.setHabitLog(
                for: habit,
                on: Date(),
                value: habit.effectiveDailyTarget
            )
            SharedModelContainer.shared.save()
            await rescheduleAll()

        case Self.actionSnooze15mIdentifier:
            habit.snoozedUntil = Date().addingTimeInterval(15 * 60)
            SharedModelContainer.shared.save()
            await rescheduleAll()

        default:
            break
        }
    }
}
