import Foundation
import Combine
import UIKit

/// Real-Time Wall-Clock Auto-Start Focus Engine + Active Deep Work Tracker + Automatic PiP Pill Driver:
/// - Scheduled timed tasks (`startTime != nil`) and Google/Apple Calendar events AUTO-START and AUTO-PLAY
///   (`isTrackingDeepWork = true`) at `startTime`, auto-open `FocusActiveTimerSheet` if foreground, clear
///   remaining 20s start notifications, and arm `FocusPiPManager` automatically for swipe-away.
/// - Self-started right-now tasks (Anytime / Quick Deep Work) start immediately with `isTrackingDeepWork = true`
///   and NEVER fire 5m / 1m / 20s start notifications.
/// - Main elapsed/total timer NEVER stops when paused — Play/Pause strictly toggles active deep work tracking.
/// - Displays exact active minutes worked out of total block minutes (`38 / 45 min worked`) on completion.
@MainActor
final class FocusAutoSessionEngine: ObservableObject {
    static let shared = FocusAutoSessionEngine()

    struct LiveSession: Equatable {
        let id: String
        let title: String
        let cue: String
        let startDate: Date
        let endDate: Date
        let isScheduledWallClock: Bool
        let requiresPhotoProof: Bool
        let taskNotes: String
    }

    struct NextUpTaskInfo: Equatable {
        let headline: String       // e.g., "Next: Gym — Upper Body • in 30m" or "All Clear Today"
        let subtitle: String       // e.g., "5-min heads-up armed before start" or "2 anytime tasks left"
        let isAllClear: Bool
        let nextStartDate: Date?
    }

    enum CompletionOverlayState: Equatable {
        case none
        case completed(
            activeWorkedMinutes: Int,
            totalBlockMinutes: Int,
            completedTitle: String,
            nextUp: NextUpTaskInfo
        )
    }

    struct ActiveTaskEscalation: Identifiable, Equatable {
        let id: String
        let title: String
        let cue: String
        let taskNotes: String
        let startDate: Date
        let endDate: Date
        let requiresPhotoProof: Bool
        let isAudioRamping: Bool

        var timeWindowLabel: String {
            let f = DateFormatter()
            f.calendar = ISOWeekCalendar.current
            f.timeZone = TimeZone.current
            f.dateFormat = "HH:mm"
            return "\(f.string(from: startDate)) – \(f.string(from: endDate))"
        }
    }

    private struct PendingExtra2MinReturn {
        let escalation: ActiveTaskEscalation
        let returnDate: Date
    }

    @Published private(set) var activeSession: LiveSession? = nil
    @Published private(set) var isTrackingDeepWork: Bool = false
    @Published private(set) var remainingSeconds: Int = 45 * 60
    @Published private(set) var activeDeepWorkSeconds: Int = 0
    @Published private(set) var completionOverlay: CompletionOverlayState = .none
    @Published var editableCue: String = ""
    @Published var adHocDurationMinutes: Int = 45
    @Published var adHocRequiresPhotoProof: Bool = false
    @Published var shouldPresentTimerSheet: Bool = false
    @Published var activeTaskEscalation: ActiveTaskEscalation? = nil

    private var tickCancellable: AnyCancellable?
    private var unloggedActiveSecondsRemainder: Int = 0
    private var dismissedScheduledIDs: Set<String> = []
    private var escalatedScheduledIDs: Set<String> = []
    private var pendingExtra2MinReturns: [String: PendingExtra2MinReturn] = [:]
    private var lastAutoEvaluatedMinuteKey: String = ""

    private init() {
        tickCancellable = Timer.publish(every: 1.0, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in
                self?.handleSecondTick()
            }
    }

    // MARK: - Derived Display Values

    var hasLiveSession: Bool {
        activeSession != nil
    }

    var sessionTitle: String {
        activeSession?.title ?? "Deep Work"
    }

    var sessionTimeWindowLabel: String {
        guard let session = activeSession, session.isScheduledWallClock else {
            return "FOCUS SESSION"
        }
        let f = DateFormatter()
        f.calendar = ISOWeekCalendar.current
        f.timeZone = TimeZone.current
        f.dateFormat = "HH:mm"
        return "\(f.string(from: session.startDate)) – \(f.string(from: session.endDate))"
    }

