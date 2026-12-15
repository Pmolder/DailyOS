import Foundation
import Combine
import UIKit

// MARK: - Isolated 1-Second Clock Bus (Prevents FocusTabView & ContextMenu Flicker!)

/// Tiny dedicated tick publisher observed ONLY by leaf timer display views (`FocusActiveTimerSheet`,
/// `ActiveDualTimerStripView`, `ActiveCardLiveStatusBadge`). Keeps `FocusTabView`'s card list and
/// `.contextMenu` modifiers 100% immune to 1-second re-renders!
@MainActor
final class FocusTimerTickBus: ObservableObject {
    static let shared = FocusTimerTickBus()
    @Published var now: Date = Date()
    private init() {}
}

// MARK: - Concurrent Multi-Session Work Engine + Wall-Clock Persisted Worked Time (v4.6.6)

/// Supports any number of overlapping Work sessions running simultaneously (`activeSessions: [String: ActiveFocusSession]`):
/// - Wall-clock persisted `accumulatedActiveSeconds` + `activeSegmentStartDate` per `taskKey` in `UserDefaults`
///   so backgrounding, locking, or finishing early NEVER loses worked minutes (`>= 30s -> max(1, round(secs/60))`).
/// - Starting overlapping Task B NEVER stops, pauses, or overwrites Task A.
/// - Drives stacked independent Lock Screen Live Activities (1-to-1 per `taskKey`) and dual-timer Floating PiP Pill.
@MainActor
final class FocusAutoSessionEngine: ObservableObject {
    static let shared = FocusAutoSessionEngine()

    struct ActiveFocusSession: Identifiable, Equatable {
        var id: String { taskKey }
        let taskKey: String
        let title: String
        let startDate: Date
        let endDate: Date
        let isScheduledWallClock: Bool
        let isWorkSession: Bool
        let requiresPhotoProof: Bool
        let taskNotes: String

        var hasUserStarted: Bool
        var isTrackingDeepWork: Bool
        var accumulatedActiveSeconds: TimeInterval
        var activeSegmentStartDate: Date?
        var hasUsedExtraTwoMin: Bool
        var hasArmedPhotoProof: Bool

        /// Exact live worked seconds (wall-clock accurate even across iOS background suspension).
        func totalActiveSeconds(at now: Date = Date()) -> TimeInterval {
            let live: TimeInterval
            if isTrackingDeepWork, let segStart = activeSegmentStartDate {
                let effectiveEnd = isScheduledWallClock ? min(now, endDate) : now
                live = max(0, effectiveEnd.timeIntervalSince(segStart))
            } else {
                live = 0
            }
            return max(0, accumulatedActiveSeconds) + live
        }

        /// Logged worked minutes using honest rounding (`>= 30s -> >= 1m`, never floors partial work to 0).
        func workedMinutes(at now: Date = Date()) -> Int {
            let secs = totalActiveSeconds(at: now)
            return secs >= 30.0 ? max(1, Int(round(secs / 60.0))) : 0
        }

        func remainingSeconds(at now: Date = Date()) -> Int {
            max(0, Int(ceil(endDate.timeIntervalSince(now))))
        }

        var totalDurationSeconds: Int {
            max(60, Int(ceil(endDate.timeIntervalSince(startDate))))
        }

        var totalDurationMinutes: Int {
            max(1, Int(round(Double(totalDurationSeconds) / 60.0)))
        }

        func elapsedWallClockSeconds(at now: Date = Date()) -> Int {
            let total = totalDurationSeconds
            let elapsed = Int(floor(now.timeIntervalSince(startDate)))
            return max(0, min(total, elapsed))
        }

        func elapsedProgressFraction(at now: Date = Date()) -> Double {
            let total = max(1.0, endDate.timeIntervalSince(startDate))
            let elapsed = now.timeIntervalSince(startDate)
            return max(0.0, min(1.0, elapsed / total))
        }

