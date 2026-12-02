import Foundation
import UserNotifications
import Combine
import UIKit

// MARK: - Configurable Smart Focus Photo Proof Settings (UserDefaults / @AppStorage)

enum PhotoProofSettings {
    static let initialMinutesKey = "dailyos.photoProof.initialPhotoMinutes"
    static let intervalMinutesKey = "dailyos.photoProof.photoIntervalMinutes"
    static let captureSecondsKey = "dailyos.photoProof.photoCaptureSeconds"

    static var initialPhotoMinutes: Int {
        get {
            let val = UserDefaults.standard.integer(forKey: initialMinutesKey)
            return (1...10).contains(val) ? val : 2
        }
        set {
            UserDefaults.standard.set(max(1, min(10, newValue)), forKey: initialMinutesKey)
        }
    }

    static var photoIntervalMinutes: Int {
        get {
            let val = UserDefaults.standard.integer(forKey: intervalMinutesKey)
            return (10...60).contains(val) ? val : 30
        }
        set {
            UserDefaults.standard.set(max(10, min(60, newValue)), forKey: intervalMinutesKey)
        }
    }

    static var photoCaptureSeconds: Int {
        get {
            let val = UserDefaults.standard.integer(forKey: captureSecondsKey)
            return (15...120).contains(val) ? val : 30
        }
        set {
            UserDefaults.standard.set(max(15, min(120, newValue)), forKey: captureSecondsKey)
        }
    }
}

// MARK: - Imported Calendar Event Opt-In Store

enum CalendarPhotoProofStore {
    private static let storageKey = "com.patrik.dailyos.calendarPhotoProofOptInMap"

    static func stableKey(for block: FocusBlockDisplayItem) -> String {
        let ts = Int(block.startDate.timeIntervalSince1970)
        return "\(block.id)_\(ts)"
    }

    static func isEnabled(forKey key: String) -> Bool {
        let map = UserDefaults.standard.dictionary(forKey: storageKey) as? [String: Bool] ?? [:]
        return map[key] ?? false
    }

    static func setEnabled(_ enabled: Bool, forKey key: String) {
        var map = UserDefaults.standard.dictionary(forKey: storageKey) as? [String: Bool] ?? [:]
        if enabled {
            map[key] = true
        } else {
            map.removeValue(forKey: key)
        }
        UserDefaults.standard.set(map, forKey: storageKey)
    }

    static func clearAll() {
        UserDefaults.standard.removeObject(forKey: storageKey)
    }
}

// MARK: - Persistent Photo Proof Status & Weekly Log Store

enum PhotoProofStatus: String, Codable {
    case armed
    case verified
    case missed
}

struct PhotoProofTaskRecord: Codable {
    var verifiedCount: Int
    var missedCount: Int
    var lastStatus: PhotoProofStatus
    var lastDayKey: String
}

enum PhotoProofLogStore {
    private static let recordsKey = "com.patrik.dailyos.photoProofRecords"
    private static let dailyVerifiedCountsKey = "com.patrik.dailyos.photoProofDailyVerified"

    static func record(for taskID: String) -> PhotoProofTaskRecord? {
        loadAll()[taskID]
    }

    static func markArmed(taskID: String) {
        var all = loadAll()
        var existing = all[taskID] ?? PhotoProofTaskRecord(
            verifiedCount: 0,
            missedCount: 0,
            lastStatus: .armed,
            lastDayKey: HabitItem.dateKey()
        )
        if existing.verifiedCount == 0 && existing.missedCount == 0 {
            existing.lastStatus = .armed
        }
        existing.lastDayKey = HabitItem.dateKey()
        all[taskID] = existing
        saveAll(all)
    }

    static func recordVerified(taskID: String) {
        var all = loadAll()
        var existing = all[taskID] ?? PhotoProofTaskRecord(
            verifiedCount: 0,
            missedCount: 0,
            lastStatus: .verified,
            lastDayKey: HabitItem.dateKey()
        )
        existing.verifiedCount += 1
        existing.lastStatus = .verified
        existing.lastDayKey = HabitItem.dateKey()
        all[taskID] = existing
        saveAll(all)

        let todayKey = HabitItem.dateKey()
        var daily = UserDefaults.standard.dictionary(forKey: dailyVerifiedCountsKey) as? [String: Int] ?? [:]
        daily[todayKey] = (daily[todayKey] ?? 0) + 1
        UserDefaults.standard.set(daily, forKey: dailyVerifiedCountsKey)
    }

