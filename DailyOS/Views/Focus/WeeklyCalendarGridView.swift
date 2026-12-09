import SwiftUI
import SwiftData
import UIKit

/// Midnight Obsidian Google-Calendar-Style Weekly Time-Grid (06:00 – 23:00)
/// Supports both full-week schedule browsing (3d | 7d zoom) and visual 1-tap Reschedule Mode for missed Work sessions.
struct WeeklyCalendarGridView: View {
    private enum ColumnZoom: String, CaseIterable {
        case threeDay = "3d"
        case sevenDay = "7d"
    }

    struct RescheduleTarget: Identifiable {
        let id: String
        let task: FocusTaskItem
    }

    struct RescheduleSlotDraft: Identifiable {
        let id = UUID()
        let task: FocusTaskItem
        let initialStart: Date
        let durationMinutes: Int
    }

    @Environment(\.modelContext) private var modelContext
    @ObservedObject private var focusManager = FocusAccountabilityManager.shared
    @ObservedObject private var calendarCompletions = CalendarEventCompletionStore.shared
    @ObservedObject private var calendarWorkMode = CalendarWorkModeStore.shared
    @ObservedObject private var sessionEngine = FocusAutoSessionEngine.shared

    let allTasks: [FocusTaskItem]
    @Binding var weekAnchorDate: Date
    @Binding var reschedulingTask: FocusTaskItem?
    let onTapTask: (FocusTaskItem) -> Void
    let onTapEmptySlot: (Date, Date) -> Void
    let onJumpToDay: (Date) -> Void
    let onShiftWeek: (Int) -> Void

    @State private var columnZoom: ColumnZoom = .threeDay
    @State private var rescheduleDraft: RescheduleSlotDraft? = nil
    @Namespace private var zoomNS

    private let startHour: Int = 6
    private let endHour: Int = 23
    private let hourHeight: CGFloat = 58
    private let railWidth: CGFloat = 46

    private var cal: Calendar { ISOWeekCalendar.current }

    private var weekDates: [Date] {
        (0..<7).compactMap { cal.date(byAdding: .day, value: $0, to: weekAnchorDate) }
    }

    private var weekRangeLabel: String {
        guard let first = weekDates.first, let last = weekDates.last else { return "" }
        let f = DateFormatter()
        f.calendar = cal
        f.timeZone = TimeZone.current
        f.dateFormat = "d MMM"
        return "\(f.string(from: first)) – \(f.string(from: last))"
    }

    private var columnWidth: CGFloat {
        columnZoom == .threeDay ? 104 : 58
    }

    private var totalGridHeight: CGFloat {
        CGFloat(endHour - startHour + 1) * hourHeight
    }

