import Foundation
import UIKit
import Combine
import SwiftData

/// Coordinates Wake alarms, Daily Randomization, Guided Access monitoring, clock ticking, and `AlarmAudioManager`.
@MainActor
final class AlarmEngine: ObservableObject {
    static let shared = AlarmEngine()

    @Published private(set) var activeRingingAlarm: AlarmItem?
    @Published private(set) var isAlarmRinging: Bool = false
    @Published private(set) var isGuidedAccessEnabled: Bool = UIAccessibility.isGuidedAccessEnabled
    @Published private(set) var nextScheduledAlarmDate: Date?
    @Published private(set) var armedAlarmCount: Int = 0

    let audioManager = AlarmAudioManager.shared

    var isSilentKeepAliveRunning: Bool {
        audioManager.isSilentKeepAliveRunning
    }

    private var checkTimer: Timer?
    private var guidedAccessObserver: NSObjectProtocol?
    private var foregroundObserver: NSObjectProtocol?
    private var didBecomeActiveObserver: NSObjectProtocol?
    private var willResignActiveObserver: NSObjectProtocol?
    private var didEnterBackgroundObserver: NSObjectProtocol?
    private var guidedAccessRecheckWorkItem: DispatchWorkItem?
    private var activeRingingFireDayKey: String?

    private init() {
        WavFileSynthesizer.ensureCustomSoundsInstalled()
        isGuidedAccessEnabled = UIAccessibility.isGuidedAccessEnabled
        UIApplication.shared.isIdleTimerDisabled = false
        observeGuidedAccessStatus()
        observeAppLifecycle()
        startMonitoringClock()
    }

    // MARK: - Guided Access & App Lifecycle Monitoring

