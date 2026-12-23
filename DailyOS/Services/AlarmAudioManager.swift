import Foundation
import AVFoundation
import AudioToolbox
import CoreHaptics
import UIKit
import Combine

/// Unified audio, haptics, and real-time hardware volume escalation engine.
/// Keeps `SystemVolumeController` and `CHHapticEngine` strictly lazy (never instantiated at app launch)
/// and scales `AVAudioPlayer.volume` logarithmically alongside the hardware `UISlider` across all profiles:
/// 1. Wake Alarm: 0-30s vibration only (0%), 30-60s hardware 1%->15%, 60-90s hardware 15%->50% hold.
/// 2. Wake Challenge Stateful Penalty: 1%->50% over 15s, supporting stateful resume from `savedRampProgress` (0.0...1.0).
/// 3. Focus Task Check-In Alarm (Normal): hardware 1%->22% over 120s (never >22%).
/// 4. Focus Task Check-In Alarm (Evasion Penalty): hardware 0%->22% over 10s (never >22%).
@MainActor
final class AlarmAudioManager: ObservableObject {
    static let shared = AlarmAudioManager()

    // MARK: - Published Telemetry

    @Published private(set) var isSilentKeepAliveRunning: Bool = false
    @Published private(set) var isWakeSirenActive: Bool = false
    @Published private(set) var isSirenSilencedForChallenge: Bool = false
    @Published private(set) var isPenaltyBlastActive: Bool = false
    @Published private(set) var isUsingSynthFallback: Bool = false
    @Published private(set) var wakeElapsedSeconds: TimeInterval = 0
    @Published private(set) var currentTargetVolumeFraction: Float = 0.0
    @Published private(set) var escalationPhaseLabel: String = "STANDBY"

    /// Mission-scoped progress (0.0...1.0) along the 15-second 1% -> 50% challenge penalty ramp.
    /// Persists across missed rep windows until the full wake sequence is completed.
    @Published private(set) var savedRampProgress: Double = 0.0
    @Published private(set) var livePenaltyRampProgress: Double = 0.0

    // Focus Task Check-In Alarm telemetry
    @Published private(set) var isFocusWarningActive: Bool = false
    @Published private(set) var isFocusWarningPaused: Bool = false
    @Published private(set) var isFocusEvasionPenalty: Bool = false
    @Published private(set) var focusWarningElapsedSeconds: TimeInterval = 0
    @Published private(set) var focusWarningVolumeFraction: Float = 0.0

    // Live Soundscape Audition State
    @Published private(set) var previewingSoundID: String? = nil

    // MARK: - Private Audio & Haptic State

    private var volumeController: SystemVolumeController {
        SystemVolumeController.shared
    }

    private var silentPlayer: AVAudioPlayer?
    private var wakeFilePlayer: AVAudioPlayer?
    private var focusWarningPlayer: AVAudioPlayer?
    private var previewPlayer: AVAudioPlayer?
    private var completionChimePlayer: AVAudioPlayer?

    private var synthAudioEngine: AVAudioEngine?
    private var synthSourceNode: AVAudioSourceNode?

    private let speechSynthesizer = AVSpeechSynthesizer()
    private var hapticEngine: CHHapticEngine?
    private let heavyImpact = UIImpactFeedbackGenerator(style: .heavy)

    private var wakeScheduleTimer: Timer?
    private var wakeHapticTimer: Timer?
    private var wakeStartDate: Date?
    private var wakePhaseIndex: Int = 0
    private var activeWakeTone: AlarmTone = .nuclearSiren
    private var activeSoundscape: AlarmSoundscape = .goldenHour

    private var penaltyBaseProgress: Double = 0.0
    private var penaltyResumeDate: Date?
    private var isBarcodeFullRampActive: Bool = false
    private var barcodeFullRampStartDate: Date?
    private var lastPlaybackWatchdogCheck: Date = .distantPast

    private var focusMonitorTimer: Timer?
    private var focusHapticTimer: Timer?
    private var focusStartDate: Date?
    private var focusWarningMaxVolume: Float = 0.22

    private var previewStopWorkItem: DispatchWorkItem?

    // Strict screen-awake ownership flags (idle timer is ONLY disabled while an active wake alarm
    // screen or a live Work FocusActiveTimerSheet is visibly open in foreground active state).
    private var isAlarmWakeViewOpen: Bool = false
    private var isStage3WakeViewOpen: Bool = false
    private var isFocusTimerSheetOpen: Bool = false
    private var isAppForegroundActive: Bool = true