    static func recordMissed(taskID: String) {
        var all = loadAll()
        var existing = all[taskID] ?? PhotoProofTaskRecord(
            verifiedCount: 0,
            missedCount: 0,
            lastStatus: .missed,
            lastDayKey: HabitItem.dateKey()
        )
        existing.missedCount += 1
        existing.lastStatus = .missed
        existing.lastDayKey = HabitItem.dateKey()
        all[taskID] = existing
        saveAll(all)
    }

    static func clearRecord(for taskID: String) {
        var all = loadAll()
        all.removeValue(forKey: taskID)
        saveAll(all)
    }

    static func verifiedCount(forDayKeys keys: [String]) -> Int {
        let daily = UserDefaults.standard.dictionary(forKey: dailyVerifiedCountsKey) as? [String: Int] ?? [:]
        return keys.reduce(0) { $0 + (daily[$1] ?? 0) }
    }

    static func clearAll() {
        UserDefaults.standard.removeObject(forKey: recordsKey)
        UserDefaults.standard.removeObject(forKey: dailyVerifiedCountsKey)
    }

    private static func loadAll() -> [String: PhotoProofTaskRecord] {
        guard let data = UserDefaults.standard.data(forKey: recordsKey),
              let decoded = try? JSONDecoder().decode([String: PhotoProofTaskRecord].self, from: data) else {
            return [:]
        }
        return decoded
    }

    private static func saveAll(_ map: [String: PhotoProofTaskRecord]) {
        if let data = try? JSONEncoder().encode(map) {
            UserDefaults.standard.set(data, forKey: recordsKey)
        }
    }
}

// MARK: - Active Photo Proof Capture Request

struct ActivePhotoProofRequest: Identifiable, Equatable {
    let id: String // checkInID
    let taskID: String
    let taskTitle: String
    let taskNotes: String
    let isInitialCheck: Bool
    let taskStart: Date
    let taskEnd: Date
    let deadline: Date
}

// MARK: - Smart Focus Photo Proof Scheduler (Exact 30s / 10s / Every-30s Backup Alerts + PiP Zero-Double-Alert Coordination)

@MainActor
final class PhotoProofScheduler: ObservableObject {
    static let shared = PhotoProofScheduler()

    static let identifierPrefix = "dailyos_photoproof_"
    static let notificationType = "smart_photo_proof"

    private struct ScheduledCheckIn {
        let checkInID: String
        let taskID: String
        let taskTitle: String
        let taskNotes: String
        let isInitialCheck: Bool
        let isRandomized: Bool
        let fireDate: Date
        let taskStart: Date
        let taskEnd: Date
        let captureSeconds: Int
    }

    @Published var activeCaptureRequest: ActivePhotoProofRequest? = nil {
        didSet {
            AlarmSuppressionState.shared.setPhotoProofCaptureActive(activeCaptureRequest != nil)
        }
    }
    @Published var logRevision: Int = 0

    var hasActiveCheckIn: Bool {
        activeCaptureRequest != nil
    }

    var activeCheckInRemainingSeconds: Int? {
        guard let req = activeCaptureRequest else { return nil }
        let secs = Int(ceil(req.deadline.timeIntervalSinceNow))
        return secs > 0 ? secs : 0
    }

    private let center = UNUserNotificationCenter.current()
    private var scheduledQueue: [ScheduledCheckIn] = []
    private var firedCheckInIDs: Set<String> = []
    private var suppressedBackupCheckInIDs: Set<String> = []
    private var tickCancellable: AnyCancellable?

    private init() {
        resumeForegroundTimer()
    }

    func resumeForegroundTimer() {
        guard tickCancellable == nil else { return }
        tickCancellable = Timer.publish(every: 1.0, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in
                self?.evaluateScheduledCheckIns()
            }
    }

    func pauseBackgroundTimerIfIdle() {
        guard activeCaptureRequest == nil, scheduledQueue.isEmpty else { return }
        tickCancellable?.cancel()
        tickCancellable = nil
    }

    // MARK: - PiP Pill Center Indicator (NEVER Expose Hidden Random Check-In Times)

    func fixedIntervalMinutesUntilNextPhoto(for taskID: String) -> Int? {
        // Hidden-random Photo Proof NEVER exposes upcoming check-in timestamps anywhere in UI or PiP pill.
        nil
    }

