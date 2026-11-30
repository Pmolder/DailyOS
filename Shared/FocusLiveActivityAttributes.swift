import Foundation
import ActivityKit

/// Shared smart elapsed-of-total time formatter compiled into BOTH `DailyOS` and `DailyOSWidgets`.
enum FocusElapsedTimeFormatter {
    static func formatTotalDuration(minutes: Int) -> String {
        let totalMins = max(1, minutes)
        if totalMins < 60 {
            return "\(totalMins)m"
        }
        let h = totalMins / 60
        let r = totalMins % 60
        if r == 0 {
            return "\(h)h"
        }
        return "\(h)h \(r)m"
    }

    static func formatTotalDuration(seconds: Int) -> String {
        let totalMins = max(1, Int(round(Double(max(60, seconds)) / 60.0)))
        return formatTotalDuration(minutes: totalMins)
    }

    static func formatElapsed(seconds: Int) -> String {
        let clamped = max(0, seconds)
        if clamped < 60 {
            return String(format: "0:%02d", clamped)
        }
        let mins = clamped / 60
        if mins < 60 {
            return "\(mins)m"
        }
        let h = mins / 60
        let r = mins % 60
        return String(format: "%dh %02dm", h, r)
    }

    static func formatElapsedOfTotal(elapsedSeconds: Int, totalSeconds: Int) -> String {
        let safeTotal = max(60, totalSeconds)
        let clampedElapsed = max(0, min(safeTotal, elapsedSeconds))
        return "\(formatElapsed(seconds: clampedElapsed)) / \(formatTotalDuration(seconds: safeTotal))"
    }
}

/// Shared ActivityKit attributes for DailyOS Work Session Lock Screen Live Activities.
/// Compiled into BOTH `DailyOS` and `DailyOSWidgets` (zero extra App IDs or extensions).
struct FocusActivityAttributes: ActivityAttributes {
    public struct ContentState: Codable, Hashable {
        var startDate: Date
        var endDate: Date
        var isPaused: Bool
        var remainingSecondsWhenPaused: Int
        var totalDurationMinutes: Int
        var pausedAt: Date?
        var workedMinutes: Int
        var nextTaskSummary: String?

        init(
            startDate: Date,
            endDate: Date,
            isPaused: Bool,
            remainingSecondsWhenPaused: Int,
            totalDurationMinutes: Int = 45,
            pausedAt: Date? = nil,
            workedMinutes: Int = 0,
            nextTaskSummary: String? = nil
        ) {
            self.startDate = startDate
            self.endDate = endDate
            self.isPaused = isPaused
            self.remainingSecondsWhenPaused = remainingSecondsWhenPaused
            self.totalDurationMinutes = max(1, totalDurationMinutes)
            self.pausedAt = pausedAt
            self.workedMinutes = max(0, workedMinutes)
            self.nextTaskSummary = nextTaskSummary
        }

        enum CodingKeys: String, CodingKey {
            case startDate, endDate, isPaused, remainingSecondsWhenPaused, totalDurationMinutes, pausedAt
            case workedMinutes, nextTaskSummary
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            startDate = try c.decode(Date.self, forKey: .startDate)
            endDate = try c.decode(Date.self, forKey: .endDate)
            isPaused = try c.decode(Bool.self, forKey: .isPaused)
            remainingSecondsWhenPaused = try c.decode(Int.self, forKey: .remainingSecondsWhenPaused)
            totalDurationMinutes = try c.decodeIfPresent(Int.self, forKey: .totalDurationMinutes) ?? 45
            pausedAt = try c.decodeIfPresent(Date.self, forKey: .pausedAt)
            workedMinutes = try c.decodeIfPresent(Int.self, forKey: .workedMinutes) ?? 0
            nextTaskSummary = try c.decodeIfPresent(String.self, forKey: .nextTaskSummary)
        }
    }

    var taskTitle: String
    var accentHex: String
    var timeWindowLabel: String

    init(
        taskTitle: String,
        accentHex: String = "#60A5FA",
        timeWindowLabel: String = "WORK SESSION"
    ) {
        self.taskTitle = taskTitle
        self.accentHex = accentHex
        self.timeWindowLabel = timeWindowLabel
    }
}
