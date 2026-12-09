import Foundation
import UserNotifications
import Combine
import SwiftData
#if canImport(AlarmKit)
import AlarmKit
import AppIntents
import SwiftUI

@available(iOS 26.0, *)
struct DailyOSAlarmMetadata: AlarmMetadata {}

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
        // Persist timestamped handoff trigger immediately so cold-launch / wake scene activation ALWAYS catches it
        if !targetID.isEmpty {
            UserDefaults.standard.set(targetID, forKey: AlarmEngine.pendingAlarmKitTriggerIDKey)
            UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: AlarmEngine.pendingAlarmKitTriggerDateKey)
        }
        await MainActor.run {
            AlarmEngine.shared.handleAlarmKitLaunch(alarmIDString: targetID)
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

// MARK: - Centralized AlarmKit Bridge (Single Owner of ALL AlarmManager.shared Operations)

/// Routes 100% of iOS 26+ `AlarmManager.shared` scheduling, reconciliation, and cancellation through one place
/// so orphaned/ghost daemon alarms can NEVER survive toggles, edits, deletes, or app restarts.
@MainActor
final class AlarmKitBridge {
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

    private static let morningIDsKey = "com.patrik.dailyos.alarmkit.morningIDs"
    private static let workIDMapKey = "com.patrik.dailyos.alarmkit.workIDMap"

    private init() {}

    // MARK: - Persisted UUID Registries

    private var storedMorningIDs: Set<UUID> {
        get {
            let raw = UserDefaults.standard.stringArray(forKey: Self.morningIDsKey) ?? []
            return Set(raw.compactMap(UUID.init(uuidString:)))
        }
        set {
            UserDefaults.standard.set(newValue.map(\.uuidString).sorted(), forKey: Self.morningIDsKey)
        }
    }

    private var storedWorkIDMap: [String: UUID] {
        get {
            let raw = UserDefaults.standard.dictionary(forKey: Self.workIDMapKey) as? [String: String] ?? [:]
            var result: [String: UUID] = [:]
            for (k, v) in raw {
                if let uuid = UUID(uuidString: v) {
                    result[k] = uuid
                }
            }
            return result
        }
        set {
            let encoded = newValue.mapValues(\.uuidString)
            UserDefaults.standard.set(encoded, forKey: Self.workIDMapKey)
        }
    }

    // MARK: - Morning Alarm Reconciliation (Purge Stale Daemon Alarms First)

    func reconcileMorningAlarms(enabledAlarms: [AlarmItem]) async {
        #if canImport(AlarmKit)
        if #available(iOS 26.0, *) {
            let manager = AlarmManager.shared
            if manager.authorizationState == .notDetermined && !enabledAlarms.isEmpty {
                _ = try? await manager.requestAuthorization()
            }

            let validEnabledAlarms = enabledAlarms.filter { $0.isEnabled }
            let validMorningIDs = Set(validEnabledAlarms.map(\.id))
            let validWorkIDs = Set(storedWorkIDMap.values)

            // 1. Query real iOS daemon alarms + persisted morning registry and cancel EVERY stale/disabled/orphaned ID
            let daemonAlarms = (try? manager.alarms) ?? []
            var idsToCancel = Set<UUID>()
            for sysAlarm in daemonAlarms {
                if !validMorningIDs.contains(sysAlarm.id) && !validWorkIDs.contains(sysAlarm.id) {
                    idsToCancel.insert(sysAlarm.id)
                }
            }
            for oldID in storedMorningIDs where !validMorningIDs.contains(oldID) {
                idsToCancel.insert(oldID)
            }
            for staleID in idsToCancel {
                try? manager.cancel(id: staleID)
            }

            guard manager.authorizationState == .authorized else {
                storedMorningIDs = []
                return
            }

            // 2. Schedule ONLY valid enabled morning alarms (cancel existing ID first so edits cleanly replace daemon schedule)
            var scheduledMorningIDs = Set<UUID>()
            let now = Date()

            for alarm in validEnabledAlarms {
                guard alarm.isEnabled else {
                    try? manager.cancel(id: alarm.id)
                    continue
                }

                // Always cancel prior daemon entry for this alarm ID before re-scheduling (guarantees edits take effect)
                try? manager.cancel(id: alarm.id)

                let weekdays = AlarmWeekdayMapper.localeWeekdays(from: alarm.repeatDays)
                let schedule: Alarm.Schedule
                if !weekdays.isEmpty {
                    // Repeating alarm: STRICTLY only the exact selected weekdays — NEVER fall back to daily!
                    let time = Alarm.Schedule.Relative.Time(hour: alarm.hour, minute: alarm.minute)
                    schedule = .relative(.init(time: time, repeats: .weekly(weekdays)))
                } else {
                    // One-shot alarm: exact next future Date (> now + 5s) using .fixed(date)
                    guard let nextFireDate = AlarmWeekdayMapper.nextFutureOneShotDate(
                        hour: alarm.hour,
                        minute: alarm.minute,
                        after: now
                    ) else {
                        continue
                    }
                    schedule = .fixed(nextFireDate)
                }

                let alert = AlarmPresentation.Alert(
                    title: LocalizedStringResource(stringLiteral: alarm.displayLabel),
                    stopButton: AlarmButton(text: "Start Challenge", textColor: .white, systemImageName: "sun.max.fill")
                )
                let attributes = AlarmAttributes(
                    presentation: AlarmPresentation(alert: alert),
                    metadata: DailyOSAlarmMetadata(),
                    tintColor: .orange
                )
                let config = AlarmManager.AlarmConfiguration(
                    countdownDuration: nil,
                    schedule: schedule,
                    attributes: attributes,
                    stopIntent: StartWakeChallengeIntent(alarmID: alarm.id.uuidString),
                    secondaryIntent: nil,
                    sound: .default
                )
                do {
                    _ = try await manager.schedule(id: alarm.id, configuration: config)
                    scheduledMorningIDs.insert(alarm.id)
                } catch {
                    print("[AlarmKitBridge] Morning alarm schedule notice: \(error.localizedDescription)")
                }
            }

            storedMorningIDs = scheduledMorningIDs
        }
        #endif
    }

    /// Completely removes a morning alarm from iOS's AlarmKit daemon (used on toggle OFF, delete, edit, or one-shot completion).
    func cancelMorningAlarm(id: UUID) {
        #if canImport(AlarmKit)
        if #available(iOS 26.0, *) {
            try? AlarmManager.shared.cancel(id: id)
            try? AlarmManager.shared.stop(id: id)
        }
        #endif
        var current = storedMorningIDs
        current.remove(id)
        storedMorningIDs = current
    }

    /// Stops an actively alerting repeating morning alarm without deleting tomorrow's repeat.
    func stopMorningAlarmIfAlerting(id: UUID) {
        #if canImport(AlarmKit)
        if #available(iOS 26.0, *) {
            try? AlarmManager.shared.stop(id: id)
        }
        #endif
    }

    // MARK: - Work Task Escalation Reconciliation (Multi-Task Concurrent, Strictly Scoped Per taskKey)

    func reconcileWorkEscalation(soonestTask: WorkAlarmSpec?, enabledMorningAlarmIDs: Set<UUID>) async {
        await reconcileWorkEscalations(
            tasks: soonestTask.map { [$0] } ?? [],
            enabledMorningAlarmIDs: enabledMorningAlarmIDs
        )
    }

    /// Reconciles daytime Work `AlarmKit` alerts across ALL qualifying imminent un-started Work tasks today
    /// (supports overlapping Work sessions!), cancelling any stale/orphaned Work daemon IDs first.
    func reconcileWorkEscalations(tasks: [WorkAlarmSpec], enabledMorningAlarmIDs: Set<UUID>) async {
        #if canImport(AlarmKit)
        if #available(iOS 26.0, *) {
            let manager = AlarmManager.shared
            let now = Date()
            let cal = Calendar.current

            // Filter strictly by ALL 5 Work-AlarmKit preconditions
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

            // 1. Cancel stale/orphaned Work daemon IDs + any daemon ID not belonging to an enabled morning alarm or valid qualifying Work task
            var existingMap = storedWorkIDMap
            var toCancel = Set<UUID>()
            for (oldKey, oldUUID) in existingMap where qualifyingByKey[oldKey] == nil {
                toCancel.insert(oldUUID)
                existingMap.removeValue(forKey: oldKey)
            }
            let keptWorkUUIDs = Set(existingMap.values)
            let daemonAlarms = (try? manager.alarms) ?? []
            for sysAlarm in daemonAlarms {
                if !enabledMorningAlarmIDs.contains(sysAlarm.id) && !keptWorkUUIDs.contains(sysAlarm.id) {
                    toCancel.insert(sysAlarm.id)
                }
            }
            for staleID in toCancel {
                try? manager.cancel(id: staleID)
            }

            guard manager.authorizationState == .authorized else {
                storedWorkIDMap = [:]
                return
            }

            // 2. Schedule or refresh each qualifying Work task with its own scoped UUID & StartWorkSessionIntent
            var updatedMap: [String: UUID] = [:]
            for spec in qualifying.prefix(4) {
                if let priorUUID = existingMap[spec.taskID] {
                    try? manager.cancel(id: priorUUID)
                }
                let newUUID = UUID()
                updatedMap[spec.taskID] = newUUID
                storedWorkIDMap = updatedMap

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
                    storedWorkIDMap = updatedMap
                    print("[AlarmKitBridge] Work escalation schedule notice: \(error.localizedDescription)")
                }
            }
            storedWorkIDMap = updatedMap
        }
        #endif
    }

    func cancelWorkAlarm(taskID: String) {
        var map = storedWorkIDMap
        guard let uuid = map.removeValue(forKey: taskID) else { return }
        storedWorkIDMap = map
        #if canImport(AlarmKit)
        if #available(iOS 26.0, *) {
            try? AlarmManager.shared.cancel(id: uuid)
            try? AlarmManager.shared.stop(id: uuid)
        }
        #endif
    }

    func cancelAllWorkAlarms() {
        let uuids = Array(storedWorkIDMap.values)
        storedWorkIDMap = [:]
        #if canImport(AlarmKit)
        if #available(iOS 26.0, *) {
            for uuid in uuids {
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
            clearedIDs.formUnion(storedMorningIDs)
            clearedIDs.formUnion(storedWorkIDMap.values)
            for id in clearedIDs {
                try? manager.cancel(id: id)
                try? manager.stop(id: id)
            }
        }
        #endif
        storedMorningIDs = []
        storedWorkIDMap = [:]

        let clearedNotifCount = await NotificationScheduler.shared.cancelAllWakeAlarmNotifications()
        await NotificationScheduler.shared.rescheduleAll()
        FocusNudgeScheduler.shared.rescheduleFromStore()

        return clearedIDs.count > 0 ? clearedIDs.count : clearedNotifCount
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
        center.getDeliveredNotifications { [weak self] delivered in
            let legacyBedtimeIDs = delivered
                .map(\.request.identifier)
                .filter { $0.hasPrefix("bedtime_lockin_") }
            if !legacyBedtimeIDs.isEmpty {
                self?.center.removeDeliveredNotifications(withIdentifiers: legacyBedtimeIDs)
            }
        }

        let now = Date()
        var totalScheduled = preservedCount
        var alarmBurstScheduled = 0
        var habitScheduled = 0
        var summaries: [QueuedNotificationSummary] = []

        // 1. Reconcile & purge ALL stale/disabled/ghost AlarmKit alarms BEFORE scheduling ONLY enabled alarms!
        let enabledAlarms = alarms.filter { $0.isEnabled }
        await AlarmKitBridge.shared.reconcileMorningAlarms(enabledAlarms: enabledAlarms)

        // 2. Native Wake-Up Fallback Notifications (+0s, +30s, +60s Time-Sensitive Bursts)
        // Repeating alarms use ONLY exact AlarmWeekdayMapper weekdays; one-shots use non-repeating future DateComponents!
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

    /// Clears delivered wake alerts for today without cancelling tomorrow's repeating calendar triggers.
    func clearDeliveredAlarmNotifications(for alarmID: UUID) {
        let wakePrefix = "alarm_wake_\(alarmID.uuidString)_"
        let legacyPrefix = "alarm_burst_\(alarmID.uuidString)_"
        center.getDeliveredNotifications { [weak self] notifications in
            let ids = notifications
                .map(\.request.identifier)
                .filter { $0.hasPrefix(wakePrefix) || $0.hasPrefix(legacyPrefix) }
            if !ids.isEmpty {
                self?.center.removeDeliveredNotifications(withIdentifiers: ids)
            }
        }
    }

    /// Cancels ALL pending AND delivered wake alarm notifications across every alarm ID (used by Settings safety reset).
    func cancelAllWakeAlarmNotifications() async -> Int {
        let pending = await center.pendingNotificationRequests()
        let pendingIDs = pending
            .map(\.identifier)
            .filter { $0.hasPrefix("alarm_wake_") || $0.hasPrefix("alarm_burst_") }
        if !pendingIDs.isEmpty {
            center.removePendingNotificationRequests(withIdentifiers: pendingIDs)
        }
        let delivered = await center.deliveredNotifications()
        let deliveredIDs = delivered
            .map(\.request.identifier)
            .filter { $0.hasPrefix("alarm_wake_") || $0.hasPrefix("alarm_burst_") }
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
        center.getPendingNotificationRequests { [weak self] requests in
            let ids = requests
                .map(\.identifier)
                .filter { $0.hasPrefix(wakePrefix) || $0.hasPrefix(legacyPrefix) }
            if !ids.isEmpty {
                self?.center.removePendingNotificationRequests(withIdentifiers: ids)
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