    // MARK: - Strict Work-Only Authorization Guard

    func isTaskAllowedForPhotoProof(taskID: String) -> Bool {
        if taskID.hasPrefix("adhoc_") {
            return true
        }
        let allTasks = SharedModelContainer.shared.fetchFocusTasks()
        if let matchedTask = allTasks.first(where: { $0.id.uuidString == taskID }) {
            return matchedTask.isWorkSession
        }
        let blocks = FocusAccountabilityManager.shared.upcomingBlocks
        if let matchedBlock = blocks.first(where: { $0.id == taskID || CalendarPhotoProofStore.stableKey(for: $0) == taskID }) {
            return CalendarWorkModeStore.shared.isWorkSession(matchedBlock)
        }
        return false
    }

    func hasScheduledOrActiveProofs(for taskID: String) -> Bool {
        if activeCaptureRequest?.taskID == taskID { return true }
        let now = Date()
        return scheduledQueue.contains { $0.taskID == taskID && $0.fireDate > now }
    }

    // MARK: - Automatic Notification Permission Check

    func ensureNotificationAuthorization() {
        center.getNotificationSettings { [weak self] settings in
            if settings.authorizationStatus == .notDetermined {
                self?.center.requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
            }
        }
    }

    // MARK: - Schedule Opted-In WORK Task (Initial Check at startTime + initialPhotoMinutes + Hidden Random Spot-Checks)

    func scheduleProofs(
        taskID: String,
        taskTitle: String,
        taskNotes: String = "",
        taskStart: Date,
        durationMinutes: Int,
        isWorkSession: Bool = true,
        triggerInitialImmediatelyIfNow: Bool = false
    ) {
        // Hard Work-Only Guard: NEVER schedule, arm, or fire Photo Proof for ANY Regular task!
        guard isWorkSession, isTaskAllowedForPhotoProof(taskID: taskID) else {
            cancelProofs(for: taskID)
            return
        }

        ensureNotificationAuthorization()
        resumeForegroundTimer()
        // Synchronously clear in-memory queue & active capture for this task BEFORE scheduling fresh check-ins,
        // then remove only stale OS pending/delivered notifications preserving the brand-new checkInIDs (zero async race!).
        scheduledQueue.removeAll { $0.taskID == taskID }
        if activeCaptureRequest?.taskID == taskID {
            AlarmAudioManager.shared.stopTaskEscalationRamp()
            activeCaptureRequest = nil
        }
        FocusNudgeScheduler.shared.cancelExtra2MinNotifications(for: taskID)
        PhotoProofLogStore.markArmed(taskID: taskID)
        logRevision += 1

        let cleanTitle = taskTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Focus Task" : taskTitle
        let initialMins = PhotoProofSettings.initialPhotoMinutes
        let intervalMins = PhotoProofSettings.photoIntervalMinutes
        let captureSecs = PhotoProofSettings.photoCaptureSeconds
        let totalSecs = TimeInterval(max(5, durationMinutes) * 60)
        let now = Date()
        let taskEnd = taskStart.addingTimeInterval(totalSecs)

        guard taskEnd > now.addingTimeInterval(35) else {
            cancelPendingCheckIns(forTaskID: taskID)
            return
        }

        // 1. Initial Photo Check-In fires strictly at `startTime + initialPhotoMinutes` (configured in Settings, e.g. 2 min)
        let initialCheckID = "init_\(UUID().uuidString.prefix(8))"
        let desiredInitialFire = taskStart.addingTimeInterval(TimeInterval(initialMins * 60))
        let maxAllowedInitial = taskEnd.addingTimeInterval(-TimeInterval(max(35, captureSecs)))
        let initialFireDate = min(desiredInitialFire, maxAllowedInitial)

        if initialFireDate > now.addingTimeInterval(2.0) {
            scheduleCheckIn(
                taskID: taskID,
                checkInID: initialCheckID,
                taskTitle: cleanTitle,
                taskNotes: taskNotes,
                isInitial: true,
                isRandomized: true,
                fireDate: initialFireDate,
                taskStart: taskStart,
                taskEnd: taskEnd,
                captureSeconds: captureSecs
            )
        } else if triggerInitialImmediatelyIfNow && now < maxAllowedInitial {
            activeCaptureRequest = ActivePhotoProofRequest(
                id: initialCheckID,
                taskID: taskID,
                taskTitle: cleanTitle,
                taskNotes: taskNotes,
                isInitialCheck: true,
                taskStart: taskStart,
                taskEnd: taskEnd,
                deadline: now.addingTimeInterval(TimeInterval(captureSecs))
            )
        }

        // 2. Hidden Random Follow-Up Spot-Checks (NEVER exposed in UI or PiP pill)
        scheduleHiddenRandomFollowUpChecks(
            taskID: taskID,
            taskTitle: cleanTitle,
            taskNotes: taskNotes,
            anchorDate: max(initialFireDate, now),
            taskStart: taskStart,
            taskEnd: taskEnd,
            durationMinutes: durationMinutes,
            intervalMinutes: intervalMins,
            captureSeconds: captureSecs
        )

        var preservedCheckInIDs = Set(scheduledQueue.filter { $0.taskID == taskID }.map(\.checkInID))
        if let activeID = activeCaptureRequest?.id, activeCaptureRequest?.taskID == taskID {
            preservedCheckInIDs.insert(activeID)
        }
        cancelPendingCheckIns(forTaskID: taskID, preservingCheckInIDs: preservedCheckInIDs)
    }