        var formattedTimeWindow: String {
            let f = DateFormatter()
            f.calendar = ISOWeekCalendar.current
            f.locale = Locale(identifier: "en_US_POSIX")
            f.timeZone = TimeZone.current
            f.dateFormat = "HH:mm"
            return "\(f.string(from: startDate))–\(f.string(from: endDate))"
        }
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
            f.locale = Locale(identifier: "en_US_POSIX")
            f.timeZone = TimeZone.current
            f.dateFormat = "HH:mm"
            return "\(f.string(from: startDate)) – \(f.string(from: endDate))"
        }
    }

    struct LiveActivityNextTask: Equatable {
        let title: String
        let startTime: String
        let summary: String
    }

    private struct PendingExtra2MinReturn {
        let escalation: ActiveTaskEscalation
        let returnDate: Date
    }

    private struct PersistedSessionLedger: Codable {
        var accumulatedActiveSeconds: TimeInterval
        var activeSegmentStartTs: Double?
        var hasUserStarted: Bool
        var isTrackingDeepWork: Bool
        var endTs: Double
    }

    // MARK: - Published Structural State (NO 1-Second Tick Churn!)

    @Published private(set) var activeSessions: [String: ActiveFocusSession] = [:] {
        didSet {
            AlarmAudioManager.shared.recomputeIdleTimer()
            if !activeSessions.isEmpty {
                resumeForegroundTimer()
            }
        }
    }
    @Published var selectedTaskKey: String? = nil
    @Published private(set) var completionOverlay: CompletionOverlayState = .none
    @Published var adHocDurationMinutes: Int = 45
    @Published var adHocRequiresPhotoProof: Bool = false
    @Published var shouldPresentTimerSheet: Bool = false
    @Published var activeTaskEscalation: ActiveTaskEscalation? = nil

    private static let ledgerPrefix = "com.patrik.dailyos.workLedger."

    private var tickCancellable: AnyCancellable?
    private var lastSyncedWorkedMinutesByTask: [String: Int] = [:]
    private var lastSyncedNextTaskByTask: [String: String] = [:]
    private var lastRegularLiveActivityKey: String = ""
    private var dismissedScheduledIDs: Set<String> = []
    private var escalatedScheduledIDs: Set<String> = []
    private var pendingExtra2MinReturns: [String: PendingExtra2MinReturn] = [:]
    private var lastAutoEvaluatedMinuteKey: String = ""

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
        guard activeSessions.isEmpty,
              pendingExtra2MinReturns.isEmpty,
              activeTaskEscalation == nil else {
            return
        }
        tickCancellable?.cancel()
        tickCancellable = nil
        FocusPiPManager.shared.stopAndDisarmPiP()
        AlarmAudioManager.shared.deactivateAudioSessionIfIdle()
    }

    // MARK: - Ordered Multi-Session & Selected-Session Accessors

    /// Deterministic ordering: soonest-ending overlapping task first, then earliest startDate.
    var orderedActiveSessions: [ActiveFocusSession] {
        activeSessions.values.sorted { lhs, rhs in
            if lhs.endDate != rhs.endDate { return lhs.endDate < rhs.endDate }
            if lhs.startDate != rhs.startDate { return lhs.startDate < rhs.startDate }
            return lhs.taskKey < rhs.taskKey
        }
    }

    var activeSession: ActiveFocusSession? {
        if let key = selectedTaskKey, let found = activeSessions[key] {
            return found
        }
        return orderedActiveSessions.first
    }

    var hasLiveSession: Bool {
        !activeSessions.isEmpty
    }

    func isSessionActive(taskKey: String) -> Bool {
        activeSessions[taskKey] != nil
    }

    func session(for taskKey: String) -> ActiveFocusSession? {
        activeSessions[taskKey]
    }

    func selectSession(taskKey: String, openTimerSheet: Bool = false) {
        if activeSessions[taskKey] != nil {
            selectedTaskKey = taskKey
            completionOverlay = .none
        }
        if openTimerSheet {
            shouldPresentTimerSheet = true
        }
    }

    var hasUserStarted: Bool {
        activeSession?.hasUserStarted ?? false
    }

    var isTrackingDeepWork: Bool {
        activeSession?.isTrackingDeepWork ?? false
    }

    var sessionTitle: String {
        activeSession?.title ?? "Work Session"
    }

    var sessionTimeWindowLabel: String {
        guard let session = activeSession, session.isScheduledWallClock else {
            return "WORK SESSION"
        }
        return session.formattedTimeWindow
    }

    var remainingSeconds: Int {
        guard let session = activeSession else { return max(60, adHocDurationMinutes * 60) }
        return session.remainingSeconds(at: Date())
    }

    var activeMinutesLoggedForSession: Int {
        guard let session = activeSession else { return 0 }
        return session.workedMinutes(at: Date())
    }

    var isPhotoProofArmedForCurrentSession: Bool {
        guard let session = activeSession else { return false }
        return session.requiresPhotoProof
            && (session.hasArmedPhotoProof || PhotoProofScheduler.shared.hasScheduledOrActiveProofs(for: session.taskKey))
    }

    var elapsedProgressFraction: Double {
        guard let session = activeSession else { return 0.0 }
        return session.elapsedProgressFraction(at: Date())
    }

    var formattedElapsedOfTotal: String {
        guard let session = activeSession else {
            return FocusElapsedTimeFormatter.formatElapsedOfTotal(
                elapsedSeconds: 0,
                totalSeconds: max(60, adHocDurationMinutes * 60)
            )
        }
        let now = Date()
        return FocusElapsedTimeFormatter.formatElapsedOfTotal(
            elapsedSeconds: session.elapsedWallClockSeconds(at: now),
            totalSeconds: session.totalDurationSeconds
        )
    }

    func formattedShortRemaining(for session: ActiveFocusSession, at now: Date = Date()) -> String {
        let secs = session.remainingSeconds(at: now)
        if secs < 60 { return "\(secs)s" }
        let mins = Int(ceil(Double(secs) / 60.0))
        if mins < 60 { return "\(mins)m" }
        let h = mins / 60
        let r = mins % 60
        return r == 0 ? "\(h)h" : "\(h)h \(r)m"
    }

    // MARK: - Wall-Clock Per-Task Ledger Persistence (Survives Background & Relaunch!)

    private func ledgerKey(for taskKey: String) -> String {
        Self.ledgerPrefix + taskKey
    }

    private func saveLedger(for session: ActiveFocusSession) {
        let ledger = PersistedSessionLedger(
            accumulatedActiveSeconds: max(0, session.accumulatedActiveSeconds),
            activeSegmentStartTs: session.activeSegmentStartDate?.timeIntervalSince1970,
            hasUserStarted: session.hasUserStarted,
            isTrackingDeepWork: session.isTrackingDeepWork,
            endTs: session.endDate.timeIntervalSince1970
        )
        if let data = try? JSONEncoder().encode(ledger) {
            UserDefaults.standard.set(data, forKey: ledgerKey(for: session.taskKey))
        }
    }

    private func loadLedger(for taskKey: String, expectedEndDate: Date) -> PersistedSessionLedger? {
        guard let data = UserDefaults.standard.data(forKey: ledgerKey(for: taskKey)),
              let ledger = try? JSONDecoder().decode(PersistedSessionLedger.self, from: data) else {
            return nil
        }
        // Reject stale ledger from a completely different rescheduled window
        if abs(ledger.endTs - expectedEndDate.timeIntervalSince1970) > 120 {
            clearLedger(for: taskKey)
            return nil
        }
        return ledger
    }

    private func clearLedger(for taskKey: String) {
        UserDefaults.standard.removeObject(forKey: ledgerKey(for: taskKey))
    }

    // MARK: - Hard Work-Session Authorization Check

    func isScheduledTaskCurrentlyWorkSession(taskID: String) -> Bool {
        if taskID.hasPrefix("adhoc_") { return true }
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

    // MARK: - Concurrent Session Activation (Task B NEVER Stops Task A!)

    func focusOnScheduledWorkBlock(
        taskID: String,
        title: String,
        taskNotes: String = "",
        startDate: Date,
        endDate: Date,
        requiresPhotoProof: Bool,
        openTimerSheet: Bool = true
    ) {
        guard isScheduledTaskCurrentlyWorkSession(taskID: taskID) else { return }

        let now = Date()
        let safeEnd = max(endDate, startDate.addingTimeInterval(60))
        guard safeEnd > now else { return }

        // Clear Regular Live Activity if we had one open while zero Work sessions ran
        if !lastRegularLiveActivityKey.isEmpty {
            FocusLiveActivityManager.shared.end(taskKey: lastRegularLiveActivityKey)
            lastRegularLiveActivityKey = ""
        }

        completionOverlay = .none
        dismissedScheduledIDs.remove(taskID)
        pendingExtra2MinReturns.removeValue(forKey: taskID)

        if activeTaskEscalation?.id == taskID {
            AlarmAudioManager.shared.stopTaskEscalationRamp()
            activeTaskEscalation = nil
        }

        FocusNudgeScheduler.shared.acknowledgeAndClear(taskID: taskID)

        if activeSessions[taskID] == nil {
            let restored = loadLedger(for: taskID, expectedEndDate: safeEnd)
            let session = ActiveFocusSession(
                taskKey: taskID,
                title: title,
                startDate: startDate,
                endDate: safeEnd,
                isScheduledWallClock: true,
                isWorkSession: true,
                requiresPhotoProof: requiresPhotoProof,
                taskNotes: taskNotes,
                hasUserStarted: restored?.hasUserStarted ?? false,
                isTrackingDeepWork: restored?.isTrackingDeepWork ?? false,
                accumulatedActiveSeconds: restored?.accumulatedActiveSeconds ?? 0,
                activeSegmentStartDate: restored?.activeSegmentStartTs.map(Date.init(timeIntervalSince1970:)),
                hasUsedExtraTwoMin: false,
                hasArmedPhotoProof: PhotoProofScheduler.shared.hasScheduledOrActiveProofs(for: taskID)
            )
            activeSessions[taskID] = session
            saveLedger(for: session)
            syncLiveActivity(for: session, forceStart: true)
        } else {
            // Update live activity without touching any overlapping sessions
            if let existing = activeSessions[taskID] {
                syncLiveActivity(for: existing, forceStart: false)
            }
        }

        selectedTaskKey = taskID
        if openTimerSheet {
            shouldPresentTimerSheet = true
        }
        syncPiPForAllActiveSessions()
    }

    func startAdHocSession(
        title: String = "Deep Work",
        minutes: Int,
        requiresPhotoProof: Bool = false,
        taskID: String? = nil,
        taskNotes: String = ""
    ) {
        let now = Date()
        let clampedMins = max(1, min(360, minutes))
        let end = now.addingTimeInterval(TimeInterval(clampedMins * 60))
        let id = taskID ?? "adhoc_\(UUID().uuidString)"
        let allowedPhoto = isScheduledTaskCurrentlyWorkSession(taskID: id)
        let effectiveProof = requiresPhotoProof && allowedPhoto

        if !lastRegularLiveActivityKey.isEmpty {
            FocusLiveActivityManager.shared.end(taskKey: lastRegularLiveActivityKey)
            lastRegularLiveActivityKey = ""
        }

        completionOverlay = .none

        var session = ActiveFocusSession(
            taskKey: id,
            title: title,
            startDate: now,
            endDate: end,
            isScheduledWallClock: false,
            isWorkSession: true,
            requiresPhotoProof: effectiveProof,
            taskNotes: taskNotes,
            hasUserStarted: true,
            isTrackingDeepWork: true,
            accumulatedActiveSeconds: 0,
            activeSegmentStartDate: now,
            hasUsedExtraTwoMin: false,
            hasArmedPhotoProof: false
        )

        if effectiveProof {
            session.hasArmedPhotoProof = true
            PhotoProofScheduler.shared.scheduleProofs(
                taskID: id,
                taskTitle: title,
                taskNotes: taskNotes,
                taskStart: now,
                durationMinutes: clampedMins,
                isWorkSession: true,
                triggerInitialImmediatelyIfNow: false
            )
        }

        activeSessions[id] = session
        selectedTaskKey = id
        saveLedger(for: session)
        syncLiveActivity(for: session, forceStart: true)
        syncPiPForAllActiveSessions()
    }

    func updateActiveSessionPhotoProof(taskID: String, enabled: Bool) {
        syncPhotoProofSetting(for: taskID, enabled: enabled)
    }

    func updateActiveSessionPhotoProof(taskID: UUID, enabled: Bool) {
        syncPhotoProofSetting(for: taskID.uuidString, enabled: enabled)
    }

    func syncPhotoProofSetting(for taskID: String, enabled: Bool, taskNotes: String = "") {
        let effectiveEnabled = enabled && isScheduledTaskCurrentlyWorkSession(taskID: taskID)
        guard var session = activeSessions[taskID] else { return }

        session = ActiveFocusSession(
            taskKey: session.taskKey,
            title: session.title,
            startDate: session.startDate,
            endDate: session.endDate,
            isScheduledWallClock: session.isScheduledWallClock,
            isWorkSession: session.isWorkSession,
            requiresPhotoProof: effectiveEnabled,
            taskNotes: taskNotes.isEmpty ? session.taskNotes : taskNotes,
            hasUserStarted: session.hasUserStarted,
            isTrackingDeepWork: session.isTrackingDeepWork,
            accumulatedActiveSeconds: session.accumulatedActiveSeconds,
            activeSegmentStartDate: session.activeSegmentStartDate,
            hasUsedExtraTwoMin: session.hasUsedExtraTwoMin,
            hasArmedPhotoProof: effectiveEnabled ? session.hasArmedPhotoProof : false
        )

        if effectiveEnabled {
            if session.hasUserStarted && !session.hasArmedPhotoProof {
                session.hasArmedPhotoProof = true
                let remainingMins = max(1, Int(ceil(session.endDate.timeIntervalSinceNow / 60.0)))
                PhotoProofScheduler.shared.scheduleProofs(
                    taskID: session.taskKey,
                    taskTitle: session.title,
                    taskNotes: session.taskNotes,
                    taskStart: Date(),
                    durationMinutes: remainingMins,
                    isWorkSession: true,
                    triggerInitialImmediatelyIfNow: false
                )
            }
        } else {
            PhotoProofScheduler.shared.cancelProofs(for: session.taskKey)
        }
        activeSessions[taskID] = session
        syncPiPForAllActiveSessions()
    }

    // MARK: - Per-Task Start / Pause / Resume / Finish Early (Strictly Scoped to `taskKey`!)

    func handlePrimaryStartPauseResume(taskKey: String? = nil) {
        let resolvedKey = taskKey ?? activeSession?.taskKey
        guard let key = resolvedKey, let session = activeSessions[key] else {
            startAdHocSession(
                minutes: adHocDurationMinutes,
                requiresPhotoProof: adHocRequiresPhotoProof
            )
            return
        }

        if !session.hasUserStarted {
            start(taskKey: key)
        } else if session.isTrackingDeepWork {
            pause(taskKey: key)
        } else {
            resume(taskKey: key)
        }
    }

    func start(taskKey: String) {
        setActiveTracking(true, taskKey: taskKey)
    }

    func pause(taskKey: String) {
        setActiveTracking(false, taskKey: taskKey)
    }

    func resume(taskKey: String) {
        setActiveTracking(true, taskKey: taskKey)
    }

    func setActiveTracking(_ active: Bool, taskKey: String? = nil) {
        let resolvedKey = taskKey ?? activeSession?.taskKey
        guard let key = resolvedKey, var session = activeSessions[key] else { return }

        let now = Date()
        let wasTracking = session.isTrackingDeepWork

        if active {
            if !wasTracking {
                session.activeSegmentStartDate = now
            }
            session.isTrackingDeepWork = true
            if !session.hasUserStarted {
                session.hasUserStarted = true
                persistTaskWasStarted(taskID: key)
                FocusNudgeScheduler.shared.acknowledgeAndClear(taskID: key)
            }

            if session.requiresPhotoProof
                && !session.hasArmedPhotoProof
                && isScheduledTaskCurrentlyWorkSession(taskID: key) {
                session.hasArmedPhotoProof = true
                PhotoProofScheduler.shared.scheduleProofs(
                    taskID: session.taskKey,
                    taskTitle: session.title,
                    taskNotes: session.taskNotes,
                    taskStart: now,
                    durationMinutes: max(1, Int(ceil(session.endDate.timeIntervalSince(now) / 60.0))),
                    isWorkSession: true,
                    triggerInitialImmediatelyIfNow: false
                )
            }
        } else {
            if wasTracking, let segStart = session.activeSegmentStartDate {
                session.accumulatedActiveSeconds += max(0, now.timeIntervalSince(segStart))
            }
            session.activeSegmentStartDate = nil
            session.isTrackingDeepWork = false
        }

        activeSessions[key] = session
        saveLedger(for: session)
        syncLiveActivity(for: session, forceStart: true)
        syncPiPForAllActiveSessions()
    }

    /// Finishes ONLY `taskKey` early with mandatory reason — flushes wall-clock workedMinutes BEFORE clearing state!
    func finishEarly(reason: String, taskKey: String? = nil) {
        let trimmed = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedKey = taskKey ?? activeSession?.taskKey
        guard !trimmed.isEmpty, let key = resolvedKey, var session = activeSessions[key] else { return }

        let now = Date()
        // 1. Flush running wall-clock segment BEFORE clearing session state
        if session.isTrackingDeepWork, let segStart = session.activeSegmentStartDate {
            session.accumulatedActiveSeconds += max(0, now.timeIntervalSince(segStart))
            session.activeSegmentStartDate = nil
        }
        session.isTrackingDeepWork = false

        let totalSecs = session.accumulatedActiveSeconds
        let workedMins = totalSecs >= 30.0 ? max(1, Int(round(totalSecs / 60.0))) : 0

        // 2. Persist workedMinutes + earlyFinishReason to SwiftData AND CalendarEventCompletionStore FIRST!
        persistWorkSessionOutcome(
            session: session,
            workedMinutes: workedMins,
            wasStarted: session.hasUserStarted || workedMins > 0,
            earlyFinishReason: trimmed,
            markCompleted: true
        )

        // 3. Cancel ONLY this taskKey's proofs, nudges, and Live Activity (NEVER touch overlapping sessions!)
        PhotoProofScheduler.shared.cancelProofs(for: key)
        FocusNudgeScheduler.shared.acknowledgeAndClear(taskID: key)
        if session.isScheduledWallClock {
            dismissedScheduledIDs.insert(key)
        }
        removeSessionCleanly(taskKey: key)

        if activeSessions.isEmpty {
            shouldPresentTimerSheet = false
        }
        WidgetSyncCoordinator.syncSnapshotFromStore()
        UINotificationFeedbackGenerator().notificationOccurred(.success)
    }

    /// Instant teardown when switching an active Work task -> Regular (strictly scoped to `taskID`!).
    func teardownWorkSessionSwitchedToRegular(
        taskID: String,
        alternatePhotoProofKey: String? = nil,
        title: String,
        startDate: Date?,
        endDate: Date?
    ) {
        let wasActive = (activeSessions[taskID] != nil)
        if wasActive {
            dismissedScheduledIDs.insert(taskID)
            removeSessionCleanly(taskKey: taskID)
        } else {
            clearLedger(for: taskID)
            FocusLiveActivityManager.shared.end(taskKey: taskID)
        }

        if activeSessions.isEmpty {
            shouldPresentTimerSheet = false
            completionOverlay = .none
        }

        if activeTaskEscalation?.id == taskID {
            AlarmAudioManager.shared.stopTaskEscalationRamp()
            activeTaskEscalation = nil
        }
        pendingExtra2MinReturns.removeValue(forKey: taskID)
        escalatedScheduledIDs.remove(taskID)

        // Cancel ONLY this task's Photo Proof & Work notifications (never touch overlapping tasks!)
        PhotoProofScheduler.shared.cancelProofs(for: taskID)
        PhotoProofLogStore.clearRecord(for: taskID)
        if let altKey = alternatePhotoProofKey, !altKey.isEmpty, altKey != taskID {
            PhotoProofScheduler.shared.cancelProofs(for: altKey)
            PhotoProofLogStore.clearRecord(for: altKey)
        }
        PhotoProofScheduler.shared.logRevision += 1
        FocusNudgeScheduler.shared.cancelAllPendingAndDelivered(for: taskID, rescheduleAfter: true)

        // If zero Work sessions remain and this Regular task is currently ongoing, show calm Regular Live Activity
        let now = Date()
        if activeSessions.isEmpty, let start = startDate, let end = endDate, start <= now && now < end {
            let nextInfo = computeLiveActivityNextTask(excludingTaskID: taskID, after: start)
            let rangeLabel = formatTimeRange(start: start, end: end)
            lastRegularLiveActivityKey = taskID
            FocusLiveActivityManager.shared.startOrUpdateRegular(
                taskKey: taskID,
                taskTitle: title,
                startDate: start,
                endDate: end,
                nextTaskTitle: nextInfo?.title,
                nextTaskStartTime: nextInfo?.startTime,
                timeRangeLabel: rangeLabel
            )
        } else if activeSessions.isEmpty {
            syncRegularLiveActivityIfNeeded(force: true)
        }

        syncPiPForAllActiveSessions()
        WidgetSyncCoordinator.syncSnapshotFromStore()
    }

    func dismissCompletionOverlay() {
        completionOverlay = .none
    }

    func endCurrentSession(markDismissedIfScheduled: Bool = true) {
        if let key = activeSession?.taskKey {
            if let session = activeSessions[key] {
                PhotoProofScheduler.shared.cancelProofs(for: key)
                FocusNudgeScheduler.shared.acknowledgeAndClear(taskID: key)
                if markDismissedIfScheduled && session.isScheduledWallClock {
                    dismissedScheduledIDs.insert(key)
                }
            }
            removeSessionCleanly(taskKey: key)
        }
        if activeSessions.isEmpty {
            completionOverlay = .none
            FocusPiPManager.shared.stopAndDisarmPiP()
        }
    }

    func resetDismissalForRescheduledTask(taskID: String) {
        dismissedScheduledIDs.remove(taskID)
        escalatedScheduledIDs.remove(taskID)
        pendingExtra2MinReturns.removeValue(forKey: taskID)
        clearLedger(for: taskID)
        FocusNudgeScheduler.shared.unacknowledge(taskID: taskID)
    }

    // MARK: - Natural End-of-Block Completion (Strictly Per-Task, Never Stops Overlapping Sessions!)

    private func completeSessionNaturally(taskKey: String) {
        guard var session = activeSessions[taskKey] else { return }

        // 1. Flush running wall-clock segment clamped at session.endDate BEFORE removing state!
        if session.isTrackingDeepWork, let segStart = session.activeSegmentStartDate {
            let clampedEnd = min(Date(), session.endDate)
            session.accumulatedActiveSeconds += max(0, clampedEnd.timeIntervalSince(segStart))
            session.activeSegmentStartDate = nil
        }
        session.isTrackingDeepWork = false

        let totalSecs = session.accumulatedActiveSeconds
        let workedMins = totalSecs >= 30.0 ? max(1, Int(round(totalSecs / 60.0))) : 0
        let totalMins = session.totalDurationMinutes
        let didStartOrWork = session.hasUserStarted || workedMins > 0

        // 2. Persist workedMinutes FIRST
        persistWorkSessionOutcome(
            session: session,
            workedMinutes: workedMins,
            wasStarted: didStartOrWork,
            earlyFinishReason: nil,
            markCompleted: didStartOrWork
        )

        // 3. Clean up ONLY this finished taskKey
        PhotoProofScheduler.shared.cancelProofs(for: taskKey)
        FocusNudgeScheduler.shared.acknowledgeAndClear(taskID: taskKey)
        if session.isScheduledWallClock {
            dismissedScheduledIDs.insert(taskKey)
        }
        removeSessionCleanly(taskKey: taskKey)

        // 4. Only show completion overlay if NO other overlapping Work session is still running!
        if activeSessions.isEmpty {
            let nextUp = computeNextUpTask(excludingTaskID: taskKey)
            completionOverlay = .completed(
                activeWorkedMinutes: workedMins,
                totalBlockMinutes: totalMins,
                completedTitle: session.title,
                nextUp: nextUp
            )
            if didStartOrWork {
                UINotificationFeedbackGenerator().notificationOccurred(.success)
            }
        }
        WidgetSyncCoordinator.syncSnapshotFromStore()
    }

    private func removeSessionCleanly(taskKey: String) {
        activeSessions.removeValue(forKey: taskKey)
        lastSyncedWorkedMinutesByTask.removeValue(forKey: taskKey)
        lastSyncedNextTaskByTask.removeValue(forKey: taskKey)
        clearLedger(for: taskKey)
        FocusLiveActivityManager.shared.end(taskKey: taskKey)

        if selectedTaskKey == taskKey || selectedTaskKey == nil {
            selectedTaskKey = orderedActiveSessions.first?.taskKey
        }
        syncPiPForAllActiveSessions()
    }

    // MARK: - Persistence Helpers (SwiftData FocusTaskItem + CalendarEventCompletionStore)

    private func persistTaskWasStarted(taskID: String) {
        let allTasks = SharedModelContainer.shared.fetchFocusTasks()
        if let matched = allTasks.first(where: { $0.id.uuidString == taskID }) {
            matched.wasStarted = true
            SharedModelContainer.shared.save()
            return
        }
        let blocks = FocusAccountabilityManager.shared.upcomingBlocks
        if let matchedBlock = blocks.first(where: { $0.id == taskID || CalendarEventCompletionStore.eventKey(for: $0) == taskID }) {
            let compKey = CalendarEventCompletionStore.eventKey(for: matchedBlock)
            CalendarEventCompletionStore.shared.markStarted(eventKey: compKey)
        }
    }

    private func persistWorkSessionOutcome(
        session: ActiveFocusSession,
        workedMinutes: Int,
        wasStarted: Bool,
        earlyFinishReason: String?,
        markCompleted: Bool
    ) {
        let allTasks = SharedModelContainer.shared.fetchFocusTasks()
        if let matched = allTasks.first(where: { $0.id.uuidString == session.taskKey }) {
            matched.workedMinutes = max(matched.workedMinutes, max(0, workedMinutes))
            if wasStarted { matched.wasStarted = true }
            if let reason = earlyFinishReason, !reason.isEmpty {
                matched.earlyFinishReason = reason
            }
            if markCompleted {
                matched.isCompleted = true
            }
            SharedModelContainer.shared.save()
            return
        }

        let blocks = FocusAccountabilityManager.shared.upcomingBlocks
        if let matchedBlock = blocks.first(where: {
            $0.id == session.taskKey || CalendarEventCompletionStore.eventKey(for: $0) == session.taskKey
        }) {
            let compKey = CalendarEventCompletionStore.eventKey(for: matchedBlock)
            CalendarEventCompletionStore.shared.recordWorkOutcome(
                eventKey: compKey,
                dayKey: matchedBlock.dayKey,
                workedMinutes: workedMinutes,
                wasStarted: wasStarted,
                earlyFinishReason: earlyFinishReason,
                markCompleted: markCompleted
            )
        } else if !session.taskKey.hasPrefix("adhoc_") {
            // Defensive fallback if calendar cache refreshed mid-session
            CalendarEventCompletionStore.shared.recordWorkOutcome(
                eventKey: session.taskKey,
                dayKey: HabitItem.dateKey(for: session.startDate),
                workedMinutes: workedMinutes,
                wasStarted: wasStarted,
                earlyFinishReason: earlyFinishReason,
                markCompleted: markCompleted
            )
        }
    }

    // MARK: - Next-Up & Live Activity Helpers

    private func computeNextUpTask(excludingTaskID: String) -> NextUpTaskInfo {
        let now = Date()
        let todayKey = HabitItem.dateKey(for: now)
        let cal = ISOWeekCalendar.current

        struct Candidate {
            let title: String
            let start: Date
        }
        var candidates: [Candidate] = []

        let todayTasks = SharedModelContainer.shared.fetchFocusTasks(dayKey: todayKey)
        let linkedIDs = Set(todayTasks.compactMap(\.googleCalendarEventID).filter { !$0.isEmpty })

        for task in todayTasks where !task.isCompleted && task.id.uuidString != excludingTaskID {
            if let start = task.startTime, start > now {
                candidates.append(Candidate(title: task.title, start: start))
            }
        }

        for block in FocusAccountabilityManager.shared.upcomingBlocks where !block.isAllDay && block.dayKey == todayKey {
            if block.id == excludingTaskID { continue }
            if let rID = block.remoteEventID, linkedIDs.contains(rID) { continue }
            if CalendarEventCompletionStore.shared.isCompleted(block) { continue }
            if block.startDate > now {
                candidates.append(Candidate(title: block.title, start: block.startDate))
            }
        }

        if let next = candidates.sorted(by: { $0.start < $1.start }).first {
            let f = DateFormatter()
            f.calendar = cal
            f.locale = Locale(identifier: "en_US_POSIX")
            f.timeZone = TimeZone.current
            f.dateFormat = "HH:mm"
            let timeStr = f.string(from: next.start)
            return NextUpTaskInfo(
                headline: "Next up: \(next.title) at \(timeStr)",
                subtitle: "Scheduled later today",
                isAllClear: false,
                nextStartDate: next.start
            )
        }

        return NextUpTaskInfo(
            headline: "All clear for today!",
            subtitle: "All scheduled blocks complete",
            isAllClear: true,
            nextStartDate: nil
        )
    }

    private func computeLiveActivityNextTask(excludingTaskID: String, after referenceDate: Date = Date()) -> LiveActivityNextTask? {
        let now = Date()
        let todayKey = HabitItem.dateKey(for: now)
        let cal = ISOWeekCalendar.current
        let todayTasks = SharedModelContainer.shared.fetchFocusTasks(dayKey: todayKey)
        let linkedIDs = Set(todayTasks.compactMap(\.googleCalendarEventID).filter { !$0.isEmpty })

        var candidates: [(title: String, start: Date)] = []
        for task in todayTasks where !task.isCompleted && task.id.uuidString != excludingTaskID {
            if let start = task.startTime, start > now {
                candidates.append((task.title, start))
            }
        }
        for block in FocusAccountabilityManager.shared.upcomingBlocks where !block.isAllDay && block.dayKey == todayKey {
            if block.id == excludingTaskID { continue }
            if let rID = block.remoteEventID, linkedIDs.contains(rID) { continue }
            if CalendarEventCompletionStore.shared.isCompleted(block) { continue }
            if block.startDate > now {
                candidates.append((block.title, block.startDate))
            }
        }

        guard let next = candidates.sorted(by: { $0.start < $1.start }).first else {
            return nil
        }
        let f = DateFormatter()
        f.calendar = cal
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone.current
        f.dateFormat = "HH:mm"
        let startTime = f.string(from: next.start)
        let cleanTitle = next.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTitle.isEmpty else { return nil }
        return LiveActivityNextTask(
            title: cleanTitle,
            startTime: startTime,
            summary: "Next: \(cleanTitle) · \(startTime)"
        )
    }

    private func formatTimeRange(start: Date, end: Date) -> String {
        let f = DateFormatter()
        f.calendar = ISOWeekCalendar.current
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone.current
        f.dateFormat = "HH:mm"
        return "\(f.string(from: start))–\(f.string(from: end))"
    }

    // MARK: - Task 3-Min Escalation & Extra 2 Min Buffer (Strictly Work Sessions ONLY)

    func presentTaskEscalation(
        taskID: String,
        title: String,
        taskNotes: String,
        startDate: Date,
        endDate: Date,
        requiresPhotoProof: Bool,
        startAudioRamp: Bool
    ) {
        guard !AlarmEngine.shared.isAlarmRinging else { return }
        guard PhotoProofScheduler.shared.activeCaptureRequest == nil else { return }
        guard isScheduledTaskCurrentlyWorkSession(taskID: taskID) else {
            FocusNudgeScheduler.shared.cancelAllPendingAndDelivered(for: taskID)
            return
        }
        let now = Date()
        guard endDate > now else { return }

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

        if startAudioRamp {
            AlarmAudioManager.shared.startTaskEscalationRamp()
        }
    }

    func startTaskFromEscalation(_ escalation: ActiveTaskEscalation) {
        startFromEscalation(escalation)
    }

    func startFromEscalation(_ escalation: ActiveTaskEscalation) {
        AlarmAudioManager.shared.stopTaskEscalationRamp()
        activeTaskEscalation = nil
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
        start(taskKey: escalation.id)
    }

    func triggerExtra2MinFromEscalation(_ escalation: ActiveTaskEscalation) {
        AlarmAudioManager.shared.stopTaskEscalationRamp()
        activeTaskEscalation = nil
        FocusNudgeScheduler.shared.acknowledgeAndClear(taskID: escalation.id)

        if var existing = activeSessions[escalation.id] {
            existing.hasUsedExtraTwoMin = true
            activeSessions[escalation.id] = existing
        }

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
    }

    func dismissTaskEscalation(_ escalation: ActiveTaskEscalation) {
        AlarmAudioManager.shared.stopTaskEscalationRamp()
        if activeTaskEscalation?.id == escalation.id {
            activeTaskEscalation = nil
        }
        FocusNudgeScheduler.shared.acknowledgeAndClear(taskID: escalation.id)
    }

    /// Invoked by iOS 26 AlarmKit `StartWorkSessionIntent` when tapping "Start Work" from outside the app.
    func handleWorkAlarmKitLaunch(taskID: String) {
        guard !taskID.isEmpty, isScheduledTaskCurrentlyWorkSession(taskID: taskID) else { return }
        let now = Date()
        let todayKey = HabitItem.dateKey(for: now)

        let tasks = SharedModelContainer.shared.fetchFocusTasks(dayKey: todayKey)
        if let task = tasks.first(where: { $0.id.uuidString == taskID && $0.isWorkSession && !$0.isCompleted }),
           let start = task.startTime {
            let end = start.addingTimeInterval(TimeInterval(max(5, task.durationMinutes) * 60))
            if end > now {
                focusOnScheduledWorkBlock(
                    taskID: taskID,
                    title: task.title,
                    taskNotes: task.notes,
                    startDate: start,
                    endDate: end,
                    requiresPhotoProof: task.requiresPhotoProof,
                    openTimerSheet: true
                )
                return
            }
        }

        let blocks = FocusAccountabilityManager.shared.upcomingBlocks
        if let block = blocks.first(where: {
            ($0.id == taskID || CalendarEventCompletionStore.eventKey(for: $0) == taskID)
            && CalendarWorkModeStore.shared.isWorkSession($0)
            && !CalendarEventCompletionStore.shared.isCompleted($0)
            && $0.endDate > now
        }) {
            let proofKey = CalendarPhotoProofStore.stableKey(for: block)
            focusOnScheduledWorkBlock(
                taskID: block.id,
                title: block.title,
                taskNotes: block.notes,
                startDate: block.startDate,
                endDate: block.endDate,
                requiresPhotoProof: CalendarPhotoProofStore.isEnabled(forKey: proofKey),
                openTimerSheet: true
            )
        }
    }

    // MARK: - 1-Second Heartbeat (Isolated to FocusTimerTickBus — Zero ContextMenu Flicker!)

    private func handleSecondTick() {
        let now = Date()
        FocusTimerTickBus.shared.now = now
        FocusLiveActivityManager.shared.endStaleActivitiesIfNeeded()

        // 1. Check pending "+2 min" return timers (strictly Work sessions only)
        for (id, entry) in pendingExtra2MinReturns {
            if now >= entry.returnDate {
                pendingExtra2MinReturns.removeValue(forKey: id)
                if isScheduledTaskCurrentlyWorkSession(taskID: entry.escalation.id),
                   entry.escalation.endDate > now,
                   activeTaskEscalation == nil,
                   !AlarmEngine.shared.isAlarmRinging,
                   PhotoProofScheduler.shared.activeCaptureRequest == nil {
                    presentTaskEscalation(
                        taskID: entry.escalation.id,
                        title: entry.escalation.title,
                        taskNotes: entry.escalation.taskNotes,
                        startDate: entry.escalation.startDate,
                        endDate: entry.escalation.endDate,
                        requiresPhotoProof: entry.escalation.requiresPhotoProof,
                        startAudioRamp: true
                    )
                }
                break
            }
        }

        // 2. Evaluate EVERY concurrent active Work session independently!
        let snapshotKeys = Array(activeSessions.keys)
        for key in snapshotKeys {
            guard let session = activeSessions[key] else { continue }

            // Safety: if a scheduled task was switched to Regular externally, tear down ONLY this key
            if session.isScheduledWallClock && !isScheduledTaskCurrentlyWorkSession(taskID: key) {
                teardownWorkSessionSwitchedToRegular(
                    taskID: key,
                    title: session.title,
                    startDate: session.startDate,
                    endDate: session.endDate
                )
                continue
            }

            // Natural completion check for THIS specific taskKey
            if now >= session.endDate {
                completeSessionNaturally(taskKey: key)
                continue
            }

            // Foreground 3-minute unstarted Work escalation check (ONLY when this Work task wasn't started!)
            if session.isScheduledWallClock && UIApplication.shared.applicationState == .active {
                FocusNudgeScheduler.shared.acknowledgeAndClear(taskID: key)
                if !session.hasUserStarted
                    && now >= session.startDate.addingTimeInterval(180)
                    && activeTaskEscalation == nil
                    && !escalatedScheduledIDs.contains(key)
                    && pendingExtra2MinReturns[key] == nil
                    && !AlarmEngine.shared.isAlarmRinging
                    && PhotoProofScheduler.shared.activeCaptureRequest == nil {
                    escalatedScheduledIDs.insert(key)
                    presentTaskEscalation(
                        taskID: key,
                        title: session.title,
                        taskNotes: session.taskNotes,
                        startDate: session.startDate,
                        endDate: session.endDate,
                        requiresPhotoProof: session.requiresPhotoProof,
                        startAudioRamp: true
                    )
                }
            }

            // Sync Live Activity whenever workedMinutes or Next task changes for THIS taskKey
            let workedMins = session.workedMinutes(at: now)
            let nextInfo = computeLiveActivityNextTask(excludingTaskID: key)
            let nextKey = nextInfo?.summary ?? ""
            if workedMins != (lastSyncedWorkedMinutesByTask[key] ?? -1)
                || nextKey != (lastSyncedNextTaskByTask[key] ?? "") {
                syncLiveActivity(for: session, forceStart: false)
            }
        }

        // 3. Keep dual/single Floating PiP Pill smoothly refreshed while any Work session is live
        if !activeSessions.isEmpty {
            syncPiPForAllActiveSessions()
        }

        // 4. Every minute (or immediately when new overlapping tasks start), scan schedule for newly active Work sessions!
        let f = DateFormatter()
        f.calendar = ISOWeekCalendar.current
        f.timeZone = TimeZone.current
        f.dateFormat = "yyyy-MM-dd-HH-mm"
        let minuteKey = f.string(from: now)
        if minuteKey != lastAutoEvaluatedMinuteKey {
            lastAutoEvaluatedMinuteKey = minuteKey
            evaluateAutoStartSchedule()
        }
    }

    /// Scans today's manual `FocusTaskItem`s and selected Calendar events marked as WORK (`isWorkSession == true`)
    /// and activates ALL overlapping currently-active Work sessions simultaneously!
    func evaluateAutoStartSchedule() {
        let now = Date()
        let todayKey = HabitItem.dateKey(for: now)

        let todayTasks = SharedModelContainer.shared.fetchFocusTasks(dayKey: todayKey)
        let linkedIDs = Set(todayTasks.compactMap(\.googleCalendarEventID).filter { !$0.isEmpty })

        // 1. Check ALL manual FocusTaskItem WORK blocks overlapping `now`
        for task in todayTasks where task.isWorkSession && !task.isCompleted {
            guard let start = task.startTime else { continue }
            let end = start.addingTimeInterval(TimeInterval(max(5, task.durationMinutes) * 60))
            let id = task.id.uuidString
            guard start <= now && now < end else { continue }
            guard !dismissedScheduledIDs.contains(id) else { continue }
            guard activeSessions[id] == nil else { continue }

            focusOnScheduledWorkBlock(
                taskID: id,
                title: task.title,
                taskNotes: task.notes,
                startDate: start,
                endDate: end,
                requiresPhotoProof: task.requiresPhotoProof,
                openTimerSheet: activeSessions.isEmpty && UIApplication.shared.applicationState == .active
            )
        }

        // 2. Check ALL selected Calendar WORK events overlapping `now`
        for block in FocusAccountabilityManager.shared.upcomingBlocks where !block.isAllDay && block.dayKey == todayKey {
            if let rID = block.remoteEventID, linkedIDs.contains(rID) { continue }
            guard CalendarWorkModeStore.shared.isWorkSession(block) else { continue }
            if CalendarEventCompletionStore.shared.isCompleted(block) { continue }
            guard block.startDate <= now && now < block.endDate else { continue }
            guard !dismissedScheduledIDs.contains(block.id) else { continue }
            guard activeSessions[block.id] == nil else { continue }

            let proofKey = CalendarPhotoProofStore.stableKey(for: block)
            focusOnScheduledWorkBlock(
                taskID: block.id,
                title: block.title,
                taskNotes: block.notes,
                startDate: block.startDate,
                endDate: block.endDate,
                requiresPhotoProof: CalendarPhotoProofStore.isEnabled(forKey: proofKey),
                openTimerSheet: activeSessions.isEmpty && UIApplication.shared.applicationState == .active
            )
        }

        // 3. Reconcile Live Activities against active Work sessions (or calm Regular if zero Work sessions active)
        if !activeSessions.isEmpty {
            FocusLiveActivityManager.shared.reconcile(activeTaskKeys: Set(activeSessions.keys))
        } else {
            syncRegularLiveActivityIfNeeded(force: false)
        }
    }

    func syncRegularLiveActivityIfNeeded(force: Bool = false) {
        guard activeSessions.isEmpty else { return }

        let now = Date()
        let todayKey = HabitItem.dateKey(for: now)
        let todayTasks = SharedModelContainer.shared.fetchFocusTasks(dayKey: todayKey)
        let linkedIDs = Set(todayTasks.compactMap(\.googleCalendarEventID).filter { !$0.isEmpty })

        var candidates: [(id: String, title: String, startDate: Date, endDate: Date)] = []

        for task in todayTasks where !task.isWorkSession && !task.isCompleted {
            guard let start = task.startTime else { continue }
            let end = start.addingTimeInterval(TimeInterval(max(5, task.durationMinutes) * 60))
            if start <= now && now < end {
                candidates.append((task.id.uuidString, task.title, start, end))
            }
        }

        for block in FocusAccountabilityManager.shared.upcomingBlocks where !block.isAllDay && block.dayKey == todayKey {
            if let rID = block.remoteEventID, linkedIDs.contains(rID) { continue }
            guard !CalendarWorkModeStore.shared.isWorkSession(block) else { continue }
            if CalendarEventCompletionStore.shared.isCompleted(block) { continue }
            if block.startDate <= now && now < block.endDate {
                candidates.append((block.id, block.title, block.startDate, block.endDate))
            }
        }

        if let currentRegular = candidates.sorted(by: { $0.endDate < $1.endDate }).first {
            let nextInfo = computeLiveActivityNextTask(excludingTaskID: currentRegular.id, after: currentRegular.startDate)
            let rangeLabel = formatTimeRange(start: currentRegular.startDate, end: currentRegular.endDate)
            let dedupKey = "\(currentRegular.id)|\(rangeLabel)|\(nextInfo?.summary ?? "")"
            if force || dedupKey != lastRegularLiveActivityKey {
                lastRegularLiveActivityKey = currentRegular.id
                FocusLiveActivityManager.shared.reconcile(activeTaskKeys: [currentRegular.id])
                FocusLiveActivityManager.shared.startOrUpdateRegular(
                    taskKey: currentRegular.id,
                    taskTitle: currentRegular.title,
                    startDate: currentRegular.startDate,
                    endDate: currentRegular.endDate,
                    nextTaskTitle: nextInfo?.title,
                    nextTaskStartTime: nextInfo?.startTime,
                    timeRangeLabel: rangeLabel
                )
            }
        } else {
            lastRegularLiveActivityKey = ""
            FocusLiveActivityManager.shared.reconcile(activeTaskKeys: [])
        }
    }

    func handleAppBecameActive() {
        resumeForegroundTimer()
        evaluateAutoStartSchedule()
        let now = Date()

        // Ensure all active scheduled Work sessions are still Work & update their Live Activities
        for key in Array(activeSessions.keys) {
            guard let session = activeSessions[key] else { continue }
            if session.endDate <= now {
                completeSessionNaturally(taskKey: key)
                continue
            }
            if session.isScheduledWallClock && !isScheduledTaskCurrentlyWorkSession(taskID: key) {
                teardownWorkSessionSwitchedToRegular(
                    taskID: key,
                    title: session.title,
                    startDate: session.startDate,
                    endDate: session.endDate
                )
                continue
            }
            FocusNudgeScheduler.shared.acknowledgeAndClear(taskID: key)
            syncLiveActivity(for: session, forceStart: true)
        }

        if !activeSessions.isEmpty {
            FocusLiveActivityManager.shared.reconcile(activeTaskKeys: Set(activeSessions.keys))
            syncPiPForAllActiveSessions()
            if activeTaskEscalation == nil
                && !AlarmEngine.shared.isAlarmRinging
                && PhotoProofScheduler.shared.activeCaptureRequest == nil {
                shouldPresentTimerSheet = true
            }
        } else {
            syncRegularLiveActivityIfNeeded(force: true)
            FocusPiPManager.shared.stopAndDisarmPiP()
        }
    }

    // MARK: - Live Activity & Dual-Timer PiP Synchronization

    private func syncLiveActivity(for session: ActiveFocusSession, forceStart: Bool) {
        let now = Date()
        let workedMins = session.workedMinutes(at: now)
        let nextInfo = computeLiveActivityNextTask(excludingTaskID: session.taskKey)
        let timeRange = formatTimeRange(start: session.startDate, end: session.endDate)

        lastSyncedWorkedMinutesByTask[session.taskKey] = workedMins
        lastSyncedNextTaskByTask[session.taskKey] = nextInfo?.summary ?? ""

        if forceStart {
            FocusLiveActivityManager.shared.startOrUpdate(
                taskKey: session.taskKey,
                taskTitle: session.title,
                accentHex: session.isTrackingDeepWork ? "#34D399" : "#F59E0B",
                timeWindowLabel: session.isScheduledWallClock ? timeRange : "WORK SESSION",
                startDate: session.startDate,
                endDate: session.endDate,
                isPaused: !session.isTrackingDeepWork,
                workedMinutes: workedMins,
                nextTaskSummary: nextInfo?.summary,
                nextTaskTitle: nextInfo?.title,
                nextTaskStartTime: nextInfo?.startTime,
                isRegularTask: false,
                timeRangeLabel: timeRange
            )
        } else {
            FocusLiveActivityManager.shared.update(
                taskKey: session.taskKey,
                startDate: session.startDate,
                endDate: session.endDate,
                isPaused: !session.isTrackingDeepWork,
                workedMinutes: workedMins,
                nextTaskSummary: nextInfo?.summary,
                nextTaskTitle: nextInfo?.title,
                nextTaskStartTime: nextInfo?.startTime,
                isRegularTask: false,
                timeRangeLabel: timeRange
            )
        }
    }

    private func syncPiPForAllActiveSessions() {
        let ordered = orderedActiveSessions
        guard !ordered.isEmpty else {
            FocusPiPManager.shared.stopAndDisarmPiP()
            return
        }

        let now = Date()
        let activePhotoSecs = PhotoProofScheduler.shared.activeCheckInRemainingSeconds

        // Prefer longer/outer session on left and soonest-ending overlapping session on right (matches `62/180 | 8/20`)
        let primary: ActiveFocusSession
        let secondary: ActiveFocusSession?
        if ordered.count >= 2 {
            let byDurationDesc = ordered.sorted { $0.totalDurationSeconds > $1.totalDurationSeconds }
            primary = byDurationDesc[0]
            secondary = byDurationDesc[1]
        } else {
            primary = ordered[0]
            secondary = nil
        }

        let primaryElapsedMins = max(0, primary.elapsedWallClockSeconds(at: now) / 60)
        let secondarySnap: FocusPiPManager.SecondaryPillTimer? = secondary.map { sec in
            FocusPiPManager.SecondaryPillTimer(
                elapsedMinutes: max(0, sec.elapsedWallClockSeconds(at: now) / 60),
                totalMinutes: sec.totalDurationMinutes,
                progressFraction: sec.elapsedProgressFraction(at: now),
                isActiveDeepWork: sec.isTrackingDeepWork
            )
        }

        let snap = FocusPiPManager.PillSnapshot(
            elapsedMinutes: primaryElapsedMins,
            totalMinutes: primary.totalDurationMinutes,
            progressFraction: primary.elapsedProgressFraction(at: now),
            isActiveDeepWork: primary.isTrackingDeepWork,
            fixedIntervalMinutesUntilNextPhoto: nil,
            activePhotoCountdownSeconds: activePhotoSecs,
            secondaryTimer: secondarySnap
        )

        if !FocusPiPManager.shared.isPiPArmed {
            FocusPiPManager.shared.armAndWarmPiP(with: snap)
        } else {
            FocusPiPManager.shared.updateSnapshot(snap)
        }
    }
}
