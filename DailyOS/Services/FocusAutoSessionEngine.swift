import Foundation
import Combine
import UIKit

/// Real-Time Wall-Clock Work Session Engine + Start/Pause/Resume Tracker + Floating PiP Pill Driver (v4.6.1):
/// - Applies strictly to **Work Sessions (`isWorkSession == true`)** and Quick Deep Work / Anytime sessions.
///   NEVER starts Live Activities, Floating PiP Pill, or timer screens for **Regular** tasks!
/// - At exact `startDate`, scheduled Work blocks activate on wall-clock time (`startDate → endDate`),
///   starting **PAUSED (`isTrackingDeepWork = false`, `hasUserStarted = false`)** until the user explicitly taps `Start`.
/// - Main block timer, progress ring, Lock Screen Live Activity, and Floating PiP Pill ALL continue running
///   even while active work logging is paused.
/// - Supports `Finish Early` with mandatory reason, exact logged `workedMinutes`, and clean red `RESCHEDULE` if never started.
@MainActor
final class FocusAutoSessionEngine: ObservableObject {
    static let shared = FocusAutoSessionEngine()

    struct LiveSession: Equatable {
        let id: String
        let title: String
        let startDate: Date
        let endDate: Date
        let isScheduledWallClock: Bool
        let requiresPhotoProof: Bool
        let taskNotes: String
    }

    struct NextUpTaskInfo: Equatable {
        let headline: String
        let subtitle: String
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

    @Published private(set) var activeSession: LiveSession? = nil {
        didSet {
            AlarmAudioManager.shared.recomputeIdleTimer()
            if activeSession != nil {
                resumeForegroundTimer()
            }
        }
    }
    @Published private(set) var hasUserStarted: Bool = false
    @Published private(set) var isTrackingDeepWork: Bool = false
    @Published private(set) var remainingSeconds: Int = 45 * 60
    @Published private(set) var activeDeepWorkSeconds: Int = 0
    @Published private(set) var completionOverlay: CompletionOverlayState = .none
    @Published var adHocDurationMinutes: Int = 45
    @Published var adHocRequiresPhotoProof: Bool = false
    @Published var shouldPresentTimerSheet: Bool = false
    @Published var activeTaskEscalation: ActiveTaskEscalation? = nil

    private var tickCancellable: AnyCancellable?
    private var unloggedActiveSecondsRemainder: Int = 0
    private var lastSyncedLiveActivityWorkedMinutes: Int = -1
    private var lastSyncedWorkNextTaskKey: String = ""
    private var lastRegularLiveActivityKey: String = ""
    private var hasArmedPhotoProofForCurrentSession: Bool = false
    private var dismissedScheduledIDs: Set<String> = []
    private var escalatedScheduledIDs: Set<String> = []
    private var pendingExtra2MinReturns: [String: PendingExtra2MinReturn] = [:]
    private var lastAutoEvaluatedMinuteKey: String = ""

    struct LiveActivityNextTask: Equatable {
        let title: String
        let startTime: String
        let summary: String
    }

    private init() {
        resumeForegroundTimer()
    }

    func resumeForegroundTimer() {
        guard tickCancellable == nil else { return }
        tickCancellable = Timer.publish(every: 1.0, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in
                self?.handleSecondTick()
            }
    }

    func pauseBackgroundTimerIfIdle() {
        guard activeSession == nil,
              pendingExtra2MinReturns.isEmpty,
              activeTaskEscalation == nil else {
            return
        }
        tickCancellable?.cancel()
        tickCancellable = nil
        FocusPiPManager.shared.stopAndDisarmPiP()
        AlarmAudioManager.shared.deactivateAudioSessionIfIdle()
    }

    // MARK: - Derived Display Values

    var hasLiveSession: Bool {
        activeSession != nil
    }

    var sessionTitle: String {
        activeSession?.title ?? "Work Session"
    }