    func handleInitialPhotoSubmitted(for request: ActivePhotoProofRequest) {
        guard isTaskAllowedForPhotoProof(taskID: request.taskID) else {
            cancelProofs(for: request.taskID)
            return
        }

        // If hidden random follow-ups are already queued for this task, keep them intact.
        // Only rebuild if empty (e.g., after an app restart/cold notification tap).
        let now = Date()
        let hasRemainingFollowUps = scheduledQueue.contains {
            $0.taskID == request.taskID && !$0.isInitialCheck && $0.fireDate > now
        }
        guard request.isInitialCheck, !hasRemainingFollowUps else { return }

        let intervalMins = PhotoProofSettings.photoIntervalMinutes
        let captureSecs = PhotoProofSettings.photoCaptureSeconds
        let totalDurationMins = max(5, Int(round(request.taskEnd.timeIntervalSince(request.taskStart) / 60.0)))

        scheduleHiddenRandomFollowUpChecks(
            taskID: request.taskID,
            taskTitle: request.taskTitle,
            taskNotes: request.taskNotes,
            anchorDate: now,
            taskStart: request.taskStart,
            taskEnd: request.taskEnd,
            durationMinutes: totalDurationMins,
            intervalMinutes: intervalMins,
            captureSeconds: captureSecs
        )
    }

