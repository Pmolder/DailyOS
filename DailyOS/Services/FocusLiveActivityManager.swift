import Foundation
import ActivityKit

/// Concurrent ActivityKit lifecycle manager supporting multiple stacked Work Session Lock Screen
/// Live Activities simultaneously (1-to-1 keyed by `taskKey`) plus calm Regular static display.
@MainActor
final class FocusLiveActivityManager {
    static let shared = FocusLiveActivityManager()

    private var activitiesByTaskKey: [String: Activity<FocusActivityAttributes>] = [:]

    private init() {
        hydrateExistingActivities()
    }

    private func hydrateExistingActivities() {
        for activity in Activity<FocusActivityAttributes>.activities {
            let key = activity.attributes.taskKey
            if !key.isEmpty {
                activitiesByTaskKey[key] = activity
            }
        }
    }

    // MARK: - Concurrent Per-Task Start / Update / End (Never Kills Overlapping Tasks!)

    func startOrUpdate(
        taskKey: String,
        taskTitle: String,
        accentHex: String = "#60A5FA",
        timeWindowLabel: String = "WORK SESSION",
        startDate: Date,
        endDate: Date,
        isPaused: Bool,
        workedMinutes: Int,
        nextTaskSummary: String? = nil,
        nextTaskTitle: String? = nil,
        nextTaskStartTime: String? = nil,
        isRegularTask: Bool = false,
        timeRangeLabel: String = ""
    ) {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        hydrateExistingActivities()

        let normalizedKey = taskKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? taskTitle
            : taskKey

        let now = Date()
        let safeStart = min(startDate, endDate.addingTimeInterval(-1))
        let safeEnd = max(endDate, safeStart.addingTimeInterval(60))
        let totalSecs = max(60, Int(ceil(safeEnd.timeIntervalSince(safeStart))))
        let rem = max(0, Int(ceil(safeEnd.timeIntervalSince(now))))
        let totalMins = max(1, Int(round(Double(totalSecs) / 60.0)))

        let trimmedTitle = taskTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanTitle = trimmedTitle.isEmpty ? (isRegularTask ? "Scheduled Task" : "Work Session") : trimmedTitle
        let resolvedRange = Self.resolvedTimeRangeLabel(explicit: timeRangeLabel, startDate: safeStart, endDate: safeEnd)
        let trimmedWindow = timeWindowLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanWindow = trimmedWindow.isEmpty ? (isRegularTask ? resolvedRange : "WORK SESSION") : trimmedWindow
        let resolvedSummary = Self.resolvedNextSummary(
            explicitSummary: nextTaskSummary,
            nextTitle: nextTaskTitle,
            nextStartTime: nextTaskStartTime
        )

        let state = FocusActivityAttributes.ContentState(
            startDate: safeStart,
            endDate: safeEnd,
            isPaused: isRegularTask ? false : isPaused,
            remainingSecondsWhenPaused: rem,
            totalDurationMinutes: totalMins,
            pausedAt: nil,
            workedMinutes: isRegularTask ? 0 : max(0, workedMinutes),
            nextTaskSummary: resolvedSummary,
            nextTaskTitle: Self.cleanOptional(nextTaskTitle),
            nextTaskStartTime: Self.cleanOptional(nextTaskStartTime),
            isRegularTask: isRegularTask,
            timeRangeLabel: resolvedRange
        )
        let content = ActivityContent(state: state, staleDate: safeEnd)

        // Update existing Live Activity for THIS exact taskKey if already running
        if let existing = resolveActivity(for: normalizedKey), existing.activityState == .active {
            activitiesByTaskKey[normalizedKey] = existing
            Task {
                await existing.update(content)
            }
            return
        }

        // Request an independent stacked Live Activity for THIS taskKey WITHOUT ending other active tasks!
        let attributes = FocusActivityAttributes(
            taskKey: normalizedKey,
            taskTitle: cleanTitle,
            accentHex: isRegularTask ? "#8B7CFF" : accentHex,
            timeWindowLabel: cleanWindow
        )
        do {
            let requested = try Activity.request(
                attributes: attributes,
                content: content,
                pushType: nil
            )
            activitiesByTaskKey[normalizedKey] = requested
        } catch {
            print("[FocusLiveActivityManager] Live Activity request failed for \(normalizedKey): \(error.localizedDescription)")
        }
    }

    func update(
        taskKey: String,
        startDate: Date,
        endDate: Date,
        isPaused: Bool,
        workedMinutes: Int,
        nextTaskSummary: String? = nil,
        nextTaskTitle: String? = nil,
        nextTaskStartTime: String? = nil,
        isRegularTask: Bool = false,
        timeRangeLabel: String = ""
    ) {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        hydrateExistingActivities()
        guard let existing = resolveActivity(for: taskKey) else { return }

        let now = Date()
        let safeStart = min(startDate, endDate.addingTimeInterval(-1))
        let safeEnd = max(endDate, safeStart.addingTimeInterval(60))
        let totalSecs = max(60, Int(ceil(safeEnd.timeIntervalSince(safeStart))))
        let rem = max(0, Int(ceil(safeEnd.timeIntervalSince(now))))
        let totalMins = max(1, Int(round(Double(totalSecs) / 60.0)))
        let resolvedRange = Self.resolvedTimeRangeLabel(explicit: timeRangeLabel, startDate: safeStart, endDate: safeEnd)
        let resolvedSummary = Self.resolvedNextSummary(
            explicitSummary: nextTaskSummary,
            nextTitle: nextTaskTitle,
            nextStartTime: nextTaskStartTime
        )

        let state = FocusActivityAttributes.ContentState(
            startDate: safeStart,
            endDate: safeEnd,
            isPaused: isRegularTask ? false : isPaused,
            remainingSecondsWhenPaused: rem,
            totalDurationMinutes: totalMins,
            pausedAt: nil,
            workedMinutes: isRegularTask ? 0 : max(0, workedMinutes),
            nextTaskSummary: resolvedSummary,
            nextTaskTitle: Self.cleanOptional(nextTaskTitle),
            nextTaskStartTime: Self.cleanOptional(nextTaskStartTime),
            isRegularTask: isRegularTask,
            timeRangeLabel: resolvedRange
        )
        let content = ActivityContent(state: state, staleDate: safeEnd)
        Task {
            await existing.update(content)
        }
    }