    var body: some View {
        VStack(spacing: 10) {
            // Active Reschedule Mode Banner
            if let target = reschedulingTask {
                HStack(spacing: 10) {
                    Image(systemName: "calendar.badge.clock")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(Color(hex: "#EF4444"))

                    Text("Rescheduling \"\(target.title)\" • Tap an open slot")
                        .font(.system(size: 12.5, weight: .bold, design: .rounded))
                        .foregroundStyle(Color.white)
                        .lineLimit(2)

                    Spacer(minLength: 4)

                    Button("Cancel") {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        withAnimation(ProMotionSpring.glide) {
                            reschedulingTask = nil
                        }
                    }
                    .font(.system(size: 12, weight: .bold, design: .rounded))
                    .foregroundStyle(DailyOSTheme.eyebrow)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(DailyOSTheme.inputSurface, in: Capsule())
                    .buttonStyle(MidnightPressButtonStyle())
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 11)
                .ambientCard(accent: Color(hex: "#EF4444"), cornerRadius: 16, washOpacity: 0.14)
                .transition(.move(edge: .top).combined(with: .opacity))
            }

            // Week Navigator + Today + 3d | 7d Zoom Pill
            HStack(spacing: 8) {
                Button { onShiftWeek(-1) } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(Color.white)
                        .frame(width: 30, height: 30)
                        .background(DailyOSTheme.buttonSurface, in: Circle())
                        .overlay(Circle().stroke(DailyOSTheme.buttonStroke, lineWidth: 1))
                }
                .buttonStyle(MidnightPressButtonStyle())

                Text(weekRangeLabel)
                    .font(.system(size: 14, weight: .bold, design: .rounded))
                    .foregroundStyle(Color.white)
                    .lineLimit(1)

                Button { onShiftWeek(1) } label: {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(Color.white)
                        .frame(width: 30, height: 30)
                        .background(DailyOSTheme.buttonSurface, in: Circle())
                        .overlay(Circle().stroke(DailyOSTheme.buttonStroke, lineWidth: 1))
                }
                .buttonStyle(MidnightPressButtonStyle())

                Spacer(minLength: 4)

                Button("Today") {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    let today = cal.startOfDay(for: Date())
                    withAnimation(ProMotionSpring.glide) {
                        weekAnchorDate = ISOWeekCalendar.startOfMondayWeek(for: today)
                    }
                }
                .font(.system(size: 11, weight: .bold, design: .rounded))
                .foregroundStyle(DailyOSTheme.skyGlow)
                .padding(.horizontal, 10)
                .frame(height: 28)
                .background(DailyOSTheme.skyGlow.opacity(0.14), in: Capsule())
                .buttonStyle(MidnightPressButtonStyle())

                // Compact 3d | 7d Column Zoom Pill
                HStack(spacing: 0) {
                    ForEach(ColumnZoom.allCases, id: \.self) { zoom in
                        let active = columnZoom == zoom
                        Button {
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            withAnimation(ProMotionSpring.glide) {
                                columnZoom = zoom
                            }
                        } label: {
                            ZStack {
                                if active {
                                    Capsule()
                                        .fill(Color.white)
                                        .frame(height: 24)
                                        .matchedGeometryEffect(id: "weekZoomPill", in: zoomNS)
                                }
                                Text(zoom.rawValue)
                                    .font(.system(size: 11, weight: .bold, design: .rounded))
                                    .foregroundStyle(active ? DailyOSTheme.canvas : DailyOSTheme.eyebrow)
                                    .frame(width: 34, height: 24)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(2)
                .background(DailyOSTheme.inputSurface, in: Capsule())
                .overlay(Capsule().stroke(DailyOSTheme.hairline, lineWidth: 1))
            }

            // Main Scrollable Calendar Time-Grid (Sticky Left Hour Rail + Horizontally Scrollable Columns)
            ScrollViewReader { verticalProxy in
                ScrollView(.vertical, showsIndicators: false) {
                    HStack(alignment: .top, spacing: 0) {
                        // Sticky Left Hour Rail (06:00 – 23:00)
                        VStack(spacing: 0) {
                            // Top-left spacer aligned with day header strip
                            Color.clear
                                .frame(width: railWidth, height: 48)

                            ForEach(startHour...endHour, id: \.self) { hour in
                                Text(String(format: "%02d:00", hour))
                                    .font(.system(size: 10, weight: .semibold, design: .rounded))
                                    .monospacedDigit()
                                    .foregroundStyle(DailyOSTheme.eyebrow)
                                    .frame(width: railWidth, height: hourHeight, alignment: .topLeading)
                                    .offset(y: -6)
                                    .id("hour_\(hour)")
                            }
                        }

                        // Horizontally Scrollable 7-Day Columns + Sticky Top Header
                        ScrollView(.horizontal, showsIndicators: false) {
                            VStack(spacing: 0) {
                                // Day Header Strip (Mon–Sun)
                                HStack(spacing: 0) {
                                    ForEach(weekDates, id: \.self) { day in
                                        let isToday = cal.isDateInToday(day)
                                        Button {
                                            if reschedulingTask == nil {
                                                onJumpToDay(day)
                                            }
                                        } label: {
                                            VStack(spacing: 3) {
                                                Text(shortWeekday(day))
                                                    .font(.system(size: 10, weight: .bold, design: .rounded))
                                                    .foregroundStyle(isToday ? DailyOSTheme.skyGlow : DailyOSTheme.eyebrow)
                                                Text(dayNumber(day))
                                                    .font(.system(size: 14, weight: .bold, design: .rounded))
                                                    .monospacedDigit()
                                                    .foregroundStyle(isToday ? Color.black : Color.white)
                                                    .frame(width: 26, height: 26)
                                                    .background(isToday ? DailyOSTheme.skyGlow : Color.clear, in: Circle())
                                            }
                                            .frame(width: columnWidth, height: 48)
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                                .background(DailyOSTheme.card.opacity(0.85))
                                .overlay(alignment: .bottom) {
                                    Rectangle().fill(DailyOSTheme.hairline).frame(height: 1)
                                }

                                // 7 Vertical Day Time Columns
                                HStack(spacing: 0) {
                                    ForEach(weekDates, id: \.self) { day in
                                        dayColumn(for: day)
                                    }
                                }
                                .frame(height: totalGridHeight)
                            }
                        }
                    }
                }
                .frame(height: 540)
                .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                .ambientCard(cornerRadius: 20)
                .onAppear {
                    let currentHour = cal.component(.hour, from: Date())
                    let isCurrentWeek = weekDates.contains { cal.isDateInToday($0) }
                    let targetHour = isCurrentWeek
                        ? max(startHour, min(endHour - 3, currentHour - 1))
                        : 8
                    DispatchQueue.main.async {
                        verticalProxy.scrollTo("hour_\(targetHour)", anchor: .top)
                    }
                }
            }
        }
        .sheet(item: $rescheduleDraft) { draft in
            RescheduleConfirmSheet(
                draft: draft,
                onConfirm: { newStart, newDuration in
                    applyReschedule(task: draft.task, newStart: newStart, newDuration: newDuration)
                    rescheduleDraft = nil
                    reschedulingTask = nil
                }
            )
            .presentationDetents([.medium])
        }
    }

    // MARK: - Single Day Column With Hour Gridlines, Empty Slot Taps, Current-Time Line & Proportional Blocks

    private struct OverlapPositionedEvent: Identifiable {
        enum Kind {
            case task(FocusTaskItem)
            case block(FocusBlockDisplayItem)
        }
        let id: String
        let kind: Kind
        let startDate: Date
        let endDate: Date
        var columnIndex: Int = 0
        var totalColumns: Int = 1
    }

    /// Computes side-by-side overlap columns (`columnIndex`, `totalColumns`) so overlapping tasks render
    /// cleanly beside each other instead of stacking on top of one another.
    private func computeOverlapLayout(
        dayTasks: [FocusTaskItem],
        dayBlocks: [FocusBlockDisplayItem]
    ) -> [OverlapPositionedEvent] {
        var items: [OverlapPositionedEvent] = []
        for task in dayTasks {
            guard let start = task.startTime else { continue }
            let end = start.addingTimeInterval(TimeInterval(max(5, task.durationMinutes) * 60))
            items.append(OverlapPositionedEvent(id: "t_\(task.id.uuidString)", kind: .task(task), startDate: start, endDate: end))
        }
        for block in dayBlocks {
            items.append(OverlapPositionedEvent(id: "b_\(block.id)", kind: .block(block), startDate: block.startDate, endDate: block.endDate))
        }
        items.sort { lhs, rhs in
            if lhs.startDate != rhs.startDate { return lhs.startDate < rhs.startDate }
            return lhs.endDate > rhs.endDate
        }

        // Partition into connected overlapping clusters, then greedily assign lanes per cluster
        var result: [OverlapPositionedEvent] = []
        var cluster: [OverlapPositionedEvent] = []
        var clusterMaxEnd: Date = .distantPast

        func flushCluster() {
            guard !cluster.isEmpty else { return }
            var laneEndDates: [Date] = []
            for idx in cluster.indices {
                let item = cluster[idx]
                if let freeLane = laneEndDates.firstIndex(where: { $0 <= item.startDate }) {
                    cluster[idx].columnIndex = freeLane
                    laneEndDates[freeLane] = item.endDate
                } else {
                    cluster[idx].columnIndex = laneEndDates.count
                    laneEndDates.append(item.endDate)
                }
            }
            let totalCols = max(1, laneEndDates.count)
            for idx in cluster.indices {
                cluster[idx].totalColumns = totalCols
            }
            result.append(contentsOf: cluster)
            cluster.removeAll(keepingCapacity: true)
            clusterMaxEnd = .distantPast
        }

        for item in items {
            if cluster.isEmpty {
                cluster.append(item)
                clusterMaxEnd = item.endDate
            } else if item.startDate < clusterMaxEnd {
                cluster.append(item)
                if item.endDate > clusterMaxEnd { clusterMaxEnd = item.endDate }
            } else {
                flushCluster()
                cluster.append(item)
                clusterMaxEnd = item.endDate
            }
        }
        flushCluster()
        return result
    }

    private func dayColumn(for day: Date) -> some View {
        let _ = calendarCompletions.revision
        let _ = calendarWorkMode.revision
        let isToday = cal.isDateInToday(day)
        let dayKey = HabitItem.dateKey(for: day)
        let dayTasks = allTasks.filter { $0.dayKey == dayKey && $0.startTime != nil }
        let linkedIDs = Set(allTasks.compactMap(\.googleCalendarEventID).filter { !$0.isEmpty })
        let dayBlocks = focusManager.upcomingBlocks.filter { b in
            guard !b.isAllDay && b.dayKey == dayKey else { return false }
            if let rID = b.remoteEventID, linkedIDs.contains(rID) { return false }
            return true
        }
        let positionedEvents = computeOverlapLayout(dayTasks: dayTasks, dayBlocks: dayBlocks)

        return ZStack(alignment: .topLeading) {
            // Interactive Hour Slots + Subtle 1pt Gridlines
            VStack(spacing: 0) {
                ForEach(startHour...endHour, id: \.self) { hour in
                    Button {
                        handleSlotTap(day: day, hour: hour)
                    } label: {
                        Rectangle()
                            .fill(Color.clear)
                            .frame(width: columnWidth, height: hourHeight)
                            .overlay(alignment: .top) {
                                Rectangle()
                                    .fill(Color.white.opacity(0.06))
                                    .frame(height: 1)
                            }
                            .overlay(alignment: .trailing) {
                                Rectangle()
                                    .fill(Color.white.opacity(0.05))
                                    .frame(width: 1)
                            }
                    }
                    .buttonStyle(.plain)
                }
            }

            // Proportional Side-by-Side Overlap-Aware Cards (Manual + Calendar)
            ForEach(positionedEvents) { positioned in
                let layout = blockFrame(start: positioned.startDate, end: positioned.endDate)
                let gap: CGFloat = 2
                let availableW = max(28, columnWidth - 4 - gap * CGFloat(max(0, positioned.totalColumns - 1)))
                let laneW = max(24, availableW / CGFloat(max(1, positioned.totalColumns)))
                let laneX = 2 + CGFloat(positioned.columnIndex) * (laneW + gap)

                switch positioned.kind {
                case .task(let task):
                    let now = Date()
                    let isMissedWork = task.isWorkSession && !task.isCompleted && positioned.endDate <= now && !task.wasStarted && task.workedMinutes == 0
                    let isDoneWork = task.isWorkSession && (task.isCompleted || (positioned.endDate <= now && (task.wasStarted || task.workedMinutes > 0)))

                    gridEventCard(
                        title: task.title,
                        startDate: positioned.startDate,
                        endDate: positioned.endDate,
                        isWork: task.isWorkSession,
                        isDone: isDoneWork || task.isCompleted,
                        isMissedWork: isMissedWork,
                        workedMinutes: task.workedMinutes,
                        height: layout.height
                    )
                    .frame(width: laneW, height: layout.height)
                    .offset(x: laneX, y: layout.yOffset)
                    .onTapGesture {
                        if isMissedWork {
                            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                            withAnimation(ProMotionSpring.glide) {
                                reschedulingTask = task
                            }
                        } else if reschedulingTask == nil {
                            onTapTask(task)
                        }
                    }

                case .block(let block):
                    let isWork = calendarWorkMode.isWorkSession(block)
                    let isDone = calendarCompletions.isCompleted(block)
                    let workedMins = calendarCompletions.workedMinutes(for: block)
                    let started = calendarCompletions.wasStarted(block)
                    let isMissedWork = isWork && !isDone && block.endDate <= Date() && !started && workedMins == 0

                    gridEventCard(
                        title: block.title,
                        startDate: block.startDate,
                        endDate: block.endDate,
                        isWork: isWork,
                        isDone: isDone,
                        isMissedWork: isMissedWork,
                        workedMinutes: workedMins,
                        height: layout.height
                    )
                    .frame(width: laneW, height: layout.height)
                    .offset(x: laneX, y: layout.yOffset)
                }
            }

            // Glowing Current-Time Indicator Line + Dot on Today's Column
            if isToday, let nowY = currentTimeYOffset() {
                HStack(spacing: 0) {
                    Circle()
                        .fill(DailyOSTheme.solarAccent)
                        .frame(width: 7, height: 7)
                        .shadow(color: DailyOSTheme.solarAccent.opacity(0.9), radius: 4)
                    Rectangle()
                        .fill(DailyOSTheme.solarAccent)
                        .frame(height: 1.5)
                }
                .frame(width: columnWidth)
                .offset(y: nowY - 3.5)
                .allowsHitTesting(false)
            }
        }
        .frame(width: columnWidth, height: totalGridHeight, alignment: .topLeading)
    }

    private func gridEventCard(
        title: String,
        startDate: Date,
        endDate: Date,
        isWork: Bool,
        isDone: Bool,
        isMissedWork: Bool,
        workedMinutes: Int,
        height: CGFloat
    ) -> some View {
        let tint: Color = {
            if isMissedWork { return Color(hex: "#EF4444") }
            if isDone && isWork { return DailyOSTheme.emerald }
            if isWork { return DailyOSTheme.skyGlow }
            return Color(hex: "#8B7CFF")
        }()

        return HStack(spacing: 0) {
            Rectangle()
                .fill(tint)
                .frame(width: 3)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 3) {
                    if isWork && !isMissedWork && !isDone {
                        Image(systemName: "bolt.fill")
                            .font(.system(size: 8.5, weight: .bold))
                            .foregroundStyle(DailyOSTheme.solarAccent)
                    }
                    Text(title)
                        .font(.system(size: columnZoom == .threeDay ? 11 : 9.5, weight: .bold, design: .rounded))
                        .foregroundStyle(Color.white)
                        .lineLimit(height >= 44 ? 2 : 1)
                }

                if height >= 36 {
                    if isMissedWork {
                        Text("Missed")
                            .font(.system(size: 9, weight: .black, design: .rounded))
                            .foregroundStyle(Color(hex: "#EF4444"))
                            .lineLimit(1)
                    } else if isDone && isWork {
                        Text("\(workedMinutes)m worked")
                            .font(.system(size: 9, weight: .bold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(DailyOSTheme.emerald)
                            .lineLimit(1)
                    } else {
                        Text("\(hhmm(startDate))–\(hhmm(endDate))")
                            .font(.system(size: 9, weight: .medium, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(Color.white.opacity(0.65))
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 5)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .background(tint.opacity(isMissedWork ? 0.22 : (isWork ? 0.20 : 0.14)))
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(tint.opacity(0.42), lineWidth: 0.8)
        )
    }

    // MARK: - Slot Interaction & Reschedule Application

    private func handleSlotTap(day: Date, hour: Int) {
        var comps = cal.dateComponents([.year, .month, .day], from: day)
        comps.hour = hour
        comps.minute = 0
        comps.second = 0
        guard let slotDate = cal.date(from: comps) else { return }

        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        if let target = reschedulingTask {
            rescheduleDraft = RescheduleSlotDraft(
                task: target,
                initialStart: slotDate,
                durationMinutes: max(15, target.durationMinutes)
            )
        } else {
            onTapEmptySlot(day, slotDate)
        }
    }

    private func applyReschedule(task: FocusTaskItem, newStart: Date, newDuration: Int) {
        let taskID = task.id.uuidString
        task.dayKey = HabitItem.dateKey(for: newStart)
        task.startTime = newStart
        task.durationMinutes = max(15, newDuration)
        task.isCompleted = false
        task.wasStarted = false
        task.workedMinutes = 0
        task.earlyFinishReason = nil
        if !task.isWorkSession {
            task.requiresPhotoProof = false
        }

        try? modelContext.save()
        SharedModelContainer.shared.save()

        sessionEngine.resetDismissalForRescheduledTask(taskID: taskID)
        PhotoProofScheduler.shared.cancelProofs(for: taskID)

        if task.isWorkSession && task.requiresPhotoProof {
            PhotoProofScheduler.shared.ensureNotificationAuthorization()
            PhotoProofLogStore.markArmed(taskID: taskID)
            PhotoProofScheduler.shared.logRevision += 1
        } else {
            PhotoProofLogStore.clearRecord(for: taskID)
            PhotoProofScheduler.shared.logRevision += 1
        }

        if task.syncToGoogleCalendar {
            Task { await GoogleCalendarService.pushTask(task) }
        }

        FocusNudgeScheduler.shared.rescheduleFromStore()
        sessionEngine.evaluateAutoStartSchedule()
        WidgetSyncCoordinator.syncSnapshotFromStore()
        UINotificationFeedbackGenerator().notificationOccurred(.success)
    }

    // MARK: - Geometry & Formatting Helpers

    private func blockFrame(start: Date, end: Date) -> (yOffset: CGFloat, height: CGFloat) {
        let sComps = cal.dateComponents([.hour, .minute], from: start)
        let startTotalMins = (sComps.hour ?? startHour) * 60 + (sComps.minute ?? 0)
        let originMins = startHour * 60
        let durationMins = max(15.0, end.timeIntervalSince(start) / 60.0)
        let clampedOffsetMins = max(0.0, Double(startTotalMins - originMins))
        let y = CGFloat(clampedOffsetMins / 60.0) * hourHeight
        let h = max(24.0, CGFloat(durationMins / 60.0) * hourHeight - 2.0)
        return (y, h)
    }

    private func currentTimeYOffset() -> CGFloat? {
        let comps = cal.dateComponents([.hour, .minute], from: Date())
        let mins = (comps.hour ?? 0) * 60 + (comps.minute ?? 0)
        let minBound = startHour * 60
        let maxBound = (endHour + 1) * 60
        guard mins >= minBound && mins <= maxBound else { return nil }
        return CGFloat(Double(mins - minBound) / 60.0) * hourHeight
    }

    private func shortWeekday(_ date: Date) -> String {
        let f = DateFormatter()
        f.calendar = cal
        f.timeZone = TimeZone.current
        f.dateFormat = "EEE"
        return f.string(from: date)
    }

    private func dayNumber(_ date: Date) -> String {
        let f = DateFormatter()
        f.calendar = cal
        f.timeZone = TimeZone.current
        f.dateFormat = "d"
        return f.string(from: date)
    }

    private func hhmm(_ date: Date) -> String {
        let f = DateFormatter()
        f.calendar = cal
        f.timeZone = TimeZone.current
        f.dateFormat = "HH:mm"
        return f.string(from: date)
    }
}

// MARK: - Compact Reschedule Confirmation Sheet

private struct RescheduleConfirmSheet: View {
    @Environment(\.dismiss) private var dismiss
    let draft: WeeklyCalendarGridView.RescheduleSlotDraft
    let onConfirm: (Date, Int) -> Void

    @State private var chosenDate: Date
    @State private var chosenDuration: Int

    init(draft: WeeklyCalendarGridView.RescheduleSlotDraft, onConfirm: @escaping (Date, Int) -> Void) {
        self.draft = draft
        self.onConfirm = onConfirm
        _chosenDate = State(initialValue: draft.initialStart)
        _chosenDuration = State(initialValue: draft.durationMinutes)
    }

    var body: some View {
        ZStack {
            DailyOSTheme.canvas.ignoresSafeArea()

            VStack(spacing: 18) {
                HStack {
                    FrostedCircleButton(icon: "xmark", size: 34) { dismiss() }
                    Spacer()
                    Text("Reschedule Work")
                        .font(.system(size: 16, weight: .bold, design: .rounded))
                        .foregroundStyle(Color.white)
                    Spacer()
                    Color.clear.frame(width: 34, height: 34)
                }

                Text(draft.task.title)
                    .font(.system(size: 19, weight: .bold, design: .rounded))
                    .foregroundStyle(DailyOSTheme.skyGlow)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)

                VStack(spacing: 12) {
                    DatePicker("Start", selection: $chosenDate, displayedComponents: [.date, .hourAndMinute])
                        .font(.system(size: 14, weight: .semibold, design: .rounded))
                        .foregroundStyle(Color.white)
                        .tint(DailyOSTheme.skyGlow)

                    Divider().overlay(DailyOSTheme.hairline)

                    Stepper("Duration: \(chosenDuration) min", value: $chosenDuration, in: 15...360, step: 15)
                        .font(.system(size: 14, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(Color.white)
                }
                .padding(16)
                .ambientCard(accent: DailyOSTheme.skyGlow, cornerRadius: 18, washOpacity: 0.08)

                Spacer(minLength: 0)

                Button {
                    onConfirm(chosenDate, chosenDuration)
                    dismiss()
                } label: {
                    Text("Confirm Reschedule")
                        .font(.system(size: 16, weight: .bold, design: .rounded))
                        .foregroundStyle(Color.black)
                        .frame(maxWidth: .infinity)
                        .frame(height: 52)
                        .background(DailyOSTheme.emerald, in: Capsule())
                }
                .buttonStyle(MidnightPressButtonStyle())
            }
            .padding(20)
        }
        .preferredColorScheme(.dark)
        .environment(\.calendar, ISOWeekCalendar.current)
        .environment(\.locale, Locale(identifier: "en_GB"))
    }
}