    private func observeGuidedAccessStatus() {
        guidedAccessObserver = NotificationCenter.default.addObserver(
            forName: UIAccessibility.guidedAccessStatusDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isGuidedAccessEnabled = UIAccessibility.isGuidedAccessEnabled
                if self.isGuidedAccessEnabled && UIApplication.shared.applicationState == .active {
                    self.checkForFiredUndismissedAlarm(triggeredByUserInteraction: false)
                }
            }
        }
    }

    private func observeAppLifecycle() {
        foregroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.refreshGuidedAccessStatus()
                self.startMonitoringClock()
                self.checkForFiredUndismissedAlarm(triggeredByUserInteraction: false)
            }
        }
        didBecomeActiveObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.refreshGuidedAccessStatus()
                self.startMonitoringClock()
                self.checkForFiredUndismissedAlarm(triggeredByUserInteraction: false)
            }
        }
        willResignActiveObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.pauseMonitoringClockForBackground()
            }
        }
        didEnterBackgroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.pauseMonitoringClockForBackground()
            }
        }
    }

    func refreshGuidedAccessStatus() {
        isGuidedAccessEnabled = UIAccessibility.isGuidedAccessEnabled
    }

    // MARK: - Per-Day Alarm Dismissal & AlarmKit Handoff Persistence

    nonisolated static let pendingAlarmKitTriggerIDKey = "pendingAlarmKitTriggerID"
    nonisolated static let pendingAlarmKitTriggerDateKey = "pendingAlarmKitTriggerDate"

    static func dismissedStorageKey(alarmID: UUID, dayKey: String) -> String {
        "alarm_dismissed_\(alarmID.uuidString)_\(dayKey)"
    }

    func isAlarmDismissed(alarmID: UUID, dayKey: String) -> Bool {
        UserDefaults.standard.bool(forKey: Self.dismissedStorageKey(alarmID: alarmID, dayKey: dayKey))
    }

    func markAlarmDismissed(alarmID: UUID, dayKey: String) {
        UserDefaults.standard.set(true, forKey: Self.dismissedStorageKey(alarmID: alarmID, dayKey: dayKey))
    }

    func clearAlarmDismissedForToday(alarmID: UUID) {
        let todayKey = HabitItem.dateKey(for: Date())
        UserDefaults.standard.removeObject(forKey: Self.dismissedStorageKey(alarmID: alarmID, dayKey: todayKey))
    }

    func clearPendingAlarmKitHandoff() {
        UserDefaults.standard.removeObject(forKey: Self.pendingAlarmKitTriggerIDKey)
        UserDefaults.standard.removeObject(forKey: Self.pendingAlarmKitTriggerDateKey)
    }

    /// Consumes a recent (< 5 min) timestamped morning AlarmKit handoff written by `StartWakeChallengeIntent`
    /// and launches `AlarmRingingView` strictly for a valid, enabled, undismissed today alarm.
    @discardableResult
    func consumePendingAlarmKitTriggerIfNeeded() -> Bool {
        guard activeRingingAlarm == nil else { return false }
        guard let idStr = UserDefaults.standard.string(forKey: Self.pendingAlarmKitTriggerIDKey),
              !idStr.isEmpty else {
            return false
        }
        let ts = UserDefaults.standard.double(forKey: Self.pendingAlarmKitTriggerDateKey)
        let now = Date()
        let age = now.timeIntervalSince1970 - ts
        // Expire stale handoff entries older than 5 minutes
        guard ts > 0 && age >= -5 && age <= 300 else {
            clearPendingAlarmKitHandoff()
            return false
        }

        clearPendingAlarmKitHandoff()

        guard let uuid = UUID(uuidString: idStr) else { return false }
        let alarms = SharedModelContainer.shared.fetchAlarms()
        guard let matched = alarms.first(where: { $0.id == uuid }) else { return false }

        // NEVER launch AlarmRingingView for a disabled alarm or an alarm not scheduled for today!
        guard matched.isEnabled else {
            NotificationScheduler.shared.cancelAlarmBurstNotifications(for: matched.id)
            return false
        }

        let fireDate: Date
        if let recent = AlarmWeekdayMapper.mostRecentValidTriggerDate(for: matched, at: now),
           now.timeIntervalSince(recent) <= 900 {
            fireDate = recent
        } else if AlarmWeekdayMapper.isAlarmScheduled(matched, on: now) {
            fireDate = now
        } else {
            return false
        }

        let fireDayKey = HabitItem.dateKey(for: fireDate)
        guard !isAlarmDismissed(alarmID: matched.id, dayKey: fireDayKey) else {
            NotificationScheduler.shared.clearDeliveredAlarmNotifications(for: matched.id)
            return false
        }

        triggerAlarm(matched, forcePresent: true, fireDayKey: fireDayKey)
        return true
    }

    // MARK: - Clock Monitoring & Synchronization (Zero Idle Overnight Audio or Timers)

    func startMonitoringClock() {
        guard checkTimer == nil else { return }
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.evaluateAlarmsTick()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        checkTimer = timer
    }

    func pauseMonitoringClockForBackground() {
        guidedAccessRecheckWorkItem?.cancel()
        guidedAccessRecheckWorkItem = nil
        guard !isAlarmRinging else { return }
        checkTimer?.invalidate()
        checkTimer = nil
        audioManager.stopSilentKeepAlive(reEnableIdleTimer: true)
    }

    func syncWithAlarms() {
        let alarms = SharedModelContainer.shared.fetchAlarms()
        let enabledAlarms = alarms.filter { $0.isEnabled }
        armedAlarmCount = enabledAlarms.count

        let now = Date()
        nextScheduledAlarmDate = enabledAlarms
            .compactMap { $0.nextTriggerDate(after: now) }
            .min()

        // Never run silent overnight keep-alive audio or force isIdleTimerDisabled = true while waiting!
        if !isAlarmRinging && !audioManager.isFocusWarningActive {
            audioManager.stopSilentKeepAlive(reEnableIdleTimer: true)
        }

        Task {
            await NotificationScheduler.shared.rescheduleAll()
        }
    }

    /// Pending Fired-Alarm Detector:
    /// 1. First consumes any pending native Apple AlarmKit handoff trigger (`< 5 min`) for a valid enabled today alarm.
    /// 2. Otherwise checks whether any enabled alarm scheduled for today (via canonical `AlarmWeekdayMapper`)
    ///    fired within the last 15 minutes (`0 <= elapsed <= 900s`) and has NOT yet been dismissed for that day.
    ///    Handles the iOS Guided Access wake-up race condition with a single 0.45s re-check.
    func checkForFiredUndismissedAlarm(triggeredByUserInteraction: Bool = false) {
        guard activeRingingAlarm == nil else { return }

        if consumePendingAlarmKitTriggerIfNeeded() {
            return
        }

        let now = Date()
        let alarms = SharedModelContainer.shared.fetchAlarms().filter { $0.isEnabled }
        guard !alarms.isEmpty else { return }

        var matchedCandidate: (alarm: AlarmItem, fireDate: Date, fireDayKey: String)? = nil
        for alarm in alarms {
            guard alarm.isEnabled,
                  let fireDate = AlarmWeekdayMapper.mostRecentValidTriggerDate(for: alarm, at: now) else {
                continue
            }
            let elapsed = now.timeIntervalSince(fireDate)
            guard elapsed >= 0 && elapsed <= 900 else { continue }
            let fireDayKey = HabitItem.dateKey(for: fireDate)
            guard !isAlarmDismissed(alarmID: alarm.id, dayKey: fireDayKey) else { continue }
            if matchedCandidate == nil || fireDate > matchedCandidate!.fireDate {
                matchedCandidate = (alarm, fireDate, fireDayKey)
            }
        }

        guard let candidate = matchedCandidate else { return }

        isGuidedAccessEnabled = UIAccessibility.isGuidedAccessEnabled
        if triggeredByUserInteraction || isGuidedAccessEnabled {
            guidedAccessRecheckWorkItem?.cancel()
            guidedAccessRecheckWorkItem = nil
            triggerAlarm(candidate.alarm, forcePresent: true, fireDayKey: candidate.fireDayKey)
            return
        }

        // Guided Access wake-up race guard: iOS can briefly report `false` for ~200-400ms right as the screen wakes.
        guidedAccessRecheckWorkItem?.cancel()
        let candidateID = candidate.alarm.id
        let candidateDayKey = candidate.fireDayKey
        let recheck = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.activeRingingAlarm == nil else { return }
                self.isGuidedAccessEnabled = UIAccessibility.isGuidedAccessEnabled
                guard self.isGuidedAccessEnabled else { return }
                guard !self.isAlarmDismissed(alarmID: candidateID, dayKey: candidateDayKey) else { return }
                let freshAlarms = SharedModelContainer.shared.fetchAlarms()
                if let freshAlarm = freshAlarms.first(where: { $0.id == candidateID && $0.isEnabled }),
                   AlarmWeekdayMapper.mostRecentValidTriggerDate(for: freshAlarm, at: Date()) != nil {
                    self.triggerAlarm(freshAlarm, forcePresent: true, fireDayKey: candidateDayKey)
                }
            }
        }
        guidedAccessRecheckWorkItem = recheck
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45, execute: recheck)
    }

    /// Invoked directly by iOS 26 AlarmKit's `StartWakeChallengeIntent` when the user taps "Start Challenge".
    func handleAlarmKitLaunch(alarmIDString: String) {
        let trimmed = alarmIDString.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            UserDefaults.standard.set(trimmed, forKey: Self.pendingAlarmKitTriggerIDKey)
            UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Self.pendingAlarmKitTriggerDateKey)
        }
        guard activeRingingAlarm == nil else {
            clearPendingAlarmKitHandoff()
            return
        }
        if consumePendingAlarmKitTriggerIfNeeded() {
            return
        }
        checkForFiredUndismissedAlarm(triggeredByUserInteraction: true)
    }

    private func evaluateAlarmsTick() {
        // Strictly run foreground clock checks ONLY while app is foreground active
        guard UIApplication.shared.applicationState == .active || isAlarmRinging else {
            pauseMonitoringClockForBackground()
            return
        }

        let alarms = SharedModelContainer.shared.fetchAlarms()
        let enabledAlarms = alarms.filter { $0.isEnabled }
        armedAlarmCount = enabledAlarms.count

        let now = Date()
        nextScheduledAlarmDate = enabledAlarms
            .compactMap { $0.nextTriggerDate(after: now) }
            .min()

        guard activeRingingAlarm == nil else { return }

        let calendar = Calendar.current
        let comps = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: now)
        guard let year = comps.year,
              let month = comps.month,
              let day = comps.day,
              let hour = comps.hour,
              let minute = comps.minute else {
            return
        }

        let currentMinuteKey = String(format: "%04d-%02d-%02d-%02d-%02d", year, month, day, hour, minute)

        for alarm in enabledAlarms {
            guard alarm.isEnabled else { continue }
            guard alarm.hour == hour && alarm.minute == minute else { continue }
            guard alarm.lastTriggeredMinuteKey != currentMinuteKey else { continue }
            guard AlarmWeekdayMapper.isAlarmScheduled(alarm, on: now) else { continue }

            let fireDayKey = HabitItem.dateKey(for: now)
            guard !isAlarmDismissed(alarmID: alarm.id, dayKey: fireDayKey) else { continue }

            alarm.lastTriggeredMinuteKey = currentMinuteKey
            SharedModelContainer.shared.save()

            // Guided Access Gate: auto-lock into full-screen Solar-Orange AlarmRingingView when Guided Access is ON.
            isGuidedAccessEnabled = UIAccessibility.isGuidedAccessEnabled
            if isGuidedAccessEnabled {
                triggerAlarm(alarm, forcePresent: false, fireDayKey: fireDayKey)
            }
            break
        }
    }

    // MARK: - Trigger, Stateful Penalty Controls & Completion

    func triggerAlarm(_ alarm: AlarmItem, forcePresent: Bool = false, fireDayKey: String? = nil) {
        guard activeRingingAlarm == nil else { return }
        isGuidedAccessEnabled = UIAccessibility.isGuidedAccessEnabled
        guard forcePresent || isGuidedAccessEnabled else { return }

        let resolvedDayKey: String = {
            if let provided = fireDayKey, !provided.isEmpty { return provided }
            if let recent = alarm.mostRecentTriggerDate(at: Date()) {
                return HabitItem.dateKey(for: recent)
            }
            return HabitItem.dateKey(for: Date())
        }()

        // Guard against re-triggering a real alarm that was already completed for today's firing instance
        if alarm.isEnabled && isAlarmDismissed(alarmID: alarm.id, dayKey: resolvedDayKey) && !forcePresent {
            return
        }

        guidedAccessRecheckWorkItem?.cancel()
        guidedAccessRecheckWorkItem = nil

        activeRingingFireDayKey = alarm.isEnabled ? resolvedDayKey : nil
        activeRingingAlarm = alarm
        isAlarmRinging = true
        AlarmSuppressionState.shared.setMorningWakeActive(true)
        NotificationScheduler.shared.clearDeliveredAlarmNotifications(for: alarm.id)
        audioManager.startWakeEscalation(soundscape: alarm.soundscape)
    }

    /// Launches a temporary non-persisted alarm to preview the Solar-Orange Wake UI & missions from Settings.
    func triggerTestWakeAlarm(
        mission: MissionType = .random,
        brainGame: BrainGameMode = .random
    ) {
        let nowComps = ISOWeekCalendar.current.dateComponents([.hour, .minute], from: Date())
        let previewAlarm = AlarmItem(
            label: "Wake Preview",
            hour: nowComps.hour ?? 7,
            minute: nowComps.minute ?? 0,
            isEnabled: false,
            repeatDays: [],
            tone: .nuclearSiren,
            missionType: mission,
            repGoal: 5,
            stepGoal: 50,
            stepsTimeLimitSeconds: 120,
            qrGraceSeconds: 45,
            brainGameMode: brainGame,
            reflexThresholdMs: WakeQRStorage.defaultReflexThresholdMs
        )
        triggerAlarm(previewAlarm, forcePresent: true)
    }

    @discardableResult
    func silenceForChallenge() -> Double {
        audioManager.pauseChallengePenaltyAndSaveProgress()
    }

    func startOrResumeInactivityPenalty() {
        audioManager.startOrResumeChallengePenaltyRamp()
    }

    /// Permanently stops all alarms, marks today's instance dismissed (so locking/reopening NEVER re-triggers it),
    /// auto-disables one-shot alarms (`repeatDays.isEmpty`) so they never ring again the next morning,
    /// and clears today's delivered alerts while preserving repeating daily calendar triggers for tomorrow.
    func finalizeWakeAudioAndNotifications() {
        HabitMetricsEngine.markWakeCompletedToday()
        clearPendingAlarmKitHandoff()
        if let current = activeRingingAlarm {
            if current.isEnabled {
                let dayKey = activeRingingFireDayKey ?? HabitItem.dateKey(for: Date())
                markAlarmDismissed(alarmID: current.id, dayKey: dayKey)
                if AlarmWeekdayMapper.calendarWeekdays(from: current.repeatDays).isEmpty {
                    current.isEnabled = false
                    SharedModelContainer.shared.save()
                    NotificationScheduler.shared.cancelAlarmBurstNotifications(for: current.id)
                } else {
                    NotificationScheduler.shared.clearDeliveredAlarmNotifications(for: current.id)
                    NotificationScheduler.shared.stopNativeAlarmKitIfActive(for: current.id)
                }
            } else {
                NotificationScheduler.shared.clearDeliveredAlarmNotifications(for: current.id)
            }
        }
        audioManager.completeWakeMissionAndCelebrate()
        AlarmSuppressionState.shared.setMorningWakeActive(false)
        Task {
            await NotificationScheduler.shared.rescheduleAll()
        }
    }

    func dismissActiveAlarm() {
        clearPendingAlarmKitHandoff()
        if audioManager.isWakeSirenActive {
            finalizeWakeAudioAndNotifications()
        } else {
            if let current = activeRingingAlarm, current.isEnabled {
                let dayKey = activeRingingFireDayKey ?? HabitItem.dateKey(for: Date())
                markAlarmDismissed(alarmID: current.id, dayKey: dayKey)
                if AlarmWeekdayMapper.calendarWeekdays(from: current.repeatDays).isEmpty {
                    current.isEnabled = false
                    SharedModelContainer.shared.save()
                    NotificationScheduler.shared.cancelAlarmBurstNotifications(for: current.id)
                } else {
                    NotificationScheduler.shared.clearDeliveredAlarmNotifications(for: current.id)
                    NotificationScheduler.shared.stopNativeAlarmKitIfActive(for: current.id)
                }
            }
            audioManager.completeWakeMissionAndCelebrate()
        }
        activeRingingAlarm = nil
        activeRingingFireDayKey = nil
        isAlarmRinging = false
        AlarmSuppressionState.shared.setMorningWakeActive(false)
        audioManager.setAlarmWakeViewOpen(false)
        audioManager.setStage3WakeViewOpen(false)
    }

    // MARK: - Preview Forwarding

    func previewAlarmTone(_ tone: AlarmTone) {
        audioManager.previewAlarmTone(tone)
    }

    func togglePreview(soundscape: AlarmSoundscape) {
        audioManager.togglePreview(soundscape: soundscape)
    }

    func previewNotificationSound(_ option: NotificationSoundOption) {
        audioManager.previewNotificationSound(option)
    }

    func stopPreview() {
        audioManager.stopPreview()
    }
}
