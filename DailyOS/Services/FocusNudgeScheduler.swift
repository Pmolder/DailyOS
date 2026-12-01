import Foundation
import UserNotifications
#if canImport(AlarmKit)
import AlarmKit
import SwiftUI
#endif

/// Scheduled Task Notification & Work-Mode 15-Second Escalation Scheduler (v4.6.2):
/// - Strict 58-slot app-wide pending notification budget:
///   1. Respects all enabled Morning Alarm pending notifications (and active alerts/today's habits).
///   2. Pass 1: Schedules the single `T - 5 min` notification (`[HH:mm] • [Task Title]` / `Starts in 5 min`)
///      for EVERY upcoming Regular AND Work task over the next 24 hours (manual today+tomorrow + Google/Apple Calendar).
///   3. Regular Tasks (`isWorkSession == false`): STRICTLY ONLY `T - 5 min`. ZERO `-1m`, `+0m`, `+1m`, `+2m`, or `15s` alerts!
///   4. Pass 2: Schedules `-1m`, `+0m`, `+1m`, `+2m`, and dynamically capped `15s` escalation bursts (`T+3:00`, `T+3:15`, ...)
///      STRICTLY ONLY for the soonest upcoming Work session (`isWorkSession == true`), staying `<= 58` app-wide.
@MainActor
final class FocusNudgeScheduler {
    static let shared = FocusNudgeScheduler()

    static let idPrefix = "focus_nudge_"
    static let startNudgeType = "focus_start_nudge"
    static let pre5HeadsUpType = "focus_pre5_nudge"
    static let pre1HeadsUpType = "focus_pre1_nudge"
    static let taskEscalationType = "task_escalation_3m"
    static let extra2MinReturnType = "extra_2m_return"

    private static let maxTotalPendingCap = 58
    private static let maxImminentEscalationSlots = 16
    private let center = UNUserNotificationCenter.current()
    private var acknowledgedTaskIDsByDay: [String: Set<String>] = [:]
    private var scheduledAlarmKitIDs: [String: UUID] = [:]
    private var rescheduleGeneration: Int = 0

    private init() {}

    struct TimedFocusEntry {
        let taskID: String
        let title: String
        let location: String
        let taskNotes: String
        let startDate: Date
        let endDate: Date
        let durationMinutes: Int
        let isWorkSession: Bool
        let requiresPhotoProof: Bool
        let wasStarted: Bool
    }

    // MARK: - Convenience Full-Store Reschedule (Today + Tomorrow Manual + All Calendar Events)

    func rescheduleFromStore() {
        let tasks = Self.fetchTodayAndTomorrowTasks()
        rescheduleUpcomingNudges(
            tasks: tasks,
            calendarBlocks: FocusAccountabilityManager.shared.upcomingBlocks
        )
    }

    static func fetchTodayAndTomorrowTasks() -> [FocusTaskItem] {
        let now = Date()
        let todayKey = HabitItem.dateKey(for: now)
        let tomorrow = ISOWeekCalendar.current.date(byAdding: .day, value: 1, to: now) ?? now.addingTimeInterval(86400)
        let tomorrowKey = HabitItem.dateKey(for: tomorrow)
        return SharedModelContainer.shared.fetchFocusTasks().filter {
            $0.dayKey == todayKey || $0.dayKey == tomorrowKey
        }
    }

    // MARK: - Reschedule Upcoming Scheduled Task Notifications (Strict Priority Budgeting <= 58 App-Wide)