    var totalBlockSeconds: Int {
        guard let s = activeSession else { return max(60, adHocDurationMinutes * 60) }
        return max(60, Int(ceil(s.endDate.timeIntervalSince(s.startDate))))
    }

    var totalBlockMinutes: Int {
        max(1, Int(round(Double(totalBlockSeconds) / 60.0)))
    }

    var elapsedSeconds: Int {
        guard activeSession != nil else { return 0 }
        return max(0, min(totalBlockSeconds, totalBlockSeconds - remainingSeconds))
    }

    var elapsedMinutes: Int {
        elapsedSeconds / 60
    }

    var elapsedProgressFraction: Double {
        guard activeSession != nil, totalBlockSeconds > 0 else { return 0.0 }
        return max(0.0, min(1.0, Double(elapsedSeconds) / Double(totalBlockSeconds)))
    }

    /// Calm Elapsed-of-Total text (`0:42 / 45m`, `1m / 45m`, `35m / 45m`, `1h 05m / 1h 30m`).
    var formattedElapsedOfTotal: String {
        FocusElapsedTimeFormatter.formatElapsedOfTotal(
            elapsedSeconds: elapsedSeconds,
            totalSeconds: totalBlockSeconds
        )
    }

    var activeMinutesLoggedForSession: Int {
        activeDeepWorkSeconds / 60
    }

    var isPhotoProofArmedForCurrentSession: Bool {
        activeSession?.requiresPhotoProof ?? adHocRequiresPhotoProof
    }

    var isScheduledWallClockSession: Bool {
        activeSession?.isScheduledWallClock == true
    }

    /// Done button unlocks ONLY once the full session duration has actually elapsed (`remainingSeconds <= 0` / `now >= endDate`).
    var canCompleteActiveSession: Bool {
        guard let session = activeSession else { return false }
        return remainingSeconds <= 0 || Date() >= session.endDate
    }

    var formattedLockedRemainingLabel: String {
        let secs = max(0, remainingSeconds)
        if secs >= 3600 {
            let h = secs / 3600
            let m = Int(ceil(Double(secs % 3600) / 60.0))
            if m >= 60 {
                return "Locked • \(h + 1)h left"
            }
            return m > 0 ? "Locked • \(h)h \(m)m left" : "Locked • \(h)h left"
        }
        if secs >= 60 {
            let mins = max(1, Int(ceil(Double(secs) / 60.0)))
            return "Locked • \(mins)m left"
        }
        return "Locked • \(max(1, secs))s left"
    }

    // MARK: - Explicit Controls (Play/Pause Strictly Toggles Active Work Tracking; Main Clock Never Stops!)

    func focusOnScheduledBlock(
        taskID: String,
        title: String,
        cue: String = "",
        taskNotes: String = "",
        startDate: Date,
        endDate: Date,
        requiresPhotoProof: Bool = false,
        autoStartTracking: Bool = true,
        openTimerSheet: Bool = true
    ) {
        // Hard Guard: NEVER start a scheduled timed block before its actual startDate or after its endDate!
        let now = Date()
        guard now >= startDate && now < endDate else { return }

        completionOverlay = .none
        dismissedScheduledIDs.remove(taskID)
        escalatedScheduledIDs.insert(taskID)
        pendingExtra2MinReturns.removeValue(forKey: taskID)
        if activeTaskEscalation?.id == taskID {
            activeTaskEscalation = nil
            AlarmAudioManager.shared.stopTaskEscalationRamp()
            AlarmSuppressionState.shared.setTaskEscalationActive(false)
        }
        FocusNudgeScheduler.shared.acknowledgeAndClear(taskID: taskID)

        let isSame = activeSession?.id == taskID
        if !isSame {
            activeSession = LiveSession(
                id: taskID,
                title: title,
                cue: cue,
                startDate: startDate,
                endDate: endDate,
                isScheduledWallClock: true,
                requiresPhotoProof: requiresPhotoProof,
                taskNotes: taskNotes
            )
            editableCue = cue
            activeDeepWorkSeconds = 0
            unloggedActiveSecondsRemainder = 0
        }

        remainingSeconds = max(0, Int(ceil(endDate.timeIntervalSinceNow)))

        if autoStartTracking {
            setActiveTracking(true)
        } else {
            syncLiveActivityAndPiP(armPiP: true)
        }

        if openTimerSheet {
            shouldPresentTimerSheet = true
        }
    }