    var sessionTimeWindowLabel: String {
        guard let session = activeSession, session.isScheduledWallClock else {
            return "WORK SESSION"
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

    // MARK: - Hard Work-Session Authorization Gate (NEVER Auto-Start, Escalate, PiP, or Photo-Proof Regular Tasks)

    func isScheduledTaskCurrentlyWorkSession(taskID: String) -> Bool {
        if taskID.hasPrefix("adhoc_") {
            return true
        }
        let allTasks = SharedModelContainer.shared.fetchFocusTasks()
        if let matchedTask = allTasks.first(where: { $0.id.uuidString == taskID }) {
            return matchedTask.isWorkSession
        }
        let blocks = FocusAccountabilityManager.shared.upcomingBlocks
        if let matchedBlock = blocks.first(where: { $0.id == taskID || CalendarEventCompletionStore.eventKey(for: $0) == taskID }) {
            return CalendarWorkModeStore.shared.isWorkSession(matchedBlock)
        }
        return false
    }

    // MARK: - Activate Scheduled Work Block (Strictly Inside [startDate, endDate), Starts PAUSED Until User Taps Start)

    func focusOnScheduledWorkBlock(
        taskID: String,
        title: String,
        taskNotes: String = "",
        startDate: Date,
        endDate: Date,
        requiresPhotoProof: Bool = false,
        openTimerSheet: Bool = true
    ) {
        // Hard Work-Only & Wall-Clock Guard: NEVER start a Regular task or outside [startDate, endDate)!
        guard isScheduledTaskCurrentlyWorkSession(taskID: taskID) else { return }
        let now = Date()
        guard now >= startDate && now < endDate else { return }

        completionOverlay = .none
        lastRegularLiveActivityKey = ""
        dismissedScheduledIDs.remove(taskID)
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
                startDate: startDate,
                endDate: endDate,
                isScheduledWallClock: true,
                requiresPhotoProof: requiresPhotoProof,
                taskNotes: taskNotes
            )
            hasUserStarted = false
            isTrackingDeepWork = false
            activeDeepWorkSeconds = 0
            unloggedActiveSecondsRemainder = 0
            lastSyncedLiveActivityWorkedMinutes = -1
            lastSyncedWorkNextTaskKey = ""
            hasArmedPhotoProofForCurrentSession = false
        }

        remainingSeconds = max(0, Int(ceil(endDate.timeIntervalSince(now))))
        syncLiveActivityAndPiP(armPiP: true, restartLiveActivity: !isSame)

        if openTimerSheet {
            shouldPresentTimerSheet = true
        }
    }

    /// Self-started Quick Deep Work / Anytime Work Session (starts immediately with Play active).
    func startAdHocSession(
        title: String = "Work Session",
        minutes: Int? = nil,
        taskID: String? = nil,
        requiresPhotoProof: Bool? = nil,
        taskNotes: String = ""
    ) {
        completionOverlay = .none
        lastRegularLiveActivityKey = ""
        let mins = max(5, min(240, minutes ?? adHocDurationMinutes))
        adHocDurationMinutes = mins
        let now = Date()
        let end = now.addingTimeInterval(TimeInterval(mins * 60))
        let id = taskID ?? "adhoc_\(Int(now.timeIntervalSince1970))"
        let allowedPhoto = isScheduledTaskCurrentlyWorkSession(taskID: id)
        let proofEnabled = allowedPhoto && (requiresPhotoProof ?? adHocRequiresPhotoProof)

        activeSession = LiveSession(
            id: id,
            title: title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Work Session" : title,
            startDate: now,
            endDate: end,
            isScheduledWallClock: false,
            requiresPhotoProof: proofEnabled,
            taskNotes: taskNotes
        )
        remainingSeconds = mins * 60
        activeDeepWorkSeconds = 0
        unloggedActiveSecondsRemainder = 0
        hasUserStarted = true
        isTrackingDeepWork = true
        lastSyncedLiveActivityWorkedMinutes = -1
        lastSyncedWorkNextTaskKey = ""
        hasArmedPhotoProofForCurrentSession = false

        if proofEnabled {
            hasArmedPhotoProofForCurrentSession = true
            PhotoProofScheduler.shared.scheduleProofs(
                taskID: id,
                taskTitle: activeSession?.title ?? "Work Session",
                taskNotes: taskNotes,
                taskStart: now,
                durationMinutes: mins,
                isWorkSession: true,
                triggerInitialImmediatelyIfNow: false
            )
        }

        syncLiveActivityAndPiP(armPiP: true, restartLiveActivity: true)
    }

    /// Keeps active Work session's Photo Proof armed state synced when toggled mid-session.
    func updateActiveSessionPhotoProof(taskID: String, enabled: Bool) {
        guard let session = activeSession, session.id == taskID else { return }
        let effectiveEnabled = enabled && isScheduledTaskCurrentlyWorkSession(taskID: taskID)
        activeSession = LiveSession(
            id: session.id,
            title: session.title,
            startDate: session.startDate,
            endDate: session.endDate,
            isScheduledWallClock: session.isScheduledWallClock,
            requiresPhotoProof: effectiveEnabled,
            taskNotes: session.taskNotes
        )
        if effectiveEnabled {
            if hasUserStarted && !hasArmedPhotoProofForCurrentSession {
                hasArmedPhotoProofForCurrentSession = true
                let minsLeft = max(5, Int(ceil(session.endDate.timeIntervalSinceNow / 60.0)))
                PhotoProofScheduler.shared.scheduleProofs(
                    taskID: session.id,
                    taskTitle: session.title,
                    taskNotes: session.taskNotes,
                    taskStart: Date(),
                    durationMinutes: minsLeft,
                    isWorkSession: true,
                    triggerInitialImmediatelyIfNow: false
                )
            }
        } else {
            hasArmedPhotoProofForCurrentSession = false
            PhotoProofScheduler.shared.cancelProofs(for: session.id)
        }
    }

    // MARK: - Instant Teardown When Switching Active Work Session -> Regular Task

