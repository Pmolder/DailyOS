import Foundation
import ActivityKit

/// Safe ActivityKit lifecycle manager for both Work Session (live countdown + worked badge)
/// and Calm Regular Task (static scheduled time window, zero ticking countdown) Live Activities.
@MainActor
final class FocusLiveActivityManager {
    static let shared = FocusLiveActivityManager()

    private var currentActivity: Activity<FocusActivityAttributes>?

    private init() {}

    func start(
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

        endAll()

        let now = Date()
        let safeEnd = max(endDate, startDate.addingTimeInterval(60))
        let totalSecs = max(60, Int(ceil(safeEnd.timeIntervalSince(startDate))))
        let rem = max(0, Int(ceil(safeEnd.timeIntervalSince(now))))
        let totalMins = max(1, Int(round(Double(totalSecs) / 60.0)))

        let trimmedTitle = taskTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanTitle = trimmedTitle.isEmpty ? (isRegularTask ? "Scheduled Task" : "Work Session") : trimmedTitle
        let resolvedRange = Self.resolvedTimeRangeLabel(explicit: timeRangeLabel, startDate: startDate, endDate: safeEnd)
        let trimmedWindow = timeWindowLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanWindow = trimmedWindow.isEmpty ? (isRegularTask ? resolvedRange : "WORK SESSION") : trimmedWindow
        let resolvedSummary = Self.resolvedNextSummary(
            explicitSummary: nextTaskSummary,
            nextTitle: nextTaskTitle,
            nextStartTime: nextTaskStartTime
        )

        let attributes = FocusActivityAttributes(
            taskTitle: cleanTitle,
            accentHex: isRegularTask ? "#8B7CFF" : accentHex,
            timeWindowLabel: cleanWindow
        )
        let state = FocusActivityAttributes.ContentState(
            startDate: startDate,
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

        do {
            let content = ActivityContent(state: state, staleDate: safeEnd)
            currentActivity = try Activity.request(
                attributes: attributes,
                content: content,
                pushType: nil
            )
        } catch {
            print("[FocusLiveActivityManager] Live Activity request failed: \(error.localizedDescription)")
        }
    }

    func update(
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
        guard let activity = currentActivity ?? Activity<FocusActivityAttributes>.activities.first else { return }

        let now = Date()
        let safeEnd = max(endDate, startDate.addingTimeInterval(60))
        let totalSecs = max(60, Int(ceil(safeEnd.timeIntervalSince(startDate))))
        let rem = max(0, Int(ceil(safeEnd.timeIntervalSince(now))))
        let totalMins = max(1, Int(round(Double(totalSecs) / 60.0)))
        let resolvedRange = Self.resolvedTimeRangeLabel(explicit: timeRangeLabel, startDate: startDate, endDate: safeEnd)
        let resolvedSummary = Self.resolvedNextSummary(
            explicitSummary: nextTaskSummary,
            nextTitle: nextTaskTitle,
            nextStartTime: nextTaskStartTime
        )

        let state = FocusActivityAttributes.ContentState(
            startDate: startDate,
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
            await activity.update(content)
        }
    }

    /// Starts or updates an ongoing Regular (non-Work) task Live Activity in calm static mode
    /// (static time window `HH:mm–HH:mm`, zero ticking countdown, zero `0m worked` badge).
    func startOrUpdateRegular(
        taskTitle: String,
        startDate: Date,
        endDate: Date,
        nextTaskTitle: String?,
        nextTaskStartTime: String?,
        timeRangeLabel: String
    ) {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }

        let trimmedTitle = taskTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanTitle = trimmedTitle.isEmpty ? "Scheduled Task" : trimmedTitle
        let safeEnd = max(endDate, startDate.addingTimeInterval(60))
        let cleanRange = Self.resolvedTimeRangeLabel(explicit: timeRangeLabel, startDate: startDate, endDate: safeEnd)
        let cleanNextTitle = Self.cleanOptional(nextTaskTitle)
        let cleanNextTime = Self.cleanOptional(nextTaskStartTime)
        let resolvedSummary = Self.resolvedNextSummary(
            explicitSummary: nil,
            nextTitle: cleanNextTitle,
            nextStartTime: cleanNextTime
        )

        let runningActivities = Activity<FocusActivityAttributes>.activities
        let matchingActivity: Activity<FocusActivityAttributes>?
        if let current = currentActivity, current.attributes.taskTitle == cleanTitle {
            matchingActivity = current
        } else {
            matchingActivity = runningActivities.first(where: { $0.attributes.taskTitle == cleanTitle })
        }

        if let existing = matchingActivity {
            currentActivity = existing

            let now = Date()
            let totalSecs = max(60, Int(ceil(safeEnd.timeIntervalSince(startDate))))
            let rem = max(0, Int(ceil(safeEnd.timeIntervalSince(now))))
            let totalMins = max(1, Int(round(Double(totalSecs) / 60.0)))

            let state = FocusActivityAttributes.ContentState(
                startDate: startDate,
                endDate: safeEnd,
                isPaused: false,
                remainingSecondsWhenPaused: rem,
                totalDurationMinutes: totalMins,
                pausedAt: nil,
                workedMinutes: 0,
                nextTaskSummary: resolvedSummary,
                nextTaskTitle: cleanNextTitle,
                nextTaskStartTime: cleanNextTime,
                isRegularTask: true,
                timeRangeLabel: cleanRange
            )
            let content = ActivityContent(state: state, staleDate: safeEnd)
            Task {
                await existing.update(content)
            }

            // End any stray activities for different titles so only one clean banner is shown
            for other in runningActivities where other.id != existing.id {
                let staleEndState = FocusActivityAttributes.ContentState(
                    startDate: other.content.state.startDate,
                    endDate: now,
                    isPaused: false,
                    remainingSecondsWhenPaused: 0,
                    totalDurationMinutes: other.content.state.totalDurationMinutes,
                    pausedAt: nil,
                    workedMinutes: other.content.state.workedMinutes,
                    nextTaskSummary: other.content.state.nextTaskSummary,
                    nextTaskTitle: other.content.state.nextTaskTitle,
                    nextTaskStartTime: other.content.state.nextTaskStartTime,
                    isRegularTask: other.content.state.isRegularTask,
                    timeRangeLabel: other.content.state.timeRangeLabel
                )
                let endContent = ActivityContent(state: staleEndState, staleDate: nil)
                Task {
                    await other.end(endContent, dismissalPolicy: .immediate)
                }
            }
        } else {
            start(
                taskTitle: cleanTitle,
                accentHex: "#8B7CFF",
                timeWindowLabel: cleanRange,
                startDate: startDate,
                endDate: safeEnd,
                isPaused: false,
                workedMinutes: 0,
                nextTaskSummary: resolvedSummary,
                nextTaskTitle: cleanNextTitle,
                nextTaskStartTime: cleanNextTime,
                isRegularTask: true,
                timeRangeLabel: cleanRange
            )
        }
    }

