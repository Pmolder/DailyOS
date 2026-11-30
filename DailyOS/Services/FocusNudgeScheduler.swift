import Foundation
import UserNotifications
#if canImport(AlarmKit)
import AlarmKit
import SwiftUI
#endif

/// Scheduled Task Notification & Work-Mode 15-Second Escalation Scheduler (v4.6.1):
/// - Evaluates EVERY trigger timestamp independently (`interval >= 1.0`) so short-notice tasks
///   (e.g., created 1–4 minutes before start) NEVER abort and still fire every remaining trigger!
/// - **Regular Tasks (`isWorkSession == false`):** ONLY 1 single calm `T - 5 min` notification. ZERO spam.
/// - **Work Sessions (`isWorkSession == true`):**
///   - `T - 5 min`, `T - 1 min`, `T + 0m`, `T + 1m`, `T + 2m` (Time-Sensitive)
///   - `T + 3 min` & every 15 seconds after (`+3:00, +3:15, +3:30 ...`, up to 16 slots, capped `<= 55` total pending)
///     with loud alarm `.wav` (`focus_warning.wav`) from `Library/Sounds/`.
@MainActor
final class FocusNudgeScheduler {
    static let shared = FocusNudgeScheduler()

    static let idPrefix = "focus_nudge_"
    static let startNudgeType = "focus_start_nudge"
    static let pre5HeadsUpType = "focus_pre5_nudge"
    static let pre1HeadsUpType = "focus_pre1_nudge"
    static let taskEscalationType = "task_escalation_3m"
    static let extra2MinReturnType = "extra_2m_return"

