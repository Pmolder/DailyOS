import SwiftUI
import SwiftData

struct AlarmEditorView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @ObservedObject private var audioManager = AlarmAudioManager.shared

    let alarmToEdit: AlarmItem?

    @State private var selectedTime: Date = Date()
    @State private var label: String = ""
    @State private var repeatDays: Set<Int> = [2, 3, 4, 5, 6]
    @State private var selectedTone: AlarmTone = .nuclearSiren
    @State private var selectedSoundscape: AlarmSoundscape = .goldenHour
    @State private var expandedSoundPicker: Bool = false

    // Stage-1 Physical Mission (defaults to Daily Random)
    @State private var selectedMission: MissionType = .random
    @State private var repGoal: Int = 15
    @State private var stepGoal: Int = 500
    @State private var customStepsText: String = "500"
    @State private var stepsLimitMinutes: Int = 10
    @State private var stepsLimitExtraSeconds: Int = 0
    @State private var qrGraceSeconds: Int = 60

    // Secondary Main Task (Barcode Scan immediately after Stage 1)
    @State private var secondaryMissionEnabled: Bool = false
    @State private var secondaryBarcodeValue: String? = nil
    @State private var secondaryBarcodeLabel: String = ""
    @State private var showingBarcodeScannerSheet: Bool = false

    // Compact 5-Second Native AlarmKit Editor Test State
    @State private var isScheduling5sTest: Bool = false
    @State private var test5sStatusMessage: String? = nil
    @State private var test5sIsError: Bool = false
    @State private var test5sScheduledActive: Bool = false

    // Stage-2 Cognitive Brain Game (defaults to Daily Random)
    @State private var selectedBrainGame: BrainGameMode = .random
    @State private var reflexThresholdMs: Int = WakeQRStorage.defaultReflexThresholdMs

    // Stage-3 Morning Activation Checklist
    @State private var stage3Enabled: Bool = true
    @State private var stage3TimeLimitSeconds: Int = 120
    @State private var stage3ChecklistItems: [String] = AlarmItem.defaultStage3ChecklistItems
    @State private var newStage3StepText: String = ""

    private let stepPresets: [Int] = [200, 500, 1000, 2000]
    private let timeLimitMinutePresets: [Int] = [2, 5, 10, 15, 20]
    private let stage3LimitPresets: [(label: String, seconds: Int)] = [
        ("1m", 60), ("2m", 120), ("3m", 180), ("5m", 300)
    ]

    private struct AutoSleepCycleRow: Identifiable {
        let cycles: Int
        let hoursLabel: String
        let bedtimeText: String
        let isOptimal: Bool
        var id: Int { cycles }
    }

    private var selectedWakeHourMinute: (hour: Int, minute: Int) {
        let comps = ISOWeekCalendar.current.dateComponents([.hour, .minute], from: selectedTime)
        return (comps.hour ?? 7, comps.minute ?? 0)
    }

    private var automaticSleepCycleRows: [AutoSleepCycleRow] {
        let wake = selectedWakeHourMinute
        return [6, 5, 4].map { cycles in
            let totalWakeMins = wake.hour * 60 + wake.minute
            let bedMins = ((totalWakeMins - cycles * 90) % 1440 + 1440) % 1440
            let h = bedMins / 60
            let m = bedMins % 60
            return AutoSleepCycleRow(
                cycles: cycles,
                hoursLabel: AlarmItem.sleepDurationText(forCycles: cycles),
                bedtimeText: String(format: "%02d:%02d", h, m),
                isOptimal: cycles == 5
            )
        }
    }

    private var sleepNowReadout: String {
        let cal = ISOWeekCalendar.current
        let now = Date()
        let wake = selectedWakeHourMinute
        var comps = cal.dateComponents([.year, .month, .day], from: now)
        comps.hour = wake.hour
        comps.minute = wake.minute
        comps.second = 0

        var nextWake = cal.date(from: comps) ?? now.addingTimeInterval(8 * 3600)
        if nextWake <= now {
            nextWake = cal.date(byAdding: .day, value: 1, to: nextWake) ?? nextWake.addingTimeInterval(86400)
        }

        let totalMins = max(0, Int(nextWake.timeIntervalSince(now) / 60.0))
        let fullCycles = totalMins / 90
        let hrs = totalMins / 60
        let mins = totalMins % 60
        let durText: String
        if mins == 0 {
            durText = "\(hrs)h"
        } else if mins == 30 {
            durText = "\(hrs).5h"
        } else {
            durText = "\(hrs)h \(mins)m"
        }
        let cycleWord = fullCycles == 1 ? "cycle" : "cycles"
        return "Sleep now → \(fullCycles) \(cycleWord) (\(durText))"
    }

    private var totalStepsLimitSeconds: Int {
        max(30, min(3600, (stepsLimitMinutes * 60) + stepsLimitExtraSeconds))
    }

    var body: some View {
        ZStack {
            DailyOSTheme.canvas.ignoresSafeArea()

            VStack(spacing: 0) {
                // Top Sheet Header
                HStack {
                    FrostedCircleButton(icon: "xmark", size: 38) {
                        AlarmEngine.shared.stopPreview()
                        dismiss()
                    }
                    Spacer()
                    Text(alarmToEdit == nil ? "New Wake Alarm" : "Edit Wake Alarm")
                        .font(.system(size: 17, weight: .bold, design: .rounded))
                        .foregroundStyle(Color.white)
                    Spacer()
                    Color.clear.frame(width: 38, height: 38)
                }
                .padding(.horizontal, 18)
                .padding(.top, 16)
                .padding(.bottom, 10)

                ScrollView(showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 20) {
                        // 1. TIME
                        VStack(alignment: .leading, spacing: 10) {
                            Text("TIME")
                                .eyebrowStyle()

                            DatePicker(
                                "Alarm Time",
                                selection: $selectedTime,
                                displayedComponents: .hourAndMinute
                            )
                            .datePickerStyle(.wheel)
                            .labelsHidden()
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.vertical, 4)
                            .ambientCard(accent: DailyOSTheme.indigoGlow, cornerRadius: 22, washOpacity: 0.08)
                        }

                        // 1b. AUTOMATIC SLEEP CYCLES (Read-Only 90-Minute Readout)
                        VStack(alignment: .leading, spacing: 10) {
                            Text("SLEEP CYCLES")
                                .eyebrowStyle()

                            VStack(alignment: .leading, spacing: 12) {
                                HStack(spacing: 8) {
                                    ForEach(automaticSleepCycleRows) { row in
                                        VStack(spacing: 4) {
                                            Text(row.bedtimeText)
                                                .font(.system(size: 18, weight: .bold, design: .rounded))
                                                .monospacedDigit()
                                                .contentTransition(.numericText())
                                                .foregroundStyle(row.isOptimal ? DailyOSTheme.indigoGlow : Color.white)

                                            Text("\(row.cycles) cycles • \(row.hoursLabel)")
                                                .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                                                .monospacedDigit()
                                                .foregroundStyle(row.isOptimal ? DailyOSTheme.periwinkle : DailyOSTheme.eyebrow)
                                        }
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 10)
                                        .background(
                                            row.isOptimal ? DailyOSTheme.indigoGlow.opacity(0.16) : DailyOSTheme.inputSurface,
                                            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                                        )
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                                .stroke(
                                                    row.isOptimal ? DailyOSTheme.indigoGlow.opacity(0.55) : DailyOSTheme.hairline,
                                                    lineWidth: 1
                                                )
                                        )
                                    }
                                }
                                .animation(ProMotionSpring.glide, value: selectedTime)

                                Divider().overlay(DailyOSTheme.hairline)

                                HStack(spacing: 8) {
                                    Image(systemName: "moon.stars.fill")
                                        .font(.system(size: 13, weight: .semibold))
                                        .foregroundStyle(DailyOSTheme.indigoGlow)
                                    Text(sleepNowReadout)
                                        .font(.system(size: 13, weight: .semibold, design: .rounded))
                                        .monospacedDigit()
                                        .contentTransition(.numericText())
                                        .foregroundStyle(Color.white.opacity(0.9))
                                        .animation(ProMotionSpring.glide, value: sleepNowReadout)
                                    Spacer(minLength: 0)
                                }
                            }
                            .padding(14)
                            .ambientCard(accent: DailyOSTheme.indigoGlow, cornerRadius: 20, washOpacity: 0.08)
                        }

                        // 2. LABEL & SCHEDULE
                        VStack(alignment: .leading, spacing: 10) {
                            HStack {
                                Text("LABEL & SCHEDULE")
                                    .eyebrowStyle()
                                Spacer()
                                Text(Weekday.formatSummary(for: repeatDays))
                                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                                    .foregroundStyle(DailyOSTheme.indigoGlow)
                            }

                            VStack(spacing: 14) {
                                TextField("Alarm Label", text: $label)
                                    .font(.system(size: 15, weight: .semibold, design: .rounded))
                                    .foregroundStyle(Color.white)
                                    .padding(14)
                                    .background(DailyOSTheme.inputSurface, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                                    .overlay(RoundedRectangle(cornerRadius: 13, style: .continuous).stroke(DailyOSTheme.hairline, lineWidth: 1))

                                HStack(spacing: 6) {
                                    ForEach(Weekday.allCases) { day in
                                        let isSelected = repeatDays.contains(day.rawValue)
                                        Button {
                                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                            if isSelected {
                                                repeatDays.remove(day.rawValue)
                                            } else {
                                                repeatDays.insert(day.rawValue)
                                            }
                                        } label: {
                                            Text(day.shortName)
                                                .font(.system(size: 12, weight: .bold, design: .rounded))
                                                .frame(maxWidth: .infinity)
                                                .padding(.vertical, 10)
                                                .background(
                                                    isSelected ? DailyOSTheme.indigoGlow : DailyOSTheme.inputSurface,
                                                    in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                                                )
                                                .overlay(
                                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                                        .stroke(isSelected ? DailyOSTheme.indigoGlow : DailyOSTheme.hairline, lineWidth: 1)
                                                )
                                                .foregroundStyle(isSelected ? Color.black : Color.white.opacity(0.8))
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                            }
                            .padding(16)
                            .ambientCard(cornerRadius: 20)
                        }

                        // 3. PROCEDURAL ALARM SOUNDSCAPES (12 Categorized Sounds + Live Preview)
                        VStack(alignment: .leading, spacing: 10) {
                            HStack {
                                Text("ALARM SOUNDSCAPE")
                                    .eyebrowStyle()
                                Spacer()
                                Text(selectedSoundscape.displayName)
                                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                                    .foregroundStyle(DailyOSTheme.indigoGlow)
                            }

                            VStack(spacing: 12) {
                                // Current selection header + expand/collapse
                                HStack(spacing: 12) {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(selectedSoundscape.displayName)
                                            .font(.system(size: 15, weight: .bold, design: .rounded))
                                            .foregroundStyle(Color.white)
                                        Text(selectedSoundscape.vibeDescription)
                                            .font(.system(size: 11, weight: .medium, design: .rounded))
                                            .foregroundStyle(DailyOSTheme.eyebrow)
                                            .lineLimit(2)
                                    }
                                    Spacer()
                                    soundPreviewCircleButton(for: selectedSoundscape)
                                    Button {
                                        withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                                            expandedSoundPicker.toggle()
                                        }
                                    } label: {
                                        Image(systemName: expandedSoundPicker ? "chevron.up" : "chevron.down")
                                            .font(.system(size: 12, weight: .bold))
                                            .foregroundStyle(DailyOSTheme.eyebrow)
                                            .frame(width: 32, height: 32)
                                            .background(DailyOSTheme.inputSurface, in: Circle())
                                    }
                                    .buttonStyle(.plain)
                                }

                                if expandedSoundPicker {
                                    Divider().overlay(DailyOSTheme.hairline)

                                    VStack(alignment: .leading, spacing: 16) {
                                        ForEach(AlarmSoundCategory.allCases) { category in
                                            VStack(alignment: .leading, spacing: 8) {
                                                HStack {
                                                    Text(category.rawValue)
                                                        .font(.system(size: 11, weight: .bold, design: .rounded))
                                                        .tracking(0.8)
                                                        .textCase(.uppercase)
                                                        .foregroundStyle(DailyOSTheme.indigoGlow)
                                                    Spacer()
                                                    Text(category.subtitle)
                                                        .font(.system(size: 10, weight: .medium, design: .rounded))
                                                        .foregroundStyle(DailyOSTheme.eyebrow)
                                                }

                                                VStack(spacing: 6) {
                                                    ForEach(category.sounds) { sound in
                                                        let isSelected = selectedSoundscape == sound
                                                        HStack(spacing: 10) {
                                                            Button {
                                                                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                                                selectedSoundscape = sound
                                                            } label: {
                                                                HStack(spacing: 10) {
                                                                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                                                        .font(.system(size: 16, weight: .semibold))
                                                                        .foregroundStyle(isSelected ? DailyOSTheme.indigoGlow : DailyOSTheme.eyebrow)

                                                                    VStack(alignment: .leading, spacing: 2) {
                                                                        Text(sound.displayName)
                                                                            .font(.system(size: 14, weight: .semibold, design: .rounded))
                                                                            .foregroundStyle(Color.white)
                                                                        Text(sound.vibeDescription)
                                                                            .font(.system(size: 11, weight: .regular, design: .rounded))
                                                                            .foregroundStyle(DailyOSTheme.eyebrow)
                                                                            .lineLimit(2)
                                                                    }
                                                                    Spacer(minLength: 4)
                                                                }
                                                                .contentShape(Rectangle())
                                                            }
                                                            .buttonStyle(.plain)

                                                            soundPreviewCircleButton(for: sound)
                                                        }
                                                        .padding(.horizontal, 12)
                                                        .padding(.vertical, 10)
                                                        .background(
                                                            isSelected ? DailyOSTheme.indigoGlow.opacity(0.12) : DailyOSTheme.inputSurface,
                                                            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                                                        )
                                                        .overlay(
                                                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                                                .stroke(isSelected ? DailyOSTheme.indigoGlow.opacity(0.45) : DailyOSTheme.hairline, lineWidth: 1)
                                                        )
                                                    }
                                                }
                                            }
                                        }
                                    }
                                } else {
                                    Button {
                                        withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                                            expandedSoundPicker = true
                                        }
                                    } label: {
                                        Label("Browse 12 Procedural Soundscapes", systemImage: "waveform")
                                            .font(.system(size: 13, weight: .bold, design: .rounded))
                                            .foregroundStyle(DailyOSTheme.indigoGlow)
                                            .frame(maxWidth: .infinity)
                                            .padding(.vertical, 10)
                                            .background(DailyOSTheme.indigoGlow.opacity(0.14), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                    }
                                    .buttonStyle(.plain)
                                }

                                Divider().overlay(DailyOSTheme.hairline)

                                // Compact 5-Second Native AlarmKit Test Pill
                                VStack(alignment: .leading, spacing: 8) {
                                    HStack(spacing: 10) {
                                        Button {
                                            triggerFiveSecondNativeTest()
                                        } label: {
                                            HStack(spacing: 7) {
                                                if isScheduling5sTest {
                                                    ProgressView()
                                                        .scaleEffect(0.75)
                                                        .tint(DailyOSTheme.solarAccent)
                                                } else {
                                                    Image(systemName: "bell.and.waves.left.and.right.fill")
                                                        .font(.system(size: 12, weight: .bold))
                                                }
                                                Text("Test Alarm (5s)")
                                                    .font(.system(size: 12.5, weight: .bold, design: .rounded))
                                            }
                                            .foregroundStyle(DailyOSTheme.solarAccent)
                                            .padding(.horizontal, 13)
                                            .padding(.vertical, 8)
                                            .background(DailyOSTheme.solarAccent.opacity(0.15), in: Capsule())
                                            .overlay(
                                                Capsule().stroke(DailyOSTheme.solarAccent.opacity(0.42), lineWidth: 1)
                                            )
                                        }
                                        .buttonStyle(.plain)
                                        .disabled(isScheduling5sTest)
                                        .accessibilityHint("Schedules a Test Alarm (5s) via native AlarmKit")

                                        Spacer(minLength: 4)

                                        if test5sScheduledActive {
                                            Button {
                                                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                                AlarmKitBridge.shared.cancelFiveSecondTestAlarm()
                                                test5sScheduledActive = false
                                                test5sStatusMessage = "5s test alarm cancelled"
                                                test5sIsError = false
                                            } label: {
                                                Text("Cancel")
                                                    .font(.system(size: 11.5, weight: .bold, design: .rounded))
                                                    .foregroundStyle(Color(hex: "#FF6B6B"))
                                                    .padding(.horizontal, 10)
                                                    .padding(.vertical, 6)
                                                    .background(Color(hex: "#FF6B6B").opacity(0.14), in: Capsule())
                                            }
                                            .buttonStyle(.plain)
                                        } else {
                                            Text("Native AlarmKit")
                                                .font(.system(size: 11, weight: .semibold, design: .rounded))
                                                .foregroundStyle(DailyOSTheme.eyebrow)
                                        }
                                    }

                                    if let msg = test5sStatusMessage {
                                        Text(msg)
                                            .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                                            .foregroundStyle(test5sIsError ? Color(hex: "#FF6B6B") : DailyOSTheme.emerald)
                                    }
                                }
                            }
                            .padding(16)
                            .ambientCard(cornerRadius: 20)
                        }

                        // 4. PHYSICAL MISSION (Stage 1)
                        VStack(alignment: .leading, spacing: 10) {
                            Text("PHYSICAL MISSION")
                                .eyebrowStyle()

                            VStack(alignment: .leading, spacing: 14) {
                                HStack {
                                    Text("Stage-1 Mission")
                                        .font(.system(size: 15, weight: .semibold, design: .rounded))
                                        .foregroundStyle(Color.white)
                                    Spacer()
                                    Picker("Stage-1 Physical Mission", selection: $selectedMission) {
                                        ForEach(MissionType.allCases) { mission in
                                            Label(mission.displayName, systemImage: mission.iconName)
                                                .tag(mission)
                                        }
                                    }
                                    .pickerStyle(.menu)
                                    .tint(DailyOSTheme.indigoGlow)
                                }

                                if selectedMission == .random {
                                    Text("Rolls daily among Squats, Steps\(WakeQRStorage.isRegistered ? ", and QR Scan" : " (register a QR in Settings to include QR Scan)") without repeating yesterday's mission.")
                                        .font(.system(size: 12, weight: .medium, design: .rounded))
                                        .foregroundStyle(DailyOSTheme.eyebrow)
                                }

                                // Squats Settings
                                if selectedMission == .squats || selectedMission == .random {
                                    Divider().overlay(DailyOSTheme.hairline)
                                    VStack(alignment: .leading, spacing: 6) {
                                        Stepper("Squats Target: \(repGoal) reps", value: $repGoal, in: 5...60, step: 5)
                                            .font(.system(size: 14, weight: .semibold, design: .rounded))
                                            .foregroundStyle(Color.white)
                                        Text("30s initial grace for Rep 1 → 5s per rep thereafter with stateful resume-volume penalty.")
                                            .font(.system(size: 11, weight: .medium, design: .rounded))
                                            .foregroundStyle(DailyOSTheme.eyebrow)
                                    }
                                }

                                // Steps Settings
                                if selectedMission == .steps || selectedMission == .random {
                                    Divider().overlay(DailyOSTheme.hairline)
                                    VStack(alignment: .leading, spacing: 10) {
                                        HStack {
                                            Text("Steps Target")
                                                .font(.system(size: 14, weight: .semibold, design: .rounded))
                                                .foregroundStyle(Color.white)
                                            Spacer()
                                            TextField("500", text: $customStepsText)
                                                .keyboardType(.numberPad)
                                                .multilineTextAlignment(.trailing)
                                                .font(.system(size: 15, weight: .bold, design: .rounded))
                                                .monospacedDigit()
                                                .foregroundStyle(DailyOSTheme.indigoGlow)
                                                .padding(.horizontal, 10)
                                                .padding(.vertical, 6)
                                                .frame(width: 78)
                                                .background(DailyOSTheme.inputSurface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                                .onChange(of: customStepsText) { _, newValue in
                                                    if let parsed = Int(newValue) {
                                                        stepGoal = max(50, min(5000, parsed))
                                                    }
                                                }
                                            Text("steps")
                                                .font(.system(size: 12, weight: .medium, design: .rounded))
                                                .foregroundStyle(DailyOSTheme.eyebrow)
                                        }

                                        HStack(spacing: 6) {
                                            ForEach(stepPresets, id: \.self) { preset in
                                                let active = stepGoal == preset
                                                Button {
                                                    stepGoal = preset
                                                    customStepsText = "\(preset)"
                                                } label: {
                                                    Text("\(preset)")
                                                        .font(.system(size: 12, weight: .bold, design: .rounded))
                                                        .monospacedDigit()
                                                        .frame(maxWidth: .infinity)
                                                        .padding(.vertical, 7)
                                                        .background(
                                                            active ? DailyOSTheme.indigoGlow : DailyOSTheme.inputSurface,
                                                            in: RoundedRectangle(cornerRadius: 9, style: .continuous)
                                                        )
                                                        .foregroundStyle(active ? Color.black : Color.white)
                                                }
                                                .buttonStyle(.plain)
                                            }
                                        }

                                        Stepper("Adjust Steps (±50)", value: Binding(
                                            get: { stepGoal },
                                            set: { newVal in
                                                stepGoal = max(50, min(5000, newVal))
                                                customStepsText = "\(stepGoal)"
                                            }
                                        ), in: 50...5000, step: 50)
                                        .font(.system(size: 13, weight: .medium, design: .rounded))
                                        .foregroundStyle(Color.white.opacity(0.85))

                                        Divider().overlay(DailyOSTheme.hairline)

                                        HStack {
                                            Text("Steps Time Limit")
                                                .font(.system(size: 14, weight: .semibold, design: .rounded))
                                                .foregroundStyle(Color.white)
                                            Spacer()
                                            Text(formattedLimitLabel)
                                                .font(.system(size: 15, weight: .bold, design: .rounded))
                                                .monospacedDigit()
                                                .foregroundStyle(DailyOSTheme.indigoGlow)
                                        }

                                        HStack(spacing: 6) {
                                            ForEach(timeLimitMinutePresets, id: \.self) { mins in
                                                let active = stepsLimitMinutes == mins && stepsLimitExtraSeconds == 0
                                                Button {
                                                    stepsLimitMinutes = mins
                                                    stepsLimitExtraSeconds = 0
                                                } label: {
                                                    Text("\(mins)m")
                                                        .font(.system(size: 12, weight: .bold, design: .rounded))
                                                        .monospacedDigit()
                                                        .frame(maxWidth: .infinity)
                                                        .padding(.vertical, 7)
                                                        .background(
                                                            active ? DailyOSTheme.indigoGlow : DailyOSTheme.inputSurface,
                                                            in: RoundedRectangle(cornerRadius: 9, style: .continuous)
                                                        )
                                                        .foregroundStyle(active ? Color.black : Color.white)
                                                }
                                                .buttonStyle(.plain)
                                            }
                                        }

                                        Stepper("Minutes: \(stepsLimitMinutes) min", value: $stepsLimitMinutes, in: 0...60, step: 1)
                                            .font(.system(size: 13, weight: .medium, design: .rounded))
                                            .foregroundStyle(Color.white.opacity(0.85))
                                        Stepper("Seconds: \(stepsLimitExtraSeconds) sec", value: $stepsLimitExtraSeconds, in: 0...55, step: 5)
                                            .font(.system(size: 13, weight: .medium, design: .rounded))
                                            .foregroundStyle(Color.white.opacity(0.85))
                                    }
                                }

                                // QR / Barcode Settings
                                if selectedMission == .qrBarcode || selectedMission == .random {
                                    Divider().overlay(DailyOSTheme.hairline)
                                    VStack(alignment: .leading, spacing: 6) {
                                        Stepper("QR Walk Grace: \(qrGraceSeconds)s", value: $qrGraceSeconds, in: 20...180, step: 10)
                                            .font(.system(size: 14, weight: .semibold, design: .rounded))
                                            .foregroundStyle(Color.white)
                                        HStack {
                                            Text("Wake QR Code Status")
                                                .font(.system(size: 12, weight: .medium, design: .rounded))
                                                .foregroundStyle(DailyOSTheme.eyebrow)
                                            Spacer()
                                            Text(WakeQRStorage.isRegistered ? "Registered" : "Not Set (Settings)")
                                                .font(.system(size: 12, weight: .bold, design: .rounded))
                                                .foregroundStyle(WakeQRStorage.isRegistered ? DailyOSTheme.emerald : DailyOSTheme.indigoGlow)
                                        }
                                    }
                                }
                            }
                            .padding(16)
                            .ambientCard(cornerRadius: 20)
                        }

                        // 4b. SECONDARY MAIN TASK (AFTER PRIMARY — BARCODE SCAN)
                        VStack(alignment: .leading, spacing: 10) {
                            Text("SECONDARY MAIN TASK (AFTER PRIMARY)")
                                .eyebrowStyle()

                            VStack(alignment: .leading, spacing: 12) {
                                Toggle(isOn: Binding(
                                    get: { secondaryMissionEnabled },
                                    set: { newValue in
                                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                        secondaryMissionEnabled = newValue
                                        if newValue && (secondaryBarcodeValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                            showingBarcodeScannerSheet = true
                                        }
                                    }
                                )) {
                                    HStack(spacing: 10) {
                                        Image(systemName: "barcode.viewfinder")
                                            .font(.system(size: 16, weight: .bold))
                                            .foregroundStyle(DailyOSTheme.solarAccent)
                                            .frame(width: 32, height: 32)
                                            .background(DailyOSTheme.solarAccent.opacity(0.15), in: RoundedRectangle(cornerRadius: 9, style: .continuous))

                                        VStack(alignment: .leading, spacing: 2) {
                                            Text("Add Barcode Scan After Primary")
                                                .font(.system(size: 14.5, weight: .semibold, design: .rounded))
                                                .foregroundStyle(Color.white)
                                            Text("Fires immediately after Stage 1 (e.g., Squats → Barcode)")
                                                .font(.system(size: 11, weight: .medium, design: .rounded))
                                                .foregroundStyle(DailyOSTheme.eyebrow)
                                        }
                                    }
                                }
                                .tint(DailyOSTheme.solarAccent)

                                if secondaryMissionEnabled {
                                    Divider().overlay(DailyOSTheme.hairline)

                                    HStack(spacing: 10) {
                                        if let code = secondaryBarcodeValue, !code.isEmpty {
                                            HStack(spacing: 6) {
                                                Image(systemName: "checkmark.circle.fill")
                                                    .font(.system(size: 12, weight: .bold))
                                                    .foregroundStyle(DailyOSTheme.emerald)
                                                Text(maskedBarcodeBadge(code))
                                                    .font(.system(size: 12.5, weight: .bold, design: .monospaced))
                                                    .foregroundStyle(DailyOSTheme.emerald)
                                            }
                                            .padding(.horizontal, 10)
                                            .padding(.vertical, 6)
                                            .background(DailyOSTheme.emerald.opacity(0.14), in: Capsule())
                                            .overlay(Capsule().stroke(DailyOSTheme.emerald.opacity(0.35), lineWidth: 1))
                                        } else {
                                            Text("No barcode scanned yet")
                                                .font(.system(size: 12, weight: .semibold, design: .rounded))
                                                .foregroundStyle(DailyOSTheme.solarAccent)
                                        }

                                        Spacer()

                                        Button {
                                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                            showingBarcodeScannerSheet = true
                                        } label: {
                                            Label(
                                                (secondaryBarcodeValue ?? "").isEmpty ? "Scan Now" : "Re-scan",
                                                systemImage: "camera.viewfinder"
                                            )
                                            .font(.system(size: 12, weight: .bold, design: .rounded))
                                            .foregroundStyle(Color.black)
                                            .padding(.horizontal, 12)
                                            .padding(.vertical, 7)
                                            .background(DailyOSTheme.solarAccent, in: Capsule())
                                        }
                                        .buttonStyle(.plain)
                                    }

                                    VStack(alignment: .leading, spacing: 5) {
                                        Text("Item Name")
                                            .font(.system(size: 12, weight: .semibold, design: .rounded))
                                            .foregroundStyle(DailyOSTheme.eyebrow)

                                        TextField(
                                            "",
                                            text: $secondaryBarcodeLabel,
                                            prompt: Text("e.g. Toothpaste, Bathroom Soap, Coffee").foregroundStyle(Color.white.opacity(0.32))
                                        )
                                        .font(.system(size: 14, weight: .semibold, design: .rounded))
                                        .foregroundStyle(Color.white)
                                        .padding(12)
                                        .background(DailyOSTheme.inputSurface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(DailyOSTheme.hairline, lineWidth: 1))
                                    }
                                }
                            }
                            .padding(16)
                            .ambientCard(
                                accent: secondaryMissionEnabled ? DailyOSTheme.solarAccent : nil,
                                cornerRadius: 20,
                                washOpacity: 0.06
                            )
                        }

                        // 5. BRAIN GAME (Stage 2)
                        VStack(alignment: .leading, spacing: 10) {
                            Text("BRAIN GAME")
                                .eyebrowStyle()

                            VStack(alignment: .leading, spacing: 12) {
                                HStack {
                                    Text("Stage-2 Activation")
                                        .font(.system(size: 15, weight: .semibold, design: .rounded))
                                        .foregroundStyle(Color.white)
                                    Spacer()
                                    Picker("Stage-2 Brain Game", selection: $selectedBrainGame) {
                                        ForEach(BrainGameMode.allCases) { mode in
                                            Label(mode.displayName, systemImage: mode.iconName)
                                                .tag(mode)
                                        }
                                    }
                                    .pickerStyle(.menu)
                                    .tint(DailyOSTheme.indigoGlow)
                                }

                                if selectedBrainGame == .random || selectedBrainGame == .reflexStrike {
                                    Divider().overlay(DailyOSTheme.hairline)
                                    Stepper("Reflex Strike Threshold: \(reflexThresholdMs) ms", value: $reflexThresholdMs, in: 180...350, step: 10)
                                        .font(.system(size: 14, weight: .semibold, design: .rounded))
                                        .foregroundStyle(Color.white)
                                }

                                if selectedBrainGame == .random {
                                    Text("Rotates daily across Reflex Strike, Memory Grid, Math Sprint, and Node Connect without repeating yesterday's game.")
                                        .font(.system(size: 12, weight: .medium, design: .rounded))
                                        .foregroundStyle(DailyOSTheme.eyebrow)
                                }
                            }
                            .padding(16)
                            .ambientCard(cornerRadius: 20)
                        }

                        // 6. STAGE 3 • MORNING ACTIVATION CHECKLIST
                        VStack(alignment: .leading, spacing: 10) {
                            Text("STAGE 3 • MORNING ACTIVATION")
                                .eyebrowStyle()

                            VStack(alignment: .leading, spacing: 14) {
                                Toggle(isOn: $stage3Enabled) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("Anti-Grogginess Wake Checklist")
                                            .font(.system(size: 15, weight: .semibold, design: .rounded))
                                            .foregroundStyle(Color.white)
                                        Text("Runs right after Stage 2 before alarm permanently dismisses")
                                            .font(.system(size: 11, weight: .medium, design: .rounded))
                                            .foregroundStyle(DailyOSTheme.eyebrow)
                                    }
                                }
                                .tint(DailyOSTheme.emerald)

                                if stage3Enabled {
                                    Divider().overlay(DailyOSTheme.hairline)

                                    // Time-limit preset pills
                                    HStack(spacing: 8) {
                                        Text("Countdown")
                                            .font(.system(size: 13, weight: .semibold, design: .rounded))
                                            .foregroundStyle(Color.white.opacity(0.85))
                                        Spacer()
                                        ForEach(stage3LimitPresets, id: \.seconds) { preset in
                                            let active = stage3TimeLimitSeconds == preset.seconds
                                            Button {
                                                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                                stage3TimeLimitSeconds = preset.seconds
                                            } label: {
                                                Text(preset.label)
                                                    .font(.system(size: 12, weight: .bold, design: .rounded))
                                                    .monospacedDigit()
                                                    .foregroundStyle(active ? Color.black : Color.white.opacity(0.8))
                                                    .padding(.horizontal, 11)
                                                    .padding(.vertical, 6)
                                                    .background(active ? DailyOSTheme.emerald : DailyOSTheme.inputSurface, in: Capsule())
                                            }
                                            .buttonStyle(MidnightPressButtonStyle())
                                        }
                                    }

                                    // Editable checklist steps (up to 5 items)
                                    VStack(spacing: 8) {
                                        ForEach(stage3ChecklistItems.indices, id: \.self) { idx in
                                            HStack(spacing: 8) {
                                                Text("\(idx + 1).")
                                                    .font(.system(size: 12, weight: .bold, design: .rounded))
                                                    .monospacedDigit()
                                                    .foregroundStyle(DailyOSTheme.emerald)
                                                    .frame(width: 18)

                                                TextField(
                                                    "Wake step",
                                                    text: Binding(
                                                        get: { stage3ChecklistItems[idx] },
                                                        set: { stage3ChecklistItems[idx] = $0 }
                                                    )
                                                )
                                                .font(.system(size: 14, weight: .medium, design: .rounded))
                                                .foregroundStyle(Color.white)

                                                if stage3ChecklistItems.count > 1 {
                                                    Button {
                                                        stage3ChecklistItems.remove(at: idx)
                                                    } label: {
                                                        Image(systemName: "minus.circle.fill")
                                                            .font(.system(size: 16))
                                                            .foregroundStyle(Color(hex: "#FF6B6B").opacity(0.85))
                                                    }
                                                    .buttonStyle(.plain)
                                                }
                                            }
                                            .padding(.horizontal, 12)
                                            .padding(.vertical, 10)
                                            .background(DailyOSTheme.inputSurface, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                                        }
                                    }

                                    if stage3ChecklistItems.count < 5 {
                                        HStack(spacing: 8) {
                                            TextField(
                                                "",
                                                text: $newStage3StepText,
                                                prompt: Text("Add activation step...").foregroundStyle(Color.white.opacity(0.32))
                                            )
                                            .font(.system(size: 13, weight: .medium, design: .rounded))
                                            .foregroundStyle(Color.white)

                                            Button("Add Step") {
                                                let clean = newStage3StepText.trimmingCharacters(in: .whitespacesAndNewlines)
                                                guard !clean.isEmpty, stage3ChecklistItems.count < 5 else { return }
                                                stage3ChecklistItems.append(clean)
                                                newStage3StepText = ""
                                            }
                                            .font(.system(size: 12, weight: .bold, design: .rounded))
                                            .foregroundStyle(Color.black)
                                            .padding(.horizontal, 11)
                                            .padding(.vertical, 6)
                                            .background(DailyOSTheme.emerald, in: Capsule())
                                            .buttonStyle(MidnightPressButtonStyle())
                                            .disabled(newStage3StepText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                                        }
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 8)
                                        .background(DailyOSTheme.inputSurface, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                                        .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).stroke(DailyOSTheme.hairline, lineWidth: 1))
                                    }

                                    Button("Reset Defaults") {
                                        stage3ChecklistItems = AlarmItem.defaultStage3ChecklistItems
                                        stage3TimeLimitSeconds = 120
                                    }
                                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                                    .foregroundStyle(DailyOSTheme.eyebrow)
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(16)
                            .ambientCard(accent: stage3Enabled ? DailyOSTheme.emerald : nil, cornerRadius: 20, washOpacity: 0.06)
                        }

                        // Delete Button when editing existing alarm
                        if let existing = alarmToEdit {
                            Button {
                                AlarmEngine.shared.stopPreview()
                                NotificationScheduler.shared.cancelAlarmBurstNotifications(for: existing.id)
                                modelContext.delete(existing)
                                SharedModelContainer.shared.save()
                                AlarmEngine.shared.syncWithAlarms()
                                dismiss()
                            } label: {
                                Text("Delete Alarm")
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

                // Sticky Full-Width Pill Save Button
                Button {
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    AlarmEngine.shared.stopPreview()
                    saveAlarm()
                    dismiss()
                } label: {
                    Text("Save")
                        .font(.system(size: 16, weight: .bold, design: .rounded))
                        .foregroundStyle(Color.black)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 16)
                        .background(DailyOSTheme.indigoGlow, in: Capsule())
                }
                .buttonStyle(MidnightPressStyle())
                .padding(.horizontal, 18)
                .padding(.vertical, 14)
            }
        }
        .preferredColorScheme(.dark)
        .environment(\.calendar, ISOWeekCalendar.current)
        .environment(\.locale, Locale(identifier: "en_GB"))
        .onAppear(perform: loadInitialValues)
        .onDisappear {
            AlarmEngine.shared.stopPreview()
        }
        .sheet(isPresented: $showingBarcodeScannerSheet, onDismiss: {
            if (secondaryBarcodeValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                secondaryMissionEnabled = false
            }
        }) {
            BarcodeScannerSheet { scannedValue in
                secondaryBarcodeValue = scannedValue
                secondaryMissionEnabled = true
            }
        }
    }

    private func maskedBarcodeBadge(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count <= 4 { return "\(trimmed) ✓" }
        return "••••\(trimmed.suffix(4)) ✓"
    }

    private func triggerFiveSecondNativeTest() {
        guard !isScheduling5sTest else { return }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        AlarmEngine.shared.stopPreview()
        isScheduling5sTest = true
        test5sStatusMessage = nil
        test5sIsError = false

        let cleanBarcode = secondaryBarcodeValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasValidBarcode = secondaryMissionEnabled && !(cleanBarcode ?? "").isEmpty
        let cleanBarcodeLabel = secondaryBarcodeLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        let config = EditorTestAlarmConfig(
            testID: UUID().uuidString,
            label: label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "5s Test Alarm" : label.trimmingCharacters(in: .whitespacesAndNewlines),
            soundID: selectedSoundscape.rawValue,
            missionTypeRaw: selectedMission.rawValue,
            repGoal: repGoal,
            stepGoal: max(50, min(5000, stepGoal)),
            stepsTimeLimitSeconds: totalStepsLimitSeconds,
            qrGraceSeconds: qrGraceSeconds,
            secondaryMissionEnabled: hasValidBarcode,
            secondaryBarcodeValue: hasValidBarcode ? cleanBarcode : nil,
            secondaryBarcodeLabel: cleanBarcodeLabel.isEmpty ? nil : cleanBarcodeLabel,
            brainGameModeRaw: selectedBrainGame.rawValue,
            reflexThresholdMs: reflexThresholdMs,
            stage3Enabled: stage3Enabled,
            stage3TimeLimitSeconds: stage3TimeLimitSeconds,
            stage3ChecklistItems: stage3ChecklistItems
        )

        Task {
            let result = await AlarmKitBridge.shared.scheduleFiveSecondTestAlarm(config: config)
            isScheduling5sTest = false
            switch result {
            case .success:
                test5sScheduledActive = true
                test5sIsError = false
                test5sStatusMessage = "Lock screen now — ringing in 5s…"
                UINotificationFeedbackGenerator().notificationOccurred(.success)
            case .failure(let error):
                test5sScheduledActive = false
                test5sIsError = true
                test5sStatusMessage = error.localizedDescription
                UINotificationFeedbackGenerator().notificationOccurred(.error)
            }
        }
    }

    private func soundPreviewCircleButton(for sound: AlarmSoundscape) -> some View {
        let isPlaying = audioManager.previewingSoundID == sound.rawValue
        return Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            AlarmEngine.shared.togglePreview(soundscape: sound)
        } label: {
            Image(systemName: isPlaying ? "stop.fill" : "speaker.wave.2.fill")
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(isPlaying ? Color.black : DailyOSTheme.indigoGlow)
                .frame(width: 34, height: 34)
                .background(
                    isPlaying ? DailyOSTheme.indigoGlow : DailyOSTheme.indigoGlow.opacity(0.16),
                    in: Circle()
                )
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isPlaying ? "Stop Preview" : "Play Live Preview")
    }

    private var formattedLimitLabel: String {
        let secs = totalStepsLimitSeconds
        let m = secs / 60
        let s = secs % 60
        return String(format: "%02d:%02d", m, s)
    }

    private func loadInitialValues() {
        let calendar = ISOWeekCalendar.current
        if let alarm = alarmToEdit {
            var comps = calendar.dateComponents([.year, .month, .day], from: Date())
            comps.hour = alarm.hour
            comps.minute = alarm.minute
            selectedTime = calendar.date(from: comps) ?? Date()
            label = alarm.label
            repeatDays = alarm.repeatDays
            selectedTone = alarm.tone
            selectedSoundscape = alarm.soundscape
            selectedMission = alarm.missionType
            repGoal = max(5, alarm.repGoal)
            stepGoal = max(50, min(5000, alarm.stepGoal))
            customStepsText = "\(stepGoal)"
            let limit = max(30, min(3600, alarm.stepsTimeLimitSeconds))
            stepsLimitMinutes = limit / 60
            stepsLimitExtraSeconds = limit % 60
            qrGraceSeconds = max(20, min(180, alarm.qrGraceSeconds))
            secondaryMissionEnabled = alarm.hasSecondaryBarcodeMission
            secondaryBarcodeValue = alarm.secondaryBarcodeValue
            secondaryBarcodeLabel = alarm.secondaryBarcodeLabel ?? ""
            selectedBrainGame = alarm.brainGameMode
            reflexThresholdMs = max(180, min(350, alarm.reflexThresholdMs))
            stage3Enabled = alarm.stage3Enabled
            stage3TimeLimitSeconds = alarm.stage3TimeLimitSeconds
            stage3ChecklistItems = alarm.stage3ChecklistItems
        } else {
            var comps = calendar.dateComponents([.year, .month, .day], from: Date())
            comps.hour = 7
            comps.minute = 0
            selectedTime = calendar.date(from: comps) ?? Date()
            label = ""
            selectedSoundscape = .goldenHour
            selectedMission = .random
            selectedBrainGame = .random
            repGoal = 15
            stepGoal = 500
            customStepsText = "500"
            stepsLimitMinutes = 10
            stepsLimitExtraSeconds = 0
            qrGraceSeconds = 60
            secondaryMissionEnabled = false
            secondaryBarcodeValue = nil
            secondaryBarcodeLabel = ""
            reflexThresholdMs = WakeQRStorage.defaultReflexThresholdMs
            stage3Enabled = true
            stage3TimeLimitSeconds = 120
            stage3ChecklistItems = AlarmItem.defaultStage3ChecklistItems
        }
    }

    private func saveAlarm() {
        let comps = ISOWeekCalendar.current.dateComponents([.hour, .minute], from: selectedTime)
        let hour = comps.hour ?? 7
        let minute = comps.minute ?? 0
        let cleanLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let clampedSteps = max(50, min(5000, stepGoal))
        let clampedTimeLimit = totalStepsLimitSeconds
        let cleanedBarcode = secondaryBarcodeValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasValidBarcode = !(cleanedBarcode ?? "").isEmpty
        let effectiveSecondaryEnabled = secondaryMissionEnabled && hasValidBarcode
        let cleanedBarcodeLabel = secondaryBarcodeLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedBarcodeLabel: String? = cleanedBarcodeLabel.isEmpty ? nil : cleanedBarcodeLabel

        if let alarm = alarmToEdit {
            alarm.label = cleanLabel
            alarm.hour = hour
            alarm.minute = minute
            alarm.repeatDays = repeatDays
            alarm.tone = selectedTone
            alarm.soundscape = selectedSoundscape
            alarm.missionType = selectedMission
            alarm.repGoal = repGoal
            alarm.stepGoal = clampedSteps
            alarm.stepsTimeLimitSeconds = clampedTimeLimit
            alarm.qrGraceSeconds = qrGraceSeconds
            alarm.secondaryMissionEnabled = effectiveSecondaryEnabled
            alarm.secondaryBarcodeValue = hasValidBarcode ? cleanedBarcode : nil
            alarm.secondaryBarcodeLabel = resolvedBarcodeLabel
            alarm.brainGameMode = selectedBrainGame
            alarm.reflexThresholdMs = reflexThresholdMs
            alarm.bedtimeReminderEnabled = false
            alarm.stage3Enabled = stage3Enabled
            alarm.stage3TimeLimitSeconds = stage3TimeLimitSeconds
            alarm.stage3ChecklistItems = stage3ChecklistItems
            alarm.lastTriggeredMinuteKey = ""
            alarm.isEnabled = true
            AlarmEngine.shared.clearAlarmDismissedForToday(alarmID: alarm.id)
            // Immediately cancel prior AlarmKit + UNUserNotificationCenter entries before re-syncing edited schedule
            NotificationScheduler.shared.cancelAlarmBurstNotifications(for: alarm.id)
        } else {
            let newAlarm = AlarmItem(
                label: cleanLabel,
                hour: hour,
                minute: minute,
                isEnabled: true,
                repeatDays: repeatDays,
                tone: selectedTone,
                soundID: selectedSoundscape.rawValue,
                missionType: selectedMission,
                repGoal: repGoal,
                stepGoal: clampedSteps,
                stepsTimeLimitSeconds: clampedTimeLimit,
                qrGraceSeconds: qrGraceSeconds,
                brainGameMode: selectedBrainGame,
                reflexThresholdMs: reflexThresholdMs,
                bedtimeReminderEnabled: false,
                stage3Enabled: stage3Enabled,
                stage3TimeLimitSeconds: stage3TimeLimitSeconds,
                stage3ChecklistItems: stage3ChecklistItems,
                secondaryMissionEnabled: effectiveSecondaryEnabled,
                secondaryBarcodeValue: hasValidBarcode ? cleanedBarcode : nil,
                secondaryBarcodeLabel: resolvedBarcodeLabel
            )
            modelContext.insert(newAlarm)
        }

        SharedModelContainer.shared.save()
        AlarmEngine.shared.syncWithAlarms()
    }
}