    /// Divides remaining task duration after the initial check-in into windows of `photoIntervalMinutes` (default 30m)
    /// and picks a HIDDEN random timestamp inside each span (at least 5 min after previous check-in and at least 3 min before `endDate`).
    /// For tasks shorter than `photoIntervalMinutes` (e.g. 20-min Work task), schedules 1 hidden random spot-check between initial check-in and `endDate - 3 min`.
    private func scheduleHiddenRandomFollowUpChecks(
        taskID: String,
        taskTitle: String,
        taskNotes: String,
        anchorDate: Date,
        taskStart: Date,
        taskEnd: Date,
        durationMinutes: Int,
        intervalMinutes: Int,
        captureSeconds: Int
    ) {
        let now = Date()
        let minGapAfterPrevious: TimeInterval = 5 * 60 // at least 5 min after previous check-in
        let hardLatest = taskEnd.addingTimeInterval(-3 * 60) // at least 3 min before endDate
        guard hardLatest > anchorDate.addingTimeInterval(60) else { return }

        if durationMinutes < intervalMinutes {
            // Short Work task (< photoIntervalMinutes, e.g. 20-min Work task):
            // 1 hidden random spot-check between initial check-in and `endDate - 3 min`
            let preferredEarliest = anchorDate.addingTimeInterval(minGapAfterPrevious)
            let fallbackEarliest = anchorDate.addingTimeInterval(60)
            let earliest = preferredEarliest < hardLatest ? preferredEarliest : fallbackEarliest
            guard earliest < hardLatest else { return }

            let span = hardLatest.timeIntervalSince(earliest)
            let randomFireDate = earliest.addingTimeInterval(Double.random(in: 0...span))
            if randomFireDate > now.addingTimeInterval(2.0) && randomFireDate <= hardLatest {
                scheduleCheckIn(
                    taskID: taskID,
                    checkInID: "spot_\(UUID().uuidString.prefix(8))",
                    taskTitle: taskTitle,
                    taskNotes: taskNotes,
                    isInitial: false,
                    isRandomized: true,
                    fireDate: randomFireDate,
                    taskStart: taskStart,
                    taskEnd: taskEnd,
                    captureSeconds: captureSeconds
                )
            }
            return
        }

        // Standard / Long Work task (>= photoIntervalMinutes):
        // Divide remaining duration after initial check-in into consecutive `photoIntervalMinutes` spans
        // and pick 1 hidden random timestamp inside each span (>= 5m after previous, <= endDate - 3m).
        let windowSpan = TimeInterval(max(10, intervalMinutes) * 60)
        var windowStart = anchorDate
        var previousFireDate = anchorDate
        var index = 1

        while windowStart < hardLatest && index <= 12 {
            let windowEnd = min(windowStart.addingTimeInterval(windowSpan), taskEnd)
            let earliest = max(windowStart, previousFireDate.addingTimeInterval(minGapAfterPrevious))
            let latest = min(windowEnd, hardLatest)

            if earliest < latest {
                let span = latest.timeIntervalSince(earliest)
                let randomFireDate = earliest.addingTimeInterval(Double.random(in: 0...span))
                if randomFireDate > now.addingTimeInterval(2.0) {
                    scheduleCheckIn(
                        taskID: taskID,
                        checkInID: "rnd\(index)_\(UUID().uuidString.prefix(6))",
                        taskTitle: taskTitle,
                        taskNotes: taskNotes,
                        isInitial: false,
                        isRandomized: true,
                        fireDate: randomFireDate,
                        taskStart: taskStart,
                        taskEnd: taskEnd,
                        captureSeconds: captureSeconds
                    )
                }
                previousFireDate = randomFireDate
            } else if earliest <= hardLatest && earliest <= windowEnd && earliest > now.addingTimeInterval(2.0) {
                scheduleCheckIn(
                    taskID: taskID,
                    checkInID: "rnd\(index)_\(UUID().uuidString.prefix(6))",
                    taskTitle: taskTitle,
                    taskNotes: taskNotes,
                    isInitial: false,
                    isRandomized: true,
                    fireDate: earliest,
                    taskStart: taskStart,
                    taskEnd: taskEnd,
                    captureSeconds: captureSeconds
                )
                previousFireDate = earliest
            }

            windowStart = windowStart.addingTimeInterval(windowSpan)
            index += 1
        }
    }

    // MARK: - Exact Backup Notification Schedule: -30s, -10s, and +0s/+30s/+60s/+90s/+120s/+150s