    func teardownWorkSessionSwitchedToRegular(
        taskID: String,
        alternatePhotoProofKey: String? = nil,
        title: String,
        startDate: Date?,
        endDate: Date?
    ) {
        // 1. Immediately stop & dismiss active Work session & prevent FocusActiveTimerSheet from auto-popping
        let wasActiveSession = (activeSession?.id == taskID)
        if wasActiveSession {
            activeSession = nil
            hasUserStarted = false
            isTrackingDeepWork = false
            remainingSeconds = adHocDurationMinutes * 60
            activeDeepWorkSeconds = 0
            unloggedActiveSecondsRemainder = 0
            lastSyncedLiveActivityWorkedMinutes = -1
            lastSyncedWorkNextTaskKey = ""
            hasArmedPhotoProofForCurrentSession = false
            completionOverlay = .none
            shouldPresentTimerSheet = false
        }
        dismissedScheduledIDs.insert(taskID)
        escalatedScheduledIDs.remove(taskID)
        pendingExtra2MinReturns.removeValue(forKey: taskID)

        // 2. Immediately dismiss any active T+3m escalation for this task
        if activeTaskEscalation?.id == taskID {
            AlarmAudioManager.shared.stopTaskEscalationRamp()
            activeTaskEscalation = nil
            AlarmSuppressionState.shared.setTaskEscalationActive(false)
        }

        // 3. Immediately stop Floating PiP bar ONLY if this was the live session (or no other Work session is live)
        if wasActiveSession || activeSession == nil {
            FocusPiPManager.shared.stop()
        }

        // 4. Immediately cancel ALL pending & delivered Photo Proof + Work start/escalation notifications
        PhotoProofScheduler.shared.cancelProofs(for: taskID)
        PhotoProofLogStore.clearRecord(for: taskID)
        if let altKey = alternatePhotoProofKey, altKey != taskID {
            PhotoProofScheduler.shared.cancelProofs(for: altKey)
            PhotoProofLogStore.clearRecord(for: altKey)
        }
        PhotoProofScheduler.shared.logRevision += 1

        FocusNudgeScheduler.shared.cancelAllPendingAndDelivered(for: taskID, rescheduleAfter: true)

        // 5. Immediately transition Lock Screen Live Activity into calm Regular display mode (if currently active)
        let now = Date()
        if activeSession == nil, let start = startDate, let end = endDate, start <= now && now < end {
            let nextInfo = nextTaskInfoForLiveActivity(excludingID: taskID)
            let rangeLabel = formatTimeRangeLabel(start: start, end: end)
            lastRegularLiveActivityKey = "\(taskID)|\(title)|\(Int(start.timeIntervalSince1970))|\(Int(end.timeIntervalSince1970))|\(nextInfo?.title ?? "")|\(nextInfo?.startTime ?? "")"
            FocusLiveActivityManager.shared.startOrUpdateRegular(
                taskTitle: title,
                startDate: start,
                endDate: end,
                nextTaskTitle: nextInfo?.title,
                nextTaskStartTime: nextInfo?.startTime,
                timeRangeLabel: rangeLabel
            )
        } else if activeSession == nil {
            lastRegularLiveActivityKey = ""
            FocusLiveActivityManager.shared.endAll()
            syncRegularLiveActivityIfNeeded(force: true)
        }

        // 6. Immediately refresh Home & Lock Screen widgets
        WidgetSyncCoordinator.syncSnapshotFromStore()
    }

    // MARK: - Single Dynamic Button Action: Start (Yellow) -> Pause (Yellow) -> Resume (Green)

    func handlePrimaryStartPauseResume() {
        if activeSession == nil {
            startAdHocSession(
                minutes: adHocDurationMinutes,
                requiresPhotoProof: adHocRequiresPhotoProof
            )
            return
        }

        if !hasUserStarted {
            // State 1 -> State 2: First explicit Start tap
            hasUserStarted = true
            setActiveTracking(true)
            if let session = activeSession {
                persistTaskStarted(sessionID: session.id)
            }
        } else {
            // State 2 <-> State 3: Toggle Pause / Resume
            setActiveTracking(!isTrackingDeepWork)
        }
    }

    /// Strictly toggles active deep work logging (`isTrackingDeepWork`); wall-clock timer, Live Activity & PiP NEVER stop!
    func setActiveTracking(_ active: Bool) {
        if activeSession == nil && active {
            startAdHocSession(
                minutes: adHocDurationMinutes,
                requiresPhotoProof: adHocRequiresPhotoProof
            )
            return
        }

        let wasTracking = isTrackingDeepWork
        if active && !hasUserStarted {
            hasUserStarted = true
            if let session = activeSession {
                persistTaskStarted(sessionID: session.id)
            }
        }
        isTrackingDeepWork = active

        if let session = activeSession {
            if session.isScheduledWallClock {
                FocusNudgeScheduler.shared.acknowledgeAndClear(taskID: session.id)
            }

            if active && !wasTracking && session.requiresPhotoProof && !hasArmedPhotoProofForCurrentSession && isScheduledTaskCurrentlyWorkSession(taskID: session.id) {
                hasArmedPhotoProofForCurrentSession = true
                let minsLeft = max(5, Int(ceil(Double(remainingSeconds) / 60.0)))
                PhotoProofScheduler.shared.scheduleProofs(
                    taskID: session.id,
                    taskTitle: session.title,
                    taskNotes: session.taskNotes,
                    taskStart: Date(),
                    durationMinutes: minsLeft,
                    isWorkSession: true,
                    triggerInitialImmediatelyIfNow: false
                )
            }
        }

        syncLiveActivityAndPiP(armPiP: true, restartLiveActivity: false)
    }

