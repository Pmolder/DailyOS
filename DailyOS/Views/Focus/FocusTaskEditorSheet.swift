import SwiftUI
import SwiftData

/// Fast, frictionless sheet to create or edit a Focus Task / Time Block for any ISO-8601 day.
struct FocusTaskEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @ObservedObject private var googleAuth = GoogleAuthService.shared

    let existingTask: FocusTaskItem?
    let initialDate: Date
    var initialStartTime: Date? = nil

    @State private var title: String = ""
    @State private var location: String = ""
    @State private var notes: String = ""
    @State private var selectedDate: Date = Date()
    @State private var hasSpecificTime: Bool = true
    @State private var startTime: Date = Date()
    @State private var durationMinutes: Int = 60
    @State private var showingCustomDurationStepper: Bool = false
    @State private var isWorkSession: Bool = false
    @State private var requiresPhotoProof: Bool = false
    @State private var syncToGoogleCalendar: Bool = GoogleCalendarService.isAutoSyncEnabled
    @Namespace private var scheduleModeNS
    @Namespace private var taskModeNS

    private let durationPresets: [(label: String, mins: Int)] = [
        ("30m", 30),
        ("1h", 60),
        ("1.5h", 90),
        ("2h", 120),
        ("3h", 180)
    ]

    private let quickPlaces: [String] = ["Library", "Office", "Gym", "Home", "Cafe"]

    private var canSave: Bool {
        !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        ZStack {
            DailyOSTheme.canvas.ignoresSafeArea()

            VStack(spacing: 0) {
                // Header
                HStack {
                    FrostedCircleButton(icon: "xmark", size: 36) { dismiss() }
                    Spacer()
                    Text(existingTask == nil ? "New Focus Task" : "Edit Focus Task")
                        .font(.system(size: 17, weight: .bold, design: .rounded))
                        .foregroundStyle(Color.white)
                    Spacer()
                    Color.clear.frame(width: 36, height: 36)
                }
                .padding(.horizontal, 18)
                .padding(.top, 16)
                .padding(.bottom, 12)

                ScrollView(showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 18) {
                        // 0. TASK MODE: WORK SESSION vs REGULAR
                        VStack(alignment: .leading, spacing: 8) {
                            Text("TASK MODE").eyebrowStyle()

                            HStack(spacing: 4) {
                                taskModeButton(
                                    title: "Work Session",
                                    icon: "bolt.fill",
                                    active: isWorkSession,
                                    tint: DailyOSTheme.skyGlow
                                ) {
                                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                    withAnimation(ProMotionSpring.glide) { isWorkSession = true }
                                }
                                taskModeButton(
                                    title: "Regular",
                                    icon: "calendar",
                                    active: !isWorkSession,
                                    tint: DailyOSTheme.indigoGlow
                                ) {
                                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                    withAnimation(ProMotionSpring.glide) {
                                        isWorkSession = false
                                        requiresPhotoProof = false
                                    }
                                }
                            }
                            .padding(4)
                            .background(DailyOSTheme.inputSurface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .stroke(isWorkSession ? DailyOSTheme.skyGlow.opacity(0.45) : DailyOSTheme.hairline, lineWidth: 1)
                            )
                        }

                        // 1. TITLE
                        VStack(alignment: .leading, spacing: 8) {
                            Text("TITLE").eyebrowStyle()
                            TextField(
                                "",
                                text: $title,
                                prompt: Text("Work on project").foregroundStyle(Color.white.opacity(0.30))
                            )
                            .font(.system(size: 16, weight: .semibold, design: .rounded))
                            .foregroundStyle(Color.white)
                            .padding(14)
                            .background(DailyOSTheme.inputSurface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(DailyOSTheme.hairline, lineWidth: 1))
                        }

                        // 2. PLACE / LOCATION (Optional)
                        VStack(alignment: .leading, spacing: 8) {
                            Text("PLACE / LOCATION (OPTIONAL)").eyebrowStyle()
                            HStack(spacing: 10) {
                                Image(systemName: "mappin.and.ellipse")
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundStyle(DailyOSTheme.skyGlow)
                                TextField(
                                    "",
                                    text: $location,
                                    prompt: Text("Library, Gym, Office...").foregroundStyle(Color.white.opacity(0.30))
                                )
                                .font(.system(size: 15, weight: .medium, design: .rounded))
                                .foregroundStyle(Color.white)
                            }
                            .padding(14)
                            .background(DailyOSTheme.inputSurface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(DailyOSTheme.hairline, lineWidth: 1))

                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 8) {
                                    ForEach(quickPlaces, id: \.self) { place in
                                        let active = location.caseInsensitiveCompare(place) == .orderedSame
                                        Button {
                                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                            location = active ? "" : place
                                        } label: {
                                            Text(place)
                                                .font(.system(size: 12, weight: .semibold, design: .rounded))
                                                .foregroundStyle(active ? Color.black : Color.white.opacity(0.78))
                                                .padding(.horizontal, 12)
                                                .padding(.vertical, 6)
                                                .background(active ? DailyOSTheme.skyGlow : DailyOSTheme.inputSurface, in: Capsule())
                                                .overlay(Capsule().stroke(active ? DailyOSTheme.skyGlow : DailyOSTheme.hairline, lineWidth: 1))
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                            }
                        }

                        // 3. DATE
                        VStack(alignment: .leading, spacing: 8) {
                            Text("DATE (MON–SUN)").eyebrowStyle()
                            HStack {
                                Image(systemName: "calendar")
                                    .foregroundStyle(DailyOSTheme.skyGlow)
                                DatePicker(
                                    "Task Date",
                                    selection: $selectedDate,
                                    displayedComponents: .date
                                )
                                .tint(DailyOSTheme.skyGlow)
                            }
                            .padding(14)
                            .ambientCard(cornerRadius: 16)
                        }

                        // 4. TIME & DURATION
                        VStack(alignment: .leading, spacing: 10) {
                            Text("TIME & DURATION").eyebrowStyle()

                            VStack(spacing: 14) {
                                // Anytime vs Specific Time segmented pill (Matched-Geometry 120Hz glide)
                                HStack(spacing: 4) {
                                    scheduleModeButton("Specific Time", active: hasSpecificTime) {
                                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                        withAnimation(ProMotionSpring.glide) { hasSpecificTime = true }
                                    }
                                    scheduleModeButton("Anytime", active: !hasSpecificTime) {
                                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                        withAnimation(ProMotionSpring.glide) { hasSpecificTime = false }
                                    }
                                }
                                .padding(4)
                                .background(DailyOSTheme.inputSurface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(DailyOSTheme.hairline, lineWidth: 1))

                                if hasSpecificTime {
                                    HStack {
                                        Text("Start Time (24h)")
                                            .font(.system(size: 14, weight: .semibold, design: .rounded))
                                            .foregroundStyle(Color.white)
                                        Spacer()
                                        DatePicker("", selection: $startTime, displayedComponents: .hourAndMinute)
                                            .labelsHidden()
                                            .tint(DailyOSTheme.skyGlow)
                                    }
                                }

                                Divider().overlay(DailyOSTheme.hairline)

                                // Fast Duration Preset Chips (30m, 1h, 1.5h, 2h, 3h, Custom)
                                VStack(alignment: .leading, spacing: 8) {
                                    HStack {
                                        Text("Duration")
                                            .font(.system(size: 14, weight: .semibold, design: .rounded))
                                            .foregroundStyle(Color.white)
                                        Spacer()
                                        Text(formattedDuration(durationMinutes))
                                            .font(.system(size: 14, weight: .bold, design: .rounded))
                                            .monospacedDigit()
                                            .foregroundStyle(DailyOSTheme.skyGlow)
                                    }

                                    ScrollView(.horizontal, showsIndicators: false) {
                                        HStack(spacing: 8) {
                                            ForEach(durationPresets, id: \.mins) { preset in
                                                let selected = durationMinutes == preset.mins && !showingCustomDurationStepper
                                                Button {
                                                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                                    durationMinutes = preset.mins
                                                    showingCustomDurationStepper = false
                                                } label: {
                                                    Text(preset.label)
                                                        .font(.system(size: 12, weight: .bold, design: .rounded))
                                                        .monospacedDigit()
                                                        .foregroundStyle(selected ? Color.black : Color.white.opacity(0.84))
                                                        .padding(.horizontal, 13)
                                                        .padding(.vertical, 8)
                                                        .background(selected ? DailyOSTheme.skyGlow : DailyOSTheme.inputSurface, in: Capsule())
                                                        .overlay(Capsule().stroke(selected ? DailyOSTheme.skyGlow : DailyOSTheme.hairline, lineWidth: 1))
                                                }
                                                .buttonStyle(.plain)
                                            }

                                            let isCustom = showingCustomDurationStepper || !durationPresets.contains(where: { $0.mins == durationMinutes })
                                            Button {
                                                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                                withAnimation(.spring(response: 0.25)) {
                                                    showingCustomDurationStepper.toggle()
                                                }
                                            } label: {
                                                Text("Custom")
                                                    .font(.system(size: 12, weight: .bold, design: .rounded))
                                                    .foregroundStyle(isCustom ? Color.black : Color.white.opacity(0.84))
                                                    .padding(.horizontal, 13)
                                                    .padding(.vertical, 8)
                                                    .background(isCustom ? DailyOSTheme.skyGlow : DailyOSTheme.inputSurface, in: Capsule())
                                                    .overlay(Capsule().stroke(isCustom ? DailyOSTheme.skyGlow : DailyOSTheme.hairline, lineWidth: 1))
                                            }
                                            .buttonStyle(.plain)
                                        }
                                    }

                                    if showingCustomDurationStepper {
                                        Stepper("Minutes: \(durationMinutes)m", value: $durationMinutes, in: 10...480, step: 15)
                                            .font(.system(size: 13, weight: .semibold, design: .rounded))
                                            .foregroundStyle(Color.white)
                                            .padding(.top, 4)
                                    }
                                }
                            }
                            .padding(16)
                            .ambientCard(cornerRadius: 18)
                        }

                        // 5. SMART PHOTO PROOF OPT-IN (WORK SESSIONS ONLY) & GOOGLE CALENDAR SYNC
                        if isWorkSession || (googleAuth.isConnected && googleAuth.syncGoogleCalendarEnabled) {
                            VStack(alignment: .leading, spacing: 8) {
                                Text(isWorkSession ? "ACCOUNTABILITY" : "SYNC").eyebrowStyle()

                                VStack(alignment: .leading, spacing: 8) {
                                    if isWorkSession {
                                        Toggle(isOn: $requiresPhotoProof) {
                                            HStack(spacing: 10) {
                                                Image(systemName: requiresPhotoProof ? "camera.fill" : "camera")
                                                    .font(.system(size: 14, weight: .semibold))
                                                    .foregroundStyle(requiresPhotoProof ? DailyOSTheme.skyGlow : DailyOSTheme.eyebrow)
                                                    .frame(width: 30, height: 30)
                                                    .background(
                                                        (requiresPhotoProof ? DailyOSTheme.skyGlow : DailyOSTheme.eyebrow).opacity(0.14),
                                                        in: RoundedRectangle(cornerRadius: 9, style: .continuous)
                                                    )
                                                VStack(alignment: .leading, spacing: 1) {
                                                    Text("Photo Proof")
                                                        .font(.system(size: 14, weight: .semibold, design: .rounded))
                                                        .foregroundStyle(Color.white)
                                                    Text("Initial + hidden random spot-checks")
                                                        .font(.system(size: 11, weight: .medium, design: .rounded))
                                                        .foregroundStyle(DailyOSTheme.eyebrow)
                                                }
                                            }
                                        }
                                        .tint(DailyOSTheme.skyGlow)
                                    }

                                    if googleAuth.isConnected && googleAuth.syncGoogleCalendarEnabled {
                                        if isWorkSession {
                                            Divider().overlay(DailyOSTheme.hairline)
                                        }

                                        Toggle(isOn: $syncToGoogleCalendar) {
                                            HStack(spacing: 10) {
                                                Image(systemName: "g.circle.fill")
                                                    .font(.system(size: 14, weight: .semibold))
                                                    .foregroundStyle(syncToGoogleCalendar ? DailyOSTheme.indigoGlow : DailyOSTheme.eyebrow)
                                                    .frame(width: 30, height: 30)
                                                    .background(
                                                        (syncToGoogleCalendar ? DailyOSTheme.indigoGlow : DailyOSTheme.eyebrow).opacity(0.14),
                                                        in: RoundedRectangle(cornerRadius: 9, style: .continuous)
                                                    )
                                                Text("Sync to Google Calendar")
                                                    .font(.system(size: 14, weight: .semibold, design: .rounded))
                                                    .foregroundStyle(Color.white)
                                            }
                                        }
                                        .tint(DailyOSTheme.indigoGlow)
                                    }
                                }
                                .padding(14)
                                .ambientCard(accent: (isWorkSession && requiresPhotoProof) ? DailyOSTheme.skyGlow : nil, cornerRadius: 16, washOpacity: 0.08)
                            }
                        }

                        // 6. NOTES (Optional)
                        VStack(alignment: .leading, spacing: 8) {
                            Text("NOTES (OPTIONAL)").eyebrowStyle()
                            TextField(
                                "",
                                text: $notes,
                                prompt: Text("Key outcome or focus cue...").foregroundStyle(Color.white.opacity(0.30)),
                                axis: .vertical
                            )
                            .lineLimit(2...4)
                            .font(.system(size: 14, weight: .regular, design: .rounded))
                            .foregroundStyle(Color.white)
                            .padding(14)
                            .background(DailyOSTheme.inputSurface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(DailyOSTheme.hairline, lineWidth: 1))
                        }

                        if let existingTask {
                            Button {
                                let linkedID = existingTask.googleCalendarEventID
                                let taskID = existingTask.id.uuidString
                                PhotoProofScheduler.shared.cancelProofs(for: taskID)
                                FocusNudgeScheduler.shared.acknowledgeAndClear(taskID: taskID)
                                if FocusAutoSessionEngine.shared.isSessionActive(taskKey: taskID) {
                                    FocusAutoSessionEngine.shared.selectSession(taskKey: taskID)
                                    FocusAutoSessionEngine.shared.endCurrentSession(markDismissedIfScheduled: true)
                                }
                                modelContext.delete(existingTask)
                                try? modelContext.save()
                                SharedModelContainer.shared.save()
                                FocusNudgeScheduler.shared.rescheduleFromStore()
                                FocusAutoSessionEngine.shared.evaluateAutoStartSchedule()
                                WidgetSyncCoordinator.syncSnapshotFromStore()
                                if let linkedID {
                                    Task { await GoogleCalendarService.deleteLinkedEvent(eventID: linkedID) }
                                }
                                dismiss()
                            } label: {
                                Text("Delete Task")
                                    .font(.system(size: 15, weight: .bold, design: .rounded))
                                    .foregroundStyle(Color(hex: "#FF6B6B"))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 14)
                                    .background(Color(hex: "#FF6B6B").opacity(0.12), in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 18)
                    .padding(.bottom, 24)
                }

                // Sticky Full-Width Save Pill
                Button {
                    saveTask()
                    dismiss()
                } label: {
                    Text("Save Task")
                        .font(.system(size: 16, weight: .bold, design: .rounded))
                        .foregroundStyle(Color.black)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 16)
                        .background(canSave ? DailyOSTheme.skyGlow : DailyOSTheme.emptyCell, in: Capsule())
                }
                .buttonStyle(MidnightPressStyle())
                .disabled(!canSave)
                .padding(.horizontal, 18)
                .padding(.vertical, 14)
            }
        }
        .preferredColorScheme(.dark)
        .environment(\.calendar, ISOWeekCalendar.current)
        .environment(\.locale, Locale(identifier: "en_GB"))
        .onAppear(perform: loadInitial)
    }

    private func taskModeButton(
        title: String,
        icon: String,
        active: Bool,
        tint: Color,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            ZStack {
                if active {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(tint.opacity(0.20))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .stroke(tint.opacity(0.55), lineWidth: 1)
                        )
                        .matchedGeometryEffect(id: "taskModePill", in: taskModeNS)
                }
                HStack(spacing: 6) {
                    Image(systemName: icon)
                        .font(.system(size: 12, weight: .bold))
                    Text(title)
                        .font(.system(size: 13, weight: .bold, design: .rounded))
                }
                .foregroundStyle(active ? tint : DailyOSTheme.eyebrow)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
            }
        }
        .buttonStyle(.plain)
    }

    private func scheduleModeButton(_ title: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            ZStack {
                if active {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(DailyOSTheme.buttonSurface)
                        .matchedGeometryEffect(id: "scheduleModePill", in: scheduleModeNS)
                }
                Text(title)
                    .font(.system(size: 13, weight: .bold, design: .rounded))
                    .foregroundStyle(active ? Color.white : DailyOSTheme.eyebrow)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 9)
            }
        }
        .buttonStyle(.plain)
    }

    private func formattedDuration(_ mins: Int) -> String {
        if mins < 60 { return "\(mins)m" }
        let h = mins / 60
        let r = mins % 60
        if r == 0 { return "\(h)h" }
        if r == 30 { return "\(h).5h" }
        return "\(h)h \(r)m"
    }

    private func loadInitial() {
        if let task = existingTask {
            title = task.title
            location = task.location
            notes = task.notes
            selectedDate = HabitItem.date(from: task.dayKey) ?? initialDate
            if let st = task.startTime {
                hasSpecificTime = true
                startTime = st
            } else {
                hasSpecificTime = false
                startTime = defaultRoundedStartTime(for: selectedDate)
            }
            durationMinutes = task.durationMinutes
            isWorkSession = task.isWorkSession
            requiresPhotoProof = task.isWorkSession && task.requiresPhotoProof
            syncToGoogleCalendar = task.syncToGoogleCalendar
        } else {
            selectedDate = initialDate
            hasSpecificTime = true
            startTime = initialStartTime ?? defaultRoundedStartTime(for: initialDate)
            durationMinutes = 60
            isWorkSession = false
            requiresPhotoProof = false
            syncToGoogleCalendar = GoogleCalendarService.isAutoSyncEnabled
        }
    }

    /// Rounds up to the next clean 15-minute slot (e.g., 14:52 → 15:00, 14:05 → 14:15).
    private func defaultRoundedStartTime(for date: Date) -> Date {
        let cal = ISOWeekCalendar.current
        let now = Date()
        let nowComps = cal.dateComponents([.hour, .minute], from: now)
        let nowHour = nowComps.hour ?? 9
        let nowMinute = nowComps.minute ?? 0
        let totalMins = nowHour * 60 + nowMinute
        let roundedMins = ((totalMins / 15) + 1) * 15
        let clampedMins = min(23 * 60 + 45, roundedMins)

        var comps = cal.dateComponents([.year, .month, .day], from: date)
        comps.hour = clampedMins / 60
        comps.minute = clampedMins % 60
        comps.second = 0
        return cal.date(from: comps) ?? date
    }

    private func combine(date: Date, time: Date) -> Date {
        let cal = ISOWeekCalendar.current
        let d = cal.dateComponents([.year, .month, .day], from: date)
        let t = cal.dateComponents([.hour, .minute], from: time)
        var merged = DateComponents()
        merged.year = d.year
        merged.month = d.month
        merged.day = d.day
        merged.hour = t.hour
        merged.minute = t.minute
        merged.second = 0
        return cal.date(from: merged) ?? date
    }

    private func saveTask() {
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTitle.isEmpty else { return }
        let cleanLoc = location.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanNotes = notes.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = HabitItem.dateKey(for: selectedDate)
        let resolvedStart: Date? = hasSpecificTime ? combine(date: selectedDate, time: startTime) : nil

        let wasWorkSession = existingTask?.isWorkSession ?? false
        let effectiveRequiresPhotoProof = isWorkSession && requiresPhotoProof

        let savedTask: FocusTaskItem
        if let task = existingTask {
            task.title = cleanTitle
            task.location = cleanLoc
            task.notes = cleanNotes
            task.dayKey = key
            task.startTime = resolvedStart
            task.durationMinutes = durationMinutes
            task.isWorkSession = isWorkSession
            task.requiresPhotoProof = effectiveRequiresPhotoProof
            task.syncToGoogleCalendar = syncToGoogleCalendar
            savedTask = task
        } else {
            let newTask = FocusTaskItem(
                title: cleanTitle,
                location: cleanLoc,
                notes: cleanNotes,
                dayKey: key,
                startTime: resolvedStart,
                durationMinutes: durationMinutes,
                requiresPhotoProof: effectiveRequiresPhotoProof,
                isWorkSession: isWorkSession,
                syncToGoogleCalendar: syncToGoogleCalendar
            )
            modelContext.insert(newTask)
            savedTask = newTask
        }

        let savedTaskID = savedTask.id.uuidString
        try? modelContext.save()
        SharedModelContainer.shared.save()

        if wasWorkSession && !isWorkSession {
            // Instant teardown when switching Work -> Regular inside editor!
            let endDate = resolvedStart?.addingTimeInterval(TimeInterval(max(5, durationMinutes) * 60))
            FocusAutoSessionEngine.shared.teardownWorkSessionSwitchedToRegular(
                taskID: savedTaskID,
                title: cleanTitle,
                startDate: resolvedStart,
                endDate: endDate
            )
        } else if effectiveRequiresPhotoProof {
            PhotoProofScheduler.shared.ensureNotificationAuthorization()
            PhotoProofLogStore.markArmed(taskID: savedTaskID)
            PhotoProofScheduler.shared.logRevision += 1
            // Arm immediately ONLY if this Work session is already running; otherwise arms cleanly when user taps Start.
            FocusAutoSessionEngine.shared.updateActiveSessionPhotoProof(taskID: savedTaskID, enabled: true)
        } else {
            PhotoProofScheduler.shared.cancelProofs(for: savedTaskID)
            PhotoProofLogStore.clearRecord(for: savedTaskID)
            PhotoProofScheduler.shared.logRevision += 1
            FocusAutoSessionEngine.shared.updateActiveSessionPhotoProof(taskID: savedTaskID, enabled: false)
        }

        if syncToGoogleCalendar {
            Task { await GoogleCalendarService.pushTask(savedTask) }
        }

        // Immediately re-arm notifications (today + tomorrow manual + Google/Apple Calendar) and reload widgets
        if !wasWorkSession || isWorkSession {
            if isWorkSession {
                FocusAutoSessionEngine.shared.resetDismissalForRescheduledTask(taskID: savedTaskID)
            }
            FocusNudgeScheduler.shared.rescheduleFromStore()
            FocusAutoSessionEngine.shared.evaluateAutoStartSchedule()
            if !isWorkSession {
                FocusAutoSessionEngine.shared.syncRegularLiveActivityIfNeeded(force: true)
            }
            WidgetSyncCoordinator.syncSnapshotFromStore()
        }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
    }
}