    /// Self-started Right-Now task (Anytime task or Quick Deep Work):
    /// Immediately starts & auto-plays with PiP armed, NEVER fires 5m/1m/20s start notifications.
    func startAdHocSession(
        title: String = "Deep Work",
        minutes: Int? = nil,
        cue: String = "",
        taskID: String? = nil,
        requiresPhotoProof: Bool? = nil,
        taskNotes: String = ""
    ) {
        completionOverlay = .none
        let mins = max(5, min(240, minutes ?? adHocDurationMinutes))
        adHocDurationMinutes = mins
        let now = Date()
        let end = now.addingTimeInterval(TimeInterval(mins * 60))
        let id = taskID ?? "adhoc_\(Int(now.timeIntervalSince1970))"
        let proofEnabled = requiresPhotoProof ?? adHocRequiresPhotoProof

        activeSession = LiveSession(
            id: id,
            title: title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Deep Work" : title,
            cue: cue,
            startDate: now,
            endDate: end,
            isScheduledWallClock: false,
            requiresPhotoProof: proofEnabled,
            taskNotes: taskNotes
        )
        editableCue = cue
        remainingSeconds = mins * 60
        activeDeepWorkSeconds = 0
        unloggedActiveSecondsRemainder = 0
        isTrackingDeepWork = true

        if proofEnabled {
            PhotoProofScheduler.shared.scheduleProofs(
                taskID: id,
                taskTitle: activeSession?.title ?? "Deep Work",
                taskNotes: taskNotes,
                taskStart: now,
                durationMinutes: mins,
                triggerInitialImmediatelyIfNow: false
            )
        }

        syncLiveActivityAndPiP(armPiP: true)
    }

    /// Strictly toggles active deep work tracking (`isTrackingDeepWork`) — main elapsed/total clock NEVER stops!
    func setActiveTracking(_ active: Bool) {
        if activeSession == nil && active {
            startAdHocSession(
                minutes: adHocDurationMinutes,
                cue: editableCue,
                requiresPhotoProof: adHocRequiresPhotoProof
            )
            return
        }

        let wasTracking = isTrackingDeepWork
        isTrackingDeepWork = active

        if let session = activeSession {
            if session.isScheduledWallClock {
                FocusNudgeScheduler.shared.acknowledgeAndClear(taskID: session.id)
            }

            if active && !wasTracking && session.requiresPhotoProof {
                let minsLeft = max(5, Int(ceil(Double(remainingSeconds) / 60.0)))
                PhotoProofScheduler.shared.scheduleProofs(
                    taskID: session.id,
                    taskTitle: session.title,
                    taskNotes: session.taskNotes,
                    taskStart: Date(),
                    durationMinutes: minsLeft,
                    triggerInitialImmediatelyIfNow: false
                )
            }
        }

        syncLiveActivityAndPiP(armPiP: true)
    }

    func togglePlayPause() {
        setActiveTracking(!isTrackingDeepWork)
    }

    // MARK: - 1-Tap "Done" (or Natural Block End) → Exact Active / Total Worked Summary + Next Up

    func completeActiveTaskAndCelebrate() {
        guard let session = activeSession else { return }
        // Hard Guard: Lock "Done" until the scheduled/timer endDate has actually been reached!
        guard remainingSeconds <= 0 || Date() >= session.endDate else { return }

        markTaskOrCalendarEventCompleted(sessionID: session.id)
        PhotoProofScheduler.shared.cancelProofs(for: session.id)
        FocusNudgeScheduler.shared.acknowledgeAndClear(taskID: session.id)

        if session.isScheduledWallClock {
            dismissedScheduledIDs.insert(session.id)
        }

        if unloggedActiveSecondsRemainder >= 30 {
            HabitMetricsEngine.addFocusMinutesToday(1)
        }

        let workedMinutes = activeDeepWorkSeconds / 60 + (unloggedActiveSecondsRemainder >= 30 ? 1 : 0)
        let totalMins = totalBlockMinutes

        if workedMinutes > 0 {
            HabitMetricsEngine.incrementFocusSessionsToday()
            WidgetSyncCoordinator.syncSnapshotFromStore()
            Task { await DailyNotificationManager.shared.refreshScheduledNotifications() }
        }

        let nextUp = computeNextUpTask(excludingID: session.id)

        activeSession = nil
        isTrackingDeepWork = false
        remainingSeconds = adHocDurationMinutes * 60
        activeDeepWorkSeconds = 0
        unloggedActiveSecondsRemainder = 0
        FocusLiveActivityManager.shared.endAll()
        FocusPiPManager.shared.stopAndDisarmPiP()

        completionOverlay = .completed(
            activeWorkedMinutes: min(totalMins, max(0, workedMinutes)),
            totalBlockMinutes: totalMins,
            completedTitle: session.title,
            nextUp: nextUp
        )

        // Immediately reschedule remaining upcoming scheduled start notifications
        let todayKey = HabitItem.dateKey()
        let tasks = SharedModelContainer.shared.fetchFocusTasks(dayKey: todayKey)
        FocusNudgeScheduler.shared.rescheduleUpcomingNudges(
            tasks: tasks,
            calendarBlocks: FocusAccountabilityManager.shared.upcomingBlocks
        )

        if workedMinutes > 0 {
            UINotificationFeedbackGenerator().notificationOccurred(.success)
        } else {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        }
    }