    // MARK: - Finish Early (Requires Non-Empty Reason)

    func finishEarly(reason: String) {
        let trimmed = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let session = activeSession else { return }

        if unloggedActiveSecondsRemainder >= 30 {
            HabitMetricsEngine.addFocusMinutesToday(1)
        }
        let workedMins = activeDeepWorkSeconds / 60 + (unloggedActiveSecondsRemainder >= 30 ? 1 : 0)

        persistWorkOutcome(
            sessionID: session.id,
            workedMinutes: workedMins,
            wasStarted: true,
            earlyFinishReason: trimmed,
            markCompleted: true
        )

        PhotoProofScheduler.shared.cancelProofs(for: session.id)
        FocusNudgeScheduler.shared.acknowledgeAndClear(taskID: session.id)
        if session.isScheduledWallClock {
            dismissedScheduledIDs.insert(session.id)
        }
        if workedMins > 0 {
            HabitMetricsEngine.incrementFocusSessionsToday()
        }

        clearSessionState()
        shouldPresentTimerSheet = false
        WidgetSyncCoordinator.syncSnapshotFromStore()
        rescheduleRemainingNudges()
        Task { await DailyNotificationManager.shared.refreshScheduledNotifications() }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
    }

    // MARK: - Natural Block End (Wall Clock Reached endDate)

    private func finalizeAtNaturalEnd() {
        guard let session = activeSession else { return }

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
        let didWork = hasUserStarted || workedMinutes > 0

        persistWorkOutcome(
            sessionID: session.id,
            workedMinutes: workedMinutes,
            wasStarted: hasUserStarted,
            earlyFinishReason: nil,
            markCompleted: didWork
        )

        if workedMinutes > 0 {
            HabitMetricsEngine.incrementFocusSessionsToday()
        }

        let nextUp = computeNextUpTask(excludingID: session.id)
        clearSessionState()
        WidgetSyncCoordinator.syncSnapshotFromStore()
        rescheduleRemainingNudges()
        Task { await DailyNotificationManager.shared.refreshScheduledNotifications() }

        if didWork {
            completionOverlay = .completed(
                activeWorkedMinutes: min(totalMins, max(0, workedMinutes)),
                totalBlockMinutes: totalMins,
                completedTitle: session.title,
                nextUp: nextUp
            )
            if workedMinutes > 0 {
                UINotificationFeedbackGenerator().notificationOccurred(.success)
            }
        } else {
            // Never started -> closes cleanly so card turns Red RESCHEDULE on Focus tab!
            shouldPresentTimerSheet = false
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
        }
        clearSessionState()
        if let esc = activeTaskEscalation {
            dismissTaskEscalation(esc)
        }
        pendingExtra2MinReturns.removeAll()
    }

    func resetDismissalForRescheduledTask(taskID: String) {
        dismissedScheduledIDs.remove(taskID)
        escalatedScheduledIDs.remove(taskID)
        pendingExtra2MinReturns.removeValue(forKey: taskID)
        FocusNudgeScheduler.shared.unacknowledge(taskID: taskID)
    }

    private func clearSessionState() {
        activeSession = nil
        hasUserStarted = false
        isTrackingDeepWork = false
        remainingSeconds = adHocDurationMinutes * 60
        activeDeepWorkSeconds = 0
        unloggedActiveSecondsRemainder = 0
        lastSyncedLiveActivityWorkedMinutes = -1
        lastSyncedWorkNextTaskKey = ""
        lastRegularLiveActivityKey = ""
        hasArmedPhotoProofForCurrentSession = false
        FocusLiveActivityManager.shared.endAll()
        FocusPiPManager.shared.stopAndDisarmPiP()
    }

    private func rescheduleRemainingNudges() {
        FocusNudgeScheduler.shared.rescheduleFromStore()
    }

    // MARK: - Persistence Helpers (FocusTaskItem & Imported Calendar Events)