    private func scheduleCheckIn(
        taskID: String,
        checkInID: String,
        taskTitle: String,
        taskNotes: String,
        isInitial: Bool,
        isRandomized: Bool,
        fireDate: Date,
        taskStart: Date,
        taskEnd: Date,
        captureSeconds: Int
    ) {
        scheduledQueue.append(
            ScheduledCheckIn(
                checkInID: checkInID,
                taskID: taskID,
                taskTitle: taskTitle,
                taskNotes: taskNotes,
                isInitialCheck: isInitial,
                isRandomized: isRandomized,
                fireDate: fireDate,
                taskStart: taskStart,
                taskEnd: taskEnd,
                captureSeconds: captureSeconds
            )
        )

        let now = Date()
        // Extend backup tap window to cover the repeating +0s..+150s reminders if phone was locked
        let backupDeadline = fireDate.addingTimeInterval(TimeInterval(max(captureSeconds, 180)))
        let baseInfo: [String: Any] = [
            "type": Self.notificationType,
            "checkInID": checkInID,
            "taskID": taskID,
            "taskTitle": taskTitle,
            "taskNotes": taskNotes,
            "isInitialCheck": isInitial,
            "taskStartTimestamp": taskStart.timeIntervalSince1970,
            "taskEndTimestamp": taskEnd.timeIntervalSince1970,
            "deadlineTimestamp": backupDeadline.timeIntervalSince1970
        ]

        // 1. 30 Seconds Before (`T_capture - 30s`)
        let pre30Interval = fireDate.addingTimeInterval(-30).timeIntervalSince(now)
        if pre30Interval > 2.0 {
            let content = UNMutableNotificationContent()
            content.title = "Photo check-in"
            content.body = "\(taskTitle) • in 30s"
            content.sound = .default
            content.interruptionLevel = .timeSensitive
            content.threadIdentifier = "photo_proof_\(checkInID)"
            content.userInfo = baseInfo

            let trigger = UNTimeIntervalNotificationTrigger(timeInterval: pre30Interval, repeats: false)
            let id = "\(Self.identifierPrefix)\(taskID)_\(checkInID)_pre30"
            center.add(UNNotificationRequest(identifier: id, content: content, trigger: trigger), withCompletionHandler: nil)
        }

        // 2. 10 Seconds Before (`T_capture - 10s`)
        let pre10Interval = fireDate.addingTimeInterval(-10).timeIntervalSince(now)
        if pre10Interval > 2.0 {
            let content = UNMutableNotificationContent()
            content.title = "Photo check-in"
            content.body = "\(taskTitle) • in 10s"
            content.sound = .default
            content.interruptionLevel = .timeSensitive
            content.threadIdentifier = "photo_proof_\(checkInID)"
            content.userInfo = baseInfo

            let trigger = UNTimeIntervalNotificationTrigger(timeInterval: pre10Interval, repeats: false)
            let id = "\(Self.identifierPrefix)\(taskID)_\(checkInID)_pre10"
            center.add(UNNotificationRequest(identifier: id, content: content, trigger: trigger), withCompletionHandler: nil)
        }

        // 3. At `T_capture` (`0s`) and Every 30 Seconds After (`+0s, +30s, +60s, +90s, +120s, +150s`)
        let repeatOffsets: [Double] = [0, 30, 60, 90, 120, 150]
        for (idx, offset) in repeatOffsets.enumerated() {
            let pulseDate = fireDate.addingTimeInterval(offset)
            let interval = pulseDate.timeIntervalSince(now)
            guard interval > 1.0, pulseDate < taskEnd else { continue }

            let content = UNMutableNotificationContent()
            content.title = "Photo check-in"
            content.body = taskTitle
            content.sound = .default
            content.interruptionLevel = .timeSensitive
            content.threadIdentifier = "photo_proof_\(checkInID)"
            content.userInfo = baseInfo

            let trigger = UNTimeIntervalNotificationTrigger(timeInterval: interval, repeats: false)
            let id = "\(Self.identifierPrefix)\(taskID)_\(checkInID)_p\(idx)"
            center.add(UNNotificationRequest(identifier: id, content: content, trigger: trigger), withCompletionHandler: nil)
        }
    }

    // MARK: - Live Heartbeat (Zero Double Alerts With Active PiP Pill + Immediate Foreground Capture)

    func evaluateScheduledCheckIns() {
        let now = Date()

        // Expire active capture request if its countdown runs out while PiP is showing RED alert
        if let active = activeCaptureRequest, active.deadline <= now {
            markMissedAndDismiss(active)
        }

        guard !scheduledQueue.isEmpty else { return }

        // If PiP pill is currently active and a check-in is within 40s, cancel its backup banners so ONLY the red vibrating pill alerts
        if FocusPiPManager.shared.isPiPActive {
            for item in scheduledQueue where !suppressedBackupCheckInIDs.contains(item.checkInID) {
                let untilFire = item.fireDate.timeIntervalSince(now)
                if untilFire <= 40.0 && untilFire > -5.0 {
                    suppressedBackupCheckInIDs.insert(item.checkInID)
                    cancelNotificationsForCheckIn(checkInID: item.checkInID)
                }
            }
        }

        // Drop stale items well past their window
        scheduledQueue.removeAll { item in
            item.fireDate.addingTimeInterval(TimeInterval(item.captureSeconds + 180)) <= now
        }

        guard activeCaptureRequest == nil else { return }

        if let idx = scheduledQueue.firstIndex(where: { $0.fireDate <= now && !firedCheckInIDs.contains($0.checkInID) }) {
            let item = scheduledQueue.remove(at: idx)
            firedCheckInIDs.insert(item.checkInID)

            // Strict Work-Only Guard: NEVER fire Photo Proof if task was switched to Regular!
            guard isTaskAllowedForPhotoProof(taskID: item.taskID) else {
                cancelProofs(for: item.taskID)
                return
            }

            // Cancel backup banners if DailyOS is foreground OR PiP pill is actively alerting in solid RED
            if FocusPiPManager.shared.isPiPActive || UIApplication.shared.applicationState == .active {
                cancelNotificationsForCheckIn(checkInID: item.checkInID)
            }

            activeCaptureRequest = ActivePhotoProofRequest(
                id: item.checkInID,
                taskID: item.taskID,
                taskTitle: item.taskTitle,
                taskNotes: item.taskNotes,
                isInitialCheck: item.isInitialCheck,
                taskStart: item.taskStart,
                taskEnd: item.taskEnd,
                deadline: now.addingTimeInterval(TimeInterval(item.captureSeconds))
            )
            UIImpactFeedbackGenerator(style: .heavy).impactOccurred()
        }
    }