    func rescheduleUpcomingNudges(
        tasks: [FocusTaskItem],
        calendarBlocks: [FocusBlockDisplayItem]
    ) {
        guard !AlarmSuppressionState.shared.isAnyAlarmScreenActive else { return }

        let now = Date()
        let todayKey = HabitItem.dateKey(for: now)
        let tomorrow = ISOWeekCalendar.current.date(byAdding: .day, value: 1, to: now) ?? now.addingTimeInterval(86400)
        let tomorrowKey = HabitItem.dateKey(for: tomorrow)
        let acknowledged = (acknowledgedTaskIDsByDay[todayKey] ?? []).union(acknowledgedTaskIDsByDay[tomorrowKey] ?? [])

        // Ensure BOTH today and tomorrow manual FocusTaskItems are always included for the 24h horizon
        var mergedTasksByID: [UUID: FocusTaskItem] = [:]
        for t in tasks { mergedTasksByID[t.id] = t }
        for t in SharedModelContainer.shared.fetchFocusTasks(dayKey: tomorrowKey) where mergedTasksByID[t.id] == nil {
            mergedTasksByID[t.id] = t
        }
        let allTasks = Array(mergedTasksByID.values)

        let linkedIDs = Set(allTasks.compactMap(\.googleCalendarEventID).filter { !$0.isEmpty })
        let horizon = now.addingTimeInterval(24 * 3600)

        var entries: [TimedFocusEntry] = []

        // 1. Pre-scheduled timed FocusTaskItems (`startTime != nil`) for today + tomorrow
        for task in allTasks where !task.isCompleted {
            guard let start = task.startTime else { continue }
            let end = start.addingTimeInterval(TimeInterval(max(5, task.durationMinutes) * 60))
            guard end > now, start <= horizon else { continue }
            let id = task.id.uuidString
            guard !acknowledged.contains(id) else { continue }
            let isWork = task.isWorkSession
            entries.append(
                TimedFocusEntry(
                    taskID: id,
                    title: task.title,
                    location: task.trimmedLocation,
                    taskNotes: task.notes,
                    startDate: start,
                    endDate: end,
                    durationMinutes: task.durationMinutes,
                    isWorkSession: isWork,
                    requiresPhotoProof: isWork && task.requiresPhotoProof,
                    wasStarted: task.wasStarted
                )
            )
        }

        // 2. Selected Google / Apple Calendar events & Google Tasks (next 24h)
        for block in calendarBlocks where !block.isAllDay {
            if let rID = block.remoteEventID, linkedIDs.contains(rID) { continue }
            let compKey = CalendarEventCompletionStore.eventKey(for: block)
            if CalendarEventCompletionStore.shared.isCompleted(eventKey: compKey) { continue }
            guard block.endDate > now, block.startDate <= horizon else { continue }
            guard !acknowledged.contains(block.id) else { continue }
            let calProofKey = CalendarPhotoProofStore.stableKey(for: block)
            let isWork = CalendarWorkModeStore.shared.isWorkSession(block)
            let started = CalendarEventCompletionStore.shared.wasStarted(eventKey: compKey)
            entries.append(
                TimedFocusEntry(
                    taskID: block.id,
                    title: block.title,
                    location: block.trimmedLocation,
                    taskNotes: block.notes,
                    startDate: block.startDate,
                    endDate: block.endDate,
                    durationMinutes: max(5, Int(round(block.durationMinutes))),
                    isWorkSession: isWork,
                    requiresPhotoProof: isWork && CalendarPhotoProofStore.isEnabled(forKey: calProofKey),
                    wasStarted: started
                )
            )
        }

        let sorted = entries.sorted { $0.startDate < $1.startDate }
        rescheduleGeneration &+= 1
        let expectedGeneration = rescheduleGeneration

        center.getPendingNotificationRequests { [weak self] requests in
            Task { @MainActor [weak self] in
                guard let self, self.rescheduleGeneration == expectedGeneration else { return }

                let staleIDs = requests
                    .map(\.identifier)
                    .filter { $0.hasPrefix(Self.idPrefix) && !$0.contains("_extra2m_") }
                if !staleIDs.isEmpty {
                    self.center.removePendingNotificationRequests(withIdentifiers: staleIDs)
                }

                // Respect enabled Morning Alarms (and all non-focus_nudge notifications) within the 58-slot cap.
                // If 30-day habit reminders filled the queue beyond 58, only trim farthest-future (> 24h) habit slots
                // so Morning Alarms and today's 24h habits stay 100% untouched while all 24h T-5m task alerts fit!
                let nonStale = requests.filter { !($0.identifier.hasPrefix(Self.idPrefix) && !$0.identifier.contains("_extra2m_")) }
                let farFutureHabits: [(id: String, date: Date)] = nonStale.compactMap { req in
                    guard req.identifier.hasPrefix("habit_"),
                          let calTrigger = req.trigger as? UNCalendarNotificationTrigger,
                          let fireDate = calTrigger.nextTriggerDate(),
                          fireDate > horizon else {
                        return nil
                    }
                    return (req.identifier, fireDate)
                }.sorted { $0.date > $1.date } // Farthest future first

                let farFutureHabitIDSet = Set(farFutureHabits.map(\.id))
                let protectedOtherCount = nonStale.filter { !farFutureHabitIDSet.contains($0.identifier) }.count

                // Calculate desired Focus slots (Pass 1: all T-5m; Pass 2: soonest unstarted Work session escalations)
                let pass1Needed = sorted.filter { $0.startDate.addingTimeInterval(-300).timeIntervalSince(now) >= 1.0 }.count
                let maxEscOffset = TimeInterval(180 + max(0, Self.maxImminentEscalationSlots - 1) * 15)
                let soonestWorkEntry = sorted.first(where: { entry in
                    entry.isWorkSession
                    && !entry.wasStarted
                    && entry.endDate > now
                    && entry.startDate.addingTimeInterval(maxEscOffset) > now
                })
                let pass2MaxNeeded = soonestWorkEntry != nil ? (4 + Self.maxImminentEscalationSlots) : 0
                let desiredFocusSlots = pass1Needed + pass2MaxNeeded

                let currentNonStaleTotal = protectedOtherCount + farFutureHabits.count
                var trimmedHabitsCount = 0
                if currentNonStaleTotal + desiredFocusSlots > Self.maxTotalPendingCap && !farFutureHabits.isEmpty {
                    let excess = (currentNonStaleTotal + desiredFocusSlots) - Self.maxTotalPendingCap
                    let toTrim = Array(farFutureHabits.prefix(min(farFutureHabits.count, excess))).map(\.id)
                    if !toTrim.isEmpty {
                        self.center.removePendingNotificationRequests(withIdentifiers: toTrim)
                        trimmedHabitsCount = toTrim.count
                    }
                }

                let effectiveOtherCount = protectedOtherCount + (farFutureHabits.count - trimmedHabitsCount)
                var budgetRemaining = max(0, Self.maxTotalPendingCap - effectiveOtherCount)

                // PASS 1 (Highest Focus Priority):
                // Schedule the single `T - 5 min` notification for EVERY upcoming Regular AND Work task in next 24h!
                for entry in sorted {
                    guard budgetRemaining > 0 else { break }
                    let used = self.schedulePre5HeadsUp(for: entry, slotBudget: budgetRemaining)
                    budgetRemaining -= used
                }

                // PASS 2 (Soonest Upcoming Unstarted Work Session ONLY):
                // Schedule -1m, +0m, +1m, +2m, and dynamically capped 15s escalation bursts (T+3:00, T+3:15, ...)
                // STRICTLY ONLY for the soonest upcoming Work session (`isWorkSession == true`)!
                if let imminentWork = soonestWorkEntry, budgetRemaining > 0 {
                    let used = self.scheduleWorkFollowUpAndEscalations(
                        for: imminentWork,
                        maxEscalationSlots: Self.maxImminentEscalationSlots,
                        includeAlarmKit: true,
                        slotBudget: budgetRemaining
                    )
                    budgetRemaining -= used
                }
            }
        }
    }