    private func persistTaskStarted(sessionID: String) {
        let todayKey = HabitItem.dateKey(for: Date())
        let tasks = SharedModelContainer.shared.fetchFocusTasks(dayKey: todayKey)
        if let matchedTask = tasks.first(where: { $0.id.uuidString == sessionID }) {
            if !matchedTask.wasStarted {
                matchedTask.wasStarted = true
                SharedModelContainer.shared.save()
            }
            return
        }

        let blocks = FocusAccountabilityManager.shared.upcomingBlocks
        if let matchedBlock = blocks.first(where: { $0.id == sessionID }) {
            let compKey = CalendarEventCompletionStore.eventKey(for: matchedBlock)
            CalendarEventCompletionStore.shared.markStarted(eventKey: compKey)
        }
    }

    private func persistWorkOutcome(
        sessionID: String,
        workedMinutes: Int,
        wasStarted: Bool,
        earlyFinishReason: String?,
        markCompleted: Bool
    ) {
        let todayKey = HabitItem.dateKey(for: Date())
        let tasks = SharedModelContainer.shared.fetchFocusTasks(dayKey: todayKey)

        if let matchedTask = tasks.first(where: { $0.id.uuidString == sessionID }) {
            matchedTask.workedMinutes = max(matchedTask.workedMinutes, max(0, workedMinutes))
            if wasStarted { matchedTask.wasStarted = true }
            if let reason = earlyFinishReason { matchedTask.earlyFinishReason = reason }
            if markCompleted { matchedTask.isCompleted = true }
            SharedModelContainer.shared.save()
            return
        }

        let blocks = FocusAccountabilityManager.shared.upcomingBlocks
        if let matchedBlock = blocks.first(where: { $0.id == sessionID }) {
            let compKey = CalendarEventCompletionStore.eventKey(for: matchedBlock)
            CalendarEventCompletionStore.shared.recordWorkOutcome(
                eventKey: compKey,
                dayKey: matchedBlock.dayKey,
                workedMinutes: workedMinutes,
                wasStarted: wasStarted,
                earlyFinishReason: earlyFinishReason,
                markCompleted: markCompleted
            )
        }
    }

    // MARK: - Live Next-Up Task Discovery (For End Summary & Lock Screen Live Activity)

    func formatTimeRangeLabel(start: Date, end: Date) -> String {
        let f = DateFormatter()
        f.calendar = ISOWeekCalendar.current
        f.timeZone = TimeZone.current
        f.dateFormat = "HH:mm"
        return "\(f.string(from: start))–\(f.string(from: end))"
    }

    func nextTaskInfoForLiveActivity(excludingID: String? = nil) -> LiveActivityNextTask? {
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
            if CalendarEventCompletionStore.shared.isCompleted(block) { continue }
            guard block.startDate > now else { continue }
            candidates.append((block.title, block.startDate))
        }

        guard let next = candidates.sorted(by: { $0.startDate < $1.startDate }).first else {
            return nil
        }

        let f = DateFormatter()
        f.calendar = ISOWeekCalendar.current
        f.timeZone = TimeZone.current
        f.dateFormat = "HH:mm"
        let startText = f.string(from: next.startDate)
        return LiveActivityNextTask(
            title: next.title,
            startTime: startText,
            summary: "Next: \(next.title) · \(startText)"
        )
    }

    func nextTaskSummaryForLiveActivity(excludingID: String? = nil) -> String? {
        nextTaskInfoForLiveActivity(excludingID: excludingID)?.summary
    }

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
            if CalendarEventCompletionStore.shared.isCompleted(block) { continue }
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
                subtitle: "Scheduled next",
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

    // MARK: - Work Task 3-Min Escalation & "Extra 2 min" Ready Buffer Controls

