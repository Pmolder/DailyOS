import Foundation
import UserNotifications
#if canImport(AlarmKit)
import AlarmKit
import SwiftUI
#endif

/// Calm Scheduled Timed Task Notification & 3-Minute Escalation Scheduler (v4.6.0):
/// Applies EXCLUSIVELY to scheduled timed tasks (`FocusTaskItem` with `startTime != nil`)
/// and selected Google/Apple Calendar events (NEVER for self-started Anytime / Quick Deep Work tasks):
/// 1. 5 min before start: `07:00 • [Task Title]` / `Starts in 5 min`
/// 2. Minutes 0 → 3 (`T+0m`, `T+1m`, `T+2m`): calm minimalistic notifications (`Time to start` / `Tap to begin.`)
/// 3. At `T + 3 min` if still not started: Task Escalation Alarm burst (`focus_warning.wav`, Time-Sensitive,
///    plus optional iOS 26 AlarmKit schedule) and calm periodic follow-ups every 2–3 min if unlocked in another app.
/// 4. `Extra 2 min` Ready Buffer: schedules an exact `+2 minute` return notification (+ follow-up escalation).
@MainActor
final class FocusNudgeScheduler {
    static let shared = FocusNudgeScheduler()

    static let idPrefix = "focus_nudge_"
    static let startNudgeType = "focus_start_nudge"
    static let pre5HeadsUpType = "focus_pre5_nudge"
    static let taskEscalationType = "task_escalation_3m"
    static let extra2MinReturnType = "extra_2m_return"