    // MARK: - Notification Tap Deep-Link Handler

    @discardableResult
    func handleNotificationInteraction(userInfo: [AnyHashable: Any]) -> Bool {
        guard (userInfo["type"] as? String) == Self.notificationType,
              let checkInID = userInfo["checkInID"] as? String,
              let taskID = userInfo["taskID"] as? String,
              let taskTitle = userInfo["taskTitle"] as? String else {
            return false
        }

        firedCheckInIDs.insert(checkInID)
        scheduledQueue.removeAll { $0.checkInID == checkInID }
        cancelNotificationsForCheckIn(checkInID: checkInID)

        // Strict Work-Only Guard: NEVER open PhotoProofCaptureSheet for a Regular task
        guard isTaskAllowedForPhotoProof(taskID: taskID) else {
            cancelProofs(for: taskID)
            return true
        }

        let taskNotes = (userInfo["taskNotes"] as? String) ?? ""
        let isInitial = (userInfo["isInitialCheck"] as? Bool) ?? false
        let startTs = (userInfo["taskStartTimestamp"] as? Double) ?? Date().timeIntervalSince1970
        let endTs = (userInfo["taskEndTimestamp"] as? Double) ?? Date().addingTimeInterval(1800).timeIntervalSince1970
        let captureSecs = PhotoProofSettings.photoCaptureSeconds
        let freshDeadline = Date().addingTimeInterval(TimeInterval(captureSecs))

        if activeCaptureRequest?.id != checkInID {
            activeCaptureRequest = ActivePhotoProofRequest(
                id: checkInID,
                taskID: taskID,
                taskTitle: taskTitle,
                taskNotes: taskNotes,
                isInitialCheck: isInitial,
                taskStart: Date(timeIntervalSince1970: startTs),
                taskEnd: Date(timeIntervalSince1970: endTs),
                deadline: freshDeadline
            )
        }
        return true
    }

    // MARK: - Clean Cancellation Helpers

    func cancelNotificationsForCheckIn(checkInID: String) {
        let marker = "_\(checkInID)_"
        center.getPendingNotificationRequests { [weak self] requests in
            let ids = requests.map(\.identifier).filter { $0.contains(marker) }
            if !ids.isEmpty {
                self?.center.removePendingNotificationRequests(withIdentifiers: ids)
            }
        }
        center.getDeliveredNotifications { [weak self] notifications in
            let ids = notifications.map(\.request.identifier).filter { $0.contains(marker) }
            if !ids.isEmpty {
                self?.center.removeDeliveredNotifications(withIdentifiers: ids)
            }
        }
    }

    func cancelProofs(for taskID: String) {
        scheduledQueue.removeAll { $0.taskID == taskID }
        if activeCaptureRequest?.taskID == taskID {
            AlarmAudioManager.shared.stopTaskEscalationRamp()
            activeCaptureRequest = nil
        }
        FocusNudgeScheduler.shared.cancelExtra2MinNotifications(for: taskID)
        cancelPendingCheckIns(forTaskID: taskID)
    }

    private func cancelPendingCheckIns(forTaskID taskID: String, preservingCheckInIDs: Set<String> = []) {
        let prefix = "\(Self.identifierPrefix)\(taskID)_"
        let preserveMarkers = preservingCheckInIDs.map { "_\($0)_" }
        center.getPendingNotificationRequests { [weak self] requests in
            let ids = requests.map(\.identifier).filter { id in
                guard id.hasPrefix(prefix) else { return false }
                if !preserveMarkers.isEmpty && preserveMarkers.contains(where: { id.contains($0) }) {
                    return false
                }
                return true
            }
            if !ids.isEmpty {
                self?.center.removePendingNotificationRequests(withIdentifiers: ids)
            }
        }
        center.getDeliveredNotifications { [weak self] notifications in
            let ids = notifications.map(\.request.identifier).filter { id in
                guard id.hasPrefix(prefix) else { return false }
                if !preserveMarkers.isEmpty && preserveMarkers.contains(where: { id.contains($0) }) {
                    return false
                }
                return true
            }
            if !ids.isEmpty {
                self?.center.removeDeliveredNotifications(withIdentifiers: ids)
            }
        }
    }

