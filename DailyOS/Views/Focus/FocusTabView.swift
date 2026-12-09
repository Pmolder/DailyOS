import SwiftUI
import SwiftData
import EventKit
import Combine

// MARK: - Tab 3: Clean Single-Scroll Focus Hub (Day View, Timed/Anytime Sections & Week Overview)

struct FocusTabView: View {
    private enum FocusViewMode: String, CaseIterable {
        case day = "Day"
        case week = "Week"
    }

    @Environment(\.modelContext) private var modelContext
    @Query(sort: [SortDescriptor(\FocusTaskItem.createdAt, order: .forward)])
    private var allTasks: [FocusTaskItem]

    @ObservedObject private var focusManager = FocusAccountabilityManager.shared
    @ObservedObject private var sessionEngine = FocusAutoSessionEngine.shared
    @ObservedObject private var photoProofScheduler = PhotoProofScheduler.shared
    @ObservedObject private var calendarCompletions = CalendarEventCompletionStore.shared
    @ObservedObject private var calendarWorkMode = CalendarWorkModeStore.shared
    @ObservedObject private var googleAuth = GoogleAuthService.shared

    @State private var viewMode: FocusViewMode = .day
    @State private var selectedDate: Date = ISOWeekCalendar.current.startOfDay(for: Date())
    @State private var weekAnchorDate: Date = ISOWeekCalendar.startOfMondayWeek(for: Date())

    // Sheets & Reschedule Mode
    @State private var showingNewTaskSheet: Bool = false
    @State private var newTaskInitialDate: Date = Date()
    @State private var newTaskInitialStartTime: Date? = nil
    @State private var editingTask: FocusTaskItem? = nil
    @State private var showingGoogleCalendarPicker: Bool = false
    @State private var reschedulingTask: FocusTaskItem? = nil

    private enum ChronologicalScheduleEntry: Identifiable {
        case task(FocusTaskItem)
        case synced(FocusBlockDisplayItem)

        var id: String {
            switch self {
            case .task(let t): return "t_\(t.id.uuidString)"
            case .synced(let b): return "b_\(b.id)"
            }
        }

        var sortDate: Date {
            switch self {
            case .task(let t): return t.startTime ?? .distantFuture
            case .synced(let b): return b.startDate
            }
        }
    }

    // 120Hz ProMotion Animations & Shimmer
    @Namespace private var focusNS
    @State private var todo100ShimmerTrigger: Int = 0

    private var cal: Calendar { ISOWeekCalendar.current }

    private var isViewingToday: Bool {
        cal.isDateInToday(selectedDate)
    }

    private var currentWeekDates: [Date] {
        (0..<7).compactMap { cal.date(byAdding: .day, value: $0, to: weekAnchorDate) }
    }

    private var weekRangeLabel: String {
        guard let first = currentWeekDates.first, let last = currentWeekDates.last else { return "" }
        let f = DateFormatter()
        f.calendar = cal
        f.timeZone = TimeZone.current
        f.dateFormat = "d MMM"
        return "\(f.string(from: first)) – \(f.string(from: last))"
    }

    private func tasks(for date: Date) -> [FocusTaskItem] {
        let key = HabitItem.dateKey(for: date)
        return allTasks
            .filter { $0.dayKey == key }
            .sorted { lhs, rhs in
                if lhs.isCompleted != rhs.isCompleted {
                    return !lhs.isCompleted
                }
                if lhs.sortMinutesOfDay != rhs.sortMinutesOfDay {
                    return lhs.sortMinutesOfDay < rhs.sortMinutesOfDay
                }
                return lhs.createdAt < rhs.createdAt
            }
    }

    private func syncedBlocks(for date: Date) -> [FocusBlockDisplayItem] {
        let _ = calendarCompletions.revision
        let key = HabitItem.dateKey(for: date)
        let linkedIDs = Set(allTasks.compactMap(\.googleCalendarEventID).filter { !$0.isEmpty })
        return focusManager.upcomingBlocks
            .filter { block in
                guard block.dayKey == key else { return false }
                if let remoteID = block.remoteEventID, linkedIDs.contains(remoteID) {
                    return false
                }
                return true
            }
            .sorted { lhs, rhs in
                let lDone = calendarCompletions.isCompleted(lhs)
                let rDone = calendarCompletions.isCompleted(rhs)
                if lDone != rDone { return !lDone }
                return lhs.startDate < rhs.startDate
            }
    }

    private func scheduledMinutes(for date: Date) -> Int {
        let taskMins = tasks(for: date).reduce(0) { $0 + $1.durationMinutes }
        let syncedMins = syncedBlocks(for: date).reduce(0) { $0 + Int(round($1.durationMinutes)) }
        return taskMins + syncedMins
    }

