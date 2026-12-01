import ActivityKit
import WidgetKit
import SwiftUI

/// Lock Screen & Dynamic Island Live Activity (Midnight Obsidian):
/// - Work Session (`isRegularTask == false`): single 46x46 circular progress ring, bold title + `Xm worked` pill + untruncated `Next: [title] · [HH:mm]`, live ticking countdown + `left`.
/// - Calm Regular Mode (`isRegularTask == true`): calm slate/indigo calendar icon ring, bold title + untruncated `Next: [title] · [HH:mm]` (no `0m worked` badge), static scheduled window (`06:15–07:00`, zero ticking countdown).
struct FocusLiveActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: FocusActivityAttributes.self) { context in
            FocusLockScreenBannerView(context: context)
                .activityBackgroundTint(Color.dailyHex("#09090D"))
                .activitySystemActionForegroundColor(Color.white)
        } dynamicIsland: { context in
            let isRegular = context.state.isRegularTask
            let stateColor: Color = isRegular
                ? Color.dailyHex("#8B7CFF")
                : (context.state.isPaused ? Color.dailyHex("#F59E0B") : Color.dailyHex("#34D399"))
            let iconName: String = isRegular
                ? "calendar.badge.clock"
                : (context.state.isPaused ? "pause.fill" : "bolt.fill")

            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    ZStack {
                        Circle()
                            .fill(stateColor.opacity(0.18))
                            .frame(width: 36, height: 36)
                        Image(systemName: iconName)
                            .font(.system(size: 14, weight: .bold))
                            .foregroundStyle(stateColor)
                    }
                }
                DynamicIslandExpandedRegion(.trailing) {
                    if isRegular {
                        VStack(alignment: .trailing, spacing: 1) {
                            Text(context.state.resolvedTimeRangeLabel)
                                .font(.system(size: 13.5, weight: .bold, design: .rounded))
                                .monospacedDigit()
                                .foregroundStyle(Color.white)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .layoutPriority(1)

                            Text("scheduled")
                                .font(.system(size: 10, weight: .semibold, design: .rounded))
                                .foregroundStyle(Color.dailyHex("#7D7E8A"))
                        }
                    } else {
                        VStack(alignment: .trailing, spacing: 1) {
                            Text(
                                timerInterval: context.state.startDate...context.state.endDate,
                                countsDown: true
                            )
                            .font(.system(size: 15, weight: .bold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(Color.white)
                            .multilineTextAlignment(.trailing)
                            .frame(maxWidth: 66, alignment: .trailing)

                            Text("left")
                                .font(.system(size: 10, weight: .semibold, design: .rounded))
                                .foregroundStyle(Color.dailyHex("#7D7E8A"))
                        }
                    }
                }
                DynamicIslandExpandedRegion(.center) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(context.attributes.taskTitle)
                            .font(.system(size: 14, weight: .bold, design: .rounded))
                            .foregroundStyle(Color.white)
                            .lineLimit(1)
                            .truncationMode(.tail)

                        if !isRegular {
                            Text("\(context.state.workedMinutes)m worked")
                                .font(.system(size: 11, weight: .bold, design: .rounded))
                                .monospacedDigit()
                                .foregroundStyle(stateColor)
                                .lineLimit(1)
                        }
                    }
                }
                DynamicIslandExpandedRegion(.bottom) {
                    FocusLiveActivityNextTaskRow(state: context.state, fontSize: 11)
                }
            } compactLeading: {
                Image(systemName: iconName)
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(stateColor)
            } compactTrailing: {
                if isRegular {
                    Text(context.state.resolvedTimeRangeLabel)
                        .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(Color.white)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                } else {
                    Text(
                        timerInterval: context.state.startDate...context.state.endDate,
                        countsDown: true
                    )
                    .font(.system(size: 11, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(Color.white)
                    .frame(maxWidth: 46, alignment: .trailing)
                }
            } minimal: {
                Image(systemName: iconName)
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(stateColor)
            }
            .keylineTint(stateColor)
        }
    }
}

// MARK: - Untruncated Next-Task Line (`Next: [title] · [HH:mm]`)

private struct FocusLiveActivityNextTaskRow: View {
    let state: FocusActivityAttributes.ContentState
    var fontSize: CGFloat = 12

