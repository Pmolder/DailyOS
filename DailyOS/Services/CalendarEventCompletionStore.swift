import Foundation
import Combine

// MARK: - Imported Calendar Work vs Regular Mode Store (Defaults to Regular = false)

/// Persistent UserDefaults store mapping imported Google/Apple Calendar event keys to `isWorkSession` (`Bool`).
/// Defaults to `false` (Regular task) and is cleared cleanly on Factory Reset.
@MainActor
final class CalendarWorkModeStore: ObservableObject {
    static let shared = CalendarWorkModeStore()

    private static let workModeMapKey = "com.patrik.dailyos.calendarWorkModeMap"

    @Published private(set) var revision: Int = 0

    private init() {}

    static func eventKey(for block: FocusBlockDisplayItem) -> String {
        CalendarEventCompletionStore.eventKey(for: block)
    }

    func isWorkSession(eventKey: String) -> Bool {
        let map = UserDefaults.standard.dictionary(forKey: Self.workModeMapKey) as? [String: Bool] ?? [:]
        return map[eventKey] ?? false
    }

    func isWorkSession(_ block: FocusBlockDisplayItem) -> Bool {
        isWorkSession(eventKey: Self.eventKey(for: block))
    }

    func setWorkSession(_ isWork: Bool, for block: FocusBlockDisplayItem) {
        setWorkSession(isWork, eventKey: Self.eventKey(for: block))
    }

    func setWorkSession(_ isWork: Bool, eventKey: String) {
        var map = UserDefaults.standard.dictionary(forKey: Self.workModeMapKey) as? [String: Bool] ?? [:]
        if isWork {
            map[eventKey] = true
        } else {
            map.removeValue(forKey: eventKey)
        }
        UserDefaults.standard.set(map, forKey: Self.workModeMapKey)
        revision += 1

        let todayKey = HabitItem.dateKey()
        let tasks = SharedModelContainer.shared.fetchFocusTasks(dayKey: todayKey)
        FocusNudgeScheduler.shared.rescheduleUpcomingNudges(
            tasks: tasks,
            calendarBlocks: FocusAccountabilityManager.shared.upcomingBlocks
        )
        WidgetSyncCoordinator.syncSnapshotFromStore()
    }

    func clearAll() {
        UserDefaults.standard.removeObject(forKey: Self.workModeMapKey)
        revision += 1
    }
}

// MARK: - Persistent Completion & Work Session Logging Store for Imported Calendar Events

/// Persistent UserDefaults store tracking completion, logged worked minutes, started state,
/// and early-finish reasons for imported Google/Apple Calendar events.
@MainActor
final class CalendarEventCompletionStore: ObservableObject {
    static let shared = CalendarEventCompletionStore()

    private static let completedMapKey = "com.patrik.dailyos.calendarEventCompletions"
    private static let completedDayKeyMapKey = "com.patrik.dailyos.calendarEventCompletionDayKeys"
    private static let workedMinutesMapKey = "com.patrik.dailyos.calendarEventWorkedMinutes"
    private static let startedMapKey = "com.patrik.dailyos.calendarEventWasStarted"
    private static let earlyFinishReasonMapKey = "com.patrik.dailyos.calendarEventEarlyFinishReasons"

    @Published private(set) var revision: Int = 0

    private init() {}