    func dismissCompletionOverlay() {
        completionOverlay = .none
    }

    func endCurrentSession(markDismissedIfScheduled: Bool = true) {
        if let session = activeSession {
            PhotoProofScheduler.shared.cancelProofs(for: session.id)
            FocusNudgeScheduler.shared.acknowledgeAndClear(taskID: session.id)
            if markDismissedIfScheduled && session.isScheduledWallClock {
                dismissedScheduledIDs.insert(session.id)
            }
            if activeDeepWorkSeconds >= 60 {
                HabitMetricsEngine.incrementFocusSessionsToday()
                WidgetSyncCoordinator.syncSnapshotFromStore()
                Task { await DailyNotificationManager.shared.refreshScheduledNotifications() }
            }
        }
        activeSession = nil
        isTrackingDeepWork = false
        completionOverlay = .none
        if let esc = activeTaskEscalation {
            dismissTaskEscalation(esc)
        }
        pendingExtra2MinReturns.removeAll()
        remainingSeconds = adHocDurationMinutes * 60
        activeDeepWorkSeconds = 0
        unloggedActiveSecondsRemainder = 0
        FocusLiveActivityManager.shared.endAll()
        FocusPiPManager.shared.stopAndDisarmPiP()
    }

    // MARK: - Live Next-Up Task Discovery

    func computeNextUpTask(excludingID: String? = nil) -> NextUpTaskInfo {
        let now = Date()
        let todayKey = HabitItem.dateKey(for: now)
        let tasks = SharedModelContainer.shared.fetchFocusTasks(dayKey: todayKey)
        let calendarBlocks = FocusAccountabilityManager.shared.upcomingBlocks
        let linkedIDs = Set(tasks.compactMap(\.googleCalendarEventID).filter { !$0.isEmpty })

        var candidates: [(title: String, startDate: Date)] = []

        for task in tasks where !task.isCompleted {
            if let excluded = excludingID, task.id.uuidString == excluded { continue }
            guard let start = task.startTime, start > now else { continue }
            candidates.append((task.title, start))
        }

        for block in calendarBlocks where !block.isAllDay && block.dayKey == todayKey {
            if let excluded = excludingID, block.id == excluded { continue }
            if let rID = block.remoteEventID, linkedIDs.contains(rID) { continue }
            let compKey = CalendarEventCompletionStore.eventKey(for: block)
            if CalendarEventCompletionStore.shared.isCompleted(eventKey: compKey) { continue }
            guard block.startDate > now else { continue }
            candidates.append((block.title, block.startDate))
        }

        if let next = candidates.sorted(by: { $0.startDate < $1.startDate }).first {
            let minsAway = max(1, Int(ceil(next.startDate.timeIntervalSince(now) / 60.0)))
            let timingText: String
            if minsAway < 60 {
                timingText = "in \(minsAway)m"
            } else if minsAway <= 120 {
                let h = minsAway / 60
                let m = minsAway % 60
                timingText = m == 0 ? "in \(h)h" : "in \(h)h \(m)m"
            } else {
                let f = DateFormatter()
                f.calendar = ISOWeekCalendar.current
                f.timeZone = TimeZone.current
                f.dateFormat = "HH:mm"
                timingText = "at \(f.string(from: next.startDate))"
            }

            return NextUpTaskInfo(
                headline: "Next: \(next.title) • \(timingText)",
                subtitle: "5-min & 1-min reminders armed",
                isAllClear: false,
                nextStartDate: next.startDate
            )
        }

        let remainingAnytime = tasks.filter { !$0.isCompleted && $0.startTime == nil && $0.id.uuidString != excludingID }.count
        let subtitle = remainingAnytime > 0
            ? (remainingAnytime == 1 ? "1 anytime task left" : "\(remainingAnytime) anytime tasks left")
            : "All scheduled blocks complete"

        return NextUpTaskInfo(
            headline: "All Clear Today",
            subtitle: subtitle,
            isAllClear: true,
            nextStartDate: nil
        )
    }

