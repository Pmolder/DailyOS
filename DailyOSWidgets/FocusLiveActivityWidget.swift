import ActivityKit
import WidgetKit
import SwiftUI

/// High-Contrast Lock Screen & Dynamic Island Live Activity (supports stacked concurrent Work sessions):
/// - Explicit high-contrast dark slate tint `Color(red: 0.07, green: 0.08, blue: 0.12)` + `.white` primary text
///   (never black-on-black and never passes reversed/zero-length `timerInterval:` ranges!).
/// - Work Session (`isRegularTask == false`): single `40×40` circular progress ring (`.green` active / `.orange` paused),
///   bold white title + `Xm worked` pill + untruncated `Next: [title] · [HH:mm]`, live countdown + `left`.
/// - Calm Regular Mode (`isRegularTask == true`): calm slate/indigo calendar ring, bold white title + untruncated `Next`,
///   static scheduled window (`06:15–07:00`, zero ticking countdown, zero `0m worked` badge).
struct FocusLiveActivityWidget: Widget {
    private static let lockScreenTint = Color(red: 0.07, green: 0.08, blue: 0.12)

    var body: some WidgetConfiguration {
        ActivityConfiguration(for: FocusActivityAttributes.self) { context in
            FocusLockScreenBannerView(context: context)
                .activityBackgroundTint(Self.lockScreenTint)
                .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            let isRegular = context.state.isRegularTask
            let safeRange = context.state.safeTimerRange
            let stateColor: Color = isRegular
                ? Color.dailyHex("#8B7CFF")
                : (context.state.isPaused ? .orange : .green)
            let iconName: String = isRegular
                ? "calendar.badge.clock"
                : (context.state.isPaused ? "pause.fill" : "bolt.fill")

            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    ZStack {
                        Circle()
                            .fill(stateColor.opacity(0.20))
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
                                .foregroundStyle(.white)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .layoutPriority(1)

                            Text("scheduled")
                                .font(.system(size: 10, weight: .semibold, design: .rounded))
                                .foregroundStyle(.white.opacity(0.65))
                        }
                    } else {
                        VStack(alignment: .trailing, spacing: 1) {
                            Text(timerInterval: safeRange, countsDown: true)
                                .font(.system(size: 15, weight: .bold, design: .rounded))
                                .monospacedDigit()
                                .foregroundStyle(.white)
                                .multilineTextAlignment(.trailing)
                                .frame(maxWidth: 68, alignment: .trailing)

                            Text("left")
                                .font(.system(size: 10, weight: .semibold, design: .rounded))
                                .foregroundStyle(.white.opacity(0.65))
                        }
                    }
                }
                DynamicIslandExpandedRegion(.center) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(context.attributes.taskTitle)
                            .font(.system(size: 14, weight: .bold, design: .rounded))
                            .foregroundStyle(.white)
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
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                } else {
                    Text(timerInterval: safeRange, countsDown: true)
                        .font(.system(size: 11, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(.white)
                        .frame(maxWidth: 48, alignment: .trailing)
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
                    .foregroundStyle(.white.opacity(0.72))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .layoutPriority(0)

                if let startTime = next.startTime, !startTime.isEmpty {
                    Text("· \(startTime)")
                        .font(.system(size: fontSize, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(.white.opacity(0.90))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .layoutPriority(1)
                }
            }
        } else {
            Text(state.nextTaskSummary ?? "Last block today")
                .font(.system(size: fontSize, weight: .medium, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(.white.opacity(0.68))
                .lineLimit(1)
        }
    }
}

// MARK: - High-Contrast Lightweight Lock Screen Banner

private struct FocusLockScreenBannerView: View {
    let context: ActivityViewContext<FocusActivityAttributes>

    private var isRegular: Bool {
        context.state.isRegularTask
    }

    private var safeRange: ClosedRange<Date> {
        context.state.safeTimerRange
    }

    private var statusColor: Color {
        if isRegular {
            return Color.dailyHex("#8B7CFF")
        }
        return context.state.isPaused ? .orange : .green
    }

    var body: some View {
        HStack(spacing: 12) {
            // Left: Calm static ring for Regular OR single 40x40 circular progress ring for Work
            if isRegular {
                ZStack {
                    Circle()
                        .stroke(statusColor.opacity(0.45), lineWidth: 2.5)
                        .frame(width: 40, height: 40)

                    Image(systemName: "calendar.badge.clock")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(statusColor)
                }
                .frame(width: 40, height: 40)
            } else {
                ZStack {
                    ProgressView(timerInterval: safeRange, countsDown: false) {
                        EmptyView()
                    } currentValueLabel: {
                        EmptyView()
                    }
                    .progressViewStyle(.circular)
                    .tint(statusColor)
                    .frame(width: 40, height: 40)

                    Image(systemName: context.state.isPaused ? "pause.fill" : "bolt.fill")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(statusColor)
                }
                .frame(width: 40, height: 40)
            }

            // Center: Bold White Title (+ Worked Pill for Work ONLY) + Untruncated Next Task
            VStack(alignment: .leading, spacing: 4) {
                if isRegular {
                    Text(context.attributes.taskTitle)
                        .font(.system(size: 15.5, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .truncationMode(.tail)
                } else {
                    HStack(spacing: 6) {
                        Text(context.attributes.taskTitle)
                            .font(.system(size: 15.5, weight: .bold, design: .rounded))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .layoutPriority(0)

                        Text("\(context.state.workedMinutes)m worked")
                            .font(.system(size: 10.5, weight: .bold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(statusColor)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2.5)
                            .background(statusColor.opacity(0.20), in: Capsule())
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .layoutPriority(1)
                    }
                }

                FocusLiveActivityNextTaskRow(state: context.state, fontSize: 12)
            }
            .layoutPriority(0)

            Spacer(minLength: 6)

            // Right: Static Scheduled Window for Regular OR Live-Ticking Countdown + `left` for Work
            if isRegular {
                VStack(alignment: .trailing, spacing: 2) {
                    Text(context.state.resolvedTimeRangeLabel)
                        .font(.system(size: 14, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)

                    Text("scheduled")
                        .font(.system(size: 10, weight: .semibold, design: .rounded))
                        .foregroundStyle(.white.opacity(0.62))
                }
                .fixedSize(horizontal: true, vertical: false)
                .layoutPriority(1)
            } else {
                VStack(alignment: .trailing, spacing: 1) {
                    Text(timerInterval: safeRange, countsDown: true)
                        .font(.system(size: 19, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.trailing)
                        .frame(minWidth: 52, alignment: .trailing)

                    Text("left")
                        .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                        .foregroundStyle(.white.opacity(0.65))
                }
                .fixedSize(horizontal: true, vertical: false)
                .layoutPriority(1)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .foregroundStyle(.white)
    }
}