    private init() {
        WavFileSynthesizer.ensureCustomSoundsInstalled()
        UIApplication.shared.isIdleTimerDisabled = false
        setupAudioSessionObservers()
        setupAppLifecycleObservers()
    }

    // MARK: - Strict Idle Timer Control (Zero Overnight Screen Drain)

    func setAlarmWakeViewOpen(_ isOpen: Bool) {
        isAlarmWakeViewOpen = isOpen
        recomputeIdleTimer()
    }

    func setStage3WakeViewOpen(_ isOpen: Bool) {
        isStage3WakeViewOpen = isOpen
        recomputeIdleTimer()
    }

    func setFocusTimerSheetOpen(_ isOpen: Bool) {
        isFocusTimerSheetOpen = isOpen
        recomputeIdleTimer()
    }

    func setAppForegroundActive(_ isActive: Bool) {
        isAppForegroundActive = isActive
        recomputeIdleTimer()
    }

    func recomputeIdleTimer() {
        let hasLiveWorkFocus = isFocusTimerSheetOpen && FocusAutoSessionEngine.shared.hasLiveSession
        let shouldKeepScreenAwake = isAppForegroundActive
            && (isAlarmWakeViewOpen || isStage3WakeViewOpen || hasLiveWorkFocus)
        UIApplication.shared.isIdleTimerDisabled = shouldKeepScreenAwake
    }

    /// Legacy compatibility shim: forces idle timer off when `false`, and delegates to strict screen checks when `true`.
    func setIdleTimerDisabled(_ disabled: Bool) {
        if disabled {
            recomputeIdleTimer()
        } else {
            UIApplication.shared.isIdleTimerDisabled = false
        }
    }

