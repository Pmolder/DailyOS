import Foundation
import SwiftData
import WidgetKit

/// Main-app coordinator bridging SwiftData (`HabitItem` + `HabitLog`) with the crash-proof App Group
/// `WidgetBridge` JSON snapshot and consuming interactive Home Screen widget check-in deltas.
@MainActor
enum WidgetSyncCoordinator {
    /// Consumes any pending Home Screen widget check-in deltas into SwiftData, then refreshes the snapshot.
    static func consumePendingDeltasAndSync() {
        let deltas = WidgetBridge.takePendingDeltas()
        let store = SharedModelContainer.shared

        if !deltas.isEmpty {
            let habits = store.fetchHabits()
            for delta in deltas {
                guard let uuid = UUID(uuidString: delta.habitID),
                      let habit = habits.first(where: { $0.id == uuid }),
                      let date = HabitItem.date(from: delta.dayKey) else {
                    continue
                }
                store.setHabitLog(for: habit, on: date, value: delta.newValue, preserveExistingNote: true)
            }
        }

        syncSnapshotFromStore()
    }

    /// Rebuilds `widget_snapshot.json` from current SwiftData habits & logs and reloads all WidgetKit timelines.
    static func syncSnapshotFromStore() {
        let store = SharedModelContainer.shared
        let allHabits = store.fetchHabits().filter { !$0.isArchived }
        let allLogs = store.fetchHabitLogs()

        let cal = ISOWeekCalendar.current
        let today = Date()
        let todayKey = HabitItem.dateKey(for: today)
        let monday = ISOWeekCalendar.startOfMondayWeek(for: today)

        let monthComps = cal.dateComponents([.year, .month], from: today)
        let monthStart = cal.date(from: monthComps)
        let daysInMonth = monthStart.flatMap { cal.range(of: .day, in: .month, for: $0) } ?? (1..<31)

        var widgetHabits: [WidgetHabitItem] = []
        widgetHabits.reserveCapacity(allHabits.count)

        for habit in allHabits {
            let logMap = HabitMetricsEngine.logsByDayKey(for: habit.id, allLogs: allLogs)
            let todayVal = HabitMetricsEngine.loggedValue(for: habit, on: today, logMap: logMap)
            let streak = HabitMetricsEngine.currentStreak(for: habit, logMap: logMap)

            // Current ISO week Mon...Sun ratios
            var weekRatios: [Double] = []
            for offset in 0..<7 {
                if let d = cal.date(byAdding: .day, value: offset, to: monday) {
                    weekRatios.append(HabitMetricsEngine.progressRatio(for: habit, on: d, logMap: logMap))
                } else {
                    weekRatios.append(0.0)
                }
            }

            // Current month day-of-month -> ratio map
            var monthMap: [Int: Double] = [:]
            if let mStart = monthStart {
                for day in daysInMonth {
                    if let d = cal.date(byAdding: .day, value: day - 1, to: mStart) {
                        let r = HabitMetricsEngine.progressRatio(for: habit, on: d, logMap: logMap)
                        if r > 0 {
                            monthMap[day] = r
                        }
                    }
                }
            }

            widgetHabits.append(
                WidgetHabitItem(
                    id: habit.id.uuidString,
                    name: habit.title,
                    iconName: habit.iconName,
                    colorHex: habit.colorHex,
                    kind: habit.kindRaw,
                    trackingMode: habit.trackingModeRaw,
                    dailyTarget: habit.effectiveDailyTarget,
                    todayValue: todayVal,
                    streak: streak,
                    last7Days: weekRatios,
                    currentMonthDays: monthMap
                )
            )
        }

        let allFocusTasks = store.fetchFocusTasks()
        let todayTasks = allFocusTasks.filter { $0.dayKey == todayKey }
        let linkedTodayIDs = Set(
            todayTasks
                .compactMap { $0.googleCalendarEventID?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        )

        let accountability = FocusAccountabilityManager.shared
        let todayCalBlocks = accountability.upcomingBlocks.filter { block in
            guard block.dayKey == todayKey else { return false }
            if let rID = block.remoteEventID?.trimmingCharacters(in: .whitespacesAndNewlines),
               !rID.isEmpty,
               linkedTodayIDs.contains(rID) {
                return false
            }
            return true
        }
        let calDone = todayCalBlocks.filter { CalendarEventCompletionStore.shared.isCompleted($0) }.count
        let score = HabitMetricsEngine.todayScoreSummary(
            habits: allHabits,
            allLogs: allLogs,
            todayTasks: todayTasks,
            completedCalendarEventsCount: calDone,
            totalCalendarEventsCount: todayCalBlocks.count
        )
        let globalStreak = HabitMetricsEngine.globalStreakSummary(habits: allHabits, allLogs: allLogs)

        // Assemble chronological schedule blocks for today + tomorrow (36-hour horizon)
        // using exact Date comparisons (never fragile day-key string filters).
        let windowStart = today.addingTimeInterval(-300)
        let horizonEnd = today.addingTimeInterval(36 * 3600)
        var scheduleBlocks: [WidgetScheduleBlock] = []
        var seenIDs = Set<String>()

        // Collect linked Google Calendar event IDs ONLY from timed local FocusTaskItems so
        // linked duplicates are suppressed without ever dropping unlinked Google Calendar events.
        var linkedTimedRemoteIDs = Set<String>()
        for task in allFocusTasks where task.startTime != nil {
            if let rID = task.googleCalendarEventID?.trimmingCharacters(in: .whitespacesAndNewlines), !rID.isEmpty {
                linkedTimedRemoteIDs.insert(rID)
            }
        }

        // 1. All timed manual FocusTaskItems across today & tomorrow
        for task in allFocusTasks {
            guard let start = task.startTime else { continue }
            let end = start.addingTimeInterval(TimeInterval(max(5, task.durationMinutes) * 60))
            guard end > windowStart && start <= horizonEnd else { continue }
            let blockID = "task_\(task.id.uuidString)"
            guard seenIDs.insert(blockID).inserted else { continue }
            let cleanTitle = task.title.trimmingCharacters(in: .whitespacesAndNewlines)
            scheduleBlocks.append(
                WidgetScheduleBlock(
                    id: blockID,
                    title: cleanTitle.isEmpty ? "Scheduled Task" : cleanTitle,
                    startDate: start,
                    endDate: end,
                    isWorkSession: task.isWorkSession,
                    isCompleted: task.isCompleted
                )
            )
        }

        // 2. All selected imported Google Calendar, Google Tasks, Apple Calendar & local ManualFocusBlocks
        var loadedGoogleCalendarCount = 0
        var loadedGoogleTasksCount = 0
        for block in accountability.upcomingBlocks {
            guard !block.isAllDay, block.endDate > block.startDate else { continue }
            if block.source == .googleCalendar { loadedGoogleCalendarCount += 1 }
            if block.source == .googleTasks { loadedGoogleTasksCount += 1 }
            if let rID = block.remoteEventID?.trimmingCharacters(in: .whitespacesAndNewlines),
               !rID.isEmpty,
               linkedTimedRemoteIDs.contains(rID) {
                continue
            }
            guard block.endDate > windowStart && block.startDate <= horizonEnd else { continue }
            guard seenIDs.insert(block.id).inserted else { continue }
            let isWork = CalendarWorkModeStore.shared.isWorkSession(block)
            let isDone = CalendarEventCompletionStore.shared.isCompleted(block)
            scheduleBlocks.append(
                WidgetScheduleBlock(
                    id: block.id,
                    title: block.title,
                    startDate: block.startDate,
                    endDate: block.endDate,
                    isWorkSession: isWork,
                    isCompleted: isDone
                )
            )
        }

        // 3. Direct fallback for SwiftData ManualFocusBlocks if upcomingBlocks hasn't refreshed yet
        for manual in store.fetchManualFocusBlocks() where manual.isActive && manual.endDate > manual.startDate {
            let blockID = "local_\(manual.id.uuidString)"
            guard manual.endDate > windowStart && manual.startDate <= horizonEnd else { continue }
            guard seenIDs.insert(blockID).inserted else { continue }
            scheduleBlocks.append(
                WidgetScheduleBlock(
                    id: blockID,
                    title: manual.title,
                    startDate: manual.startDate,
                    endDate: manual.endDate,
                    isWorkSession: false,
                    isCompleted: false
                )
            )
        }

        // 4. Preserve previously synced Google Calendar / Google Tasks blocks during cold launch
        // or offline saves BEFORE Google sync completes (prevents wiping the Lock Screen widget to "All clear today").
        let googleAuth = GoogleAuthService.shared
        let hasAuthoritativeGoogleSync = accountability.lastGoogleSyncMessage?.hasPrefix("Synced ") == true
        let shouldPreserveGoogleCal = googleAuth.isConnected
            && googleAuth.syncGoogleCalendarEnabled
            && !hasAuthoritativeGoogleSync
            && loadedGoogleCalendarCount == 0
        let shouldPreserveGoogleTasks = googleAuth.isConnected
            && googleAuth.syncGoogleTasksEnabled
            && !hasAuthoritativeGoogleSync
            && loadedGoogleTasksCount == 0

        if shouldPreserveGoogleCal || shouldPreserveGoogleTasks {
            let previousBlocks = WidgetBridge.loadSnapshot().todayScheduleBlocks
            for cached in previousBlocks {
                let isGCal = cached.id.hasPrefix("gcal_")
                let isGTask = cached.id.hasPrefix("gtask_")
                guard (shouldPreserveGoogleCal && isGCal) || (shouldPreserveGoogleTasks && isGTask) else {
                    continue
                }
                guard cached.endDate > windowStart && cached.startDate <= horizonEnd else { continue }
                if isGCal, let lastSep = cached.id.lastIndex(of: "_") {
                    let maybeRemoteID = String(cached.id[cached.id.index(after: lastSep)...])
                    if linkedTimedRemoteIDs.contains(maybeRemoteID) { continue }
                }
                guard seenIDs.insert(cached.id).inserted else { continue }
                scheduleBlocks.append(cached)
            }
        }

        scheduleBlocks.sort { lhs, rhs in
            if lhs.startDate != rhs.startDate { return lhs.startDate < rhs.startDate }
            if lhs.endDate != rhs.endDate { return lhs.endDate < rhs.endDate }
            return lhs.id < rhs.id
        }

        let snapshot = WidgetSnapshot(
            updatedAt: Date(),
            todayKey: todayKey,
            todayScore: score.habitsPercent,
            scoreHeadline: score.headline,
            globalStreak: globalStreak.currentStreak,
            streakFreezes: globalStreak.freezesRemaining,
            habits: widgetHabits,
            habitsPercent: score.habitsPercent,
            habitsDone: score.habitsCompleted,
            habitsTotal: score.habitsTotal,
            todoPercent: score.todoPercent,
            todoDone: score.todoCompleted,
            todoTotal: score.todoTotal,
            todayScheduleBlocks: scheduleBlocks
        )

        WidgetBridge.saveSnapshot(snapshot)
        WidgetCenter.shared.reloadAllTimelines()
    }
}