    func cancelAllProofs() {
        activeCaptureRequest = nil
        scheduledQueue.removeAll()
        firedCheckInIDs.removeAll()
        suppressedBackupCheckInIDs.removeAll()
        center.getPendingNotificationRequests { [weak self] requests in
            let ids = requests.map(\.identifier).filter { $0.hasPrefix(Self.identifierPrefix) }
            if !ids.isEmpty {
                self?.center.removePendingNotificationRequests(withIdentifiers: ids)
            }
        }
        center.getDeliveredNotifications { [weak self] notifications in
            let ids = notifications.map(\.request.identifier).filter { $0.hasPrefix(Self.identifierPrefix) }
            if !ids.isEmpty {
                self?.center.removeDeliveredNotifications(withIdentifiers: ids)
            }
        }
    }

    func markVerifiedAndDismiss(_ request: ActivePhotoProofRequest) {
        AlarmAudioManager.shared.stopTaskEscalationRamp()
        cancelNotificationsForCheckIn(checkInID: request.id)
        FocusNudgeScheduler.shared.cancelExtra2MinNotifications(for: request.taskID)
        PhotoProofLogStore.recordVerified(taskID: request.taskID)
        logRevision += 1
        handleInitialPhotoSubmitted(for: request)
        activeCaptureRequest = nil
    }

    func markMissedAndDismiss(_ request: ActivePhotoProofRequest) {
        AlarmAudioManager.shared.stopTaskEscalationRamp()
        cancelNotificationsForCheckIn(checkInID: request.id)
        FocusNudgeScheduler.shared.cancelExtra2MinNotifications(for: request.taskID)
        PhotoProofLogStore.recordMissed(taskID: request.taskID)
        logRevision += 1
        activeCaptureRequest = nil
    }

    /// "Extra 2 min" Ready Buffer from Photo Proof Capture Sheet:
    /// Immediately silences audio/haptics, closes the camera sheet for 2 full minutes,
    /// and schedules an exact +2 minute return trigger (foreground auto-reopen + background/locked alert).
    func triggerExtra2Min(for request: ActivePhotoProofRequest) {
        AlarmAudioManager.shared.stopTaskEscalationRamp()
        cancelNotificationsForCheckIn(checkInID: request.id)
        activeCaptureRequest = nil

        let returnDate = Date().addingTimeInterval(120.0)
        let newCheckInID = "extra2m_\(UUID().uuidString.prefix(8))"
        let captureSecs = PhotoProofSettings.photoCaptureSeconds

        scheduledQueue.append(
            ScheduledCheckIn(
                checkInID: newCheckInID,
                taskID: request.taskID,
                taskTitle: request.taskTitle,
                taskNotes: request.taskNotes,
                isInitialCheck: request.isInitialCheck,
                isRandomized: false,
                fireDate: returnDate,
                taskStart: request.taskStart,
                taskEnd: max(request.taskEnd, returnDate.addingTimeInterval(TimeInterval(captureSecs + 60))),
                captureSeconds: captureSecs
            )
        )

        FocusNudgeScheduler.shared.scheduleExtra2MinReturn(
            taskID: request.taskID,
            title: request.taskTitle,
            location: "",
            taskNotes: request.taskNotes,
            startDate: request.taskStart,
            endDate: request.taskEnd,
            requiresPhotoProof: true,
            isPhotoCheckIn: true
        )
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
    }

    func reopenAfterExtra2Min(
        taskID: String,
        taskTitle: String,
        taskNotes: String,
        taskStart: Date,
        taskEnd: Date
    ) {
        guard isTaskAllowedForPhotoProof(taskID: taskID) else {
            cancelProofs(for: taskID)
            return
        }
        scheduledQueue.removeAll { $0.taskID == taskID && $0.checkInID.hasPrefix("extra2m_") }
        let captureSecs = PhotoProofSettings.photoCaptureSeconds
        activeCaptureRequest = ActivePhotoProofRequest(
            id: "extra2m_open_\(UUID().uuidString.prefix(6))",
            taskID: taskID,
            taskTitle: taskTitle,
            taskNotes: taskNotes,
            isInitialCheck: false,
            taskStart: taskStart,
            taskEnd: taskEnd,
            deadline: Date().addingTimeInterval(TimeInterval(captureSecs))
        )
    }
}
