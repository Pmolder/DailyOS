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
        var nextTaskTitle: String?
        var nextTaskStartTime: String?
        var isRegularTask: Bool
        var timeRangeLabel: String

        init(
            startDate: Date,
            endDate: Date,
            isPaused: Bool,
            remainingSecondsWhenPaused: Int,
            totalDurationMinutes: Int = 45,
            pausedAt: Date? = nil,
            workedMinutes: Int = 0,
            nextTaskSummary: String? = nil,
            nextTaskTitle: String? = nil,
            nextTaskStartTime: String? = nil,
            isRegularTask: Bool = false,
            timeRangeLabel: String = ""
        ) {
            self.startDate = startDate
            self.endDate = endDate
            self.isPaused = isPaused
            self.remainingSecondsWhenPaused = remainingSecondsWhenPaused
            self.totalDurationMinutes = max(1, totalDurationMinutes)
            self.pausedAt = pausedAt
            self.workedMinutes = max(0, workedMinutes)
            self.nextTaskSummary = nextTaskSummary
            self.nextTaskTitle = nextTaskTitle
            self.nextTaskStartTime = nextTaskStartTime
            self.isRegularTask = isRegularTask
            self.timeRangeLabel = timeRangeLabel
        }

        enum CodingKeys: String, CodingKey {
            case startDate, endDate, isPaused, remainingSecondsWhenPaused, totalDurationMinutes, pausedAt
            case workedMinutes, nextTaskSummary
            case nextTaskTitle, nextTaskStartTime, isRegularTask, timeRangeLabel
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
            nextTaskTitle = try c.decodeIfPresent(String.self, forKey: .nextTaskTitle)
            nextTaskStartTime = try c.decodeIfPresent(String.self, forKey: .nextTaskStartTime)
            isRegularTask = try c.decodeIfPresent(Bool.self, forKey: .isRegularTask) ?? false
            timeRangeLabel = try c.decodeIfPresent(String.self, forKey: .timeRangeLabel) ?? ""
        }

        /// Resolves structured next-task title and untruncatable start time (e.g. `"07:00"`),
        /// supporting both the dedicated v4.6.2 fields and legacy `"Next: Title · 07:00"` summaries.
        var resolvedNextTask: (title: String, startTime: String?)? {
            if let rawTitle = nextTaskTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
               !rawTitle.isEmpty {
                let rawTime = nextTaskStartTime?.trimmingCharacters(in: .whitespacesAndNewlines)
                let cleanTime = (rawTime?.isEmpty == false) ? rawTime : nil
                return (rawTitle, cleanTime)
            }

            guard let rawSummary = nextTaskSummary?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !rawSummary.isEmpty else {
                return nil
            }

            let hadNextPrefix: Bool
            var body = rawSummary
            if body.lowercased().hasPrefix("next:") {
                hadNextPrefix = true
                body = String(body.dropFirst(5)).trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                hadNextPrefix = false
            }

            if let sepRange = body.range(of: " · ", options: .backwards) {
                let titlePart = String(body[..<sepRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                let timePart = String(body[sepRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !titlePart.isEmpty {
                    return (titlePart, timePart.isEmpty ? nil : timePart)
                }
            }

            if hadNextPrefix && !body.isEmpty {
                return (body, nil)
            }

            return nil
        }

        /// Strictly clamped non-empty ClosedRange<Date> so SwiftUI `timerInterval:` never receives a reversed or zero-length range.
        var safeTimerRange: ClosedRange<Date> {
            let safeStart = min(startDate, endDate.addingTimeInterval(-1))
            let safeEnd = max(endDate, safeStart.addingTimeInterval(1))
            return safeStart...safeEnd
        }

        /// Clean static scheduled window (e.g. `"06:15–07:00"`), falling back to `startDate`/`endDate`.
        var resolvedTimeRangeLabel: String {
            let trimmed = timeRangeLabel.trimmingCharacters(in: .whitespacesAndNewlines)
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

    var taskKey: String
    var taskTitle: String
    var accentHex: String
    var timeWindowLabel: String

    init(
        taskKey: String = "",
        taskTitle: String,
        accentHex: String = "#60A5FA",
        timeWindowLabel: String = "WORK SESSION"
    ) {
        self.taskKey = taskKey
        self.taskTitle = taskTitle
        self.accentHex = accentHex
        self.timeWindowLabel = timeWindowLabel
    }
}