    // MARK: - Pass 1: Single Calm `T - 5 min` Notification (ALL Upcoming Regular & Work Tasks)

    @discardableResult
    private func schedulePre5HeadsUp(for entry: TimedFocusEntry, slotBudget: Int) -> Int {
        guard slotBudget > 0 else { return 0 }
        let now = Date()
        let pre5Interval = entry.startDate.addingTimeInterval(-300).timeIntervalSince(now)
        guard pre5Interval >= 1.0 else { return 0 }

        let safeID = sanitizeID(entry.taskID)
        let startHHmm = formatHHmm(entry.startDate)

        let content = UNMutableNotificationContent()
        content.title = "\(startHHmm) • \(entry.title)"
        content.body = "Starts in 5 min"
        content.sound = .default
        content.interruptionLevel = .timeSensitive
        content.threadIdentifier = entry.isWorkSession ? "focus_work_\(safeID)" : "focus_reg_\(safeID)"
        content.userInfo = [
            "type": Self.pre5HeadsUpType,
            "taskID": entry.taskID,
            "safeID": safeID,
            "taskTitle": entry.title,
            "taskNotes": entry.taskNotes,
            "location": entry.location,
            "startTs": entry.startDate.timeIntervalSince1970,
            "endTs": entry.endDate.timeIntervalSince1970,
            "isWorkSession": entry.isWorkSession,
            "requiresPhotoProof": entry.isWorkSession && entry.requiresPhotoProof
        ]

        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: pre5Interval, repeats: false)
        let req = UNNotificationRequest(identifier: "\(Self.idPrefix)\(safeID)_pre5", content: content, trigger: trigger)
        center.add(req, withCompletionHandler: nil)
        return 1
    }

    // MARK: - Pass 2: Soonest Work Session ONLY (-1m, +0m, +1m, +2m, and Dynamically Capped T+3m 15s Bursts)

    @discardableResult
    private func scheduleWorkFollowUpAndEscalations(
        for entry: TimedFocusEntry,
        maxEscalationSlots: Int,
        includeAlarmKit: Bool,
        slotBudget: Int
    ) -> Int {
        guard entry.isWorkSession, slotBudget > 0 else { return 0 }
        let now = Date()
        let safeID = sanitizeID(entry.taskID)
        let startHHmm = formatHHmm(entry.startDate)
        var scheduledCount = 0

        let baseUserInfo: [String: Any] = [
            "taskID": entry.taskID,
            "safeID": safeID,
            "taskTitle": entry.title,
            "taskNotes": entry.taskNotes,
            "location": entry.location,
            "startTs": entry.startDate.timeIntervalSince1970,
            "endTs": entry.endDate.timeIntervalSince1970,
            "isWorkSession": true,
            "requiresPhotoProof": entry.requiresPhotoProof
        ]

        // 1. T - 1 min
        if scheduledCount < slotBudget {
            let interval = entry.startDate.addingTimeInterval(-60).timeIntervalSince(now)
            if interval >= 1.0 {
                let content = UNMutableNotificationContent()
                content.title = "In 1 min: \(entry.title)"
                content.body = "Starts at \(startHHmm)"
                content.sound = .default
                content.interruptionLevel = .timeSensitive
                content.threadIdentifier = "focus_work_\(safeID)"
                var info = baseUserInfo
                info["type"] = Self.pre1HeadsUpType
                content.userInfo = info

                let req = UNNotificationRequest(
                    identifier: "\(Self.idPrefix)\(safeID)_pre1",
                    content: content,
                    trigger: UNTimeIntervalNotificationTrigger(timeInterval: interval, repeats: false)
                )
                center.add(req, withCompletionHandler: nil)
                scheduledCount += 1
            }
        }

        // 2. T + 0m, T + 1m, T + 2m (each evaluated independently!)
        let startSteps: [(idx: Int, secs: TimeInterval, body: String)] = [
            (0, 0, "Time to start"),
            (1, 60, "Started 1 min ago"),
            (2, 120, "Started 2 min ago")
        ]

        for step in startSteps {
            guard scheduledCount < slotBudget else { break }
            let fireDate = entry.startDate.addingTimeInterval(step.secs)
            let interval = fireDate.timeIntervalSince(now)
            guard interval >= 1.0, fireDate < entry.endDate else { continue }

            let content = UNMutableNotificationContent()
            content.title = entry.title
            content.body = step.body
            content.sound = .default
            content.interruptionLevel = .timeSensitive
            content.threadIdentifier = "focus_work_\(safeID)"
            var info = baseUserInfo
            info["type"] = Self.startNudgeType
            info["burstIndex"] = step.idx
            content.userInfo = info

            let req = UNNotificationRequest(
                identifier: "\(Self.idPrefix)\(safeID)_s\(step.idx)",
                content: content,
                trigger: UNTimeIntervalNotificationTrigger(timeInterval: interval, repeats: false)
            )
            center.add(req, withCompletionHandler: nil)
            scheduledCount += 1
        }

        // 3. T + 3 min & Every 15 Seconds After (`T+3:00`, `T+3:15`, `T+3:30`, ... dynamically capped to remaining budget <= 58)
        let dynamicEscalationCap = min(maxEscalationSlots, max(0, slotBudget - scheduledCount))
        if dynamicEscalationCap > 0 {
            WavFileSynthesizer.ensureCustomSoundsInstalled()
            for idx in 0..<dynamicEscalationCap {
                guard scheduledCount < slotBudget else { break }
                let offsetSecs = TimeInterval(180 + idx * 15)
                let fireDate = entry.startDate.addingTimeInterval(offsetSecs)
                let interval = fireDate.timeIntervalSince(now)
                guard interval >= 1.0, fireDate < entry.endDate else { continue }

                let content = UNMutableNotificationContent()
                content.title = "\(startHHmm) • \(entry.title)"
                content.body = "Tap to start Work Session"
                content.sound = UNNotificationSound(named: UNNotificationSoundName("focus_warning.wav"))
                content.interruptionLevel = .timeSensitive
                content.threadIdentifier = "focus_work_\(safeID)"
                var info = baseUserInfo
                info["type"] = Self.taskEscalationType
                info["escalationIndex"] = idx
                content.userInfo = info

                let req = UNNotificationRequest(
                    identifier: "\(Self.idPrefix)\(safeID)_esc\(idx)",
                    content: content,
                    trigger: UNTimeIntervalNotificationTrigger(timeInterval: interval, repeats: false)
                )
                center.add(req, withCompletionHandler: nil)
                scheduledCount += 1
            }
        }

        if includeAlarmKit {
            let escDate = entry.startDate.addingTimeInterval(180)
            if escDate > now.addingTimeInterval(5.0) && escDate < entry.endDate {
                scheduleOptionalAlarmKitEscalation(taskID: entry.taskID, title: entry.title, fireDate: escDate)
            }
        }

        return scheduledCount
    }

    // MARK: - Exact "+2 Minute" Ready Buffer Return Trigger (Work Tasks & Photo Check-Ins)

    func scheduleExtra2MinReturn(
        taskID: String,
        title: String,
        location: String,
        taskNotes: String,
        startDate: Date,
        endDate: Date,
        requiresPhotoProof: Bool,
        isPhotoCheckIn: Bool
    ) {
        let safeID = sanitizeID(taskID)
        cancelExtra2MinNotifications(for: taskID)

        let baseInfo: [String: Any] = [
            "type": Self.extra2MinReturnType,
            "taskID": taskID,
            "safeID": safeID,
            "taskTitle": title,
            "taskNotes": taskNotes,
            "location": location,
            "startTs": startDate.timeIntervalSince1970,
            "endTs": endDate.timeIntervalSince1970,
            "isWorkSession": true,
            "requiresPhotoProof": requiresPhotoProof,
            "isPhotoCheckIn": isPhotoCheckIn
        ]

        let readyContent = UNMutableNotificationContent()
        readyContent.title = isPhotoCheckIn ? "Photo check-in" : title
        readyContent.body = isPhotoCheckIn ? title : "Time to start"
        readyContent.sound = .default
        readyContent.interruptionLevel = .timeSensitive
        readyContent.threadIdentifier = "focus_extra2m_\(safeID)"
        readyContent.userInfo = baseInfo

        center.add(
            UNNotificationRequest(
                identifier: "\(Self.idPrefix)\(safeID)_extra2m_0",
                content: readyContent,
                trigger: UNTimeIntervalNotificationTrigger(timeInterval: 120.0, repeats: false)
            ),
            withCompletionHandler: nil
        )

        // Follow-up escalation alert 15s later if ignored while locked
        let escContent = UNMutableNotificationContent()
        escContent.title = isPhotoCheckIn ? "Photo check-in" : title
        escContent.body = "Tap to start Work Session"
        escContent.sound = UNNotificationSound(named: UNNotificationSoundName("focus_warning.wav"))
        escContent.interruptionLevel = .timeSensitive
        escContent.threadIdentifier = "focus_extra2m_\(safeID)"
        var escInfo = baseInfo
        escInfo["type"] = isPhotoCheckIn ? Self.extra2MinReturnType : Self.taskEscalationType
        escContent.userInfo = escInfo

        center.add(
            UNNotificationRequest(
                identifier: "\(Self.idPrefix)\(safeID)_extra2m_1",
                content: escContent,
                trigger: UNTimeIntervalNotificationTrigger(timeInterval: 135.0, repeats: false)
            ),
            withCompletionHandler: nil
        )
    }

    func cancelExtra2MinNotifications(for taskID: String) {
        let safeID = sanitizeID(taskID)
        let ids = [
            "\(Self.idPrefix)\(safeID)_extra2m_0",
            "\(Self.idPrefix)\(safeID)_extra2m_1"
        ]
        center.removePendingNotificationRequests(withIdentifiers: ids)
        center.removeDeliveredNotifications(withIdentifiers: ids)
    }

    // MARK: - Optional iOS 26 AlarmKit Work Task Escalation Helper

    private func scheduleOptionalAlarmKitEscalation(taskID: String, title: String, fireDate: Date) {
        #if canImport(AlarmKit)
        if #available(iOS 26.0, *) {
            Task { @MainActor in
                let manager = AlarmManager.shared
                guard manager.authorizationState == .authorized else { return }
                let alarmID = scheduledAlarmKitIDs[taskID] ?? UUID()
                scheduledAlarmKitIDs[taskID] = alarmID
                let alert = AlarmPresentation.Alert(
                    title: LocalizedStringResource(stringLiteral: title),
                    stopButton: AlarmButton(text: "Start", textColor: .white, systemImageName: "play.fill")
                )
                let attributes = AlarmAttributes(
                    presentation: AlarmPresentation(alert: alert),
                    metadata: DailyOSAlarmMetadata(),
                    tintColor: .indigo
                )
                let config = AlarmManager.AlarmConfiguration(
                    countdownDuration: nil,
                    schedule: .fixed(fireDate),
                    attributes: attributes,
                    sound: .default
                )
                _ = try? await manager.schedule(id: alarmID, configuration: config)
            }
        }
        #endif
    }

    private func cancelOptionalAlarmKitEscalation(taskID: String) {
        #if canImport(AlarmKit)
        if #available(iOS 26.0, *), let alarmID = scheduledAlarmKitIDs.removeValue(forKey: taskID) {
            try? AlarmManager.shared.stop(id: alarmID)
        }
        #endif
    }

    // MARK: - Self-Replacing Delivery & Tap Deep-Link Handler

    func handleDeliveredNudgeReplacement(userInfo: [AnyHashable: Any]) {
        guard (userInfo["type"] as? String) == Self.startNudgeType,
              let safeID = userInfo["safeID"] as? String,
              let burstIdx = userInfo["burstIndex"] as? Int,
              burstIdx > 0 else { return }

        let oldIDs = (0..<min(burstIdx, 3)).map { "\(Self.idPrefix)\(safeID)_s\($0)" }
        center.removeDeliveredNotifications(withIdentifiers: oldIDs)
    }

    @discardableResult
    func handleNotificationTap(userInfo: [AnyHashable: Any]) -> Bool {
        guard let type = userInfo["type"] as? String,
              (type == Self.startNudgeType
               || type == Self.pre5HeadsUpType
               || type == Self.pre1HeadsUpType
               || type == Self.taskEscalationType
               || type == Self.extra2MinReturnType),
              let taskID = userInfo["taskID"] as? String else {
            return false
        }

        let title = (userInfo["taskTitle"] as? String) ?? "Work Session"
        let notes = (userInfo["taskNotes"] as? String) ?? ""
        let startTs = (userInfo["startTs"] as? Double) ?? Date().timeIntervalSince1970
        let endTs = (userInfo["endTs"] as? Double) ?? Date().addingTimeInterval(3600).timeIntervalSince1970
        let isWork = (userInfo["isWorkSession"] as? Bool) ?? false
        let proofOn = (userInfo["requiresPhotoProof"] as? Bool) ?? false
        let isPhotoCheckIn = (userInfo["isPhotoCheckIn"] as? Bool) ?? false

        let startDate = Date(timeIntervalSince1970: startTs)
        let endDate = Date(timeIntervalSince1970: endTs)

        // Regular task 5-min heads-up OR task switched to Regular since scheduling:
        // NEVER open Work timer, escalation, or Photo Proof!
        let isCurrentlyWork = FocusAutoSessionEngine.shared.isScheduledTaskCurrentlyWorkSession(taskID: taskID)
        guard (isWork || isPhotoCheckIn) && isCurrentlyWork else {
            if type != Self.pre5HeadsUpType {
                cancelAllPendingAndDelivered(for: taskID)
            }
            return true
        }

        if type == Self.extra2MinReturnType && isPhotoCheckIn {
            cancelExtra2MinNotifications(for: taskID)
            PhotoProofScheduler.shared.reopenAfterExtra2Min(
                taskID: taskID,
                taskTitle: title,
                taskNotes: notes,
                taskStart: startDate,
                taskEnd: endDate
            )
            return true
        }

        if type == Self.taskEscalationType || type == Self.extra2MinReturnType {
            acknowledgeAndClear(taskID: taskID)
            FocusAutoSessionEngine.shared.presentTaskEscalation(
                taskID: taskID,
                title: title,
                taskNotes: notes,
                startDate: startDate,
                endDate: endDate,
                requiresPhotoProof: proofOn,
                startAudioRamp: type == Self.taskEscalationType
            )
            return true
        }

        // Pre-start (-5m / -1m) tapped before actual startDate: never start early & keep start nudges armed
        if Date() < startDate {
            return true
        }

        // T+0..2m tap on Work session -> cancel remaining nudges & escalation, open FocusActiveTimerSheet (PAUSED until Start)
        acknowledgeAndClear(taskID: taskID)
        FocusAutoSessionEngine.shared.focusOnScheduledWorkBlock(
            taskID: taskID,
            title: title,
            taskNotes: notes,
            startDate: startDate,
            endDate: endDate,
            requiresPhotoProof: proofOn,
            openTimerSheet: true
        )
        return true
    }

    /// Immediately removes ALL pending AND delivered notifications for a task WITHOUT marking it permanently
    /// acknowledged (used when switching Work -> Regular so future Regular T-5m notifications can still be rescheduled).
    func cancelAllPendingAndDelivered(for taskID: String, rescheduleAfter: Bool = false) {
        unacknowledge(taskID: taskID)
        cancelOptionalAlarmKitEscalation(taskID: taskID)
        cancelExtra2MinNotifications(for: taskID)

        let safeID = sanitizeID(taskID)
        let prefix = "\(Self.idPrefix)\(safeID)_"

        center.getDeliveredNotifications { [weak self] notifications in
            let ids = notifications.map(\.request.identifier).filter { $0.hasPrefix(prefix) }
            if !ids.isEmpty {
                self?.center.removeDeliveredNotifications(withIdentifiers: ids)
            }
        }
        center.getPendingNotificationRequests { [weak self] requests in
            let ids = requests.map(\.identifier).filter { $0.hasPrefix(prefix) }
            if !ids.isEmpty {
                self?.center.removePendingNotificationRequests(withIdentifiers: ids)
            }
            if rescheduleAfter {
                Task { @MainActor [weak self] in
                    self?.rescheduleFromStore()
                }
            }
        }
    }

    func acknowledgeAndClear(taskID: String) {
        let todayKey = HabitItem.dateKey()
        var set = acknowledgedTaskIDsByDay[todayKey] ?? []
        set.insert(taskID)
        acknowledgedTaskIDsByDay[todayKey] = set

        cancelOptionalAlarmKitEscalation(taskID: taskID)
        cancelExtra2MinNotifications(for: taskID)

        let safeID = sanitizeID(taskID)
        let prefix = "\(Self.idPrefix)\(safeID)_"

        center.getPendingNotificationRequests { [weak self] requests in
            let ids = requests.map(\.identifier).filter { $0.hasPrefix(prefix) }
            if !ids.isEmpty {
                self?.center.removePendingNotificationRequests(withIdentifiers: ids)
            }
        }
        center.getDeliveredNotifications { [weak self] notifications in
            let ids = notifications.map(\.request.identifier).filter { $0.hasPrefix(prefix) }
            if !ids.isEmpty {
                self?.center.removeDeliveredNotifications(withIdentifiers: ids)
            }
        }
    }

    func unacknowledge(taskID: String) {
        for key in Array(acknowledgedTaskIDsByDay.keys) {
            acknowledgedTaskIDsByDay[key]?.remove(taskID)
        }
    }

    func cancelAllNudges() {
        acknowledgedTaskIDsByDay.removeAll()
        for taskID in Array(scheduledAlarmKitIDs.keys) {
            cancelOptionalAlarmKitEscalation(taskID: taskID)
        }
        center.getPendingNotificationRequests { [weak self] requests in
            let ids = requests.map(\.identifier).filter { $0.hasPrefix(Self.idPrefix) }
            if !ids.isEmpty {
                self?.center.removePendingNotificationRequests(withIdentifiers: ids)
            }
        }
        center.getDeliveredNotifications { [weak self] notifications in
            let ids = notifications.map(\.request.identifier).filter { $0.hasPrefix(Self.idPrefix) }
            if !ids.isEmpty {
                self?.center.removeDeliveredNotifications(withIdentifiers: ids)
            }
        }
    }

    private func sanitizeID(_ raw: String) -> String {
        let allowed = CharacterSet.alphanumerics
        let filtered = raw.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }
        return String(filtered.prefix(24))
    }

    private func formatHHmm(_ date: Date) -> String {
        let f = DateFormatter()
        f.calendar = ISOWeekCalendar.current
        f.timeZone = TimeZone.current
        f.dateFormat = "HH:mm"
        return f.string(from: date)
    }
}