    private static let maxTotalScheduledSlots = 30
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
        let requiresPhotoProof: Bool
    }

    // MARK: - Reschedule Upcoming Scheduled Task Start & 3-Min Escalation Notifications

    func rescheduleUpcomingNudges(
        tasks: [FocusTaskItem],
        calendarBlocks: [FocusBlockDisplayItem]
    ) {
        // Do not schedule overlapping transient nudges while an alarm screen is open
        guard !AlarmSuppressionState.shared.isAnyAlarmScreenActive else { return }

        let now = Date()
        let todayKey = HabitItem.dateKey(for: now)
        let acknowledged = acknowledgedTaskIDsByDay[todayKey] ?? []
        let linkedIDs = Set(tasks.compactMap(\.googleCalendarEventID).filter { !$0.isEmpty })
        let horizon = now.addingTimeInterval(24 * 3600)

        var entries: [TimedFocusEntry] = []

        // 1. Pre-scheduled timed FocusTaskItems ONLY (`startTime != nil`)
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
            entries.append(
                TimedFocusEntry(
                    taskID: block.id,
                    title: block.title,
                    location: block.trimmedLocation,
                    taskNotes: block.notes,
                    startDate: block.startDate,
                    endDate: block.endDate,
                    durationMinutes: max(5, Int(round(block.durationMinutes))),
                    requiresPhotoProof: CalendarPhotoProofStore.isEnabled(forKey: calProofKey)
                )
            )
        }

        let sorted = entries.sorted { $0.startDate < $1.startDate }

        center.getPendingNotificationRequests { [weak self] requests in
            let staleIDs = requests
                .map(\.identifier)
                .filter { $0.hasPrefix(Self.idPrefix) && !$0.contains("_extra2m_") }
            if !staleIDs.isEmpty {
                self?.center.removePendingNotificationRequests(withIdentifiers: staleIDs)
            }

            Task { @MainActor [weak self] in
                guard let self else { return }
                var budgetRemaining = Self.maxTotalScheduledSlots
                for (entryIndex, entry) in sorted.enumerated() {
                    guard budgetRemaining > 0 else { break }
                    let used = self.scheduleSequence(
                        for: entry,
                        includeAlarmKit: entryIndex == 0,
                        slotBudget: budgetRemaining
                    )
                    budgetRemaining -= used
                }
            }
        }
    }

    @discardableResult
    private func scheduleSequence(
        for entry: TimedFocusEntry,
        includeAlarmKit: Bool,
        slotBudget: Int
    ) -> Int {
        let now = Date()
        let safeID = sanitizeID(entry.taskID)
        let f = DateFormatter()
        f.calendar = ISOWeekCalendar.current
        f.timeZone = TimeZone.current
        f.dateFormat = "HH:mm"
        let startHHmm = f.string(from: entry.startDate)
        var scheduledCount = 0

        let baseUserInfo: [String: Any] = [
            "taskID": entry.taskID,
            "safeID": safeID,
            "taskTitle": entry.title,
            "taskNotes": entry.taskNotes,
            "location": entry.location,
            "startTs": entry.startDate.timeIntervalSince1970,
            "endTs": entry.endDate.timeIntervalSince1970,
            "requiresPhotoProof": entry.requiresPhotoProof
        ]

        // 1. 5 Minutes Before Start (`07:00 • [Task Title]` / `Starts in 5 min`)
        if scheduledCount < slotBudget {
            let pre5Interval = entry.startDate.addingTimeInterval(-300).timeIntervalSince(now)
            if pre5Interval > 2.0 {
                let content = UNMutableNotificationContent()
                content.title = "\(startHHmm) • \(entry.title)"
                content.body = "Starts in 5 min"
                content.sound = .default
                content.interruptionLevel = .timeSensitive
                content.threadIdentifier = "focus_start_\(safeID)"
                var info = baseUserInfo
                info["type"] = Self.pre5HeadsUpType
                content.userInfo = info

                let trigger = UNTimeIntervalNotificationTrigger(timeInterval: pre5Interval, repeats: false)
                let req = UNNotificationRequest(identifier: "\(Self.idPrefix)\(safeID)_pre5", content: content, trigger: trigger)
                center.add(req, withCompletionHandler: nil)
                scheduledCount += 1
            }
        }

        // 2. Minutes 0 → 3 Calm Notifications (`T+0m`, `T+1m`, `T+2m`)
        let calmOffsets: [(idx: Int, secs: TimeInterval, body: String)] = [
            (0, 0, "Time to start"),
            (1, 60, "Tap to begin."),
            (2, 120, "Tap to begin.")
        ]

        for step in calmOffsets {
            guard scheduledCount < slotBudget else { break }
            let fireDate = entry.startDate.addingTimeInterval(step.secs)
            let interval = fireDate.timeIntervalSince(now)
            guard interval > 1.0, fireDate < entry.endDate else { continue }

            let content = UNMutableNotificationContent()
            content.title = step.idx == 0 ? entry.title : "\(startHHmm) • \(entry.title)"
            content.body = step.body
            content.sound = .default
            content.interruptionLevel = .timeSensitive
            content.threadIdentifier = "focus_start_\(safeID)"
            var info = baseUserInfo
            info["type"] = Self.startNudgeType
            info["burstIndex"] = step.idx
            content.userInfo = info

            let trigger = UNTimeIntervalNotificationTrigger(timeInterval: interval, repeats: false)
            let req = UNNotificationRequest(identifier: "\(Self.idPrefix)\(safeID)_s\(step.idx)", content: content, trigger: trigger)
            center.add(req, withCompletionHandler: nil)
            scheduledCount += 1
        }

        // 3. At T + 3 Minutes (`+180s`, `+210s`, `+240s`): Task Escalation Alarm Burst (lock-screen wake)
        let escalationOffsets: [TimeInterval] = [180, 210, 240]
        for (idx, offset) in escalationOffsets.enumerated() {
            guard scheduledCount < slotBudget else { break }
            let fireDate = entry.startDate.addingTimeInterval(offset)
            let interval = fireDate.timeIntervalSince(now)
            guard interval > 1.0, fireDate < entry.endDate else { continue }

            let content = UNMutableNotificationContent()
            content.title = "\(startHHmm) • \(entry.title)"
            content.body = "Tap to begin."
            content.sound = UNNotificationSound(named: UNNotificationSoundName("focus_warning.wav"))
            content.interruptionLevel = .timeSensitive
            content.threadIdentifier = "focus_start_\(safeID)"
            var info = baseUserInfo
            info["type"] = Self.taskEscalationType
            info["escalationIndex"] = idx
            content.userInfo = info

            let trigger = UNTimeIntervalNotificationTrigger(timeInterval: interval, repeats: false)
            let req = UNNotificationRequest(identifier: "\(Self.idPrefix)\(safeID)_esc\(idx)", content: content, trigger: trigger)
            center.add(req, withCompletionHandler: nil)
            scheduledCount += 1
        }

        // 4. Calm periodic follow-up reminders every 2–3 min if unlocked in another app (`+5m`, `+8m`)
        let gentleFollowUps: [TimeInterval] = [300, 480]
        for (idx, offset) in gentleFollowUps.enumerated() {
            guard scheduledCount < slotBudget else { break }
            let fireDate = entry.startDate.addingTimeInterval(offset)
            let interval = fireDate.timeIntervalSince(now)
            guard interval > 1.0, fireDate < entry.endDate else { continue }

            let content = UNMutableNotificationContent()
            content.title = entry.title
            content.body = "Tap to begin."
            content.sound = .default
            content.interruptionLevel = .timeSensitive
            content.threadIdentifier = "focus_start_\(safeID)"
            var info = baseUserInfo
            info["type"] = Self.startNudgeType
            info["burstIndex"] = 10 + idx
            content.userInfo = info

            let trigger = UNTimeIntervalNotificationTrigger(timeInterval: interval, repeats: false)
            let req = UNNotificationRequest(identifier: "\(Self.idPrefix)\(safeID)_f\(idx)", content: content, trigger: trigger)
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

    // MARK: - Exact "+2 Minute" Ready Buffer Return Trigger (Background / Locked Safe)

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
            "requiresPhotoProof": requiresPhotoProof,
            "isPhotoCheckIn": isPhotoCheckIn
        ]

        // Exact +2 min ready notification
        let readyContent = UNMutableNotificationContent()
        readyContent.title = isPhotoCheckIn ? "Photo check-in" : title
        readyContent.body = isPhotoCheckIn ? title : "Time to start"
        readyContent.sound = .default
        readyContent.interruptionLevel = .timeSensitive
        readyContent.threadIdentifier = "focus_extra2m_\(safeID)"
        readyContent.userInfo = baseInfo

        let readyTrigger = UNTimeIntervalNotificationTrigger(timeInterval: 120.0, repeats: false)
        let readyReq = UNNotificationRequest(
            identifier: "\(Self.idPrefix)\(safeID)_extra2m_0",
            content: readyContent,
            trigger: readyTrigger
        )
        center.add(readyReq, withCompletionHandler: nil)

        // Follow-up escalation alert 30s later if ignored while locked
        let escContent = UNMutableNotificationContent()
        escContent.title = isPhotoCheckIn ? "Photo check-in" : title
        escContent.body = "Tap to begin."
        escContent.sound = UNNotificationSound(named: UNNotificationSoundName("focus_warning.wav"))
        escContent.interruptionLevel = .timeSensitive
        escContent.threadIdentifier = "focus_extra2m_\(safeID)"
        var escInfo = baseInfo
        escInfo["type"] = isPhotoCheckIn ? Self.extra2MinReturnType : Self.taskEscalationType
        escContent.userInfo = escInfo

        let escTrigger = UNTimeIntervalNotificationTrigger(timeInterval: 150.0, repeats: false)
        let escReq = UNNotificationRequest(
            identifier: "\(Self.idPrefix)\(safeID)_extra2m_1",
            content: escContent,
            trigger: escTrigger
        )
        center.add(escReq, withCompletionHandler: nil)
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

    // MARK: - Optional iOS 26 AlarmKit Task Escalation Helper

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
               || type == Self.taskEscalationType
               || type == Self.extra2MinReturnType),
              let taskID = userInfo["taskID"] as? String else {
            return false
        }

        let title = (userInfo["taskTitle"] as? String) ?? "Focus Task"
        let notes = (userInfo["taskNotes"] as? String) ?? ""
        let loc = (userInfo["location"] as? String) ?? ""
        let startTs = (userInfo["startTs"] as? Double) ?? Date().timeIntervalSince1970
        let endTs = (userInfo["endTs"] as? Double) ?? Date().addingTimeInterval(3600).timeIntervalSince1970
        let proofOn = (userInfo["requiresPhotoProof"] as? Bool) ?? false
        let isPhotoCheckIn = (userInfo["isPhotoCheckIn"] as? Bool) ?? false

        let startDate = Date(timeIntervalSince1970: startTs)
        let endDate = Date(timeIntervalSince1970: endTs)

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
            cancelExtra2MinNotifications(for: taskID)
            FocusAutoSessionEngine.shared.presentTaskEscalation(
                taskID: taskID,
                title: title,
                cue: loc.isEmpty ? "" : "at \(loc)",
                taskNotes: notes,
                startDate: startDate,
                endDate: endDate,
                requiresPhotoProof: proofOn,
                startAudioRamp: type == Self.taskEscalationType
            )
            return true
        }

        // Pre-start -5m heads-up tapped before actual startDate: never start early and keep T+0m start nudge armed
        if Date() < startDate {
            return true
        }

        // Calm T+0..2m tap -> cancel remaining nudges & 3-min escalation, open timer directly
        acknowledgeAndClear(taskID: taskID)
        FocusAutoSessionEngine.shared.focusOnScheduledBlock(
            taskID: taskID,
            title: title,
            cue: loc.isEmpty ? "" : "at \(loc)",
            taskNotes: notes,
            startDate: startDate,
            endDate: endDate,
            requiresPhotoProof: proofOn,
            autoStartTracking: true,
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
}