    private func markTaskOrCalendarEventCompleted(sessionID: String) {
        let todayKey = HabitItem.dateKey(for: Date())
        let tasks = SharedModelContainer.shared.fetchFocusTasks(dayKey: todayKey)

        if let matchedTask = tasks.first(where: { $0.id.uuidString == sessionID }) {
            if !matchedTask.isCompleted {
                matchedTask.isCompleted = true
                SharedModelContainer.shared.save()
            }
            return
        }

        let blocks = FocusAccountabilityManager.shared.upcomingBlocks
        if let matchedBlock = blocks.first(where: { $0.id == sessionID }) {
            let compKey = CalendarEventCompletionStore.eventKey(for: matchedBlock)
            if !CalendarEventCompletionStore.shared.isCompleted(eventKey: compKey) {
                _ = CalendarEventCompletionStore.shared.toggle(eventKey: compKey, dayKey: matchedBlock.dayKey)
            }
        }
    }

    // MARK: - Scheduled Task 3-Min Escalation & "Extra 2 min" Ready Buffer Controls

    func presentTaskEscalation(
        taskID: String,
        title: String,
        cue: String = "",
        taskNotes: String = "",
        startDate: Date,
        endDate: Date,
        requiresPhotoProof: Bool,
        startAudioRamp: Bool = true
    ) {
        let now = Date()
        guard !AlarmEngine.shared.isAlarmRinging, now >= startDate, now < endDate else { return }
        escalatedScheduledIDs.insert(taskID)
        pendingExtra2MinReturns.removeValue(forKey: taskID)
        FocusNudgeScheduler.shared.acknowledgeAndClear(taskID: taskID)

        activeTaskEscalation = ActiveTaskEscalation(
            id: taskID,
            title: title,
            cue: cue,
            taskNotes: taskNotes,
            startDate: startDate,
            endDate: endDate,
            requiresPhotoProof: requiresPhotoProof,
            isAudioRamping: startAudioRamp
        )
        AlarmSuppressionState.shared.setTaskEscalationActive(true)
        if startAudioRamp {
            AlarmAudioManager.shared.startTaskEscalationRamp()
        }
    }

    func startTaskFromEscalation(_ escalation: ActiveTaskEscalation) {
        AlarmAudioManager.shared.stopTaskEscalationRamp()
        activeTaskEscalation = nil
        AlarmSuppressionState.shared.setTaskEscalationActive(false)
        pendingExtra2MinReturns.removeValue(forKey: escalation.id)
        FocusNudgeScheduler.shared.acknowledgeAndClear(taskID: escalation.id)

        focusOnScheduledBlock(
            taskID: escalation.id,
            title: escalation.title,
            cue: escalation.cue,
            taskNotes: escalation.taskNotes,
            startDate: escalation.startDate,
            endDate: escalation.endDate,
            requiresPhotoProof: escalation.requiresPhotoProof,
            autoStartTracking: true,
            openTimerSheet: true
        )
    }

    /// "Extra 2 min" Ready Buffer: immediately silences alarm audio, closes the screen for 2 full minutes,
    /// and schedules an exact +2 minute return trigger (foreground auto-reopen + background/locked alert).
    func triggerExtra2MinFromEscalation(_ escalation: ActiveTaskEscalation) {
        AlarmAudioManager.shared.stopTaskEscalationRamp()
        activeTaskEscalation = nil
        AlarmSuppressionState.shared.setTaskEscalationActive(false)
        FocusNudgeScheduler.shared.acknowledgeAndClear(taskID: escalation.id)

        let returnDate = Date().addingTimeInterval(120.0)
        pendingExtra2MinReturns[escalation.id] = PendingExtra2MinReturn(
            escalation: escalation,
            returnDate: returnDate
        )

        FocusNudgeScheduler.shared.scheduleExtra2MinReturn(
            taskID: escalation.id,
            title: escalation.title,
            location: escalation.cue,
            taskNotes: escalation.taskNotes,
            startDate: escalation.startDate,
            endDate: escalation.endDate,
            requiresPhotoProof: escalation.requiresPhotoProof,
            isPhotoCheckIn: false
        )
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
    }