    func endStaleActivitiesIfNeeded() {
        let now = Date()
        for activity in Activity<FocusActivityAttributes>.activities {
            if activity.content.state.endDate <= now {
                if currentActivity?.id == activity.id {
                    currentActivity = nil
                }
                let finalState = FocusActivityAttributes.ContentState(
                    startDate: activity.content.state.startDate,
                    endDate: now,
                    isPaused: false,
                    remainingSecondsWhenPaused: 0,
                    totalDurationMinutes: activity.content.state.totalDurationMinutes,
                    pausedAt: nil,
                    workedMinutes: activity.content.state.workedMinutes,
                    nextTaskSummary: activity.content.state.nextTaskSummary,
                    nextTaskTitle: activity.content.state.nextTaskTitle,
                    nextTaskStartTime: activity.content.state.nextTaskStartTime,
                    isRegularTask: activity.content.state.isRegularTask,
                    timeRangeLabel: activity.content.state.timeRangeLabel
                )
                let finalContent = ActivityContent(state: finalState, staleDate: nil)
                Task {
                    await activity.end(finalContent, dismissalPolicy: .immediate)
                }
            }
        }
    }

    func endAll() {
        let activeList = Activity<FocusActivityAttributes>.activities
        currentActivity = nil
        guard !activeList.isEmpty else { return }

        let finalState = FocusActivityAttributes.ContentState(
            startDate: Date(),
            endDate: Date(),
            isPaused: false,
            remainingSecondsWhenPaused: 0,
            totalDurationMinutes: 1,
            pausedAt: nil,
            workedMinutes: 0,
            nextTaskSummary: nil,
            nextTaskTitle: nil,
            nextTaskStartTime: nil,
            isRegularTask: false,
            timeRangeLabel: ""
        )
        let finalContent = ActivityContent(state: finalState, staleDate: nil)

        for activity in activeList {
            Task {
                await activity.end(finalContent, dismissalPolicy: .immediate)
            }
        }
    }

    // MARK: - Formatting Helpers

    private static func cleanOptional(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private static func resolvedNextSummary(
        explicitSummary: String?,
        nextTitle: String?,
        nextStartTime: String?
    ) -> String? {
        if let explicit = cleanOptional(explicitSummary) {
            return explicit
        }
        guard let title = cleanOptional(nextTitle) else {
            return nil
        }
        if let time = cleanOptional(nextStartTime) {
            return "Next: \(title) · \(time)"
        }
        return "Next: \(title)"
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
