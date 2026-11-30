import Foundation
import ActivityKit

/// Safe ActivityKit lifecycle manager strictly for Work Session Lock Screen Live Activities.
/// Keeps the wall-clock `startDate...endDate` countdown and single circular progress ring
/// ticking live even when active work logging is paused, while showing exact `workedMinutes` & `nextTaskSummary`.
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
        nextTaskSummary: String?
    ) {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }

        endAll()

        let now = Date()
        let safeEnd = max(endDate, startDate.addingTimeInterval(60))
        let totalSecs = max(60, Int(ceil(safeEnd.timeIntervalSince(startDate))))
        let rem = max(0, Int(ceil(safeEnd.timeIntervalSince(now))))
        let totalMins = max(1, Int(round(Double(totalSecs) / 60.0)))

        let cleanTitle = taskTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Work Session" : taskTitle
        let cleanWindow = timeWindowLabel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "WORK SESSION" : timeWindowLabel

        let attributes = FocusActivityAttributes(
            taskTitle: cleanTitle,
            accentHex: accentHex,
            timeWindowLabel: cleanWindow
        )
        let state = FocusActivityAttributes.ContentState(
            startDate: startDate,
            endDate: safeEnd,
            isPaused: isPaused,
            remainingSecondsWhenPaused: rem,
            totalDurationMinutes: totalMins,
            pausedAt: nil,
            workedMinutes: max(0, workedMinutes),
            nextTaskSummary: nextTaskSummary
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
        nextTaskSummary: String?
    ) {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        guard let activity = currentActivity ?? Activity<FocusActivityAttributes>.activities.first else { return }

        let now = Date()
        let safeEnd = max(endDate, startDate.addingTimeInterval(60))
        let totalSecs = max(60, Int(ceil(safeEnd.timeIntervalSince(startDate))))
        let rem = max(0, Int(ceil(safeEnd.timeIntervalSince(now))))
        let totalMins = max(1, Int(round(Double(totalSecs) / 60.0)))

        let state = FocusActivityAttributes.ContentState(
            startDate: startDate,
            endDate: safeEnd,
            isPaused: isPaused,
            remainingSecondsWhenPaused: rem,
            totalDurationMinutes: totalMins,
            pausedAt: nil,
            workedMinutes: max(0, workedMinutes),
            nextTaskSummary: nextTaskSummary
        )
        let content = ActivityContent(state: state, staleDate: safeEnd)

        Task {
            await activity.update(content)
        }
    }

    func endStaleActivitiesIfNeeded() {
        let now = Date()
        for activity in Activity<FocusActivityAttributes>.activities {
            if activity.content.state.endDate <= now {
                let finalState = FocusActivityAttributes.ContentState(
                    startDate: activity.content.state.startDate,
                    endDate: now,
                    isPaused: false,
                    remainingSecondsWhenPaused: 0,
                    totalDurationMinutes: activity.content.state.totalDurationMinutes,
                    pausedAt: nil,
                    workedMinutes: activity.content.state.workedMinutes,
                    nextTaskSummary: activity.content.state.nextTaskSummary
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
            nextTaskSummary: nil
        )
        let finalContent = ActivityContent(state: finalState, staleDate: nil)

        for activity in activeList {
            Task {
                await activity.end(finalContent, dismissalPolicy: .immediate)
            }
        }
    }
}