    private func setupAppLifecycleObservers() {
        NotificationCenter.default.addObserver(
            forName: UIApplication.willResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.isAppForegroundActive = false
                UIApplication.shared.isIdleTimerDisabled = false
            }
        }
        NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.isAppForegroundActive = false
                UIApplication.shared.isIdleTimerDisabled = false
            }
        }
        NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.isAppForegroundActive = true
                self?.recomputeIdleTimer()
            }
        }
    }

    // MARK: - CoreHaptics (Strictly Lazy)

    private func prepareHapticEngine() {
        guard CHHapticEngine.capabilitiesForHardware().supportsHaptics else { return }
        do {
            let engine = try CHHapticEngine()
            engine.isAutoShutdownEnabled = false
            engine.resetHandler = { [weak self] in
                Task { @MainActor [weak self] in
                    try? self?.hapticEngine?.start()
                }
            }
            try engine.start()
            hapticEngine = engine
        } catch {
            print("[AlarmAudioManager] CoreHaptics init notice: \(error.localizedDescription)")
        }
    }

    private func triggerRhythmicHapticPulse(intensity: Float = 1.0) {
        heavyImpact.prepare()
        heavyImpact.impactOccurred(intensity: CGFloat(intensity))
        AudioServicesPlaySystemSound(kSystemSoundID_Vibrate)

        guard CHHapticEngine.capabilitiesForHardware().supportsHaptics else { return }
        do {
            if hapticEngine == nil {
                prepareHapticEngine()
            }
            try hapticEngine?.start()
            let sharpness = CHHapticEventParameter(parameterID: .hapticSharpness, value: 0.85)
            let strength = CHHapticEventParameter(parameterID: .hapticIntensity, value: intensity)
            let pulse1 = CHHapticEvent(
                eventType: .hapticContinuous,
                parameters: [strength, sharpness],
                relativeTime: 0,
                duration: 0.35
            )
            let pulse2 = CHHapticEvent(
                eventType: .hapticTransient,
                parameters: [strength, sharpness],
                relativeTime: 0.45
            )
            let pattern = try CHHapticPattern(events: [pulse1, pulse2], parameters: [])
            let player = try hapticEngine?.makePlayer(with: pattern)
            try player?.start(atTime: 0)
        } catch {
            // Fallback already triggered via UIImpactFeedbackGenerator + SystemSound vibrate
        }
    }

    // MARK: - Zero Overnight Idle Audio Policy

    /// Intentionally does NOT start an overnight silent audio loop or disable the screen idle timer.
    /// Overnight wake reliability uses native AlarmKit (iOS 26+) + repeating UNCalendarNotificationTrigger bursts
    /// + AlarmEngine's fired-alarm wake detector so screen/audio battery drain is 0% overnight.
    func startSilentKeepAliveIfNeeded() {
        stopSilentKeepAlive(reEnableIdleTimer: true)
    }

    func stopSilentKeepAlive(reEnableIdleTimer: Bool = true) {
        silentPlayer?.stop()
        silentPlayer = nil
        isSilentKeepAliveRunning = false
        if reEnableIdleTimer {
            recomputeIdleTimer()
        }
        deactivateAudioSessionIfIdle()
    }

    func deactivateAudioSessionIfIdle() {
        guard !isWakeSirenActive,
              !isFocusWarningActive,
              previewPlayer == nil,
              !FocusPiPManager.shared.isPiPArmed else {
            return
        }
        try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
    }

    // MARK: - PROFILE 1: Wake Alarm (Immediate Rising Ramp 0% -> 100% Overriding Silent Switch)

    func startWakeEscalation(tone: AlarmTone) {
        startWakeEscalation(soundscape: AlarmSoundscape.resolve(legacyOrID: tone.rawValue))
    }

    func startWakeEscalation(soundscape: AlarmSoundscape) {
        stopPreview()
        stopFocusWarning()

        activeSoundscape = soundscape
        isWakeSirenActive = true
        isSirenSilencedForChallenge = false
        isPenaltyBlastActive = false
        isBarcodeFullRampActive = false
        barcodeFullRampStartDate = nil
        lastPlaybackWatchdogCheck = Date()
        wakeElapsedSeconds = 0
        wakePhaseIndex = 0
        savedRampProgress = 0.0
        livePenaltyRampProgress = 0.0
        penaltyBaseProgress = 0.0
        penaltyResumeDate = nil
        currentTargetVolumeFraction = 0.0
        escalationPhaseLabel = "PHASE 1 • RISING RAMP 0% → 30%"
        wakeStartDate = Date()

        volumeController.ensureMountedInKeyWindow()
        volumeController.stopVolumeControl()
        stopWakeAudioOnly()
        silentPlayer?.stop()
        silentPlayer = nil
        isSilentKeepAliveRunning = false

        // Immediately override Silent switch (.playback) and begin rising ramp 0% -> 100% + haptics
        activateOverridePlaybackSession()
        startWakeAudioSource(
            tone: activeWakeTone,
            initialGain: SystemVolumeController.logarithmicPlayerGain(normalizedProgress: 0.04, maxGain: 1.0)
        )
        volumeController.startRamp(from: 0.02, to: 0.30, duration: 20.0)
        startWakeHapticLoop()

        wakeScheduleTimer?.invalidate()
        let timer = Timer(timeInterval: 0.15, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.tickWakeEscalation()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        wakeScheduleTimer = timer
    }

    private func tickWakeEscalation() {
        guard isWakeSirenActive else { return }

        if isSirenSilencedForChallenge {
            currentTargetVolumeFraction = 0.0
            return
        }

        // 1-second playback watchdog: if AVCaptureSession or system audio momentarily paused playback, restart cleanly!
        let now = Date()
        if now.timeIntervalSince(lastPlaybackWatchdogCheck) >= 1.0 {
            lastPlaybackWatchdogCheck = now
            let fileRunning = wakeFilePlayer?.isPlaying ?? false
            let synthRunning = synthAudioEngine?.isRunning ?? false
            if !fileRunning && !synthRunning {
                activateOverridePlaybackSession()
                let gain = SystemVolumeController.logarithmicPlayerGain(
                    normalizedProgress: max(0.05, currentTargetVolumeFraction),
                    maxGain: 1.0
                )
                startWakeAudioSource(soundscape: activeSoundscape, initialGain: gain)
            }
        }

        if isBarcodeFullRampActive {
            if let rampStart = barcodeFullRampStartDate {
                let elapsed = now.timeIntervalSince(rampStart)
                let progress = min(1.0, max(0.0, elapsed / 25.0))
                let targetVol = Float(progress)
                currentTargetVolumeFraction = targetVol
                applyWakePlayerGain(SystemVolumeController.logarithmicPlayerGain(normalizedProgress: max(0.03, targetVol), maxGain: 1.0))
                escalationPhaseLabel = "BARCODE OVERDUE • \(Int(round(targetVol * 100)))%"
            }
            return
        }

        if isPenaltyBlastActive {
            if let resumeDate = penaltyResumeDate {
                let elapsed = Date().timeIntervalSince(resumeDate)
                let progress = min(1.0, max(0.0, penaltyBaseProgress + (elapsed / 15.0)))
                livePenaltyRampProgress = progress
                savedRampProgress = progress
                let targetVol = Float(0.01 + progress * 0.49)
                currentTargetVolumeFraction = targetVol
                applyWakePlayerGain(SystemVolumeController.logarithmicPlayerGain(normalizedProgress: Float(progress), maxGain: 1.0))
                escalationPhaseLabel = "PENALTY RAMP • \(Int(round(targetVol * 100)))% (\(Int(round(progress * 100)))%)"
            }
            return
        }

        guard let startDate = wakeStartDate else { return }
        let elapsed = Date().timeIntervalSince(startDate)
        wakeElapsedSeconds = elapsed

        if elapsed < 20.0 {
            currentTargetVolumeFraction = volumeController.targetHardwareVolume
            let progress = min(1.0, max(0.04, currentTargetVolumeFraction))
            applyWakePlayerGain(SystemVolumeController.logarithmicPlayerGain(normalizedProgress: progress, maxGain: 1.0))
            escalationPhaseLabel = "PHASE 1 • RISING RAMP 0% → 30%"
        } else if elapsed < 50.0 {
            if wakePhaseIndex < 1 {
                wakePhaseIndex = 1
                if wakeFilePlayer == nil && synthAudioEngine == nil {
                    activateOverridePlaybackSession()
                    startWakeAudioSource(
                        tone: activeWakeTone,
                        initialGain: SystemVolumeController.logarithmicPlayerGain(normalizedProgress: 0.30, maxGain: 1.0)
                    )
                }
                volumeController.startRamp(from: 0.30, to: 0.70, duration: 30.0)
            }
            currentTargetVolumeFraction = volumeController.targetHardwareVolume
            let progress = min(1.0, max(0.30, currentTargetVolumeFraction))
            applyWakePlayerGain(SystemVolumeController.logarithmicPlayerGain(normalizedProgress: progress, maxGain: 1.0))
            escalationPhaseLabel = "PHASE 2 • RISING RAMP 30% → 70%"
        } else if elapsed < 80.0 {
            if wakePhaseIndex < 2 {
                wakePhaseIndex = 2
                if wakeFilePlayer == nil && synthAudioEngine == nil {
                    activateOverridePlaybackSession()
                    startWakeAudioSource(
                        tone: activeWakeTone,
                        initialGain: SystemVolumeController.logarithmicPlayerGain(normalizedProgress: 0.70, maxGain: 1.0)
                    )
                }
                volumeController.startRamp(from: 0.70, to: 1.00, duration: 30.0)
            }
            currentTargetVolumeFraction = volumeController.targetHardwareVolume
            let progress = min(1.0, max(0.70, currentTargetVolumeFraction))
            applyWakePlayerGain(SystemVolumeController.logarithmicPlayerGain(normalizedProgress: progress, maxGain: 1.0))
            escalationPhaseLabel = "PHASE 3 • RISING RAMP 70% → 100%"
        } else {
            if wakePhaseIndex < 3 {
                wakePhaseIndex = 3
                volumeController.setLockedTargetVolume(1.00)
            }
            currentTargetVolumeFraction = 1.00
            applyWakePlayerGain(1.0)
            escalationPhaseLabel = "HOLDING HARDWARE VOLUME AT 100%"
        }
    }

    // MARK: - PROFILE 2: Stateful Challenge Silence & Resume-From-Last-Volume Escalation

    /// Silences the alarm while preserving `savedRampProgress` if a penalty ramp was running.
    @discardableResult
    func pauseChallengePenaltyAndSaveProgress() -> Double {
        if isPenaltyBlastActive, let resumeDate = penaltyResumeDate {
            let elapsed = Date().timeIntervalSince(resumeDate)
            let progress = min(1.0, max(0.0, penaltyBaseProgress + (elapsed / 15.0)))
            savedRampProgress = progress
            livePenaltyRampProgress = progress
        }

        isSirenSilencedForChallenge = true
        isPenaltyBlastActive = false
        isBarcodeFullRampActive = false
        barcodeFullRampStartDate = nil
        penaltyResumeDate = nil
        currentTargetVolumeFraction = 0.0
        escalationPhaseLabel = "CHALLENGE ACTIVE • ALARM SILENCED"

        stopWakeAudioOnly()
        silentPlayer?.stop()
        volumeController.stopVolumeControl()
        wakeHapticTimer?.invalidate()
        wakeHapticTimer = nil

        return savedRampProgress
    }

    /// Starts or resumes the 15-second `1% -> 50%` alarm ramp starting cleanly from `fromProgress` (0.0...1.0).
    func startOrResumeChallengePenaltyRamp(fromProgress: Double? = nil) {
        let base = max(0.0, min(1.0, fromProgress ?? savedRampProgress))
        savedRampProgress = base
        livePenaltyRampProgress = base
        penaltyBaseProgress = base
        penaltyResumeDate = Date()

        isWakeSirenActive = true
        isSirenSilencedForChallenge = false
        isPenaltyBlastActive = true

        let startHardwareVol = Float(0.01 + base * 0.49)
        let remainingDuration = max(0.25, (1.0 - base) * 15.0)
        currentTargetVolumeFraction = startHardwareVol
        escalationPhaseLabel = "PENALTY RAMP • \(Int(round(startHardwareVol * 100)))% → 50%"

        silentPlayer?.stop()
        activateOverridePlaybackSession()
        let initialGain = SystemVolumeController.logarithmicPlayerGain(normalizedProgress: Float(max(0.02, base)), maxGain: 1.0)
        startWakeAudioSource(tone: activeWakeTone, initialGain: initialGain)
        volumeController.startRamp(from: startHardwareVol, to: 0.50, duration: remainingDuration)
        startWakeHapticLoop()

        if wakeScheduleTimer == nil {
            let timer = Timer(timeInterval: 0.15, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.tickWakeEscalation()
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            wakeScheduleTimer = timer
        }
    }

    /// Resumes full 0% → 100% escalating wake audio (with 1-second playback watchdog) when the 20s barcode walk grace expires.
    func startBarcodeTimeoutFullRamp() {
        isWakeSirenActive = true
        isSirenSilencedForChallenge = false
        isPenaltyBlastActive = false
        isBarcodeFullRampActive = true
        barcodeFullRampStartDate = Date()
        lastPlaybackWatchdogCheck = Date()
        currentTargetVolumeFraction = 0.02
        escalationPhaseLabel = "BARCODE OVERDUE • RAMPING 0% → 100%"

        silentPlayer?.stop()
        activateOverridePlaybackSession()
        startWakeAudioSource(
            soundscape: activeSoundscape,
            initialGain: SystemVolumeController.logarithmicPlayerGain(normalizedProgress: 0.04, maxGain: 1.0)
        )
        volumeController.startRamp(from: 0.02, to: 1.00, duration: 25.0)
        startWakeHapticLoop()

        if wakeScheduleTimer == nil {
            let timer = Timer(timeInterval: 0.15, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.tickWakeEscalation()
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            wakeScheduleTimer = timer
        }
    }

    /// Convenience wrapper for legacy call sites (fresh 1% -> 50% ramp).
    func silenceWakeForChallenge() {
        _ = pauseChallengePenaltyAndSaveProgress()
    }

    func startWakeInactivityPenalty() {
        startOrResumeChallengePenaltyRamp(fromProgress: savedRampProgress)
    }

    func resetSavedRampProgress() {
        savedRampProgress = 0.0
        livePenaltyRampProgress = 0.0
        penaltyBaseProgress = 0.0
        penaltyResumeDate = nil
    }

    /// Permanently stops all wake audio & haptics, resets saved penalty progress, and transitions silently.
    func completeWakeMissionAndCelebrate() {
        stopWakeAudioOnly()
        completionChimePlayer?.stop()
        completionChimePlayer = nil
        speechSynthesizer.stopSpeaking(at: .immediate)
        silentPlayer?.stop()
        volumeController.stopVolumeControl()

        wakeScheduleTimer?.invalidate()
        wakeScheduleTimer = nil
        wakeHapticTimer?.invalidate()
        wakeHapticTimer = nil

        isWakeSirenActive = false
        isSirenSilencedForChallenge = false
        isPenaltyBlastActive = false
        isBarcodeFullRampActive = false
        barcodeFullRampStartDate = nil
        wakeElapsedSeconds = 0
        wakePhaseIndex = 0
        currentTargetVolumeFraction = 0.0
        resetSavedRampProgress()
        escalationPhaseLabel = "Good morning"

        isAlarmWakeViewOpen = false
        isStage3WakeViewOpen = false
        recomputeIdleTimer()

        // Complete silence when the wake alarm finishes — deactivate audio session cleanly.
        deactivateAudioSessionIfIdle()
    }

    private func startWakeHapticLoop() {
        wakeHapticTimer?.invalidate()
        triggerRhythmicHapticPulse(intensity: 1.0)
        let timer = Timer(timeInterval: 1.2, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isWakeSirenActive, !self.isSirenSilencedForChallenge else { return }
                self.triggerRhythmicHapticPulse(intensity: 1.0)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        wakeHapticTimer = timer
    }

    private func applyWakePlayerGain(_ gain: Float) {
        let clamped = max(0.0, min(1.0, gain))
        wakeFilePlayer?.volume = clamped
        synthAudioEngine?.mainMixerNode.outputVolume = clamped
    }

    private func startWakeAudioSource(tone: AlarmTone, initialGain: Float) {
        startWakeAudioSource(soundscape: activeSoundscape, initialGain: initialGain)
    }

    private func startWakeAudioSource(soundscape: AlarmSoundscape, initialGain: Float) {
        stopWakeAudioOnly()

        let wavData = AlarmSoundSynthesizer.wavData(for: soundscape)
        if let player = try? AVAudioPlayer(data: wavData) {
            player.numberOfLoops = -1
            player.volume = max(0.0, min(1.0, initialGain))
            player.prepareToPlay()
            if player.play() {
                wakeFilePlayer = player
                isUsingSynthFallback = false
                return
            }
        }

        startAVAudioEngineNuclearSynth(
            baseFrequency: activeWakeTone.baseFrequency,
            secondaryFrequency: activeWakeTone.secondaryFrequency,
            modulationRateHz: activeWakeTone.modulationRateHz,
            initialGain: initialGain
        )
    }

    private func stopWakeAudioOnly() {
        wakeFilePlayer?.stop()
        wakeFilePlayer = nil

        if let engine = synthAudioEngine {
            engine.stop()
            if let node = synthSourceNode {
                engine.detach(node)
            }
        }
        synthAudioEngine = nil
        synthSourceNode = nil
        isUsingSynthFallback = false
    }

    // MARK: - PROFILES 3 & 4: Focus / Task Check-In Alarm (Max 22%)

    func startFocusTaskAlarm(evasionPenalty: Bool) {
        guard !isWakeSirenActive else { return }
        stopPreview()
        silentPlayer?.stop()
        isSilentKeepAliveRunning = false

        isFocusWarningActive = true
        isFocusWarningPaused = false
        isFocusEvasionPenalty = evasionPenalty
        focusWarningElapsedSeconds = 0
        focusStartDate = Date()

        let startVol: Float = evasionPenalty ? 0.00 : 0.01
        let duration: TimeInterval = evasionPenalty ? 10.0 : 120.0
        focusWarningMaxVolume = 0.22
        focusWarningVolumeFraction = startVol

        activateOverridePlaybackSession()
        let initialProgress = startVol / 0.22
        startFocusAudioPlayer(
            initialGain: SystemVolumeController.logarithmicPlayerGain(normalizedProgress: initialProgress, maxGain: 0.75)
        )
        volumeController.startRamp(from: startVol, to: 0.22, duration: duration)
        startFocusWarningTimers()
    }

    /// Starts the scheduled Work Task 3-Min Escalation audio ramp: 0% → 50% hardware volume smoothly over 30 seconds.
    func startTaskEscalationRamp() {
        guard !isWakeSirenActive else { return }
        stopPreview()
        stopSilentKeepAlive(reEnableIdleTimer: false)

        isFocusWarningActive = true
        isFocusWarningPaused = false
        isFocusEvasionPenalty = false
        focusStartDate = Date()
        focusWarningElapsedSeconds = 0
        focusWarningMaxVolume = 0.50
        focusWarningVolumeFraction = 0.00

        activateOverridePlaybackSession()
        startFocusAudioPlayer(
            initialGain: SystemVolumeController.logarithmicPlayerGain(normalizedProgress: 0.01, maxGain: 0.85)
        )
        volumeController.startRamp(from: 0.00, to: 0.50, duration: 30.0)
        startFocusWarningTimers()
    }

    /// Immediately silences the Task 3-Min Escalation ramp (e.g., on Start, Extra 2 min, or Dismiss).
    func stopTaskEscalationRamp() {
        stopFocusWarning()
    }

    func pauseFocusWarningForPhotoProof() {
        guard isFocusWarningActive else { return }
        isFocusWarningPaused = true
        focusWarningPlayer?.pause()
        volumeController.stopVolumeControl()
        focusHapticTimer?.invalidate()
        focusHapticTimer = nil
    }

    func resumeFocusWarningAfterFailureOrTimeout(evasionPenalty: Bool) {
        guard !isWakeSirenActive else { return }
        startFocusTaskAlarm(evasionPenalty: evasionPenalty)
    }

    func stopFocusWarning() {
        focusMonitorTimer?.invalidate()
        focusMonitorTimer = nil
        focusHapticTimer?.invalidate()
        focusHapticTimer = nil
        focusWarningPlayer?.stop()
        focusWarningPlayer = nil
        focusStartDate = nil

        if !isWakeSirenActive {
            volumeController.stopVolumeControl()
        }

        isFocusWarningActive = false
        isFocusWarningPaused = false
        isFocusEvasionPenalty = false
        focusWarningElapsedSeconds = 0
        focusWarningVolumeFraction = 0.0

        if !isWakeSirenActive {
            deactivateAudioSessionIfIdle()
            recomputeIdleTimer()
            AlarmEngine.shared.syncWithAlarms()
        }
    }

    private func startFocusAudioPlayer(initialGain: Float) {
        focusWarningPlayer?.stop()

        let wavData: Data
        if let url = WavFileSynthesizer.resolveSoundURL(fileName: "focus_warning.wav"),
           let fileData = try? Data(contentsOf: url) {
            wavData = fileData
        } else {
            wavData = WavFileSynthesizer.makeAlarmToneWavData(
                baseFreq: 698.46,
                secondaryFreq: 1046.5,
                modulationHz: 3.0,
                durationSeconds: 3.0
            )
        }

        if let player = try? AVAudioPlayer(data: wavData) {
            player.numberOfLoops = -1
            player.volume = max(0.0, min(1.0, initialGain))
            player.prepareToPlay()
            player.play()
            focusWarningPlayer = player
        }
    }

    private func startFocusWarningTimers() {
        focusMonitorTimer?.invalidate()
        let timer = Timer(timeInterval: 0.15, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isFocusWarningActive, !self.isFocusWarningPaused, let start = self.focusStartDate else { return }
                self.focusWarningElapsedSeconds = Date().timeIntervalSince(start)
                let maxCap = max(0.05, self.focusWarningMaxVolume)
                let currentTarget = min(maxCap, self.volumeController.targetHardwareVolume)
                self.focusWarningVolumeFraction = currentTarget
                let progress = min(1.0, max(0.0, currentTarget / maxCap))
                self.focusWarningPlayer?.volume = SystemVolumeController.logarithmicPlayerGain(
                    normalizedProgress: progress,
                    maxGain: maxCap >= 0.45 ? 0.85 : 0.75
                )
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        focusMonitorTimer = timer

        focusHapticTimer?.invalidate()
        triggerRhythmicHapticPulse(intensity: 0.85)
        let hTimer = Timer(timeInterval: 1.8, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isFocusWarningActive, !self.isFocusWarningPaused else { return }
                self.triggerRhythmicHapticPulse(intensity: 0.85)
            }
        }
        RunLoop.main.add(hTimer, forMode: .common)
        focusHapticTimer = hTimer
    }

    // MARK: - AVAudioEngine Fallback Synth

    private func startAVAudioEngineNuclearSynth(
        baseFrequency: Double,
        secondaryFrequency: Double,
        modulationRateHz: Double,
        initialGain: Float
    ) {
        let engine = AVAudioEngine()
        let mainMixer = engine.mainMixerNode
        let outputFormat = mainMixer.outputFormat(forBus: 0)
        let sampleRate = outputFormat.sampleRate > 0 ? outputFormat.sampleRate : 44_100.0

        guard let sourceFormat = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1) else {
            return
        }

        var carrierPhase: Double = 0.0
        var tritonePhase: Double = 0.0
        var sweepPhase: Double = 0.0
        let twoPi = 2.0 * Double.pi
        let lowFreq = min(baseFrequency, secondaryFrequency)
        let highFreq = max(baseFrequency, secondaryFrequency)

        let sourceNode = AVAudioSourceNode(format: sourceFormat) { _, _, frameCount, audioBufferList -> OSStatus in
            let ablPointer = UnsafeMutableAudioBufferListPointer(audioBufferList)

            for frame in 0..<Int(frameCount) {
                sweepPhase += twoPi * (modulationRateHz * 0.25) / sampleRate
                if sweepPhase >= twoPi { sweepPhase -= twoPi }

                let sweep = 0.5 - 0.5 * cos(sweepPhase)
                let freq = lowFreq + (highFreq - lowFreq) * sweep

                carrierPhase += twoPi * freq / sampleRate
                if carrierPhase >= twoPi { carrierPhase -= twoPi }

                tritonePhase += twoPi * (freq * 1.4142) / sampleRate
                if tritonePhase >= twoPi { tritonePhase -= twoPi }

                let primary = sin(carrierPhase) + 0.5 * sin(2.0 * carrierPhase)
                let klaxon: Double = sin(tritonePhase) >= 0.0 ? 0.55 : -0.55
                let sampleVal = Float(max(-0.96, min(0.96, tanh((primary * 0.65 + klaxon * 0.55) * 1.35) * 0.92)))

                for buffer in ablPointer {
                    let samples = UnsafeMutableBufferPointer<Float>(buffer)
                    if frame < samples.count {
                        samples[frame] = sampleVal
                    }
                }
            }
            return noErr
        }

        engine.attach(sourceNode)
        engine.connect(sourceNode, to: mainMixer, format: sourceFormat)
        mainMixer.outputVolume = max(0.0, min(1.0, initialGain))

        do {
            try engine.start()
            synthAudioEngine = engine
            synthSourceNode = sourceNode
            isUsingSynthFallback = true
        } catch {
            print("[AlarmAudioManager] AVAudioEngine synth start failed: \(error.localizedDescription)")
        }
    }

    // MARK: - Tone & Soundscape Previews

    func togglePreview(soundscape: AlarmSoundscape) {
        guard !isWakeSirenActive && !isFocusWarningActive else { return }
        if previewingSoundID == soundscape.rawValue {
            stopPreview()
            return
        }
        stopPreview()

        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
            let wavData = AlarmSoundSynthesizer.wavData(for: soundscape)
            let player = try AVAudioPlayer(data: wavData)
            player.numberOfLoops = -1
            player.volume = 0.55
            player.prepareToPlay()
            player.play()
            previewPlayer = player
            previewingSoundID = soundscape.rawValue
        } catch {
            print("[AlarmAudioManager] Soundscape preview failed: \(error.localizedDescription)")
            previewingSoundID = nil
            return
        }

        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                self?.stopPreview()
            }
        }
        previewStopWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 8.0, execute: work)
    }

    func previewAlarmTone(_ tone: AlarmTone) {
        togglePreview(soundscape: AlarmSoundscape.resolve(legacyOrID: tone.rawValue))
    }

    func previewNotificationSound(_ option: NotificationSoundOption) {
        guard !isWakeSirenActive && !isFocusWarningActive else { return }
        stopPreview()

        let wavData = WavFileSynthesizer.makeArpeggioWavData(notesHz: option.notesHz, noteDuration: 0.18)
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
            let player = try AVAudioPlayer(data: wavData)
            player.volume = 0.85
            player.prepareToPlay()
            player.play()
            previewPlayer = player
        } catch {
            print("[AlarmAudioManager] Preview sound failed: \(error.localizedDescription)")
        }
    }

    func stopPreview() {
        previewStopWorkItem?.cancel()
        previewStopWorkItem = nil
        previewPlayer?.stop()
        previewPlayer = nil
        previewingSoundID = nil
        deactivateAudioSessionIfIdle()
    }

    // MARK: - Session Activation & Interruption Recovery

    private func activateOverridePlaybackSession() {
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [.duckOthers])
            try session.setActive(true)
        } catch {
            print("[AlarmAudioManager] AudioSession override error: \(error.localizedDescription)")
        }
    }

    private func setupAudioSessionObservers() {
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] notification in
            let typeVal = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let typeVal, let type = AVAudioSession.InterruptionType(rawValue: typeVal), type == .ended {
                    if self.isWakeSirenActive && !self.isSirenSilencedForChallenge {
                        self.activateOverridePlaybackSession()
                        self.wakeFilePlayer?.play()
                        if let engine = self.synthAudioEngine, !engine.isRunning {
                            try? engine.start()
                        }
                    } else if self.isFocusWarningActive && !self.isFocusWarningPaused {
                        self.activateOverridePlaybackSession()
                        self.focusWarningPlayer?.play()
                    }
                }
            }
        }
    }
}