    var body: some View {
        NavigationStack {
            ZStack {
                DailyOSTheme.canvas.ignoresSafeArea()

                // Single Full-Screen Smooth Vertical ScrollView (Zero Frozen Halves, Generous Tab Bar Clearance)
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(spacing: 14) {
                        // 1. Fixed-Height Crisp Header Bar
                        topHeaderBar

                        // 1b. Dual Active Timers Top Strip (Shown ONLY when 2+ overlapping Work sessions are active)
                        if sessionEngine.activeSessions.count >= 2 {
                            ActiveDualTimerStripView(
                                sessions: sessionEngine.orderedActiveSessions,
                                onSelect: { key in
                                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                    sessionEngine.selectSession(taskKey: key, openTimerSheet: true)
                                }
                            )
                            .transition(.dailyCardSpring)
                        }

                        // 2. Main Content: Day View vs Week Overview
                        if viewMode == .day {
                            dayModeContent
                                .transition(.dailyCardSpring)
                        } else {
                            weekModeContent
                                .transition(.dailyCardSpring)
                        }

                        // Generous bottom clearance so floating Tab Bar never overlaps buttons or cards
                        Spacer().frame(height: 120)
                    }
                    .padding(.horizontal, 18)
                    .padding(.top, 8)
                }
                .refreshable {
                    await focusManager.syncAllSources()
                    FocusNudgeScheduler.shared.rescheduleFromStore()
                    sessionEngine.evaluateAutoStartSchedule()
                    WidgetSyncCoordinator.syncSnapshotFromStore()
                }
            }
            .toolbar(.hidden, for: .navigationBar)
            .onAppear {
                Task {
                    await focusManager.syncAllSources()
                    FocusNudgeScheduler.shared.rescheduleFromStore()
                    sessionEngine.evaluateAutoStartSchedule()
                    WidgetSyncCoordinator.syncSnapshotFromStore()
                }
            }
            .sheet(isPresented: $showingNewTaskSheet) {
                FocusTaskEditorSheet(
                    existingTask: nil,
                    initialDate: newTaskInitialDate,
                    initialStartTime: newTaskInitialStartTime
                )
            }
            .sheet(item: $editingTask) { task in
                FocusTaskEditorSheet(existingTask: task, initialDate: HabitItem.date(from: task.dayKey) ?? selectedDate)
            }
            .sheet(isPresented: $showingGoogleCalendarPicker) {
                GoogleCalendarPickerSheet()
            }
        }
    }

    // MARK: - 1. Crisp Fixed-Height Top Header Bar (Never Truncates "Focus" on 390pt iPhones)

    private var topHeaderBar: some View {
        HStack(alignment: .center, spacing: 8) {
            Text("Focus")
                .font(.system(size: 24, weight: .bold, design: .rounded))
                .foregroundStyle(Color.white)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)

            Spacer(minLength: 4)

            // Compact Fixed-Dimension Day | Week Segmented Pill (112×32pt)
            HStack(spacing: 0) {
                ForEach(FocusViewMode.allCases, id: \.self) { mode in
                    let active = viewMode == mode
                    Button {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        withAnimation(ProMotionSpring.glide) {
                            viewMode = mode
                        }
                        Task { await focusManager.syncAllSources() }
                    } label: {
                        ZStack {
                            if active {
                                Capsule()
                                    .fill(Color.white)
                                    .frame(height: 26)
                                    .matchedGeometryEffect(id: "focusModePill", in: focusNS)
                            }
                            Text(mode.rawValue)
                                .font(.system(size: 11.5, weight: .bold, design: .rounded))
                                .foregroundStyle(active ? DailyOSTheme.canvas : DailyOSTheme.eyebrow)
                                .frame(maxWidth: .infinity)
                                .frame(height: 26)
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(3)
            .frame(width: 112, height: 32)
            .fixedSize(horizontal: true, vertical: true)
            .background(Color(hex: "#16161D"), in: Capsule())
            .overlay(Capsule().stroke(Color.white.opacity(0.08), lineWidth: 1))

            HStack(spacing: 6) {
                // Quick Google Calendar Filter Icon (only when Google Calendar is connected)
                if googleAuth.isConnected && googleAuth.syncGoogleCalendarEnabled {
                    FrostedCircleButton(
                        icon: "line.3.horizontal.decrease.circle",
                        size: 32,
                        tint: DailyOSTheme.skyGlow
                    ) {
                        showingGoogleCalendarPicker = true
                    }
                }

                // Quick-Launch Deep Work Timer Button (32×32pt)
                FrostedCircleButton(
                    icon: "timer",
                    size: 32,
                    tint: sessionEngine.isTrackingDeepWork
                        ? DailyOSTheme.emerald
                        : (sessionEngine.hasLiveSession ? DailyOSTheme.solarAccent : DailyOSTheme.skyGlow)
                ) {
                    sessionEngine.shouldPresentTimerSheet = true
                }

                // Quick Add Task Button (32×32pt)
                FrostedCircleButton(icon: "plus", size: 32, tint: Color.white) {
                    newTaskInitialDate = selectedDate
                    newTaskInitialStartTime = nil
                    showingNewTaskSheet = true
                }
            }
        }
        .frame(height: 44)
    }

    // MARK: - 2. DAY VIEW (Week Day Strip + To-Do Progress Pill + Clean Full-Width Timed & Anytime Sections)

    private var dayModeContent: some View {
        let dayTasks = tasks(for: selectedDate)
        let timedTasks = dayTasks.filter { $0.startTime != nil }
        let anytimeTasks = dayTasks.filter { $0.startTime == nil }
        let daySynced = syncedBlocks(for: selectedDate)
        let calCompletedCount = daySynced.filter { calendarCompletions.isCompleted($0) }.count
        let todoScore = HabitMetricsEngine.todoCompletionScore(
            focusTasks: dayTasks,
            completedCalendarEventsCount: calCompletedCount,
            totalCalendarEventsCount: daySynced.count
        )

        return VStack(alignment: .leading, spacing: 14) {
            // A. Monday-First 7-Day ISO-8601 Week Slider
            weekSliderCard

            // B. Compact To-Do Progress Strip
            dayTodoProgressPill(score: todoScore)
                .onChange(of: todoScore.percent) { oldVal, newVal in
                    if todoScore.totalCount > 0 && newVal == 100 && oldVal < 100 {
                        todo100ShimmerTrigger += 1
                        UINotificationFeedbackGenerator().notificationOccurred(.success)
                    }
                }

            // C. Unified Chronological Schedule (Timed Tasks + Selected Google Calendar + Google Tasks) + Anytime
            if dayTasks.isEmpty && daySynced.isEmpty {
                emptyDayCard
                    .padding(.top, 4)
            } else {
                let chronologicalEntries: [ChronologicalScheduleEntry] = (
                    timedTasks.map { ChronologicalScheduleEntry.task($0) }
                    + daySynced.map { ChronologicalScheduleEntry.synced($0) }
                ).sorted { $0.sortDate < $1.sortDate }

                if !chronologicalEntries.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text(dayHeaderTitle(for: selectedDate))
                                .eyebrowStyle()
                            Spacer()
                            let mins = scheduledMinutes(for: selectedDate)
                            if mins > 0 {
                                Text(formatScheduledHours(mins))
                                    .font(.system(size: 11, weight: .bold, design: .rounded))
                                    .monospacedDigit()
                                    .foregroundStyle(DailyOSTheme.skyGlow)
                            }
                        }
                        .padding(.horizontal, 2)

                        ForEach(Array(chronologicalEntries.enumerated()), id: \.element.id) { idx, entry in
                            switch entry {
                            case .task(let task):
                                let _ = photoProofScheduler.logRevision
                                let now = Date()
                                let isFocusWork = task.isWorkSession
                                let isLive = sessionEngine.isSessionActive(taskKey: task.id.uuidString)
                                let isInActiveWindow: Bool = {
                                    guard let start = task.startTime else { return false }
                                    let end = start.addingTimeInterval(TimeInterval(max(5, task.durationMinutes) * 60))
                                    return start <= now && now < end
                                }()
                                let isMissedWork: Bool = {
                                    guard isFocusWork, !task.isCompleted, !isLive, let start = task.startTime else { return false }
                                    let end = start.addingTimeInterval(TimeInterval(max(5, task.durationMinutes) * 60))
                                    return end <= now && !task.wasStarted && task.workedMinutes == 0
                                }()
                                FocusTaskCardRow(
                                    task: task,
                                    isLiveNow: isLive,
                                    showPlayButton: false,
                                    proofRecord: PhotoProofLogStore.record(for: task.id.uuidString),
                                    onToggleComplete: { toggleTaskCompletion(task) },
                                    onTapCard: {
                                        if isMissedWork {
                                            enterRescheduleMode(for: task)
                                        } else if isLive && isFocusWork {
                                            sessionEngine.selectSession(taskKey: task.id.uuidString, openTimerSheet: true)
                                        } else if isInActiveWindow && isFocusWork && !task.isCompleted {
                                            launchWorkTimer(for: task)
                                        } else {
                                            editingTask = task
                                        }
                                    },
                                    onTogglePhotoProof: { togglePhotoProof(for: task) },
                                    onPlayTimer: { launchAnytimeTimer(for: task) },
                                    onTapReschedule: { enterRescheduleMode(for: task) }
                                )
                                .staggeredEntrance(index: idx)
                                .transition(.dailyCardSpring)
                                .contextMenu {
                                    if isFocusWork {
                                        Button {
                                            setTaskWorkMode(task, isWork: false)
                                        } label: {
                                            Label("Switch to Regular", systemImage: "calendar")
                                        }
                                    } else {
                                        Button {
                                            setTaskWorkMode(task, isWork: true)
                                        } label: {
                                            Label("Set to Focus", systemImage: "bolt.fill")
                                        }
                                    }
                                    if isMissedWork {
                                        Button { enterRescheduleMode(for: task) } label: {
                                            Label("Reschedule", systemImage: "calendar.badge.clock")
                                        }
                                    }
                                    Button { editingTask = task } label: {
                                        Label("Edit Task", systemImage: "pencil")
                                    }
                                    Button { moveTaskToTomorrow(task) } label: {
                                        Label("Move to Tomorrow", systemImage: "arrow.right.circle")
                                    }
                                    Button(role: .destructive) { deleteTask(task) } label: {
                                        Label("Delete Task", systemImage: "trash")
                                    }
                                }

                            case .synced(let block):
                                let _ = photoProofScheduler.logRevision
                                let _ = calendarCompletions.revision
                                let _ = calendarWorkMode.revision
                                let now = Date()
                                let calKey = CalendarPhotoProofStore.stableKey(for: block)
                                let completionKey = CalendarEventCompletionStore.eventKey(for: block)
                                let isFocusWork = calendarWorkMode.isWorkSession(block)
                                let isOptedIn = isFocusWork && CalendarPhotoProofStore.isEnabled(forKey: calKey)
                                let isDone = calendarCompletions.isCompleted(eventKey: completionKey)
                                let workedMins = calendarCompletions.workedMinutes(forKey: completionKey)
                                let wasStarted = calendarCompletions.wasStarted(forKey: completionKey)
                                let isLiveBlock = isFocusWork && sessionEngine.isSessionActive(taskKey: block.id)
                                let isBlockInActiveWindow = block.startDate <= now && now < block.endDate

                                SyncedFocusBlockRow(
                                    block: block,
                                    isCurrent: isLiveBlock,
                                    isCompleted: isDone,
                                    isWorkSession: isFocusWork,
                                    workedMinutes: workedMins,
                                    wasStarted: wasStarted,
                                    isPhotoProofEnabled: isOptedIn,
                                    proofRecord: PhotoProofLogStore.record(for: calKey) ?? PhotoProofLogStore.record(for: block.id),
                                    onToggleComplete: {
                                        toggleSyncedBlockCompletion(block, calKey: calKey, completionKey: completionKey, isWork: isFocusWork)
                                    },
                                    onTapCard: {
                                        if isLiveBlock && isFocusWork {
                                            sessionEngine.selectSession(taskKey: block.id, openTimerSheet: true)
                                        } else if isFocusWork && isBlockInActiveWindow && !isDone {
                                            launchWorkTimer(for: block, isOptedIn: isOptedIn)
                                        }
                                    },
                                    onTogglePhotoProof: {
                                        toggleCalendarPhotoProof(for: block, key: calKey, currentlyEnabled: isOptedIn)
                                    }
                                )
                                .staggeredEntrance(index: idx)
                                .transition(.dailyCardSpring)
                                .contextMenu {
                                    if isFocusWork {
                                        Button {
                                            setSyncedBlockWorkMode(block, isWork: false)
                                        } label: {
                                            Label("Switch to Regular", systemImage: "calendar")
                                        }
                                    } else {
                                        Button {
                                            setSyncedBlockWorkMode(block, isWork: true)
                                        } label: {
                                            Label("Set to Focus", systemImage: "bolt.fill")
                                        }
                                    }
                                    if let manualID = block.manualBlockID {
                                        Button(role: .destructive) {
                                            focusManager.deleteScheduledTask(id: manualID)
                                        } label: {
                                            Label("Delete Block", systemImage: "trash")
                                        }
                                    }
                                }
                            }
                        }
                    }
                }

                // Clean Full-Width Anytime Tasks Section Below Timed Blocks
                if !anytimeTasks.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("ANYTIME")
                                .eyebrowStyle()
                            Spacer()
                            Text("\(anytimeTasks.filter { !$0.isCompleted }.count) left")
                                .font(.system(size: 11, weight: .bold, design: .rounded))
                                .monospacedDigit()
                                .foregroundStyle(DailyOSTheme.eyebrow)
                        }
                        .padding(.horizontal, 2)
                        .padding(.top, (timedTasks.isEmpty && daySynced.isEmpty) ? 0 : 4)

                        ForEach(Array(anytimeTasks.enumerated()), id: \.element.id) { idx, task in
                            let _ = photoProofScheduler.logRevision
                            let isFocusWork = task.isWorkSession
                            let isLive = sessionEngine.isSessionActive(taskKey: task.id.uuidString)
                            FocusTaskCardRow(
                                task: task,
                                isLiveNow: isLive,
                                showPlayButton: true,
                                proofRecord: PhotoProofLogStore.record(for: task.id.uuidString),
                                onToggleComplete: { toggleTaskCompletion(task) },
                                onTapCard: {
                                    if isLive {
                                        sessionEngine.selectSession(taskKey: task.id.uuidString, openTimerSheet: true)
                                    } else {
                                        editingTask = task
                                    }
                                },
                                onTogglePhotoProof: { togglePhotoProof(for: task) },
                                onPlayTimer: { launchAnytimeTimer(for: task) },
                                onTapReschedule: { enterRescheduleMode(for: task) }
                            )
                            .staggeredEntrance(index: idx)
                            .transition(.dailyCardSpring)
                            .contextMenu {
                                if isFocusWork {
                                    Button {
                                        setTaskWorkMode(task, isWork: false)
                                    } label: {
                                        Label("Switch to Regular", systemImage: "calendar")
                                    }
                                } else {
                                    Button {
                                        setTaskWorkMode(task, isWork: true)
                                    } label: {
                                        Label("Set to Focus", systemImage: "bolt.fill")
                                    }
                                }
                                Button { moveTaskToTomorrow(task) } label: {
                                    Label("Move to Tomorrow", systemImage: "arrow.right.circle")
                                }
                                Button(role: .destructive) { deleteTask(task) } label: {
                                    Label("Delete Task", systemImage: "trash")
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: - Compact To-Do Progress Ring Strip

    private func dayTodoProgressPill(score: TodoCompletionScore) -> some View {
        let progress = Double(score.percent) / 100.0
        let isAllDone = score.totalCount > 0 && score.completedCount == score.totalCount
        let ringTint = isAllDone ? DailyOSTheme.emerald : DailyOSTheme.skyGlow

        return HStack(spacing: 10) {
            ZStack {
                Circle()
                    .stroke(Color.white.opacity(0.10), lineWidth: 3)
                    .frame(width: 28, height: 28)
                Circle()
                    .trim(from: 0, to: progress)
                    .stroke(ringTint, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .frame(width: 28, height: 28)
                    .shadow(color: ringTint.opacity(0.55), radius: 4)
                    .animation(ProMotionSpring.ringFill, value: progress)

                Image(systemName: isAllDone ? "checkmark" : "checklist")
                    .font(.system(size: 10, weight: .black))
                    .symbolEffect(.bounce.up, value: score.completedCount)
                    .foregroundStyle(ringTint)
            }

            Text("TO-DO PROGRESS")
                .font(.system(size: 10.5, weight: .black, design: .rounded))
                .tracking(1.0)
                .foregroundStyle(DailyOSTheme.eyebrow)

            Spacer()

            HStack(spacing: 6) {
                Text("\(score.completedCount) / \(score.totalCount)")
                    .font(.system(size: 13, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .contentTransition(.numericText())
                    .animation(ProMotionSpring.ringFill, value: score.completedCount)
                    .foregroundStyle(Color.white)

                Text("•")
                    .foregroundStyle(DailyOSTheme.eyebrow)

                Text("\(score.percent)%")
                    .font(.system(size: 13, weight: .black, design: .rounded))
                    .monospacedDigit()
                    .contentTransition(.numericText())
                    .animation(ProMotionSpring.ringFill, value: score.percent)
                    .foregroundStyle(ringTint)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .ambientCard(accent: ringTint, cornerRadius: 16, washOpacity: 0.08)
        .midnightShimmer(trigger: todo100ShimmerTrigger, color: ringTint)
    }

    // MARK: - Interactive Monday-First Week Slider Card (Fixed-Height Equal-Width Day Pills)

    private var weekSliderCard: some View {
        VStack(spacing: 10) {
            HStack {
                Button {
                    shiftWeek(by: -1)
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(Color.white.opacity(0.8))
                        .frame(width: 28, height: 28)
                        .background(DailyOSTheme.inputSurface, in: Circle())
                }
                .buttonStyle(MidnightPressButtonStyle())

                Text(weekRangeLabel)
                    .font(.system(size: 13, weight: .bold, design: .rounded))
                    .foregroundStyle(Color.white)
                    .padding(.leading, 4)

                Spacer()

                if !isViewingToday {
                    Button("Today") {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        let today = cal.startOfDay(for: Date())
                        withAnimation(ProMotionSpring.glide) {
                            selectedDate = today
                            weekAnchorDate = ISOWeekCalendar.startOfMondayWeek(for: today)
                        }
                    }
                    .font(.system(size: 11, weight: .bold, design: .rounded))
                    .foregroundStyle(Color.black)
                    .padding(.horizontal, 10)
                    .frame(height: 26)
                    .background(DailyOSTheme.skyGlow, in: Capsule())
                    .buttonStyle(MidnightPressButtonStyle())
                }

                Button {
                    shiftWeek(by: 1)
                } label: {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(Color.white.opacity(0.8))
                        .frame(width: 28, height: 28)
                        .background(DailyOSTheme.inputSurface, in: Circle())
                }
                .buttonStyle(MidnightPressButtonStyle())
            }

            HStack(spacing: 5) {
                ForEach(currentWeekDates, id: \.self) { day in
                    let isSelected = cal.isDate(day, inSameDayAs: selectedDate)
                    let isToday = cal.isDateInToday(day)
                    let dayTasks = tasks(for: day)
                    let daySynced = syncedBlocks(for: day)
                    let totalCount = dayTasks.count + daySynced.count
                    let allTasksDone = dayTasks.allSatisfy(\.isCompleted)
                    let allSyncedDone = daySynced.allSatisfy { calendarCompletions.isCompleted($0) }
                    let allDone = totalCount > 0 && allTasksDone && allSyncedDone

                    Button {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        withAnimation(ProMotionSpring.glide) {
                            selectedDate = day
                        }
                        Task { await focusManager.syncAllSources() }
                    } label: {
                        ZStack {
                            if isSelected {
                                RoundedRectangle(cornerRadius: 13, style: .continuous)
                                    .fill(DailyOSTheme.skyGlow.opacity(0.18))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 13, style: .continuous)
                                            .stroke(DailyOSTheme.skyGlow, lineWidth: 1.5)
                                    )
                                    .matchedGeometryEffect(id: "selectedDayHighlight", in: focusNS)
                            } else if isToday {
                                RoundedRectangle(cornerRadius: 13, style: .continuous)
                                    .stroke(DailyOSTheme.skyGlow.opacity(0.32), lineWidth: 1)
                            }

                            VStack(spacing: 4) {
                                Text(shortWeekdayLabel(day))
                                    .font(.system(size: 10, weight: .bold, design: .rounded))
                                    .foregroundStyle(isSelected ? DailyOSTheme.skyGlow : DailyOSTheme.eyebrow)

                                Text(dayNumberLabel(day))
                                    .font(.system(size: 16, weight: .bold, design: .rounded))
                                    .monospacedDigit()
                                    .foregroundStyle(isSelected ? Color.white : (isToday ? DailyOSTheme.skyGlow : Color.white.opacity(0.85)))

                                HStack(spacing: 3) {
                                    if totalCount > 0 {
                                        let dots = min(3, totalCount)
                                        ForEach(0..<dots, id: \.self) { _ in
                                            Circle()
                                                .fill(allDone ? DailyOSTheme.emerald : DailyOSTheme.skyGlow)
                                                .frame(width: 4.5, height: 4.5)
                                        }
                                    } else {
                                        Circle()
                                            .fill(Color.clear)
                                            .frame(width: 4.5, height: 4.5)
                                    }
                                }
                            }
                        }
                        .frame(maxWidth: .infinity)
                        .frame(height: 62)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(14)
        .ambientCard(cornerRadius: 20)
    }

    // MARK: - 3. GOOGLE-CALENDAR WEEKLY TIME-GRID & VISUAL RESCHEDULE MODE

    private var weekModeContent: some View {
        WeeklyCalendarGridView(
            allTasks: allTasks,
            weekAnchorDate: $weekAnchorDate,
            reschedulingTask: $reschedulingTask,
            onTapTask: { task in
                editingTask = task
            },
            onTapEmptySlot: { day, slotStart in
                selectedDate = day
                newTaskInitialDate = day
                newTaskInitialStartTime = slotStart
                showingNewTaskSheet = true
            },
            onJumpToDay: { day in
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                selectedDate = day
                withAnimation(ProMotionSpring.glide) {
                    viewMode = .day
                }
            },
            onShiftWeek: { delta in
                shiftWeek(by: delta)
            }
        )
    }

    private func weekDayOverviewCard(for day: Date) -> some View {
        let dayTasks = tasks(for: day)
        let daySynced = syncedBlocks(for: day)
        let mins = scheduledMinutes(for: day)
        let isToday = cal.isDateInToday(day)
        let isOpenDay = dayTasks.isEmpty && daySynced.isEmpty

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Button {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    selectedDate = day
                    withAnimation(ProMotionSpring.glide) {
                        viewMode = .day
                    }
                } label: {
                    HStack(spacing: 8) {
                        Text(weekDayCardHeader(day))
                            .font(.system(size: 15, weight: .bold, design: .rounded))
                            .foregroundStyle(isToday ? DailyOSTheme.skyGlow : Color.white)

                        if isToday {
                            Text("TODAY")
                                .font(.system(size: 9, weight: .black, design: .rounded))
                                .foregroundStyle(Color.black)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(DailyOSTheme.skyGlow, in: Capsule())
                        }
                    }
                }
                .buttonStyle(.plain)

                Spacer()

                Text(isOpenDay ? "Open" : "\(formatScheduledHours(mins)) scheduled")
                    .font(.system(size: 11, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(isOpenDay ? DailyOSTheme.emerald : DailyOSTheme.skyGlow)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(
                        (isOpenDay ? DailyOSTheme.emerald : DailyOSTheme.skyGlow).opacity(0.14),
                        in: Capsule()
                    )

                Button {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    selectedDate = day
                    newTaskInitialDate = day
                    showingNewTaskSheet = true
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(Color.white)
                        .frame(width: 28, height: 28)
                        .background(DailyOSTheme.buttonSurface, in: Circle())
                        .overlay(Circle().stroke(DailyOSTheme.buttonStroke, lineWidth: 1))
                }
                .buttonStyle(MidnightPressButtonStyle())
            }

            if !isOpenDay {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(dayTasks) { task in
                        HStack(spacing: 8) {
                            Circle()
                                .fill(task.isCompleted ? DailyOSTheme.emerald : DailyOSTheme.skyGlow)
                                .frame(width: 6, height: 6)
                            Text(task.formattedCompactPrefix)
                                .font(.system(size: 11, weight: .bold, design: .rounded))
                                .monospacedDigit()
                                .foregroundStyle(DailyOSTheme.eyebrow)
                            Text("— \(task.title)\(task.trimmedLocation.isEmpty ? "" : " · \(task.trimmedLocation)")")
                                .font(.system(size: 12, weight: .semibold, design: .rounded))
                                .strikethrough(task.isCompleted, color: DailyOSTheme.eyebrow)
                                .foregroundStyle(task.isCompleted ? DailyOSTheme.eyebrow : Color.white.opacity(0.9))
                                .lineLimit(1)
                            Spacer(minLength: 0)
                        }
                    }

                    ForEach(daySynced) { block in
                        let isBlockDone = calendarCompletions.isCompleted(block)
                        HStack(spacing: 8) {
                            Circle()
                                .fill(isBlockDone ? DailyOSTheme.emerald : DailyOSTheme.indigoGlow)
                                .frame(width: 6, height: 6)
                            Text(block.formattedTimeAndDuration)
                                .font(.system(size: 11, weight: .bold, design: .rounded))
                                .monospacedDigit()
                                .foregroundStyle(DailyOSTheme.eyebrow)
                            Text("— \(block.title)\(block.trimmedLocation.isEmpty ? "" : " · \(block.trimmedLocation)")")
                                .font(.system(size: 12, weight: .semibold, design: .rounded))
                                .strikethrough(isBlockDone, color: DailyOSTheme.eyebrow)
                                .foregroundStyle(isBlockDone ? DailyOSTheme.eyebrow : Color.white.opacity(0.88))
                                .lineLimit(1)
                            Spacer(minLength: 0)
                        }
                    }
                }
            }
        }
        .padding(14)
        .ambientCard(accent: isToday ? DailyOSTheme.skyGlow : nil, cornerRadius: 18, washOpacity: 0.08)
    }

    // MARK: - Empty Day Card (Full-Width High-Contrast Buttons Well Above Tab Bar)

    private var emptyDayCard: some View {
        VStack(spacing: 14) {
            Image(systemName: "checklist")
                .font(.system(size: 28, weight: .medium))
                .foregroundStyle(DailyOSTheme.skyGlow)
                .frame(width: 54, height: 54)
                .background(DailyOSTheme.skyGlow.opacity(0.14), in: Circle())

            Text("Clear • \(dayShortTitle(for: selectedDate))")
                .font(.system(size: 17, weight: .bold, design: .rounded))
                .foregroundStyle(Color.white)

            HStack(spacing: 10) {
                Button {
                    newTaskInitialDate = selectedDate
                    showingNewTaskSheet = true
                } label: {
                    Label("Add Task", systemImage: "plus")
                        .font(.system(size: 14, weight: .bold, design: .rounded))
                        .foregroundStyle(Color.black)
                        .frame(maxWidth: .infinity)
                        .frame(height: 44)
                        .background(DailyOSTheme.skyGlow, in: Capsule())
                }
                .buttonStyle(MidnightPressButtonStyle())

                Button {
                    sessionEngine.shouldPresentTimerSheet = true
                } label: {
                    Label("Deep Work", systemImage: "timer")
                        .font(.system(size: 14, weight: .bold, design: .rounded))
                        .foregroundStyle(Color.white)
                        .frame(maxWidth: .infinity)
                        .frame(height: 44)
                        .background(DailyOSTheme.buttonSurface, in: Capsule())
                        .overlay(Capsule().stroke(DailyOSTheme.buttonStroke, lineWidth: 1))
                }
                .buttonStyle(MidnightPressButtonStyle())
            }
            .padding(.top, 4)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 24)
        .padding(.horizontal, 18)
        .ambientCard(accent: DailyOSTheme.skyGlow, cornerRadius: 22, washOpacity: 0.06)
    }

    // MARK: - Task Actions

    private func toggleTaskCompletion(_ task: FocusTaskItem) {
        // Scheduled Work sessions cannot be manually checked Done/Undone
        if task.startTime != nil && task.isWorkSession {
            return
        }

        withAnimation(ProMotionSpring.glide) {
            task.isCompleted.toggle()
        }
        let taskID = task.id.uuidString
        if task.isCompleted {
            PhotoProofScheduler.shared.cancelProofs(for: taskID)
            FocusNudgeScheduler.shared.acknowledgeAndClear(taskID: taskID)
            if sessionEngine.isSessionActive(taskKey: taskID) {
                sessionEngine.selectSession(taskKey: taskID)
                sessionEngine.endCurrentSession(markDismissedIfScheduled: true)
            }
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        } else {
            FocusNudgeScheduler.shared.unacknowledge(taskID: taskID)
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        }
        try? modelContext.save()
        SharedModelContainer.shared.save()
        FocusNudgeScheduler.shared.rescheduleFromStore()
        sessionEngine.evaluateAutoStartSchedule()
        WidgetSyncCoordinator.syncSnapshotFromStore()
    }

    private func toggleSyncedBlockCompletion(_ block: FocusBlockDisplayItem, calKey: String, completionKey: String, isWork: Bool) {
        // Scheduled Work calendar events cannot be manually checked Done/Undone
        guard !isWork else { return }

        let nowDone = calendarCompletions.toggle(eventKey: completionKey, dayKey: block.dayKey)
        if nowDone {
            PhotoProofScheduler.shared.cancelProofs(for: calKey)
            PhotoProofScheduler.shared.cancelProofs(for: block.id)
            FocusNudgeScheduler.shared.acknowledgeAndClear(taskID: block.id)
            if sessionEngine.isSessionActive(taskKey: block.id) {
                sessionEngine.selectSession(taskKey: block.id)
                sessionEngine.endCurrentSession(markDismissedIfScheduled: true)
            }
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        } else {
            FocusNudgeScheduler.shared.unacknowledge(taskID: block.id)
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        }
        FocusNudgeScheduler.shared.rescheduleFromStore()
        sessionEngine.evaluateAutoStartSchedule()
        WidgetSyncCoordinator.syncSnapshotFromStore()
    }

    private func setTaskWorkMode(_ task: FocusTaskItem, isWork: Bool) {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        let taskID = task.id.uuidString
        withAnimation(ProMotionSpring.glide) {
            task.isWorkSession = isWork
            if !isWork {
                task.requiresPhotoProof = false
            }
        }
        try? modelContext.save()
        SharedModelContainer.shared.save()

        if !isWork {
            let endDate = task.startTime?.addingTimeInterval(TimeInterval(max(5, task.durationMinutes) * 60))
            sessionEngine.teardownWorkSessionSwitchedToRegular(
                taskID: taskID,
                title: task.title,
                startDate: task.startTime,
                endDate: endDate
            )
        } else {
            sessionEngine.resetDismissalForRescheduledTask(taskID: taskID)
            FocusNudgeScheduler.shared.rescheduleFromStore()
            sessionEngine.evaluateAutoStartSchedule()
            WidgetSyncCoordinator.syncSnapshotFromStore()
        }
    }

    private func setSyncedBlockWorkMode(_ block: FocusBlockDisplayItem, isWork: Bool) {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        let calKey = CalendarPhotoProofStore.stableKey(for: block)
        if !isWork {
            CalendarPhotoProofStore.setEnabled(false, forKey: calKey)
            calendarWorkMode.setWorkSession(false, for: block)
            sessionEngine.teardownWorkSessionSwitchedToRegular(
                taskID: block.id,
                alternatePhotoProofKey: calKey,
                title: block.title,
                startDate: block.startDate,
                endDate: block.endDate
            )
            focusManager.refreshScheduleLocally(notifyExternalCoordinators: false)
        } else {
            calendarWorkMode.setWorkSession(true, for: block)
            sessionEngine.resetDismissalForRescheduledTask(taskID: block.id)
            FocusNudgeScheduler.shared.rescheduleFromStore()
            sessionEngine.evaluateAutoStartSchedule()
            WidgetSyncCoordinator.syncSnapshotFromStore()
        }
    }

    private func enterRescheduleMode(for task: FocusTaskItem) {
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        let today = cal.startOfDay(for: Date())
        weekAnchorDate = ISOWeekCalendar.startOfMondayWeek(for: today)
        withAnimation(ProMotionSpring.glide) {
            reschedulingTask = task
            viewMode = .week
        }
    }

    private func togglePhotoProof(for task: FocusTaskItem) {
        let taskID = task.id.uuidString
        // Strict Work-Only Guard: Regular tasks NEVER allow Photo Proof!
        guard task.isWorkSession else {
            task.requiresPhotoProof = false
            try? modelContext.save()
            SharedModelContainer.shared.save()
            PhotoProofScheduler.shared.cancelProofs(for: taskID)
            PhotoProofLogStore.clearRecord(for: taskID)
            photoProofScheduler.logRevision += 1
            return
        }

        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        task.requiresPhotoProof.toggle()
        try? modelContext.save()
        SharedModelContainer.shared.save()

        if task.requiresPhotoProof {
            PhotoProofScheduler.shared.ensureNotificationAuthorization()
            PhotoProofLogStore.markArmed(taskID: taskID)
            photoProofScheduler.logRevision += 1
            // If this Work session is already active & started, arm Photo Proof immediately;
            // otherwise Photo Proof arms cleanly once the user starts the Work session.
            sessionEngine.updateActiveSessionPhotoProof(taskID: taskID, enabled: true)
        } else {
            PhotoProofScheduler.shared.cancelProofs(for: taskID)
            PhotoProofLogStore.clearRecord(for: taskID)
            photoProofScheduler.logRevision += 1
            sessionEngine.updateActiveSessionPhotoProof(taskID: taskID, enabled: false)
        }
    }

    private func toggleCalendarPhotoProof(for block: FocusBlockDisplayItem, key: String, currentlyEnabled: Bool) {
        // Strict Work-Only Guard: Regular calendar events NEVER allow Photo Proof!
        guard calendarWorkMode.isWorkSession(block) else {
            CalendarPhotoProofStore.setEnabled(false, forKey: key)
            PhotoProofScheduler.shared.cancelProofs(for: key)
            PhotoProofScheduler.shared.cancelProofs(for: block.id)
            PhotoProofLogStore.clearRecord(for: key)
            PhotoProofLogStore.clearRecord(for: block.id)
            photoProofScheduler.logRevision += 1
            return
        }

        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        let next = !currentlyEnabled
        CalendarPhotoProofStore.setEnabled(next, forKey: key)
        if next {
            PhotoProofScheduler.shared.ensureNotificationAuthorization()
            PhotoProofLogStore.markArmed(taskID: key)
            photoProofScheduler.logRevision += 1
            sessionEngine.updateActiveSessionPhotoProof(taskID: block.id, enabled: true)
        } else {
            PhotoProofScheduler.shared.cancelProofs(for: key)
            PhotoProofScheduler.shared.cancelProofs(for: block.id)
            PhotoProofLogStore.clearRecord(for: key)
            PhotoProofLogStore.clearRecord(for: block.id)
            photoProofScheduler.logRevision += 1
            sessionEngine.updateActiveSessionPhotoProof(taskID: block.id, enabled: false)
        }
    }

    private func moveTaskToTomorrow(_ task: FocusTaskItem) {
        let base = HabitItem.date(from: task.dayKey) ?? selectedDate
        if let nextDay = cal.date(byAdding: .day, value: 1, to: base) {
            let taskID = task.id.uuidString
            FocusNudgeScheduler.shared.cancelAllPendingAndDelivered(for: taskID)
            PhotoProofScheduler.shared.cancelProofs(for: taskID)
            task.dayKey = HabitItem.dateKey(for: nextDay)
            if let oldStart = task.startTime,
               let shiftedStart = cal.date(byAdding: .day, value: 1, to: oldStart) {
                task.startTime = shiftedStart
            }
            if !task.isWorkSession {
                task.requiresPhotoProof = false
            }
            try? modelContext.save()
            SharedModelContainer.shared.save()
            FocusNudgeScheduler.shared.rescheduleFromStore()
            sessionEngine.evaluateAutoStartSchedule()
            WidgetSyncCoordinator.syncSnapshotFromStore()
            if task.syncToGoogleCalendar {
                Task { await GoogleCalendarService.pushTask(task) }
            }
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        }
    }

    private func deleteTask(_ task: FocusTaskItem) {
        let linkedEventID = task.googleCalendarEventID
        let taskID = task.id.uuidString
        PhotoProofScheduler.shared.cancelProofs(for: taskID)
        PhotoProofLogStore.clearRecord(for: taskID)
        FocusNudgeScheduler.shared.acknowledgeAndClear(taskID: taskID)
        if sessionEngine.isSessionActive(taskKey: taskID) {
            sessionEngine.selectSession(taskKey: taskID)
            sessionEngine.endCurrentSession(markDismissedIfScheduled: true)
        }
        modelContext.delete(task)
        try? modelContext.save()
        SharedModelContainer.shared.save()
        FocusNudgeScheduler.shared.rescheduleFromStore()
        sessionEngine.evaluateAutoStartSchedule()
        WidgetSyncCoordinator.syncSnapshotFromStore()
        if let linkedEventID {
            Task { await GoogleCalendarService.deleteLinkedEvent(eventID: linkedEventID) }
        }
    }

    private func launchWorkTimer(for task: FocusTaskItem) {
        guard task.isWorkSession, let start = task.startTime else { return }
        let now = Date()
        let end = start.addingTimeInterval(TimeInterval(max(5, task.durationMinutes) * 60))
        guard start <= now && now < end else { return }

        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        sessionEngine.focusOnScheduledWorkBlock(
            taskID: task.id.uuidString,
            title: task.title,
            taskNotes: task.notes,
            startDate: start,
            endDate: end,
            requiresPhotoProof: task.isWorkSession && task.requiresPhotoProof,
            openTimerSheet: true
        )
    }

    private func launchAnytimeTimer(for task: FocusTaskItem) {
        guard task.startTime == nil else { return }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        sessionEngine.startAdHocSession(
            title: task.title,
            minutes: task.durationMinutes,
            taskID: task.id.uuidString,
            requiresPhotoProof: task.isWorkSession && task.requiresPhotoProof,
            taskNotes: task.notes
        )
        sessionEngine.shouldPresentTimerSheet = true
    }

    private func launchWorkTimer(for block: FocusBlockDisplayItem, isOptedIn: Bool) {
        guard calendarWorkMode.isWorkSession(block) else { return }
        let now = Date()
        guard block.startDate <= now && now < block.endDate else { return }

        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        sessionEngine.focusOnScheduledWorkBlock(
            taskID: block.id,
            title: block.title,
            taskNotes: block.notes,
            startDate: block.startDate,
            endDate: block.endDate,
            requiresPhotoProof: isOptedIn,
            openTimerSheet: true
        )
    }

    private func shiftWeek(by weeks: Int) {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        withAnimation(ProMotionSpring.glide) {
            if let shiftedAnchor = cal.date(byAdding: .day, value: weeks * 7, to: weekAnchorDate) {
                weekAnchorDate = shiftedAnchor
            }
            if let shiftedDay = cal.date(byAdding: .day, value: weeks * 7, to: selectedDate) {
                selectedDate = shiftedDay
            }
        }
        Task { await focusManager.syncAllSources() }
    }

    // MARK: - Formatting Helpers (ISO-8601)

    private func shortWeekdayLabel(_ date: Date) -> String {
        let f = DateFormatter()
        f.calendar = cal
        f.timeZone = TimeZone.current
        f.dateFormat = "EEE"
        return f.string(from: date)
    }

    private func dayNumberLabel(_ date: Date) -> String {
        let f = DateFormatter()
        f.calendar = cal
        f.timeZone = TimeZone.current
        f.dateFormat = "d"
        return f.string(from: date)
    }

    private func dayHeaderTitle(for date: Date) -> String {
        let f = DateFormatter()
        f.calendar = cal
        f.timeZone = TimeZone.current
        f.dateFormat = "EEEE, d MMM"
        if cal.isDateInToday(date) { return "TODAY • \(f.string(from: date).uppercased())" }
        if cal.isDateInTomorrow(date) { return "TOMORROW • \(f.string(from: date).uppercased())" }
        return f.string(from: date).uppercased()
    }

    private func dayShortTitle(for date: Date) -> String {
        if cal.isDateInToday(date) { return "Today" }
        if cal.isDateInTomorrow(date) { return "Tomorrow" }
        let f = DateFormatter()
        f.calendar = cal
        f.timeZone = TimeZone.current
        f.dateFormat = "EEE, d MMM"
        return f.string(from: date)
    }

    private func weekDayCardHeader(_ date: Date) -> String {
        let f = DateFormatter()
        f.calendar = cal
        f.timeZone = TimeZone.current
        f.dateFormat = "EEE d"
        return f.string(from: date)
    }

    private func formatScheduledHours(_ mins: Int) -> String {
        if mins < 60 { return "\(mins)m" }
        let hours = Double(mins) / 60.0
        if mins % 60 == 0 { return "\(mins / 60)h" }
        return String(format: "%.1fh", hours)
    }
}

// MARK: - Full-Width Crisp Focus Task Card Row (Left Accent Timeline + Visible Burst Check-Off)

private struct FocusTaskCardRow: View {
    let task: FocusTaskItem
    let isLiveNow: Bool
    let showPlayButton: Bool
    let proofRecord: PhotoProofTaskRecord?
    let onToggleComplete: () -> Void
    let onTapCard: () -> Void
    let onTogglePhotoProof: () -> Void
    let onPlayTimer: () -> Void
    let onTapReschedule: () -> Void

    @State private var burstTrigger: Int = 0
    @State private var pulseLiveDot: Bool = false

    private static let missedRed = Color(hex: "#EF4444")

    private var isScheduledWork: Bool {
        task.startTime != nil && task.isWorkSession
    }

    private var isPastEnd: Bool {
        guard let start = task.startTime else { return false }
        let end = start.addingTimeInterval(TimeInterval(max(5, task.durationMinutes) * 60))
        return end <= Date()
    }

    /// Missed Work session: past end time, never started, and 0 worked minutes.
    private var isMissedWork: Bool {
        isScheduledWork && !task.isCompleted && !isLiveNow && isPastEnd && !task.wasStarted && task.workedMinutes == 0
    }

    private var isCompletedWork: Bool {
        isScheduledWork && (task.isCompleted || (isPastEnd && (task.wasStarted || task.workedMinutes > 0)))
    }

    private var timelineAccent: Color {
        if isCompletedWork || task.isCompleted { return DailyOSTheme.emerald }
        if isLiveNow { return DailyOSTheme.emerald }
        if isMissedWork { return Self.missedRed }
        if isScheduledWork { return DailyOSTheme.skyGlow }
        return task.startTime != nil ? DailyOSTheme.indigoGlow : DailyOSTheme.indigoGlow
    }

    var body: some View {
        HStack(spacing: 11) {
            // Left Vertical Accent Timeline Bar
            Capsule()
                .fill(timelineAccent.opacity((isCompletedWork || task.isCompleted) ? 0.55 : 0.95))
                .frame(width: isMissedWork ? 3.5 : 3, height: 42)

            // Left Indicator: Scheduled Work tasks have NO manual checkbox; Regular & Anytime keep 1-tap check circle
            if isScheduledWork {
                ZStack {
                    Circle()
                        .fill(
                            isCompletedWork
                                ? DailyOSTheme.emerald
                                : (isMissedWork
                                   ? Self.missedRed.opacity(0.18)
                                   : (isLiveNow ? DailyOSTheme.emerald.opacity(0.18) : DailyOSTheme.skyGlow.opacity(0.15)))
                        )
                        .frame(width: 26, height: 26)
                        .overlay(
                            Circle()
                                .stroke(
                                    isCompletedWork
                                        ? DailyOSTheme.emerald
                                        : (isMissedWork
                                           ? Self.missedRed.opacity(0.65)
                                           : (isLiveNow ? DailyOSTheme.emerald : DailyOSTheme.skyGlow.opacity(0.50))),
                                    lineWidth: 1.8
                                )
                        )

                    Image(systemName: isCompletedWork ? "checkmark" : (isMissedWork ? "exclamationmark" : "bolt.fill"))
                        .font(.system(size: 11, weight: .black))
                        .foregroundStyle(isCompletedWork ? DailyOSTheme.canvas : (isMissedWork ? Self.missedRed : (isLiveNow ? DailyOSTheme.emerald : DailyOSTheme.solarAccent)))
                }
            } else {
                Button {
                    if !task.isCompleted { burstTrigger += 1 }
                    onToggleComplete()
                } label: {
                    ZStack {
                        CheckInBurstEffect(trigger: burstTrigger, color: DailyOSTheme.emerald)
                        Circle()
                            .fill(task.isCompleted ? DailyOSTheme.emerald : Color.clear)
                            .frame(width: 26, height: 26)
                            .overlay(
                                Circle()
                                    .stroke(
                                        task.isCompleted ? DailyOSTheme.emerald : Color.white.opacity(0.28),
                                        lineWidth: 2
                                    )
                            )
                        if task.isCompleted {
                            Image(systemName: "checkmark")
                                .font(.system(size: 12, weight: .black))
                                .foregroundStyle(DailyOSTheme.canvas)
                        }
                    }
                    .checkPopBounce(trigger: burstTrigger)
                }
                .buttonStyle(MidnightPressButtonStyle())
            }

            // Center: Bold Title + Time Pill + Mode Badge + Logged Time / Location / Proof
            Button(action: onTapCard) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        if isLiveNow && !isCompletedWork {
                            Circle()
                                .fill(DailyOSTheme.emerald)
                                .frame(width: 7, height: 7)
                                .scaleEffect(pulseLiveDot ? 1.28 : 0.85)
                                .opacity(pulseLiveDot ? 1.0 : 0.55)
                                .shadow(color: DailyOSTheme.emerald.opacity(0.85), radius: 4)
                                .onAppear {
                                    withAnimation(.easeInOut(duration: 1.1).repeatForever(autoreverses: true)) {
                                        pulseLiveDot = true
                                    }
                                }
                        }

                        Text(task.title)
                            .font(.system(size: 15, weight: .bold, design: .rounded))
                            .strikethrough(task.isCompleted && !isScheduledWork, color: Color.white.opacity(0.45))
                            .foregroundStyle((task.isCompleted && !isScheduledWork) ? Color.white.opacity(0.72) : Color.white)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                    }

                    HStack(spacing: 6) {
                        HStack(spacing: 4) {
                            Image(systemName: task.startTime != nil ? "clock" : "hourglass")
                                .font(.system(size: 10, weight: .bold))
                            Text(task.formattedTimeRangeAndDuration)
                                .font(.system(size: 11, weight: .semibold, design: .rounded))
                                .monospacedDigit()
                                .lineLimit(1)
                        }
                        .foregroundStyle((task.isCompleted && !isScheduledWork) ? DailyOSTheme.eyebrow : timelineAccent)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(
                            ((task.isCompleted && !isScheduledWork) ? DailyOSTheme.eyebrow : timelineAccent).opacity(isMissedWork ? 0.18 : 0.14),
                            in: Capsule()
                        )

                        if isCompletedWork {
                            Text("\(task.workedMinutes)m worked")
                                .font(.system(size: 10.5, weight: .bold, design: .rounded))
                                .monospacedDigit()
                                .foregroundStyle(DailyOSTheme.emerald)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(DailyOSTheme.emerald.opacity(0.16), in: Capsule())
                        } else if task.startTime != nil {
                            HStack(spacing: 3) {
                                if task.isWorkSession {
                                    Image(systemName: "bolt.fill")
                                        .font(.system(size: 8.5, weight: .black))
                                }
                                Text(task.isWorkSession ? "WORK" : "REG")
                                    .font(.system(size: 9.5, weight: .black, design: .rounded))
                                    .tracking(0.5)
                            }
                            .foregroundStyle(task.isWorkSession ? Color(hex: "#F59E0B") : DailyOSTheme.eyebrow)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3.5)
                            .background(
                                task.isWorkSession ? Color(hex: "#F59E0B").opacity(0.16) : DailyOSTheme.inputSurface,
                                in: Capsule()
                            )
                            .overlay(
                                Capsule().stroke(
                                    task.isWorkSession ? Color(hex: "#F59E0B").opacity(0.45) : DailyOSTheme.hairline,
                                    lineWidth: 0.8
                                )
                            )
                        }

                        if !task.trimmedLocation.isEmpty && !isMissedWork {
                            HStack(spacing: 4) {
                                Image(systemName: "mappin.and.ellipse")
                                    .font(.system(size: 10, weight: .bold))
                                Text(task.trimmedLocation)
                                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                                    .lineLimit(1)
                            }
                            .foregroundStyle(Color.white.opacity(task.isCompleted ? 0.45 : 0.82))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(DailyOSTheme.inputSurface, in: Capsule())
                            .overlay(Capsule().stroke(DailyOSTheme.hairline, lineWidth: 1))
                        }

                        if task.isWorkSession && task.requiresPhotoProof && !isMissedWork {
                            PhotoProofStatusBadge(record: proofRecord)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            // Right Controls: Red RESCHEDULE Pill if Missed Work; otherwise Work-Only Camera Toggle (+ Play on Anytime)
            if isMissedWork {
                Button(action: onTapReschedule) {
                    Text("RESCHEDULE")
                        .font(.system(size: 10, weight: .black, design: .rounded))
                        .tracking(0.5)
                        .foregroundStyle(Color.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(Self.missedRed, in: Capsule())
                }
                .buttonStyle(MidnightPressButtonStyle())
            } else {
                HStack(spacing: 7) {
                    if task.isWorkSession {
                        Button(action: onTogglePhotoProof) {
                            Image(systemName: task.requiresPhotoProof ? "camera.fill" : "camera")
                                .font(.system(size: 12, weight: .semibold))
                                .symbolEffect(.bounce, value: task.requiresPhotoProof)
                                .foregroundStyle(task.requiresPhotoProof ? DailyOSTheme.emerald : DailyOSTheme.eyebrow)
                                .frame(width: 32, height: 32)
                                .background(
                                    task.requiresPhotoProof ? DailyOSTheme.emerald.opacity(0.16) : DailyOSTheme.inputSurface,
                                    in: Circle()
                                )
                                .overlay(
                                    Circle().stroke(
                                        task.requiresPhotoProof ? DailyOSTheme.emerald.opacity(0.45) : DailyOSTheme.hairline,
                                        lineWidth: 1
                                    )
                                )
                        }
                        .buttonStyle(MidnightPressButtonStyle())
                        .accessibilityLabel(task.requiresPhotoProof ? "Disable Photo Proof" : "Enable Photo Proof")
                    }

                    if showPlayButton {
                        Button(action: onPlayTimer) {
                            Image(systemName: isLiveNow ? "waveform" : "play.fill")
                                .font(.system(size: 12, weight: .bold))
                                .foregroundStyle(task.isCompleted ? DailyOSTheme.eyebrow : (isLiveNow ? DailyOSTheme.emerald : DailyOSTheme.skyGlow))
                                .frame(width: 34, height: 34)
                                .background(
                                    (task.isCompleted
                                     ? DailyOSTheme.inputSurface
                                     : (isLiveNow ? DailyOSTheme.emerald.opacity(0.18) : DailyOSTheme.skyGlow.opacity(0.16))),
                                    in: Circle()
                                )
                                .overlay(
                                    Circle().stroke(
                                        task.isCompleted
                                        ? DailyOSTheme.hairline
                                        : (isLiveNow ? DailyOSTheme.emerald.opacity(0.5) : DailyOSTheme.skyGlow.opacity(0.35)),
                                        lineWidth: 1
                                    )
                                )
                        }
                        .buttonStyle(MidnightPressButtonStyle())
                    }
                }
            }
        }
        .padding(14)
        .ambientCard(
            accent: isLiveNow
                ? DailyOSTheme.emerald
                : (isCompletedWork || task.isCompleted ? DailyOSTheme.emerald : (isMissedWork ? Self.missedRed : (isScheduledWork ? DailyOSTheme.skyGlow : nil))),
            cornerRadius: 18,
            washOpacity: isLiveNow ? 0.12 : (isMissedWork ? 0.12 : (isScheduledWork ? 0.08 : 0.05))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(isMissedWork ? Self.missedRed.opacity(0.45) : Color.clear, lineWidth: 1.2)
        )
        .opacity((task.isCompleted && !isScheduledWork) ? 0.52 : 1.0)
    }
}

private struct PhotoProofStatusBadge: View {
    let record: PhotoProofTaskRecord?

    var body: some View {
        let status = record?.lastStatus ?? .armed
        let label: String = {
            switch status {
            case .verified: return "Verified"
            case .missed: return "Missed"
            case .armed: return "Proof Armed"
            }
        }()
        let tint: Color = {
            switch status {
            case .verified: return DailyOSTheme.emerald
            case .missed: return Color(hex: "#FF6B6B")
            case .armed: return DailyOSTheme.indigoGlow
            }
        }()

        Text(label)
            .font(.system(size: 10, weight: .bold, design: .rounded))
            .foregroundStyle(tint)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(tint.opacity(0.14), in: Capsule())
    }
}

// MARK: - Native Checkable Synced Calendar / Google Tasks Row

private struct SyncedFocusBlockRow: View {
    let block: FocusBlockDisplayItem
    let isCurrent: Bool
    let isCompleted: Bool
    let isWorkSession: Bool
    let workedMinutes: Int
    let wasStarted: Bool
    let isPhotoProofEnabled: Bool
    let proofRecord: PhotoProofTaskRecord?
    let onToggleComplete: () -> Void
    let onTapCard: () -> Void
    let onTogglePhotoProof: () -> Void

    @State private var burstTrigger: Int = 0
    @State private var pulseLiveDot: Bool = false

    private static let missedRed = Color(hex: "#EF4444")

    private var isMissedWork: Bool {
        isWorkSession && !isCompleted && !isCurrent && block.endDate <= Date() && !wasStarted && workedMinutes == 0
    }

    private var isCompletedWork: Bool {
        isWorkSession && (isCompleted || (block.endDate <= Date() && (wasStarted || workedMinutes > 0)))
    }

    private var sourceColor: Color {
        if isCompletedWork || isCompleted { return DailyOSTheme.emerald }
        if isCurrent { return DailyOSTheme.emerald }
        if isMissedWork { return Self.missedRed }
        if isWorkSession { return DailyOSTheme.skyGlow }
        switch block.source {
        case .googleCalendar: return DailyOSTheme.indigoGlow
        case .googleTasks: return DailyOSTheme.indigoGlow
        case .appleCalendar: return DailyOSTheme.periwinkle
        case .local: return Color(hex: "#2DD4BF")
        }
    }

    private var compactSourceTag: String {
        switch block.source {
        case .googleCalendar: return "Google"
        case .googleTasks: return "Tasks"
        case .appleCalendar: return "Apple"
        case .local: return "Focus"
        }
    }

    var body: some View {
        HStack(spacing: 11) {
            Capsule()
                .fill(sourceColor.opacity((isCompleted && !isWorkSession) ? 0.50 : 0.95))
                .frame(width: isMissedWork ? 3.5 : 3, height: 42)

            // Work calendar events have NO manual checkbox; Regular calendar events have optional 1-tap check circle
            if isWorkSession {
                ZStack {
                    Circle()
                        .fill(
                            isCompletedWork
                                ? DailyOSTheme.emerald
                                : (isMissedWork
                                   ? Self.missedRed.opacity(0.18)
                                   : (isCurrent ? DailyOSTheme.emerald.opacity(0.18) : DailyOSTheme.skyGlow.opacity(0.15)))
                        )
                        .frame(width: 26, height: 26)
                        .overlay(
                            Circle()
                                .stroke(
                                    isCompletedWork
                                        ? DailyOSTheme.emerald
                                        : (isMissedWork ? Self.missedRed.opacity(0.65) : (isCurrent ? DailyOSTheme.emerald : DailyOSTheme.skyGlow.opacity(0.50))),
                                    lineWidth: 1.8
                                )
                        )

                    Image(systemName: isCompletedWork ? "checkmark" : (isMissedWork ? "exclamationmark" : "bolt.fill"))
                        .font(.system(size: 11, weight: .black))
                        .foregroundStyle(isCompletedWork ? DailyOSTheme.canvas : (isMissedWork ? Self.missedRed : (isCurrent ? DailyOSTheme.emerald : DailyOSTheme.solarAccent)))
                }
            } else {
                Button {
                    if !isCompleted { burstTrigger += 1 }
                    onToggleComplete()
                } label: {
                    ZStack {
                        CheckInBurstEffect(trigger: burstTrigger, color: DailyOSTheme.emerald)
                        Circle()
                            .fill(isCompleted ? DailyOSTheme.emerald : Color.clear)
                            .frame(width: 26, height: 26)
                            .overlay(
                                Circle()
                                    .stroke(isCompleted ? DailyOSTheme.emerald : Color.white.opacity(0.28), lineWidth: 2)
                            )
                        if isCompleted {
                            Image(systemName: "checkmark")
                                .font(.system(size: 12, weight: .black))
                                .foregroundStyle(DailyOSTheme.canvas)
                        }
                    }
                    .checkPopBounce(trigger: burstTrigger)
                }
                .buttonStyle(MidnightPressButtonStyle())
            }

            Button(action: onTapCard) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        if isCurrent && !isCompletedWork {
                            Circle()
                                .fill(DailyOSTheme.emerald)
                                .frame(width: 7, height: 7)
                                .scaleEffect(pulseLiveDot ? 1.28 : 0.85)
                                .opacity(pulseLiveDot ? 1.0 : 0.55)
                                .shadow(color: DailyOSTheme.emerald.opacity(0.85), radius: 4)
                                .onAppear {
                                    withAnimation(.easeInOut(duration: 1.1).repeatForever(autoreverses: true)) {
                                        pulseLiveDot = true
                                    }
                                }
                        }

                        Text(block.title)
                            .font(.system(size: 15, weight: .bold, design: .rounded))
                            .strikethrough(isCompleted && !isWorkSession, color: Color.white.opacity(0.45))
                            .foregroundStyle((isCompleted && !isWorkSession) ? Color.white.opacity(0.72) : Color.white)
                            .lineLimit(2)
                    }

                    HStack(spacing: 6) {
                        HStack(spacing: 4) {
                            Image(systemName: "clock")
                                .font(.system(size: 10, weight: .bold))
                            Text(block.formattedTimeAndDuration)
                                .font(.system(size: 11, weight: .semibold, design: .rounded))
                                .monospacedDigit()
                                .lineLimit(1)
                        }
                        .foregroundStyle((isCompleted && !isWorkSession) ? DailyOSTheme.eyebrow : sourceColor)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(
                            ((isCompleted && !isWorkSession) ? DailyOSTheme.eyebrow : sourceColor).opacity(isMissedWork ? 0.18 : 0.14),
                            in: Capsule()
                        )

                        if isCompletedWork {
                            Text("\(workedMinutes)m worked")
                                .font(.system(size: 10.5, weight: .bold, design: .rounded))
                                .monospacedDigit()
                                .foregroundStyle(DailyOSTheme.emerald)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(DailyOSTheme.emerald.opacity(0.16), in: Capsule())
                        } else if isMissedWork {
                            Text("MISSED")
                                .font(.system(size: 9.5, weight: .black, design: .rounded))
                                .tracking(0.5)
                                .foregroundStyle(Self.missedRed)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3.5)
                                .background(Self.missedRed.opacity(0.18), in: Capsule())
                        } else {
                            HStack(spacing: 3) {
                                if isWorkSession {
                                    Image(systemName: "bolt.fill")
                                        .font(.system(size: 8.5, weight: .black))
                                }
                                Text(isWorkSession ? "WORK" : "REG")
                                    .font(.system(size: 9.5, weight: .black, design: .rounded))
                                    .tracking(0.5)
                            }
                            .foregroundStyle(isWorkSession ? Color(hex: "#F59E0B") : DailyOSTheme.eyebrow)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3.5)
                            .background(
                                isWorkSession ? Color(hex: "#F59E0B").opacity(0.16) : DailyOSTheme.inputSurface,
                                in: Capsule()
                            )
                            .overlay(
                                Capsule().stroke(
                                    isWorkSession ? Color(hex: "#F59E0B").opacity(0.45) : DailyOSTheme.hairline,
                                    lineWidth: 0.8
                                )
                            )
                        }

                        Text(compactSourceTag)
                            .font(.system(size: 10, weight: .bold, design: .rounded))
                            .foregroundStyle(DailyOSTheme.eyebrow)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(DailyOSTheme.inputSurface, in: Capsule())
                            .overlay(Capsule().stroke(DailyOSTheme.hairline, lineWidth: 1))

                        if isPhotoProofEnabled && isWorkSession {
                            PhotoProofStatusBadge(record: proofRecord)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            // Camera Proof Toggle shown only for Work sessions
            if isWorkSession {
                Button(action: onTogglePhotoProof) {
                    Image(systemName: isPhotoProofEnabled ? "camera.fill" : "camera")
                        .font(.system(size: 12, weight: .semibold))
                        .symbolEffect(.bounce, value: isPhotoProofEnabled)
                        .foregroundStyle(isPhotoProofEnabled ? DailyOSTheme.emerald : DailyOSTheme.eyebrow)
                        .frame(width: 32, height: 32)
                        .background(
                            isPhotoProofEnabled ? DailyOSTheme.emerald.opacity(0.16) : DailyOSTheme.inputSurface,
                            in: Circle()
                        )
                        .overlay(
                            Circle().stroke(
                                isPhotoProofEnabled ? DailyOSTheme.emerald.opacity(0.45) : DailyOSTheme.hairline,
                                lineWidth: 1
                            )
                        )
                }
                .buttonStyle(MidnightPressButtonStyle())
            }
        }
        .padding(14)
        .ambientCard(
            accent: isCurrent ? DailyOSTheme.emerald : (isCompletedWork || isCompleted ? DailyOSTheme.emerald : (isMissedWork ? Self.missedRed : (isWorkSession ? DailyOSTheme.skyGlow : nil))),
            cornerRadius: 18,
            washOpacity: isCurrent ? 0.12 : (isMissedWork ? 0.12 : (isWorkSession ? 0.08 : 0.05))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(isMissedWork ? Self.missedRed.opacity(0.45) : Color.clear, lineWidth: 1.2)
        )
        .opacity((isCompleted && !isWorkSession) ? 0.52 : 1.0)
    }
}

// MARK: - Work Session Active Timer Sheet (Single Dynamic Start/Pause/Resume + Finish Early With Mandatory Reason)

// MARK: - Isolated Dual-Timer Top Strip (Observes TickBus Only — Zero Card List / ContextMenu Flicker!)

private struct ActiveDualTimerStripView: View {
    @ObservedObject private var tickBus = FocusTimerTickBus.shared
    let sessions: [FocusAutoSessionEngine.ActiveFocusSession]
    let onSelect: (String) -> Void

    var body: some View {
        let now = tickBus.now
        HStack(spacing: 8) {
            ForEach(sessions.prefix(3)) { session in
                let isWorking = session.isTrackingDeepWork
                let dotColor = isWorking ? DailyOSTheme.emerald : Color(hex: "#F59E0B")
                let remainingText = FocusAutoSessionEngine.shared.formattedShortRemaining(for: session, at: now)

                Button {
                    onSelect(session.taskKey)
                } label: {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(dotColor)
                            .frame(width: 7, height: 7)
                        Text(session.title)
                            .font(.system(size: 12, weight: .bold, design: .rounded))
                            .foregroundStyle(Color.white)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .layoutPriority(0)
                        Text("· \(remainingText)")
                            .font(.system(size: 11.5, weight: .bold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(dotColor)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .layoutPriority(1)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 9)
                    .background(DailyOSTheme.inputSurface, in: Capsule())
                    .overlay(Capsule().stroke(dotColor.opacity(0.35), lineWidth: 1))
                }
                .buttonStyle(MidnightPressButtonStyle())
            }
        }
    }
}

struct FocusActiveTimerSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var sessionEngine = FocusAutoSessionEngine.shared
    @ObservedObject private var tickBus = FocusTimerTickBus.shared

    @State private var celebrationBounceTrigger: Int = 0
    @State private var showingFinishEarlySheet: Bool = false
    @Namespace private var dualTimerSwitchNS
    private let presets: [Int] = [15, 25, 45, 60, 90]

    private static let amber = Color(hex: "#F59E0B")

    private var ringAccent: Color {
        if case .completed = sessionEngine.completionOverlay {
            return DailyOSTheme.emerald
        }
        if !sessionEngine.hasLiveSession { return DailyOSTheme.skyGlow }
        return sessionEngine.isTrackingDeepWork ? DailyOSTheme.emerald : Self.amber
    }

    /// Single fixed-position dynamic button spec:
    /// - State 1 (Not yet started): Yellow `Start` (`play.fill`)
    /// - State 2 (Actively working): Yellow `Pause` (`pause.fill`)
    /// - State 3 (Paused mid-task): Green `Resume` (`play.fill`)
    private var primaryButtonConfig: (title: String, icon: String, color: Color) {
        if !sessionEngine.hasLiveSession {
            return ("Start", "play.fill", DailyOSTheme.skyGlow)
        }
        if !sessionEngine.hasUserStarted {
            return ("Start", "play.fill", Self.amber)
        }
        if sessionEngine.isTrackingDeepWork {
            return ("Pause", "pause.fill", Self.amber)
        }
        return ("Resume", "play.fill", DailyOSTheme.emerald)
    }

    var body: some View {
        let now = tickBus.now
        let orderedSessions = sessionEngine.orderedActiveSessions
        ZStack {
            DailyOSTheme.canvas.ignoresSafeArea()

            RadialGradient(
                colors: [ringAccent.opacity(0.15), Color.clear],
                center: .center,
                startRadius: 40,
                endRadius: 275
            )
            .ignoresSafeArea()

            VStack(spacing: 0) {
                // Top Header: Dismiss Left + Centered Time Window + Balanced Right Spacer
                HStack {
                    FrostedCircleButton(icon: "chevron.down", size: 40) {
                        sessionEngine.dismissCompletionOverlay()
                        sessionEngine.shouldPresentTimerSheet = false
                        dismiss()
                    }

                    Spacer()

                    Text(sessionEngine.sessionTimeWindowLabel)
                        .font(.system(size: 11.5, weight: .bold, design: .rounded))
                        .tracking(1.3)
                        .textCase(.uppercase)
                        .monospacedDigit()
                        .foregroundStyle(DailyOSTheme.eyebrow)

                    Spacer()

                    Color.clear.frame(width: 40, height: 40)
                }
                .padding(.horizontal, 20)
                .padding(.top, 14)

                // Compact Dual-Timer Switcher Strip (Pinned at Top ONLY when 2+ Overlapping Sessions Are Active)
                if orderedSessions.count >= 2 && sessionEngine.completionOverlay == .none {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(orderedSessions) { session in
                                let isSelected = session.taskKey == sessionEngine.activeSession?.taskKey
                                let dotColor = session.isTrackingDeepWork ? DailyOSTheme.emerald : Self.amber
                                let remainingText = sessionEngine.formattedShortRemaining(for: session, at: now)

                                Button {
                                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                    withAnimation(ProMotionSpring.glide) {
                                        sessionEngine.selectSession(taskKey: session.taskKey)
                                    }
                                } label: {
                                    HStack(spacing: 6) {
                                        Circle()
                                            .fill(dotColor)
                                            .frame(width: 7, height: 7)
                                        Text(session.title)
                                            .font(.system(size: 12.5, weight: .bold, design: .rounded))
                                            .foregroundStyle(isSelected ? Color.white : Color.white.opacity(0.68))
                                            .lineLimit(1)
                                            .frame(maxWidth: 112, alignment: .leading)
                                        Text("· \(remainingText)")
                                            .font(.system(size: 12, weight: .bold, design: .rounded))
                                            .monospacedDigit()
                                            .foregroundStyle(isSelected ? dotColor : DailyOSTheme.eyebrow)
                                            .fixedSize(horizontal: true, vertical: false)
                                    }
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 8)
                                    .background {
                                        if isSelected {
                                            Capsule()
                                                .fill(dotColor.opacity(0.16))
                                                .overlay(Capsule().stroke(dotColor.opacity(0.55), lineWidth: 1.2))
                                                .matchedGeometryEffect(id: "activeTimerSwitchPill", in: dualTimerSwitchNS)
                                        } else {
                                            Capsule()
                                                .fill(DailyOSTheme.inputSurface)
                                                .overlay(Capsule().stroke(DailyOSTheme.hairline, lineWidth: 1))
                                        }
                                    }
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, 20)
                    }
                    .padding(.top, 12)
                }

                Spacer()

                // Main Centerpiece: Honest End-of-Block Summary OR Glowing Elapsed-of-Total Ring
                switch sessionEngine.completionOverlay {
                case .completed(let workedMins, let totalMins, let completedTitle, let nextUp):
                    let didTrackWork = workedMins > 0
                    let summaryTint = didTrackWork ? DailyOSTheme.emerald : DailyOSTheme.eyebrow
                    VStack(spacing: 18) {
                        ZStack {
                            OrganicBreathingAura(color: summaryTint, diameter: 250)
                            Circle()
                                .fill(summaryTint.opacity(0.18))
                                .frame(width: 112, height: 112)
                                .overlay(Circle().stroke(summaryTint, lineWidth: 3))
                            Image(systemName: didTrackWork ? "checkmark" : "clock")
                                .font(.system(size: 44, weight: .black))
                                .symbolEffect(.bounce.up, value: celebrationBounceTrigger)
                                .foregroundStyle(summaryTint)
                        }

                        VStack(spacing: 6) {
                            Text(didTrackWork ? "Good Job!" : "Session Ended")
                                .font(.system(size: 30, weight: .black, design: .rounded))
                                .foregroundStyle(Color.white)

                            Text(didTrackWork
                                 ? "\(workedMins) / \(totalMins) min worked"
                                 : "0 / \(totalMins) min tracked")
                                .font(.system(size: 17, weight: .bold, design: .rounded))
                                .monospacedDigit()
                                .foregroundStyle(summaryTint)

                            Text(didTrackWork ? "Completed \(completedTitle)" : completedTitle)
                                .font(.system(size: 14, weight: .medium, design: .rounded))
                                .foregroundStyle(DailyOSTheme.eyebrow)
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 28)
                        }

                        VStack(spacing: 4) {
                            Text(nextUp.headline)
                                .font(.system(size: 15, weight: .bold, design: .rounded))
                                .foregroundStyle(nextUp.isAllClear ? DailyOSTheme.emerald : Color.white)
                                .multilineTextAlignment(.center)
                            Text(nextUp.subtitle)
                                .font(.system(size: 12, weight: .medium, design: .rounded))
                                .foregroundStyle(DailyOSTheme.eyebrow)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 14)
                        .ambientCard(
                            accent: nextUp.isAllClear ? DailyOSTheme.emerald : DailyOSTheme.indigoGlow,
                            cornerRadius: 18,
                            washOpacity: 0.10
                        )
                        .padding(.horizontal, 28)
                        .padding(.top, 4)

                        Button {
                            sessionEngine.dismissCompletionOverlay()
                            sessionEngine.shouldPresentTimerSheet = false
                            dismiss()
                        } label: {
                            Text("Close")
                                .font(.system(size: 16, weight: .bold, design: .rounded))
                                .foregroundStyle(didTrackWork ? Color.black : Color.white)
                                .frame(width: 180, height: 48)
                                .background(didTrackWork ? DailyOSTheme.emerald : DailyOSTheme.buttonSurface, in: Capsule())
                                .overlay(Capsule().stroke(didTrackWork ? Color.clear : DailyOSTheme.buttonStroke, lineWidth: 1))
                        }
                        .buttonStyle(MidnightPressButtonStyle())
                        .padding(.top, 8)
                    }
                    .onAppear {
                        celebrationBounceTrigger += 1
                    }
                    .transition(.scale(scale: 0.94).combined(with: .opacity))

                case .none:
                    VStack(spacing: 18) {
                        ZStack {
                            OrganicBreathingAura(color: ringAccent, diameter: 318)
                            AmbientBloomRing(
                                progress: sessionEngine.hasLiveSession ? sessionEngine.elapsedProgressFraction : 0.0,
                                color: ringAccent,
                                lineWidth: 14,
                                diameter: 268
                            )

                            VStack(spacing: 8) {
                                Text(sessionEngine.sessionTitle)
                                    .font(.system(size: 15, weight: .bold, design: .rounded))
                                    .foregroundStyle(Color.white.opacity(0.88))
                                    .lineLimit(1)
                                    .frame(maxWidth: 190)

                                Text(sessionEngine.formattedElapsedOfTotal)
                                    .font(.system(size: sessionEngine.formattedElapsedOfTotal.count > 11 ? 30 : 38, weight: .bold, design: .rounded))
                                    .monospacedDigit()
                                    .foregroundStyle(Color.white)
                                    .contentTransition(.numericText())
                                    .animation(.easeInOut(duration: 0.2), value: sessionEngine.formattedElapsedOfTotal)
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.78)
                                    .frame(maxWidth: 215)

                                if sessionEngine.hasLiveSession {
                                    let isWorking = sessionEngine.isTrackingDeepWork
                                    let pillTint = isWorking ? DailyOSTheme.emerald : Self.amber
                                    HStack(spacing: 5) {
                                        Circle()
                                            .fill(isWorking ? DailyOSTheme.emerald : Color.clear)
                                            .overlay(Circle().stroke(pillTint, lineWidth: 1.5))
                                            .frame(width: 7, height: 7)
                                        Text(isWorking
                                             ? "WORKING • \(sessionEngine.activeMinutesLoggedForSession)m worked"
                                             : "PAUSED • \(sessionEngine.activeMinutesLoggedForSession)m worked")
                                            .font(.system(size: 11, weight: .black, design: .rounded))
                                            .monospacedDigit()
                                            .contentTransition(.numericText())
                                            .foregroundStyle(pillTint)
                                    }
                                    .padding(.horizontal, 11)
                                    .padding(.vertical, 5)
                                    .background(pillTint.opacity(0.16), in: Capsule())
                                }
                            }
                        }

                        if sessionEngine.hasLiveSession && sessionEngine.isPhotoProofArmedForCurrentSession {
                            HStack(spacing: 6) {
                                Image(systemName: "camera.fill")
                                    .font(.system(size: 11, weight: .semibold))
                                Text("Photo check-in armed")
                                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                            }
                            .foregroundStyle(DailyOSTheme.eyebrow)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(DailyOSTheme.inputSurface, in: Capsule())
                            .overlay(Capsule().stroke(DailyOSTheme.hairline, lineWidth: 1))
                        }

                        if !sessionEngine.hasLiveSession {
                            VStack(spacing: 14) {
                                HStack(spacing: 8) {
                                    ForEach(presets, id: \.self) { mins in
                                        let selected = sessionEngine.adHocDurationMinutes == mins
                                        Button {
                                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                            sessionEngine.adHocDurationMinutes = mins
                                        } label: {
                                            Text("\(mins)m")
                                                .font(.system(size: 13, weight: .bold, design: .rounded))
                                                .monospacedDigit()
                                                .foregroundStyle(selected ? Color.black : Color.white.opacity(0.84))
                                                .padding(.horizontal, 14)
                                                .padding(.vertical, 9)
                                                .background(selected ? DailyOSTheme.skyGlow : DailyOSTheme.buttonSurface, in: Capsule())
                                        }
                                        .buttonStyle(MidnightPressButtonStyle())
                                    }
                                }

                                Button {
                                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                    withAnimation(ProMotionSpring.glide) {
                                        sessionEngine.adHocRequiresPhotoProof.toggle()
                                    }
                                    if sessionEngine.adHocRequiresPhotoProof {
                                        PhotoProofScheduler.shared.ensureNotificationAuthorization()
                                    }
                                } label: {
                                    HStack(spacing: 8) {
                                        Image(systemName: sessionEngine.adHocRequiresPhotoProof ? "camera.fill" : "camera")
                                            .font(.system(size: 13, weight: .semibold))
                                            .symbolEffect(.bounce, value: sessionEngine.adHocRequiresPhotoProof)
                                        Text(sessionEngine.adHocRequiresPhotoProof ? "Photo Proof: ON" : "Photo Proof: OFF")
                                            .font(.system(size: 12.5, weight: .bold, design: .rounded))
                                    }
                                    .foregroundStyle(sessionEngine.adHocRequiresPhotoProof ? DailyOSTheme.emerald : DailyOSTheme.eyebrow)
                                    .padding(.horizontal, 16)
                                    .frame(height: 36)
                                    .background(
                                        sessionEngine.adHocRequiresPhotoProof ? DailyOSTheme.emerald.opacity(0.15) : DailyOSTheme.buttonSurface,
                                        in: Capsule()
                                    )
                                    .overlay(
                                        Capsule().stroke(
                                            sessionEngine.adHocRequiresPhotoProof ? DailyOSTheme.emerald.opacity(0.55) : DailyOSTheme.buttonStroke,
                                            lineWidth: 1
                                        )
                                    )
                                }
                                .buttonStyle(MidnightPressButtonStyle())
                            }
                        }
                    }
                }

                Spacer()

                // Single Dynamic Button in One Fixed Spot (Start / Pause / Resume) + Subtle Finish Early Below
                if sessionEngine.completionOverlay == .none {
                    let btn = primaryButtonConfig
                    VStack(spacing: 16) {
                        Button {
                            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                            withAnimation(ProMotionSpring.pop) {
                                sessionEngine.handlePrimaryStartPauseResume()
                            }
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: btn.icon)
                                    .font(.system(size: 17, weight: .bold))
                                Text(btn.title)
                                    .font(.system(size: 18, weight: .bold, design: .rounded))
                            }
                            .foregroundStyle(Color.black)
                            .frame(width: 220, height: 56)
                            .background(btn.color, in: Capsule())
                            .shadow(color: btn.color.opacity(0.40), radius: 16)
                        }
                        .buttonStyle(MidnightPressButtonStyle())

                        if sessionEngine.hasLiveSession {
                            Button {
                                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                showingFinishEarlySheet = true
                            } label: {
                                Text("Finish Early")
                                    .font(.system(size: 13, weight: .semibold, design: .rounded))
                                    .foregroundStyle(DailyOSTheme.eyebrow)
                                    .padding(.horizontal, 16)
                                    .padding(.vertical, 8)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.bottom, 38)
                }
            }
        }
        .preferredColorScheme(.dark)
        .onAppear {
            AlarmAudioManager.shared.setFocusTimerSheetOpen(true)
        }
        .onDisappear {
            AlarmAudioManager.shared.setFocusTimerSheetOpen(false)
        }
        .animation(ProMotionSpring.glide, value: sessionEngine.completionOverlay)
        .animation(ProMotionSpring.glide, value: sessionEngine.isTrackingDeepWork)
        .sheet(isPresented: $showingFinishEarlySheet) {
            FinishEarlyReasonSheet(
                sessionTitle: sessionEngine.sessionTitle,
                workedMinutes: sessionEngine.activeMinutesLoggedForSession,
                onConfirm: { reason in
                    let targetKey = sessionEngine.activeSession?.taskKey
                    sessionEngine.finishEarly(reason: reason, taskKey: targetKey)
                    showingFinishEarlySheet = false
                    if sessionEngine.activeSessions.isEmpty {
                        dismiss()
                    }
                }
            )
            .presentationDetents([.medium])
        }
    }
}

// MARK: - Mandatory Reason Sheet for "Finish Early"

private struct FinishEarlyReasonSheet: View {
    @Environment(\.dismiss) private var dismiss
    let sessionTitle: String
    let workedMinutes: Int
    let onConfirm: (String) -> Void

    @State private var reasonText: String = ""

    private var canConfirm: Bool {
        !reasonText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        ZStack {
            DailyOSTheme.canvas.ignoresSafeArea()

            VStack(alignment: .leading, spacing: 18) {
                HStack {
                    FrostedCircleButton(icon: "xmark", size: 34) { dismiss() }
                    Spacer()
                    Text("Finish Early")
                        .font(.system(size: 16, weight: .bold, design: .rounded))
                        .foregroundStyle(Color.white)
                    Spacer()
                    Color.clear.frame(width: 34, height: 34)
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text(sessionTitle)
                        .font(.system(size: 17, weight: .bold, design: .rounded))
                        .foregroundStyle(Color.white)
                    Text("\(workedMinutes)m worked logged")
                        .font(.system(size: 12, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(DailyOSTheme.emerald)
                }

                VStack(alignment: .leading, spacing: 8) {
                    Text("Why are you finishing early?")
                        .font(.system(size: 13, weight: .semibold, design: .rounded))
                        .foregroundStyle(DailyOSTheme.eyebrow)

                    TextField(
                        "",
                        text: $reasonText,
                        prompt: Text("Type your reason...").foregroundStyle(Color.white.opacity(0.30)),
                        axis: .vertical
                    )
                    .lineLimit(3...5)
                    .font(.system(size: 15, weight: .medium, design: .rounded))
                    .foregroundStyle(Color.white)
                    .padding(14)
                    .background(DailyOSTheme.inputSurface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(DailyOSTheme.hairline, lineWidth: 1))
                }

                Spacer(minLength: 0)

                Button {
                    guard canConfirm else { return }
                    onConfirm(reasonText)
                } label: {
                    Text("Confirm Finish Early")
                        .font(.system(size: 15, weight: .bold, design: .rounded))
                        .foregroundStyle(canConfirm ? Color.black : DailyOSTheme.eyebrow)
                        .frame(maxWidth: .infinity)
                        .frame(height: 50)
                        .background(canConfirm ? DailyOSTheme.emerald : DailyOSTheme.inputSurface, in: Capsule())
                        .overlay(Capsule().stroke(canConfirm ? Color.clear : DailyOSTheme.hairline, lineWidth: 1))
                }
                .buttonStyle(MidnightPressButtonStyle())
                .disabled(!canConfirm)
            }
            .padding(20)
        }
        .preferredColorScheme(.dark)
    }
}

// MARK: - Non-Dismissible Full-Screen Task Check-In Alarm + Live Photo Proof Modal

struct FocusTaskAlarmFullScreenView: View {
    @ObservedObject private var focusManager = FocusAccountabilityManager.shared
    @ObservedObject private var audioManager = AlarmAudioManager.shared
    @ObservedObject private var volumeController = SystemVolumeController.shared
    @StateObject private var cameraVM = LivePhotoCaptureViewModel()

    var body: some View {
        ZStack {
            LinearGradient(
                colors: focusManager.isEvasionPenaltyActive
                    ? [Color(red: 0.40, green: 0.02, blue: 0.05), Color(red: 0.16, green: 0.01, blue: 0.02), DailyOSTheme.canvas]
                    : [Color(red: 0.12, green: 0.05, blue: 0.02), Color(red: 0.08, green: 0.04, blue: 0.12), DailyOSTheme.canvas],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            .ignoresSafeArea()

            if !focusManager.isCapturingPhotoProof {
                alarmRingingStageView
            } else {
                liveCameraProofStageView
            }
        }
        .preferredColorScheme(.dark)
        .interactiveDismissDisabled(true)
        .onAppear {
            volumeController.ensureMountedInKeyWindow()
        }
    }

    private var alarmRingingStageView: some View {
        VStack(spacing: 20) {
            HStack(spacing: 8) {
                Image(systemName: focusManager.isEvasionPenaltyActive ? "exclamationmark.shield.fill" : "speaker.wave.3.fill")
                    .foregroundStyle(focusManager.isEvasionPenaltyActive ? Color.red : Color.orange)
                Text(focusManager.isEvasionPenaltyActive
                     ? "EVASION PENALTY • 0% → 22% IN 10s"
                     : "TASK CHECK-IN ALARM • 1% → 22% IN 2m")
                    .font(.caption.weight(.black))
                    .foregroundStyle(Color.white)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background((focusManager.isEvasionPenaltyActive ? Color.red : Color.orange).opacity(0.28), in: Capsule())
            .overlay(Capsule().stroke(focusManager.isEvasionPenaltyActive ? Color.red : Color.orange, lineWidth: 1.5))
            .padding(.top, 16)

            Spacer()

            VStack(spacing: 8) {
                Text(focusManager.activeAlarmSource.uppercased())
                    .font(.caption.weight(.bold))
                    .foregroundStyle(DailyOSTheme.skyGlow)

                Text(focusManager.activeAlarmTitle.isEmpty ? "Scheduled Focus Task" : focusManager.activeAlarmTitle)
                    .font(.title.weight(.black))
                    .multilineTextAlignment(.center)
                    .foregroundStyle(Color.white)

                if !focusManager.activeAlarmNotes.isEmpty {
                    Text(focusManager.activeAlarmNotes)
                        .font(.subheadline)
                        .foregroundStyle(Color.white.opacity(0.75))
                        .multilineTextAlignment(.center)
                }
            }
            .padding(.horizontal)

            VStack(spacing: 10) {
                HStack {
                    Text("SYSTEM VOLUME (MAX 22%)")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(DailyOSTheme.eyebrow)
                    Spacer()
                    Text("\(Int(round(audioManager.focusWarningVolumeFraction * 100)))% (HW: \(Int(round(volumeController.currentHardwareVolume * 100)))%)")
                        .font(.subheadline.weight(.black).monospacedDigit())
                        .foregroundStyle(Color.red)
                }

                ProgressView(value: Double(min(0.22, audioManager.focusWarningVolumeFraction)), total: 0.22)
                    .tint(.red)

                Text("Hardware Volume-Down Lock Active • Submit live photo proof to stop alarm")
                    .font(.caption2)
                    .foregroundStyle(Color.white.opacity(0.7))
                    .multilineTextAlignment(.center)
            }
            .padding(16)
            .ambientCard(cornerRadius: 18)
            .padding(.horizontal)

            if let feedback = focusManager.lastVerificationFeedback {
                Text(feedback)
                    .font(.caption.weight(.bold))
                    .foregroundStyle(Color.red)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal)
            }

            Spacer()

            Button {
                focusManager.beginPhotoProofCaptureFromAlarm()
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "camera.fill")
                        .font(.title3)
                    Text("TAKE PROOF PHOTO (20s GRACE)")
                        .font(.headline.weight(.black))
                }
                .foregroundStyle(Color.black)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 18)
                .background(DailyOSTheme.solarAccent, in: Capsule())
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 18)
        }
    }

    private var liveCameraProofStageView: some View {
        NavigationStack {
            VStack(spacing: 14) {
                HStack {
                    HStack(spacing: 6) {
                        Image(systemName: "timer")
                        Text("GRACE: \(focusManager.photoGraceSecondsRemaining)s")
                            .monospacedDigit()
                    }
                    .font(.subheadline.weight(.black))
                    .foregroundStyle(focusManager.photoGraceSecondsRemaining <= 5 ? Color.red : DailyOSTheme.emerald)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(
                        (focusManager.photoGraceSecondsRemaining <= 5 ? Color.red : DailyOSTheme.emerald).opacity(0.2),
                        in: Capsule()
                    )

                    Spacer()

                    if audioManager.isFocusWarningActive && !audioManager.isFocusWarningPaused {
                        Label("ALARM RINGING", systemImage: "speaker.wave.3.fill")
                            .font(.caption.weight(.black))
                            .foregroundStyle(Color.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(Color.red, in: Capsule())
                    } else {
                        Label("ALARM PAUSED", systemImage: "speaker.slash.fill")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(DailyOSTheme.skyGlow)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(DailyOSTheme.skyGlow.opacity(0.18), in: Capsule())
                    }
                }
                .padding(.horizontal)

                VStack(spacing: 2) {
                    Text(focusManager.activeAlarmTitle)
                        .font(.headline.weight(.bold))
                        .foregroundStyle(Color.white)
                        .multilineTextAlignment(.center)
                    Text("Live camera only — photo library disabled. Gemini verifies your task.")
                        .font(.caption)
                        .foregroundStyle(DailyOSTheme.eyebrow)
                        .multilineTextAlignment(.center)
                }
                .padding(.horizontal)

                if let feedback = focusManager.lastVerificationFeedback {
                    HStack(spacing: 8) {
                        if focusManager.isSubmittingToGemini {
                            ProgressView()
                                .tint(DailyOSTheme.skyGlow)
                        } else {
                            Image(systemName: focusManager.lastVerificationWasRejected ? "xmark.octagon.fill" : "checkmark.seal.fill")
                                .foregroundStyle(focusManager.lastVerificationWasRejected ? Color.red : DailyOSTheme.emerald)
                        }
                        Text(feedback)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(focusManager.lastVerificationWasRejected ? Color.red : Color.white)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .background(
                        (focusManager.lastVerificationWasRejected ? Color.red : DailyOSTheme.skyGlow).opacity(0.16),
                        in: RoundedRectangle(cornerRadius: 12)
                    )
                    .padding(.horizontal)
                }

                ZStack {
                    if let captured = cameraVM.capturedImage {
                        Image(uiImage: captured)
                            .resizable()
                            .scaledToFill()
                            .frame(maxWidth: .infinity, maxHeight: 380)
                            .clipShape(RoundedRectangle(cornerRadius: 20))
                            .overlay(
                                RoundedRectangle(cornerRadius: 20)
                                    .stroke(DailyOSTheme.solarAccent, lineWidth: 2)
                            )
                    } else {
                        CameraPreviewView(session: cameraVM.captureSession)
                            .frame(maxWidth: .infinity, maxHeight: 380)
                            .clipShape(RoundedRectangle(cornerRadius: 20))
                            .overlay(
                                RoundedRectangle(cornerRadius: 20)
                                    .stroke(DailyOSTheme.skyGlow.opacity(0.65), lineWidth: 2)
                            )
                    }
                }
                .padding(.horizontal)

                Spacer(minLength: 0)

                if let captured = cameraVM.capturedImage {
                    HStack(spacing: 12) {
                        Button {
                            cameraVM.retakePhoto()
                        } label: {
                            Label("Retake", systemImage: "arrow.counterclockwise")
                                .font(.headline)
                                .foregroundStyle(Color.white)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 14)
                                .background(DailyOSTheme.buttonSurface, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .disabled(focusManager.isSubmittingToGemini)

                        Button {
                            Task {
                                await focusManager.submitLiveProofPhoto(captured)
                                if focusManager.lastVerificationWasRejected {
                                    cameraVM.retakePhoto()
                                }
                            }
                        } label: {
                            HStack {
                                if focusManager.isSubmittingToGemini {
                                    ProgressView()
                                        .tint(.black)
                                } else {
                                    Image(systemName: "sparkles")
                                }
                                Text(focusManager.isSubmittingToGemini ? "Verifying..." : "Submit Proof")
                                    .font(.headline.weight(.bold))
                            }
                            .foregroundStyle(Color.black)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 14)
                            .background(DailyOSTheme.emerald, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .disabled(focusManager.isSubmittingToGemini)
                    }
                    .padding(.horizontal)
                } else {
                    HStack(spacing: 36) {
                        Color.clear.frame(width: 48, height: 48)

                        Button {
                            cameraVM.takeLivePhoto()
                        } label: {
                            ZStack {
                                Circle()
                                    .stroke(Color.white, lineWidth: 4)
                                    .frame(width: 74, height: 74)
                                Circle()
                                    .fill(DailyOSTheme.solarAccent)
                                    .frame(width: 60, height: 60)
                                Image(systemName: "camera.fill")
                                    .font(.title2)
                                    .foregroundStyle(Color.black)
                            }
                        }
                        .disabled(cameraVM.isCapturing)

                        Button {
                            cameraVM.switchCamera()
                        } label: {
                            Image(systemName: "arrow.triangle.2.circlepath.camera")
                                .font(.title3)
                                .foregroundStyle(Color.white)
                                .frame(width: 48, height: 48)
                                .background(DailyOSTheme.buttonSurface, in: Circle())
                        }
                    }
                }
            }
            .padding(.vertical)
            .background(DailyOSTheme.canvas.ignoresSafeArea())
            .navigationTitle("Live Task Proof")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Back") {
                        cameraVM.stopSession()
                        focusManager.returnFromCameraWithoutSubmitting()
                    }
                    .disabled(focusManager.isSubmittingToGemini)
                }
            }
            .onAppear {
                cameraVM.checkPermissionAndStart()
            }
            .onDisappear {
                cameraVM.stopSession()
            }
        }
    }
}

// MARK: - Google Calendar Picker Sheet (Primary Only by Default — Zero Unwanted Shared Calendars)

struct GoogleCalendarPickerSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var focusManager = FocusAccountabilityManager.shared
    @State private var isLoading = false

    var body: some View {
        NavigationStack {
            ZStack {
                DailyOSTheme.canvas.ignoresSafeArea()

                if isLoading && focusManager.availableGoogleCalendars.isEmpty {
                    ProgressView()
                        .tint(DailyOSTheme.skyGlow)
                } else if focusManager.availableGoogleCalendars.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "calendar")
                            .font(.system(size: 28, weight: .medium))
                            .foregroundStyle(DailyOSTheme.eyebrow)
                        Text("No Google Calendars Found")
                            .font(.system(size: 15, weight: .bold, design: .rounded))
                            .foregroundStyle(Color.white)
                    }
                } else {
                    List {
                        Section {
                            ForEach(focusManager.availableGoogleCalendars) { cal in
                                let isOn = focusManager.selectedGoogleCalendarIDs.contains(cal.id)
                                Toggle(
                                    isOn: Binding(
                                        get: { isOn },
                                        set: { _ in
                                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                            focusManager.toggleGoogleCalendar(cal.id)
                                        }
                                    )
                                ) {
                                    HStack(spacing: 10) {
                                        Circle()
                                            .fill(Color(hex: cal.backgroundColorHex))
                                            .frame(width: 10, height: 10)

                                        Text(cal.summary)
                                            .font(.system(size: 14, weight: .semibold, design: .rounded))
                                            .foregroundStyle(Color.white)
                                            .lineLimit(1)

                                        if cal.isPrimary {
                                            Text("Primary")
                                                .font(.system(size: 10, weight: .bold, design: .rounded))
                                                .foregroundStyle(DailyOSTheme.skyGlow)
                                                .padding(.horizontal, 7)
                                                .padding(.vertical, 2)
                                                .background(DailyOSTheme.skyGlow.opacity(0.16), in: Capsule())
                                        }
                                    }
                                }
                                .tint(DailyOSTheme.skyGlow)
                                .listRowBackground(DailyOSTheme.card)
                            }
                        }
                    }
                    .scrollContentBackground(.hidden)
                }
            }
            .navigationTitle("Google Calendars")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .fontWeight(.bold)
                }
            }
            .task {
                isLoading = true
                await focusManager.refreshGoogleCalendars()
                isLoading = false
            }
        }
        .preferredColorScheme(.dark)
    }
}

// MARK: - Optional Apple Calendar Filter Sheet (Opened from Settings → Connected Sources)

struct AppleCalendarFilterSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var focusManager = FocusAccountabilityManager.shared

    var body: some View {
        NavigationStack {
            List {
                Section("Select Apple Calendars to Track") {
                    ForEach(focusManager.availableAppleCalendars) { cal in
                        let isSelected = focusManager.trackedAppleCalendarIDs.contains(cal.id)
                        Button {
                            focusManager.toggleAppleCalendarTracking(cal.id)
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(cal.title)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(Color.white)
                                    Text(cal.sourceTitle)
                                        .font(.caption2)
                                        .foregroundStyle(DailyOSTheme.eyebrow)
                                }
                                Spacer()
                                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(isSelected ? DailyOSTheme.emerald : DailyOSTheme.eyebrow)
                            }
                        }
                        .listRowBackground(DailyOSTheme.card)
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(DailyOSTheme.canvas)
            .navigationTitle("Apple Calendars")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .fontWeight(.bold)
                }
            }
        }
        .preferredColorScheme(.dark)
    }
}