    var body: some View {
        if let next = state.resolvedNextTask {
            HStack(spacing: 4) {
                Text("Next: \(next.title)")
                    .font(.system(size: fontSize, weight: .medium, design: .rounded))
                    .foregroundStyle(Color.white.opacity(0.65))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .layoutPriority(0)

                if let startTime = next.startTime, !startTime.isEmpty {
                    Text("· \(startTime)")
                        .font(.system(size: fontSize, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(Color.white.opacity(0.84))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .layoutPriority(1)
                }
            }
        } else {
            Text(state.nextTaskSummary ?? "Last block today")
                .font(.system(size: fontSize, weight: .medium, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(Color.white.opacity(0.62))
                .lineLimit(1)
        }
    }
}

// MARK: - Lock Screen Banner (Work Session Countdown OR Calm Regular Static Window)

private struct FocusLockScreenBannerView: View {
    let context: ActivityViewContext<FocusActivityAttributes>

    private var isRegular: Bool {
        context.state.isRegularTask
    }

    private var statusColor: Color {
        if isRegular {
            return Color.dailyHex("#8B7CFF")
        }
        return context.state.isPaused ? Color.dailyHex("#F59E0B") : Color.dailyHex("#34D399")
    }

    var body: some View {
        ZStack {
            Color.dailyHex("#09090D")
            RadialGradient(
                colors: [statusColor.opacity(isRegular ? 0.14 : 0.18), statusColor.opacity(0.0)],
                center: .leading,
                startRadius: 4,
                endRadius: 170
            )

            HStack(spacing: 14) {
                // Left: Calm static slate/indigo ring for Regular, or single 46x46 progress ring for Work
                if isRegular {
                    ZStack {
                        Circle()
                            .fill(Color.dailyHex("#141419"))
                            .frame(width: 46, height: 46)

                        Circle()
                            .stroke(statusColor.opacity(0.42), lineWidth: 2.5)
                            .frame(width: 46, height: 46)

                        Image(systemName: "calendar.badge.clock")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(statusColor)
                    }
                } else {
                    ZStack {
                        Circle()
                            .fill(Color.dailyHex("#141419"))
                            .frame(width: 46, height: 46)

                        ProgressView(
                            timerInterval: context.state.startDate...context.state.endDate,
                            countsDown: false
                        ) {
                            EmptyView()
                        } currentValueLabel: {
                            EmptyView()
                        }
                        .progressViewStyle(.circular)
                        .tint(statusColor)
                        .frame(width: 46, height: 46)

                        Image(systemName: context.state.isPaused ? "pause.fill" : "bolt.fill")
                            .font(.system(size: 15, weight: .bold))
                            .foregroundStyle(statusColor)
                    }
                }

                // Center: Bold Title (+ Worked Pill for Work ONLY) + Untruncated Next Task
                VStack(alignment: .leading, spacing: 4) {
                    if isRegular {
                        Text(context.attributes.taskTitle)
                            .font(.system(size: 15.5, weight: .bold, design: .rounded))
                            .foregroundStyle(Color.white)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    } else {
                        HStack(spacing: 7) {
                            Text(context.attributes.taskTitle)
                                .font(.system(size: 15.5, weight: .bold, design: .rounded))
                                .foregroundStyle(Color.white)
                                .lineLimit(1)
                                .truncationMode(.tail)
                                .layoutPriority(0)

                            Text("\(context.state.workedMinutes)m worked")
                                .font(.system(size: 10.5, weight: .bold, design: .rounded))
                                .monospacedDigit()
                                .foregroundStyle(statusColor)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2.5)
                                .background(statusColor.opacity(0.16), in: Capsule())
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .layoutPriority(1)
                        }
                    }

                    FocusLiveActivityNextTaskRow(state: context.state, fontSize: 12)
                }
                .layoutPriority(0)

                Spacer(minLength: 6)

                // Right: Static Time Window for Regular (ZERO ticking countdown) OR Live Countdown for Work
                if isRegular {
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(context.state.resolvedTimeRangeLabel)
                            .font(.system(size: 14.5, weight: .bold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(Color.white)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .layoutPriority(1)

                        Text("scheduled")
                            .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                            .foregroundStyle(Color.dailyHex("#7D7E8A"))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    .fixedSize(horizontal: true, vertical: false)
                    .layoutPriority(1)
                } else {
                    VStack(alignment: .trailing, spacing: 1) {
                        Text(
                            timerInterval: context.state.startDate...context.state.endDate,
                            countsDown: true
                        )
                        .font(.system(size: 19, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(Color.white)
                        .multilineTextAlignment(.trailing)
                        .frame(minWidth: 52, alignment: .trailing)

                        Text("left")
                            .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                            .foregroundStyle(Color.dailyHex("#7D7E8A"))
                    }
                    .fixedSize(horizontal: true, vertical: false)
                    .layoutPriority(1)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
        }
    }
}