    func presentTaskEscalation(
        taskID: String,
        title: String,
        taskNotes: String = "",
        startDate: Date,
        endDate: Date,
        requiresPhotoProof: Bool,
        startAudioRamp: Bool = true
    ) {
        // Hard Work-Only Gate: NEVER escalate ANY Regular task (`isWorkSession == false`)!
        guard isScheduledTaskCurrentlyWorkSession(taskID: taskID) else {
            FocusNudgeScheduler.shared.cancelAllPendingAndDelivered(for: taskID)
            return
        }
        let now = Date()
        guard !AlarmEngine.shared.isAlarmRinging, now >= startDate, now < endDate else { return }
        escalatedScheduledIDs.insert(taskID)
        pendingExtra2MinReturns.removeValue(forKey: taskID)
        FocusNudgeScheduler.shared.acknowledgeAndClear(taskID: taskID)

        activeTaskEscalation = ActiveTaskEscalation(
            id: taskID,
            title: title,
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

        focusOnScheduledWorkBlock(
            taskID: escalation.id,
            title: escalation.title,
            taskNotes: escalation.taskNotes,
            startDate: escalation.startDate,
            endDate: escalation.endDate,
            requiresPhotoProof: escalation.requiresPhotoProof,
            openTimerSheet: true
        )
        // Pressing "Start Task" on Escalation counts as explicit Start!
        if activeSession?.id == escalation.id {
            hasUserStarted = true
            setActiveTracking(true)
            persistTaskStarted(sessionID: escalation.id)
        }
    }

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
            location: "",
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

    // MARK: - Wall-Clock Evaluation (Work Sessions ONLY: Auto-Activate at startDate PAUSED + T+3m Escalation)

    func evaluateAutoStartSchedule() {
        FocusLiveActivityManager.shared.endStaleActivitiesIfNeeded()

        let now = Date()
        let todayKey = HabitItem.dateKey(for: now)
        let tasks = SharedModelContainer.shared.fetchFocusTasks(dayKey: todayKey)
        let calendarBlocks = FocusAccountabilityManager.shared.upcomingBlocks

        let minuteKey = "\(todayKey)_\(ISOWeekCalendar.current.component(.hour, from: now))_\(ISOWeekCalendar.current.component(.minute, from: now))"
        if minuteKey != lastAutoEvaluatedMinuteKey {
            lastAutoEvaluatedMinuteKey = minuteKey
            FocusNudgeScheduler.shared.rescheduleFromStore()
        }

        // 0. Check exact "+2 min" ready buffer foreground return triggers (Work sessions ONLY!)
        if activeTaskEscalation == nil && !AlarmEngine.shared.isAlarmRinging && PhotoProofScheduler.shared.activeCaptureRequest == nil {
            if let readyEntry = pendingExtra2MinReturns.values.first(where: { $0.returnDate <= now }) {
                pendingExtra2MinReturns.removeValue(forKey: readyEntry.escalation.id)
                if isScheduledTaskCurrentlyWorkSession(taskID: readyEntry.escalation.id),
                   UIApplication.shared.applicationState == .active {
                    presentTaskEscalation(
                        taskID: readyEntry.escalation.id,
                        title: readyEntry.escalation.title,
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

        // If a scheduled Work session is already active, verify it is STILL a Work session; if switched to Regular, tear down immediately!
        if let current = activeSession, current.endDate > now {
            if current.isScheduledWallClock && !isScheduledTaskCurrentlyWorkSession(taskID: current.id) {
                teardownWorkSessionSwitchedToRegular(
                    taskID: current.id,
                    title: current.title,
                    startDate: current.startDate,
                    endDate: current.endDate
                )
                return
            }
            if current.isScheduledWallClock && UIApplication.shared.applicationState == .active {
                FocusNudgeScheduler.shared.acknowledgeAndClear(taskID: current.id)
                if !hasUserStarted
                    && now >= current.startDate.addingTimeInterval(180)
                    && activeTaskEscalation == nil
                    && !escalatedScheduledIDs.contains(current.id)
                    && pendingExtra2MinReturns[current.id] == nil
                    && !AlarmEngine.shared.isAlarmRinging
                    && PhotoProofScheduler.shared.activeCaptureRequest == nil {
                    presentTaskEscalation(
                        taskID: current.id,
                        title: current.title,
                        taskNotes: current.taskNotes,
                        startDate: current.startDate,
                        endDate: current.endDate,
                        requiresPhotoProof: current.requiresPhotoProof,
                        startAudioRamp: true
                    )
                }
            }
            return
        }

        guard activeTaskEscalation == nil,
              !AlarmEngine.shared.isAlarmRinging,
              PhotoProofScheduler.shared.activeCaptureRequest == nil else {
            return
        }

        let isForeground = UIApplication.shared.applicationState == .active

        // 1. Check today's incomplete timed WORK FocusTaskItems ONLY (`isWorkSession == true`)
        for task in tasks where !task.isCompleted && task.isWorkSession {
            guard let start = task.startTime else { continue }
            let end = start.addingTimeInterval(TimeInterval(max(5, task.durationMinutes) * 60))
            guard start <= now && now < end else { continue }
            let id = task.id.uuidString
            guard !dismissedScheduledIDs.contains(id), pendingExtra2MinReturns[id] == nil else { continue }

            // Auto-activate wall-clock Work session PAUSED (Yellow) at startDate
            focusOnScheduledWorkBlock(
                taskID: id,
                title: task.title,
                taskNotes: task.notes,
                startDate: start,
                endDate: end,
                requiresPhotoProof: task.requiresPhotoProof,
                openTimerSheet: isForeground
            )

            // If already past T+3 min while foregrounded and never started, present escalation screen
            if isForeground && now >= start.addingTimeInterval(180) && !escalatedScheduledIDs.contains(id) {
                presentTaskEscalation(
                    taskID: id,
                    title: task.title,
                    taskNotes: task.notes,
                    startDate: start,
                    endDate: end,
                    requiresPhotoProof: task.requiresPhotoProof,
                    startAudioRamp: true
                )
            }
            return
        }

        // 2. Check selected Calendar events marked as WORK ONLY (`CalendarWorkModeStore.isWorkSession == true`)
        let linkedIDs = Set(tasks.compactMap(\.googleCalendarEventID).filter { !$0.isEmpty })
        for block in calendarBlocks where !block.isAllDay && block.dayKey == todayKey {
            if let rID = block.remoteEventID, linkedIDs.contains(rID) { continue }
            guard CalendarWorkModeStore.shared.isWorkSession(block) else { continue }
            if CalendarEventCompletionStore.shared.isCompleted(block) { continue }
            guard block.startDate <= now && now < block.endDate else { continue }
            guard !dismissedScheduledIDs.contains(block.id), pendingExtra2MinReturns[block.id] == nil else { continue }

            let calProofKey = CalendarPhotoProofStore.stableKey(for: block)
            let proofEnabled = CalendarPhotoProofStore.isEnabled(forKey: calProofKey)
            focusOnScheduledWorkBlock(
                taskID: block.id,
                title: block.title,
                taskNotes: block.notes,
                startDate: block.startDate,
                endDate: block.endDate,
                requiresPhotoProof: proofEnabled,
                openTimerSheet: isForeground
            )

            if isForeground && now >= block.startDate.addingTimeInterval(180) && !escalatedScheduledIDs.contains(block.id) {
                presentTaskEscalation(
                    taskID: block.id,
                    title: block.title,
                    taskNotes: block.notes,
                    startDate: block.startDate,
                    endDate: block.endDate,
                    requiresPhotoProof: proofEnabled,
                    startAudioRamp: true
                )
            }
            return
        }

        // 3. No Work session is active -> if a Regular task IS currently active, display calm Regular Live Activity
        //    automatically while keeping FocusActiveTimerSheet closed and FocusPiPManager OFF!
        syncRegularLiveActivityIfNeeded(force: false)
    }

    /// Shows calm Regular Live Activity when NO Work session is active and a Regular task is inside `[startDate, endDate)`.
    /// NEVER opens `FocusActiveTimerSheet` and NEVER starts `FocusPiPManager`.
    func syncRegularLiveActivityIfNeeded(force: Bool = false) {
        guard activeSession == nil else { return }

        let now = Date()
        let todayKey = HabitItem.dateKey(for: now)
        let tasks = SharedModelContainer.shared.fetchFocusTasks(dayKey: todayKey)
        let calendarBlocks = FocusAccountabilityManager.shared.upcomingBlocks
        let linkedIDs = Set(tasks.compactMap(\.googleCalendarEventID).filter { !$0.isEmpty })

        var activeRegularCandidates: [(id: String, title: String, startDate: Date, endDate: Date)] = []

        for task in tasks where !task.isCompleted && !task.isWorkSession {
            guard let start = task.startTime else { continue }
            let end = start.addingTimeInterval(TimeInterval(max(5, task.durationMinutes) * 60))
            guard start <= now && now < end else { continue }
            activeRegularCandidates.append((task.id.uuidString, task.title, start, end))
        }

        for block in calendarBlocks where !block.isAllDay && block.dayKey == todayKey {
            if let rID = block.remoteEventID, linkedIDs.contains(rID) { continue }
            guard !CalendarWorkModeStore.shared.isWorkSession(block) else { continue }
            if CalendarEventCompletionStore.shared.isCompleted(block) { continue }
            guard block.startDate <= now && now < block.endDate else { continue }
            activeRegularCandidates.append((block.id, block.title, block.startDate, block.endDate))
        }

        if let currentRegular = activeRegularCandidates.sorted(by: { $0.startDate < $1.startDate }).first {
            let nextInfo = nextTaskInfoForLiveActivity(excludingID: currentRegular.id)
            let rangeLabel = formatTimeRangeLabel(start: currentRegular.startDate, end: currentRegular.endDate)
            let stateKey = "\(currentRegular.id)|\(currentRegular.title)|\(Int(currentRegular.startDate.timeIntervalSince1970))|\(Int(currentRegular.endDate.timeIntervalSince1970))|\(nextInfo?.title ?? "")|\(nextInfo?.startTime ?? "")"
            if force || stateKey != lastRegularLiveActivityKey {
                lastRegularLiveActivityKey = stateKey
                FocusLiveActivityManager.shared.startOrUpdateRegular(
                    taskTitle: currentRegular.title,
                    startDate: currentRegular.startDate,
                    endDate: currentRegular.endDate,
                    nextTaskTitle: nextInfo?.title,
                    nextTaskStartTime: nextInfo?.startTime,
                    timeRangeLabel: rangeLabel
                )
            }
        } else if !lastRegularLiveActivityKey.isEmpty {
            lastRegularLiveActivityKey = ""
            FocusLiveActivityManager.shared.endAll()
        }
    }

    /// Called when app becomes `.active` so an ongoing scheduled Work session immediately opens `FocusActiveTimerSheet`
    /// and cancels remaining start/escalation notifications — OR if no Work session is active and a Regular task is ongoing,
    /// refreshes calm Regular Live Activity while keeping `FocusActiveTimerSheet` closed and `FocusPiPManager` OFF.
    func handleAppBecameActive() {
        resumeForegroundTimer()
        evaluateAutoStartSchedule()
        if let current = activeSession, current.isScheduledWallClock, current.endDate > Date() {
            guard isScheduledTaskCurrentlyWorkSession(taskID: current.id) else {
                teardownWorkSessionSwitchedToRegular(
                    taskID: current.id,
                    title: current.title,
                    startDate: current.startDate,
                    endDate: current.endDate
                )
                return
            }
            FocusNudgeScheduler.shared.acknowledgeAndClear(taskID: current.id)
            if activeTaskEscalation == nil
                && !AlarmEngine.shared.isAlarmRinging
                && PhotoProofScheduler.shared.activeCaptureRequest == nil {
                shouldPresentTimerSheet = true
            }
        } else if activeSession == nil {
            syncRegularLiveActivityIfNeeded(force: true)
        }
    }

    // MARK: - 1-Second Heartbeat (Wall Clock, Live Activity & PiP NEVER Stop; Active Work Logs Only While Playing)

    private func handleSecondTick() {
        evaluateAutoStartSchedule()
        PhotoProofScheduler.shared.evaluateScheduledCheckIns()

        guard let session = activeSession else { return }
        let now = Date()

        remainingSeconds = max(0, Int(ceil(session.endDate.timeIntervalSince(now))))

        if isTrackingDeepWork {
            activeDeepWorkSeconds += 1
            unloggedActiveSecondsRemainder += 1
            if unloggedActiveSecondsRemainder >= 60 {
                unloggedActiveSecondsRemainder -= 1 * 60
                HabitMetricsEngine.addFocusMinutesToday(1)
                WidgetSyncCoordinator.syncSnapshotFromStore()
            }
        }

        // Refresh Lock Screen Live Activity whenever logged worked minutes or next task changes
        let workedMins = activeMinutesLoggedForSession
        let nextInfo = nextTaskInfoForLiveActivity(excludingID: session.id)
        let nextKey = "\(nextInfo?.title ?? "")|\(nextInfo?.startTime ?? "")"
        if workedMins != lastSyncedLiveActivityWorkedMinutes || nextKey != lastSyncedWorkNextTaskKey {
            lastSyncedLiveActivityWorkedMinutes = workedMins
            lastSyncedWorkNextTaskKey = nextKey
            FocusLiveActivityManager.shared.update(
                startDate: session.startDate,
                endDate: session.endDate,
                isPaused: !isTrackingDeepWork,
                workedMinutes: workedMins,
                nextTaskSummary: nextInfo?.summary,
                nextTaskTitle: nextInfo?.title,
                nextTaskStartTime: nextInfo?.startTime,
                isRegularTask: false,
                timeRangeLabel: formatTimeRangeLabel(start: session.startDate, end: session.endDate)
            )
        }

        // Keep Floating PiP Pill frame snapshot fresh (ticks continuously even while paused!)
        FocusPiPManager.shared.updateSnapshot(makePiPSnapshot(for: session))

        if remainingSeconds <= 0 {
            finalizeAtNaturalEnd()
        }
    }

    private func makePiPSnapshot(for session: LiveSession) -> FocusPiPManager.PillSnapshot {
        FocusPiPManager.PillSnapshot(
            elapsedMinutes: elapsedMinutes,
            totalMinutes: totalBlockMinutes,
            progressFraction: elapsedProgressFraction,
            isActiveDeepWork: isTrackingDeepWork,
            fixedIntervalMinutesUntilNextPhoto: nil,
            activePhotoCountdownSeconds: PhotoProofScheduler.shared.activeCheckInRemainingSeconds
        )
    }

    private func syncLiveActivityAndPiP(armPiP: Bool, restartLiveActivity: Bool) {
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

        let workedMins = activeMinutesLoggedForSession
        let nextInfo = nextTaskInfoForLiveActivity(excludingID: session.id)
        let timeRange = formatTimeRangeLabel(start: session.startDate, end: session.endDate)
        lastSyncedLiveActivityWorkedMinutes = workedMins
        lastSyncedWorkNextTaskKey = "\(nextInfo?.title ?? "")|\(nextInfo?.startTime ?? "")"

        if restartLiveActivity {
            FocusLiveActivityManager.shared.start(
                taskTitle: session.title,
                timeWindowLabel: sessionTimeWindowLabel,
                startDate: session.startDate,
                endDate: session.endDate,
                isPaused: !isTrackingDeepWork,
                workedMinutes: workedMins,
                nextTaskSummary: nextInfo?.summary,
                nextTaskTitle: nextInfo?.title,
                nextTaskStartTime: nextInfo?.startTime,
                isRegularTask: false,
                timeRangeLabel: timeRange
            )
        } else {
            FocusLiveActivityManager.shared.update(
                startDate: session.startDate,
                endDate: session.endDate,
                isPaused: !isTrackingDeepWork,
                workedMinutes: workedMins,
                nextTaskSummary: nextInfo?.summary,
                nextTaskTitle: nextInfo?.title,
                nextTaskStartTime: nextInfo?.startTime,
                isRegularTask: false,
                timeRangeLabel: timeRange
            )
        }
    }
}