    func dismissTaskEscalation(_ escalation: ActiveTaskEscalation) {
        AlarmAudioManager.shared.stopTaskEscalationRamp()
        activeTaskEscalation = nil
        AlarmSuppressionState.shared.setTaskEscalationActive(false)
        dismissedScheduledIDs.insert(escalation.id)
        pendingExtra2MinReturns.removeValue(forKey: escalation.id)
        FocusNudgeScheduler.shared.acknowledgeAndClear(taskID: escalation.id)
    }

    // MARK: - Wall-Clock Evaluation (Extra 2 Min Return + T+3 Min Escalation)

    func evaluateAutoStartSchedule() {
        FocusLiveActivityManager.shared.endStaleActivitiesIfNeeded()

        let now = Date()
        let todayKey = HabitItem.dateKey(for: now)
        let tasks = SharedModelContainer.shared.fetchFocusTasks(dayKey: todayKey)
        let calendarBlocks = FocusAccountabilityManager.shared.upcomingBlocks

        let minuteKey = "\(todayKey)_\(ISOWeekCalendar.current.component(.hour, from: now))_\(ISOWeekCalendar.current.component(.minute, from: now))"
        if minuteKey != lastAutoEvaluatedMinuteKey {
            lastAutoEvaluatedMinuteKey = minuteKey
            FocusNudgeScheduler.shared.rescheduleUpcomingNudges(tasks: tasks, calendarBlocks: calendarBlocks)
        }

        // 0. Check exact "+2 min" ready buffer foreground return triggers
        if activeTaskEscalation == nil && !AlarmEngine.shared.isAlarmRinging && PhotoProofScheduler.shared.activeCaptureRequest == nil {
            if let readyEntry = pendingExtra2MinReturns.values.first(where: { $0.returnDate <= now }) {
                pendingExtra2MinReturns.removeValue(forKey: readyEntry.escalation.id)
                if UIApplication.shared.applicationState == .active {
                    presentTaskEscalation(
                        taskID: readyEntry.escalation.id,
                        title: readyEntry.escalation.title,
                        cue: readyEntry.escalation.cue,
                        taskNotes: readyEntry.escalation.taskNotes,
                        startDate: readyEntry.escalation.startDate,
                        endDate: readyEntry.escalation.endDate,
                        requiresPhotoProof: readyEntry.escalation.requiresPhotoProof,
                        startAudioRamp: true
                    )
                    return
                }
            }
        }

        if let current = activeSession, current.endDate > now {
            if current.isScheduledWallClock && UIApplication.shared.applicationState == .active {
                FocusNudgeScheduler.shared.acknowledgeAndClear(taskID: current.id)
            }
            return
        }

        // Only auto-present the T+3 min Task Escalation screen when DailyOS is foregrounded
        // and no other alarm or photo-proof sheet is active.
        guard UIApplication.shared.applicationState == .active,
              activeTaskEscalation == nil,
              !AlarmEngine.shared.isAlarmRinging,
              PhotoProofScheduler.shared.activeCaptureRequest == nil else {
            return
        }

        // 1. Check today's incomplete timed FocusTaskItems at T + 3 minutes (`start + 180s`)
        for task in tasks where !task.isCompleted {
            guard let start = task.startTime else { continue }
            let end = start.addingTimeInterval(TimeInterval(max(5, task.durationMinutes) * 60))
            let escalationAt = start.addingTimeInterval(180)
            guard escalationAt <= now && now < end else { continue }
            let id = task.id.uuidString
            guard !dismissedScheduledIDs.contains(id),
                  !escalatedScheduledIDs.contains(id),
                  pendingExtra2MinReturns[id] == nil else { continue }

            presentTaskEscalation(
                taskID: id,
                title: task.title,
                cue: task.trimmedLocation.isEmpty ? task.trimmedNotes : "at \(task.trimmedLocation)",
                taskNotes: task.notes,
                startDate: start,
                endDate: end,
                requiresPhotoProof: task.requiresPhotoProof,
                startAudioRamp: true
            )
            return
        }

        // 2. Check selected Google / Apple Calendar events at T + 3 minutes (`start + 180s`)
        let linkedIDs = Set(tasks.compactMap(\.googleCalendarEventID).filter { !$0.isEmpty })
        for block in calendarBlocks where !block.isAllDay && block.dayKey == todayKey {
            if let rID = block.remoteEventID, linkedIDs.contains(rID) { continue }
            let compKey = CalendarEventCompletionStore.eventKey(for: block)
            if CalendarEventCompletionStore.shared.isCompleted(eventKey: compKey) { continue }
            let escalationAt = block.startDate.addingTimeInterval(180)
            guard escalationAt <= now && now < block.endDate else { continue }
            guard !dismissedScheduledIDs.contains(block.id),
                  !escalatedScheduledIDs.contains(block.id),
                  pendingExtra2MinReturns[block.id] == nil else { continue }

            let calProofKey = CalendarPhotoProofStore.stableKey(for: block)
            let proofEnabled = CalendarPhotoProofStore.isEnabled(forKey: calProofKey)
            presentTaskEscalation(
                taskID: block.id,
                title: block.title,
                cue: block.trimmedLocation.isEmpty ? block.notes : "at \(block.trimmedLocation)",
                taskNotes: block.notes,
                startDate: block.startDate,
                endDate: block.endDate,
                requiresPhotoProof: proofEnabled,
                startAudioRamp: true
            )
            return
        }
    }

