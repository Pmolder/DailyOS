import Foundation
import UserNotifications
import Combine
import SwiftData
#if canImport(AlarmKit)
import AlarmKit
import SwiftUI

@available(iOS 26.0, *)
struct DailyOSAlarmMetadata: AlarmMetadata {}
#endif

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
            .filter { id in !preservedPrefixes.contains { id.hasPrefix($0) } }
        center.removePendingNotificationRequests(withIdentifiers: toRemove)

        let now = Date()
        var totalScheduled = preservedCount
        var alarmBurstScheduled = 0
        var habitScheduled = 0
        var summaries: [QueuedNotificationSummary] = []

        // 0. Automatic Sleep-Cycle Wind-Down Bedtime Reminders for Enabled Alarms
        for alarm in alarms where alarm.isEnabled && alarm.bedtimeReminderEnabled {
            let bed = alarm.bedtimeSchedule()
            let content = UNMutableNotificationContent()
            content.title = "Wind-down • \(alarm.formattedTime) wake"
            content.body = "Lights out by \(bed.lightsOutText) (\(alarm.sleepCycleCount) cycles)."
            content.sound = .default
            content.interruptionLevel = .timeSensitive
            content.userInfo = [
                "type": "bedtime_lockin",
                "alarmID": alarm.id.uuidString
            ]

            let activeDays = alarm.repeatDays
            if activeDays.isEmpty || activeDays.count == 7 {
                guard totalScheduled < Self.maxPendingLimit else { break }
                var comps = DateComponents()
                comps.calendar = ISOWeekCalendar.current
                comps.hour = bed.windDownHour
                comps.minute = bed.windDownMinute
                let trigger = UNCalendarNotificationTrigger(dateMatching: comps, repeats: true)
                let req = UNNotificationRequest(identifier: "bedtime_lockin_\(alarm.id.uuidString)_all", content: content, trigger: trigger)
                if (try? await center.add(req)) != nil {
                    totalScheduled += 1
                }
            } else {
                for wakeWeekday in activeDays.sorted() {
                    guard totalScheduled < Self.maxPendingLimit else { break }
                    let targetWeekday: Int
                    if bed.fallsOnPreviousDay {
                        targetWeekday = (wakeWeekday == 1) ? 7 : (wakeWeekday - 1)
                    } else {
                        targetWeekday = wakeWeekday
                    }
                    var comps = DateComponents()
                    comps.calendar = ISOWeekCalendar.current
                    comps.weekday = targetWeekday
                    comps.hour = bed.windDownHour
                    comps.minute = bed.windDownMinute
                    let trigger = UNCalendarNotificationTrigger(dateMatching: comps, repeats: true)
                    let req = UNNotificationRequest(identifier: "bedtime_lockin_\(alarm.id.uuidString)_w\(targetWeekday)", content: content, trigger: trigger)
                    if (try? await center.add(req)) != nil {
                        totalScheduled += 1
                    }
                }
            }
        }

        // 1. Native Repeating Daily / Weekday Wake-Up Alarms (+0s, +30s, +60s Time-Sensitive Bursts)
        // Uses UNCalendarNotificationTrigger(..., repeats: true) so alarms NEVER silently drop off after a few days!
        let enabledAlarms = alarms.filter { $0.isEnabled }
        let alarmBudgetCap = max(totalScheduled, min(Self.maxPendingLimit - 12, totalScheduled + 30))

        for alarm in enabledAlarms {
            guard totalScheduled < alarmBudgetCap else { break }

            let soundFileName = WavFileSynthesizer.ensureSoundscapeWavInstalled(for: alarm.soundscape)
            let activeDays = alarm.repeatDays.sorted()
            let isDaily = activeDays.isEmpty || activeDays.count == 7
            let staggerOffsets: [Int] = {
                let neededPerOffset = isDaily ? 1 : activeDays.count
                let slotsLeft = max(0, alarmBudgetCap - totalScheduled)
                if slotsLeft >= neededPerOffset * 3 { return [0, 30, 60] }
                if slotsLeft >= neededPerOffset * 2 { return [0, 30] }
                return [0]
            }()

            let nextPreviewDate = alarm.nextTriggerDate(after: now) ?? now

            if isDaily {
                for (burstIdx, secOffset) in staggerOffsets.enumerated() {
                    guard totalScheduled < alarmBudgetCap else { break }
                    let shifted = shiftedHourMinuteSecond(
                        hour: alarm.hour,
                        minute: alarm.minute,
                        weekday: nil,
                        addingSeconds: secOffset
                    )

                    var comps = DateComponents()
                    comps.calendar = ISOWeekCalendar.current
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
                        comps.calendar = ISOWeekCalendar.current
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

            await syncNativeAlarmKitIfAvailable(for: alarm)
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

    private func syncNativeAlarmKitIfAvailable(for alarm: AlarmItem) async {
        #if canImport(AlarmKit)
        if #available(iOS 26.0, *) {
            do {
                let manager = AlarmManager.shared
                if manager.authorizationState == .notDetermined {
                    _ = try await manager.requestAuthorization()
                }
                guard manager.authorizationState == .authorized else { return }

                let time = Alarm.Schedule.Relative.Time(hour: alarm.hour, minute: alarm.minute)
                let weekdays = mapToLocaleWeekdays(Array(alarm.repeatDays))
                let recurrence: Alarm.Schedule.Relative.Recurrence = weekdays.isEmpty
                    ? .weekly([.monday, .tuesday, .wednesday, .thursday, .friday, .saturday, .sunday])
                    : .weekly(weekdays)
                let schedule = Alarm.Schedule.relative(.init(time: time, repeats: recurrence))

                let alert = AlarmPresentation.Alert(
                    title: LocalizedStringResource(stringLiteral: alarm.displayLabel),
                    stopButton: AlarmButton(text: "Wake", textColor: .white, systemImageName: "sun.max.fill")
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
                    sound: .default
                )
                _ = try await manager.schedule(id: alarm.id, configuration: config)
            } catch {
                // Graceful fallback: repeating UNCalendarNotificationTrigger + AlarmAudioManager remain active
                print("[NotificationScheduler] AlarmKit fallback notice: \(error.localizedDescription)")
            }
        }
        #endif
    }

    #if canImport(AlarmKit)
    @available(iOS 26.0, *)
    private func mapToLocaleWeekdays(_ days: [Int]) -> [Locale.Weekday] {
        days.compactMap { raw in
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

    /// Cancels both pending repeating requests and delivered alerts (used when disabling or deleting an alarm).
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
        #if canImport(AlarmKit)
        if #available(iOS 26.0, *) {
            try? AlarmManager.shared.stop(id: alarmID)
        }
        #endif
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

        // 2. Wake Alarm Notification Tap
        if let alarmIDString = userInfo["alarmID"] as? String,
           let alarmUUID = UUID(uuidString: alarmIDString) {
            let alarms = SharedModelContainer.shared.fetchAlarms()
            if let matchingAlarm = alarms.first(where: { $0.id == alarmUUID }),
               AlarmEngine.shared.activeRingingAlarm == nil {
                AlarmEngine.shared.triggerAlarm(matchingAlarm, forcePresent: true)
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
