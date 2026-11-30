import Foundation
import Combine
import UserNotifications

/// Thread-safe mirror of `AlarmSuppressionState.isAnyAlarmScreenActive` so nonisolated
/// `UNUserNotificationCenterDelegate` callbacks can synchronously check mute status with zero races.
private final class SuppressionFlagBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _active: Bool = false

    var isActive: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _active
        }
        set {
            lock.lock()
            _active = newValue
            lock.unlock()
        }
    }
}

/// Global notification suppression coordinator whenever ANY alarm screen is open
/// (Morning Wake-Up Alarm, Task 3-Min Escalation Alarm, or active Photo-Proof Capture sheet).
@MainActor
final class AlarmSuppressionState: ObservableObject {
    static let shared = AlarmSuppressionState()

    @Published private(set) var isAnyAlarmScreenActive: Bool = false

    private var morningWakeActive: Bool = false
    private var taskEscalationActive: Bool = false
    private var photoProofCaptureActive: Bool = false
    private let flagBox = SuppressionFlagBox()

    private init() {}

    /// Thread-safe synchronous check usable from nonisolated `UNUserNotificationCenterDelegate` callbacks.
    nonisolated var isAnyAlarmScreenActiveSync: Bool {
        flagBox.isActive
    }

    func setMorningWakeActive(_ active: Bool) {
        morningWakeActive = active
        recomputeState()
    }

    func setTaskEscalationActive(_ active: Bool) {
        taskEscalationActive = active
        recomputeState()
    }

    func setPhotoProofCaptureActive(_ active: Bool) {
        photoProofCaptureActive = active
        recomputeState()
    }

    func resetAll() {
        morningWakeActive = false
        taskEscalationActive = false
        photoProofCaptureActive = false
        recomputeState()
    }

    private func recomputeState() {
        let next = morningWakeActive || taskEscalationActive || photoProofCaptureActive
        let becameActive = next && !isAnyAlarmScreenActive

        flagBox.isActive = next

        if isAnyAlarmScreenActive != next {
            isAnyAlarmScreenActive = next
        }

        if becameActive {
            clearDeliveredTransientNudges()
        }
    }

    /// Immediately clears delivered transient task/focus nudges so they never clutter the screen
    /// while an alarm or photo-proof capture sheet is open.
    func clearDeliveredTransientNudges() {
        let center = UNUserNotificationCenter.current()
        let transientPrefixes = [
            FocusNudgeScheduler.idPrefix,
            PhotoProofScheduler.identifierPrefix,
            "focus_cascade_"
        ]
        center.getDeliveredNotifications { notifications in
            let ids = notifications
                .map(\.request.identifier)
                .filter { id in transientPrefixes.contains { id.hasPrefix($0) } }
            if !ids.isEmpty {
                center.removeDeliveredNotifications(withIdentifiers: ids)
            }
        }
    }
}