    /// Computes a stable persistence key for any imported calendar or Google Tasks display block.
    static func eventKey(for block: FocusBlockDisplayItem) -> String {
        if let remoteID = block.remoteEventID?.trimmingCharacters(in: .whitespacesAndNewlines), !remoteID.isEmpty {
            return remoteID
        }
        if !block.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return block.id
        }
        return "\(block.title)_\(Int(block.startDate.timeIntervalSince1970))"
    }

    func isCompleted(eventKey: String) -> Bool {
        let map = UserDefaults.standard.dictionary(forKey: Self.completedMapKey) as? [String: Bool] ?? [:]
        return map[eventKey] ?? false
    }

    func isCompleted(_ block: FocusBlockDisplayItem) -> Bool {
        isCompleted(eventKey: Self.eventKey(for: block))
    }

    func workedMinutes(forKey eventKey: String) -> Int {
        let map = UserDefaults.standard.dictionary(forKey: Self.workedMinutesMapKey) as? [String: Int] ?? [:]
        return map[eventKey] ?? 0
    }

    func workedMinutes(for block: FocusBlockDisplayItem) -> Int {
        workedMinutes(forKey: Self.eventKey(for: block))
    }

    func wasStarted(forKey eventKey: String) -> Bool {
        let map = UserDefaults.standard.dictionary(forKey: Self.startedMapKey) as? [String: Bool] ?? [:]
        return map[eventKey] ?? false
    }

    func wasStarted(_ block: FocusBlockDisplayItem) -> Bool {
        wasStarted(forKey: Self.eventKey(for: block))
    }

    func earlyFinishReason(forKey eventKey: String) -> String? {
        let map = UserDefaults.standard.dictionary(forKey: Self.earlyFinishReasonMapKey) as? [String: String] ?? [:]
        return map[eventKey]
    }

    func markStarted(eventKey: String) {
        var map = UserDefaults.standard.dictionary(forKey: Self.startedMapKey) as? [String: Bool] ?? [:]
        if map[eventKey] != true {
            map[eventKey] = true
            UserDefaults.standard.set(map, forKey: Self.startedMapKey)
            revision += 1
        }
    }

    func recordWorkOutcome(
        eventKey: String,
        dayKey: String,
        workedMinutes: Int,
        wasStarted: Bool,
        earlyFinishReason: String? = nil,
        markCompleted: Bool
    ) {
        var minsMap = UserDefaults.standard.dictionary(forKey: Self.workedMinutesMapKey) as? [String: Int] ?? [:]
        minsMap[eventKey] = max(minsMap[eventKey] ?? 0, max(0, workedMinutes))
        UserDefaults.standard.set(minsMap, forKey: Self.workedMinutesMapKey)

        if wasStarted {
            var startedMap = UserDefaults.standard.dictionary(forKey: Self.startedMapKey) as? [String: Bool] ?? [:]
            startedMap[eventKey] = true
            UserDefaults.standard.set(startedMap, forKey: Self.startedMapKey)
        }

        if let reason = earlyFinishReason?.trimmingCharacters(in: .whitespacesAndNewlines), !reason.isEmpty {
            var reasonMap = UserDefaults.standard.dictionary(forKey: Self.earlyFinishReasonMapKey) as? [String: String] ?? [:]
            reasonMap[eventKey] = reason
            UserDefaults.standard.set(reasonMap, forKey: Self.earlyFinishReasonMapKey)
        }

        if markCompleted {
            setCompleted(eventKey: eventKey, true, dayKey: dayKey)
        } else {
            revision += 1
            WidgetSyncCoordinator.syncSnapshotFromStore()
        }
    }

    @discardableResult
    func toggle(eventKey: String, dayKey: String = HabitItem.dateKey()) -> Bool {
        let next = !isCompleted(eventKey: eventKey)
        setCompleted(eventKey: eventKey, next, dayKey: dayKey)
        return next
    }

    func setCompleted(eventKey: String, _ completed: Bool, dayKey: String = HabitItem.dateKey()) {
        var map = UserDefaults.standard.dictionary(forKey: Self.completedMapKey) as? [String: Bool] ?? [:]
        var dayMap = UserDefaults.standard.dictionary(forKey: Self.completedDayKeyMapKey) as? [String: String] ?? [:]

        if completed {
            map[eventKey] = true
            dayMap[eventKey] = dayKey
        } else {
            map.removeValue(forKey: eventKey)
            dayMap.removeValue(forKey: eventKey)
        }

        UserDefaults.standard.set(map, forKey: Self.completedMapKey)
        UserDefaults.standard.set(dayMap, forKey: Self.completedDayKeyMapKey)
        revision += 1

        WidgetSyncCoordinator.syncSnapshotFromStore()
        Task {
            await DailyNotificationManager.shared.refreshScheduledNotifications()
        }
    }

    func completedCount(forDayKey dayKey: String) -> Int {
        let map = UserDefaults.standard.dictionary(forKey: Self.completedMapKey) as? [String: Bool] ?? [:]
        let dayMap = UserDefaults.standard.dictionary(forKey: Self.completedDayKeyMapKey) as? [String: String] ?? [:]
        return dayMap.reduce(0) { count, pair in
            if pair.value == dayKey && (map[pair.key] == true) {
                return count + 1
            }
            return count
        }
    }

    func clearAll() {
        UserDefaults.standard.removeObject(forKey: Self.completedMapKey)
        UserDefaults.standard.removeObject(forKey: Self.completedDayKeyMapKey)
        UserDefaults.standard.removeObject(forKey: Self.workedMinutesMapKey)
        UserDefaults.standard.removeObject(forKey: Self.startedMapKey)
        UserDefaults.standard.removeObject(forKey: Self.earlyFinishReasonMapKey)
        revision += 1
    }
}