    // MARK: - 1-Second Heartbeat (Real-Time Wall Clock NEVER Stops + Active Work Tracking + PiP Pill Feed)

    private func handleSecondTick() {
        evaluateAutoStartSchedule()
        PhotoProofScheduler.shared.evaluateScheduledCheckIns()

        guard let session = activeSession else { return }
        let now = Date()

        // Main elapsed/total timer NEVER stops when paused (both scheduled & self-started!)
        remainingSeconds = max(0, Int(ceil(session.endDate.timeIntervalSince(now))))

        // Accumulate genuine Active Deep Work seconds ONLY while Play/Active is ON
        if isTrackingDeepWork {
            activeDeepWorkSeconds += 1
            unloggedActiveSecondsRemainder += 1
            if unloggedActiveSecondsRemainder >= 60 {
                unloggedActiveSecondsRemainder -= 60
                HabitMetricsEngine.addFocusMinutesToday(1)
                WidgetSyncCoordinator.syncSnapshotFromStore()
            }
        }

        // Keep Floating PiP Pill frame snapshot fresh (normal `2 / 180` OR solid RED ringing bell `30..0`)
        FocusPiPManager.shared.updateSnapshot(makePiPSnapshot(for: session))

        if remainingSeconds <= 0 {
            completeActiveTaskAndCelebrate()
        }
    }

    private func makePiPSnapshot(for session: LiveSession) -> FocusPiPManager.PillSnapshot {
        let fixedMins: Int? = session.requiresPhotoProof
            ? PhotoProofScheduler.shared.fixedIntervalMinutesUntilNextPhoto(for: session.id)
            : nil
        return FocusPiPManager.PillSnapshot(
            elapsedMinutes: elapsedMinutes,
            totalMinutes: totalBlockMinutes,
            progressFraction: elapsedProgressFraction,
            isActiveDeepWork: isTrackingDeepWork,
            fixedIntervalMinutesUntilNextPhoto: fixedMins,
            activePhotoCountdownSeconds: PhotoProofScheduler.shared.activeCheckInRemainingSeconds
        )
    }

    private func syncLiveActivityAndPiP(armPiP: Bool) {
        guard let session = activeSession else {
            FocusLiveActivityManager.shared.endAll()
            FocusPiPManager.shared.stopAndDisarmPiP()
            return
        }

        let snap = makePiPSnapshot(for: session)
        if armPiP {
            FocusPiPManager.shared.armAndWarmPiP(with: snap)
        } else {
            FocusPiPManager.shared.updateSnapshot(snap)
        }

        FocusLiveActivityManager.shared.start(
            taskTitle: session.title,
            focusCue: editableCue.isEmpty ? session.cue : editableCue,
            timeWindowLabel: sessionTimeWindowLabel,
            durationSeconds: totalBlockSeconds,
            elapsedSeconds: elapsedSeconds,
            isPaused: !isTrackingDeepWork
        )
    }
}