    private static let maxTotalPendingCap = 55
    private static let maxImminentEscalationSlots = 16
    private let center = UNUserNotificationCenter.current()
    private var acknowledgedTaskIDsByDay: [String: Set<String>] = [:]
    private var scheduledAlarmKitIDs: [String: UUID] = [:]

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
    }

    // MARK: - Reschedule Upcoming Scheduled Task Notifications (Respects Work vs Regular Mode)

    func rescheduleUpcomingNudges(
        tasks: [FocusTaskItem],
        calendarBlocks: [FocusBlockDisplayItem]
    ) {
        guard !AlarmSuppressionState.shared.isAnyAlarmScreenActive else { return }

        let now = Date()
        let todayKey = HabitItem.dateKey(for: now)
        let acknowledged = acknowledgedTaskIDsByDay[todayKey] ?? []
        let linkedIDs = Set(tasks.compactMap(\.googleCalendarEventID).filter { !$0.isEmpty })
        let horizon = now.addingTimeInterval(24 * 3600)

        var entries: [TimedFocusEntry] = []

        // 1. Pre-scheduled timed FocusTaskItems (`startTime != nil`)
        for task in tasks where !task.isCompleted {
            guard let start = task.startTime else { continue }
            let end = start.addingTimeInterval(TimeInterval(max(5, task.durationMinutes) * 60))
            guard end > now, start <= horizon else { continue }
            let id = task.id.uuidString
            guard !acknowledged.contains(id) else { continue }
            entries.append(
                TimedFocusEntry(
                    taskID: id,
                    title: task.title,
                    location: task.trimmedLocation,
                    taskNotes: task.notes,
                    startDate: start,
                    endDate: end,
                    durationMinutes: task.durationMinutes,
                    isWorkSession: task.isWorkSession,
                    requiresPhotoProof: task.requiresPhotoProof
                )
            )
        }

        // 2. Selected Google / Apple Calendar events & Google Tasks
        for block in calendarBlocks where !block.isAllDay {
            if let rID = block.remoteEventID, linkedIDs.contains(rID) { continue }
            let compKey = CalendarEventCompletionStore.eventKey(for: block)
            if CalendarEventCompletionStore.shared.isCompleted(eventKey: compKey) { continue }
            guard block.endDate > now, block.startDate <= horizon else { continue }
            guard !acknowledged.contains(block.id) else { continue }
            let calProofKey = CalendarPhotoProofStore.stableKey(for: block)
            let isWork = CalendarWorkModeStore.shared.isWorkSession(block)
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
                    requiresPhotoProof: CalendarPhotoProofStore.isEnabled(forKey: calProofKey)
                )
            )
        }

        let sorted = entries.sorted { $0.startDate < $1.startDate }

        center.getPendingNotificationRequests { [weak self] requests in
            let otherCount = requests.filter { !$0.identifier.hasPrefix(Self.idPrefix) || $0.identifier.contains("_extra2m_") }.count
            let staleIDs = requests
                .map(\.identifier)
                .filter { $0.hasPrefix(Self.idPrefix) && !$0.contains("_extra2m_") }
            if !staleIDs.isEmpty {
                self?.center.removePendingNotificationRequests(withIdentifiers: staleIDs)
            }

            Task { @MainActor [weak self] in
                guard let self else { return }
                var budgetRemaining = max(0, Self.maxTotalPendingCap - otherCount)
                var scheduledFirstWork = false

                for entry in sorted {
                    guard budgetRemaining > 0 else { break }
                    if entry.isWorkSession {
                        let isImminentWork = !scheduledFirstWork
                        scheduledFirstWork = true
                        let used = self.scheduleWorkSequence(
                            for: entry,
                            maxEscalationSlots: isImminentWork ? Self.maxImminentEscalationSlots : 4,
                            includeAlarmKit: isImminentWork,
                            slotBudget: budgetRemaining
                        )
                        budgetRemaining -= used
                    } else {
                        let used = self.scheduleRegularSequence(for: entry, slotBudget: budgetRemaining)
                        budgetRemaining -= used
                    }
                }
            }
        }
    }

    // MARK: - Regular Mode: ONLY 1 Single Calm `T - 5 min` Notification (ZERO Spam)

    @discardableResult
    private func scheduleRegularSequence(for entry: TimedFocusEntry, slotBudget: Int) -> Int {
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
        content.threadIdentifier = "focus_reg_\(safeID)"
        content.userInfo = [
            "type": Self.pre5HeadsUpType,
            "taskID": entry.taskID,
            "safeID": safeID,
            "taskTitle": entry.title,
            "taskNotes": entry.taskNotes,
            "location": entry.location,
            "startTs": entry.startDate.timeIntervalSince1970,
            "endTs": entry.endDate.timeIntervalSince1970,
            "isWorkSession": false,
            "requiresPhotoProof": false
        ]

        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: pre5Interval, repeats: false)
        let req = UNNotificationRequest(identifier: "\(Self.idPrefix)\(safeID)_pre5", content: content, trigger: trigger)
        center.add(req, withCompletionHandler: nil)
        return 1
    }

    // MARK: - Work Session Mode: T-5m, T-1m, T+0m, T+1m, T+2m, and T+3m+ Every 15s Alarm Escalation

    @discardableResult
    private func scheduleWorkSequence(
        for entry: TimedFocusEntry,
        maxEscalationSlots: Int,
        includeAlarmKit: Bool,
        slotBudget: Int
    ) -> Int {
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

        // 1. T - 5 min (independent timestamp check — never aborts later notifications!)
        if scheduledCount < slotBudget {
            let interval = entry.startDate.addingTimeInterval(-300).timeIntervalSince(now)
            if interval >= 1.0 {
                let content = UNMutableNotificationContent()
                content.title = "\(startHHmm) • \(entry.title)"
                content.body = "Starts in 5 min"
                content.sound = .default
                content.interruptionLevel = .timeSensitive
                content.threadIdentifier = "focus_work_\(safeID)"
                var info = baseUserInfo
                info["type"] = Self.pre5HeadsUpType
                content.userInfo = info

                let req = UNNotificationRequest(
                    identifier: "\(Self.idPrefix)\(safeID)_pre5",
                    content: content,
                    trigger: UNTimeIntervalNotificationTrigger(timeInterval: interval, repeats: false)
                )
                center.add(req, withCompletionHandler: nil)
                scheduledCount += 1
            }
        }

        // 2. T - 1 min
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

        // 3. T + 0m, T + 1m, T + 2m (each evaluated independently!)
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

        // 4. T + 3 min & Every 15 Seconds After (`T+3:00`, `T+3:15`, `T+3:30`, ... up to maxEscalationSlots)
        // High-priority Time-Sensitive with loud alarm `.wav` from `Library/Sounds/`
        WavFileSynthesizer.ensureCustomSoundsInstalled()
        for idx in 0..<maxEscalationSlots {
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

        // Regular task 5-min heads-up: never open Work timer or escalation
        guard isWork || isPhotoCheckIn else { return true }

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
        let todayKey = HabitItem.dateKey()
        acknowledgedTaskIDsByDay[todayKey]?.remove(taskID)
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