    func startOrUpdateRegular(
        taskKey: String,
        taskTitle: String,
        startDate: Date,
        endDate: Date,
        nextTaskTitle: String?,
        nextTaskStartTime: String?,
        timeRangeLabel: String
    ) {
        startOrUpdate(
            taskKey: taskKey,
            taskTitle: taskTitle,
            accentHex: "#8B7CFF",
            timeWindowLabel: timeRangeLabel,
            startDate: startDate,
            endDate: endDate,
            isPaused: false,
            workedMinutes: 0,
            nextTaskSummary: nil,
            nextTaskTitle: nextTaskTitle,
            nextTaskStartTime: nextTaskStartTime,
            isRegularTask: true,
            timeRangeLabel: timeRangeLabel
        )
    }

    /// Ends ONLY the Live Activity belonging to `taskKey` (leaving overlapping tasks untouched!).
    func end(taskKey: String) {
        hydrateExistingActivities()
        let now = Date()
        let matches = Activity<FocusActivityAttributes>.activities.filter { $0.attributes.taskKey == taskKey }
        if let tracked = activitiesByTaskKey.removeValue(forKey: taskKey) {
            endSingleActivity(tracked, at: now)
        }
        for activity in matches {
            endSingleActivity(activity, at: now)
        }
    }

    /// Reconciles live OS activities against `activeTaskKeys`: ends ONLY activities whose `taskKey`
    /// is no longer active or whose `endDate <= now`.
    func reconcile(activeTaskKeys: Set<String>) {
        hydrateExistingActivities()
        let now = Date()
        var seenIDs = Set<String>()

        for activity in Activity<FocusActivityAttributes>.activities {
            let key = activity.attributes.taskKey
            let isExpired = activity.content.state.endDate <= now
            let isOrphan = key.isEmpty || !activeTaskKeys.contains(key)
            let isDuplicate = !key.isEmpty && seenIDs.contains(key)
            if isExpired || isOrphan || isDuplicate {
                endSingleActivity(activity, at: now)
                if !key.isEmpty && activitiesByTaskKey[key]?.id == activity.id {
                    activitiesByTaskKey.removeValue(forKey: key)
                }
            } else {
                seenIDs.insert(key)
                activitiesByTaskKey[key] = activity
            }
        }
    }

    func endStaleActivitiesIfNeeded() {
        let now = Date()
        for activity in Activity<FocusActivityAttributes>.activities {
            if activity.content.state.endDate <= now {
                let key = activity.attributes.taskKey
                endSingleActivity(activity, at: now)
                if !key.isEmpty && activitiesByTaskKey[key]?.id == activity.id {
                    activitiesByTaskKey.removeValue(forKey: key)
                }
            }
        }
    }

    /// Ends ALL DailyOS Focus Live Activities (strictly for Factory Reset or when zero tasks are active).
    func endAll() {
        let activeList = Activity<FocusActivityAttributes>.activities
        activitiesByTaskKey.removeAll()
        let now = Date()
        for activity in activeList {
            endSingleActivity(activity, at: now)
        }
    }

    // MARK: - Helpers

    private func resolveActivity(for taskKey: String) -> Activity<FocusActivityAttributes>? {
        if let cached = activitiesByTaskKey[taskKey], cached.activityState == .active {
            return cached
        }
        return Activity<FocusActivityAttributes>.activities.first {
            $0.attributes.taskKey == taskKey && $0.activityState == .active
        }
    }

    private func endSingleActivity(_ activity: Activity<FocusActivityAttributes>, at now: Date) {
        let prev = activity.content.state
        let safeStart = min(prev.startDate, now.addingTimeInterval(-1))
        let finalState = FocusActivityAttributes.ContentState(
            startDate: safeStart,
            endDate: now,
            isPaused: false,
            remainingSecondsWhenPaused: 0,
            totalDurationMinutes: prev.totalDurationMinutes,
            pausedAt: nil,
            workedMinutes: prev.workedMinutes,
            nextTaskSummary: prev.nextTaskSummary,
            nextTaskTitle: prev.nextTaskTitle,
            nextTaskStartTime: prev.nextTaskStartTime,
            isRegularTask: prev.isRegularTask,
            timeRangeLabel: prev.timeRangeLabel
        )
        let finalContent = ActivityContent(state: finalState, staleDate: nil)
        Task {
            await activity.end(finalContent, dismissalPolicy: .immediate)
        }
    }

    private static func cleanOptional(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private static func resolvedNextSummary(
        explicitSummary: String?,
        nextTitle: String?,
        nextStartTime: String?
    ) -> String? {
        if let title = cleanOptional(nextTitle) {
            if let time = cleanOptional(nextStartTime) {
                return "Next: \(title) · \(time)"
            }
            return "Next: \(title)"
        }
        return cleanOptional(explicitSummary)
    }

    private static func resolvedTimeRangeLabel(explicit: String, startDate: Date, endDate: Date) -> String {
        let trimmed = explicit.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            return trimmed
        }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone.current
        f.dateFormat = "HH:mm"
        return "\(f.string(from: startDate))–\(f.string(from: endDate))"
    }
}
