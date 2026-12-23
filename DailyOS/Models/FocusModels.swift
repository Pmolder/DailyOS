import Foundation
import SwiftData

// MARK: - Focus Task Source

enum FocusBlockSource: String, Codable, CaseIterable, Identifiable {
    case local = "local"
    case googleCalendar = "google_calendar"
    case googleTasks = "google_tasks"
    case appleCalendar = "apple_calendar"

    var id: String { rawValue }

    var badgeTitle: String {
        switch self {
        case .local: return "Local"
        case .googleCalendar: return "Google Calendar"
        case .googleTasks: return "Google Tasks"
        case .appleCalendar: return "Apple Calendar"
        }
    }

    var iconName: String {
        switch self {
        case .local: return "calendar.badge.plus"
        case .googleCalendar: return "g.circle.fill"
        case .googleTasks: return "checkmark.circle.badge.questionmark"
        case .appleCalendar: return "apple.logo"
        }
    }
}

// MARK: - SwiftData Local Scheduled Focus Task Model

@Model
final class ManualFocusBlock {
    var id: UUID
    var title: String
    var notes: String
    var startDate: Date
    var endDate: Date
    var isActive: Bool
    var createdAt: Date

    init(
        id: UUID = UUID(),
        title: String = "",
        notes: String = "",
        startDate: Date = Date(),
        endDate: Date = Date().addingTimeInterval(60 * 60),
        isActive: Bool = true,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.title = title
        self.notes = notes
        self.startDate = startDate
        self.endDate = endDate
        self.isActive = isActive
        self.createdAt = createdAt
    }

    func isOngoing(at date: Date = Date()) -> Bool {
        isActive && startDate <= date && endDate > date
    }
}

// MARK: - SwiftData Focus Check-In Log Model

@Model
final class FocusCheckInLog {
    var id: UUID
    var taskTitle: String
    var calendarSource: String
    var timestamp: Date
    var verified: Bool
    var reason: String
    var wasOfflineFallback: Bool

    init(
        id: UUID = UUID(),
        taskTitle: String,
        calendarSource: String,
        timestamp: Date = Date(),
        verified: Bool,
        reason: String,
        wasOfflineFallback: Bool = false
    ) {
        self.id = id
        self.taskTitle = taskTitle
        self.calendarSource = calendarSource
        self.timestamp = timestamp
        self.verified = verified
        self.reason = reason
        self.wasOfflineFallback = wasOfflineFallback
    }
}

// MARK: - Unified Multi-Day Focus Schedule Item

struct FocusBlockDisplayItem: Identifiable, Equatable {
    let id: String
    let title: String
    let notes: String
    var location: String = ""
    let calendarTitle: String
    let source: FocusBlockSource
    let startDate: Date
    let endDate: Date
    let manualBlockID: UUID?
    var remoteEventID: String? = nil
    var isAllDay: Bool = false

    var trimmedLocation: String {
        location.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var durationMinutes: Double {
        max(1.0, endDate.timeIntervalSince(startDate) / 60.0)
    }

    var formattedDuration: String {
        let mins = max(5, Int(round(durationMinutes)))
        if mins < 60 { return "\(mins)m" }
        let h = mins / 60
        let rem = mins % 60
        if rem == 0 { return "\(h)h" }
        if rem == 30 { return "\(h).5h" }
        return "\(h)h \(rem)m"
    }

    var formattedTimeAndDuration: String {
        if isAllDay { return "All Day" }
        return "\(timeRangeText) · \(formattedDuration)"
    }

    var requiresRecurringCheckIns: Bool {
        durationMinutes > 35.0
    }

    var isManual: Bool {
        source == .local && manualBlockID != nil
    }

    func isOngoing(at date: Date = Date()) -> Bool {
        startDate <= date && endDate > date
    }

    var timeRangeText: String {
        let formatter = DateFormatter()
        formatter.calendar = ISOWeekCalendar.current
        formatter.timeZone = TimeZone.current
        formatter.dateFormat = "HH:mm"
        return "\(formatter.string(from: startDate)) – \(formatter.string(from: endDate))"
    }

    var dayKey: String {
        HabitItem.dateKey(for: startDate)
    }
}

// MARK: - JSON Backup DTOs (SideStore Weekly Re-Install Protection)

struct DailyOSBackupPayload: Codable {
    var schemaVersion: Int = 4
    var exportedAt: Date = Date()
    var trackedAppleCalendarIDs: [String]
    var appleCalendarSyncEnabled: Bool
    var googleCalendarSyncEnabled: Bool
    var googleTasksSyncEnabled: Bool
    var offlineVisionFallbackEnabled: Bool
    var registeredWakeQRCode: String?
    var defaultReflexThresholdMs: Int?
    var alarms: [AlarmBackupDTO]
    var habits: [HabitBackupDTO]
    var habitLogs: [HabitLogBackupDTO]?
    var manualFocusBlocks: [ManualFocusBlockDTO]
    var focusCheckInLogs: [FocusCheckInLogDTO]
}

struct HabitLogBackupDTO: Codable {
    var id: UUID
    var habitID: UUID
    var dayKey: String
    var date: Date
    var value: Double
    var note: String?
    var updatedAt: Date
}

struct AlarmBackupDTO: Codable {
    var id: UUID
    var label: String
    var hour: Int
    var minute: Int
    var isEnabled: Bool
    var repeatDaysRaw: String
    var toneRaw: String
    var soundID: String?
    var missionTypeRaw: String
    var repGoal: Int
    var stepGoal: Int
    var stepsTimeLimitSeconds: Int?
    var qrGraceSeconds: Int?
    var brainGameModeRaw: String?
    var reflexThresholdMs: Int?
    var secondaryMissionEnabled: Bool?
    var secondaryBarcodeValue: String?
    var secondaryBarcodeLabel: String?
    var createdAt: Date
}

struct HabitBackupDTO: Codable {
    var id: UUID
    var title: String
    var notes: String
    var iconName: String
    var colorHex: String?
    var kindRaw: String?
    var trackingModeRaw: String?
    var dailyTarget: Double?
    var unitLabel: String?
    var isArchived: Bool?
    var timeOfDayRaw: String
    var sortOrder: Int
    var reminderEnabled: Bool
    var reminderHour: Int
    var reminderMinute: Int
    var repeatDaysRaw: String
    var soundOptionRaw: String
    var completedDatesRaw: String
    var createdAt: Date
}

struct ManualFocusBlockDTO: Codable {
    var id: UUID
    var title: String
    var notes: String
    var startDate: Date
    var endDate: Date
    var isActive: Bool
    var createdAt: Date
}

struct FocusCheckInLogDTO: Codable {
    var id: UUID
    var taskTitle: String
    var calendarSource: String
    var timestamp: Date
    var verified: Bool
    var reason: String
    var wasOfflineFallback: Bool
}
