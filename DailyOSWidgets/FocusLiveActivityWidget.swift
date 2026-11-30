import ActivityKit
import WidgetKit
import SwiftUI

/// Upgraded Work Session Lock Screen Live Activity (iPhone 13 Pro–first Midnight Obsidian):
/// - Left: ONE single glowing 46×46pt circular progress ring (never duplicated!)
/// - Center: Bold Work task title + worked badge (`14m worked`, green active / amber paused) + upcoming task (`Next: Gym · 17:00`)
/// - Right: Live-ticking time remaining (`Text(timerInterval: startDate...endDate, countsDown: true)`) + subtle `left` label
struct FocusLiveActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: FocusActivityAttributes.self) { context in
            FocusLockScreenBannerView(context: context)
                .activityBackgroundTint(Color.dailyHex("#09090D"))
                .activitySystemActionForegroundColor(Color.white)
        } dynamicIsland: { context in
            let stateColor = context.state.isPaused ? Color.dailyHex("#F59E0B") : Color.dailyHex("#34D399")
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    ZStack {
                        Circle()
                            .fill(stateColor.opacity(0.18))
                            .frame(width: 36, height: 36)
                        Image(systemName: context.state.isPaused ? "pause.fill" : "bolt.fill")
                            .font(.system(size: 14, weight: .bold))
                            .foregroundStyle(stateColor)
                    }
                }
                DynamicIslandExpandedRegion(.trailing) {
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
                DynamicIslandExpandedRegion(.center) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(context.attributes.taskTitle)
                            .font(.system(size: 14, weight: .bold, design: .rounded))
                            .foregroundStyle(Color.white)
                            .lineLimit(1)

                        Text("\(context.state.workedMinutes)m worked")
                            .font(.system(size: 11, weight: .bold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(stateColor)
                            .lineLimit(1)
                    }
                }
                DynamicIslandExpandedRegion(.bottom) {
                    Text(context.state.nextTaskSummary ?? "Last block today")
                        .font(.system(size: 11, weight: .medium, design: .rounded))
                        .foregroundStyle(Color.white.opacity(0.65))
                        .lineLimit(1)
                }
            } compactLeading: {
                Image(systemName: context.state.isPaused ? "pause.fill" : "bolt.fill")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(stateColor)
            } compactTrailing: {
                Text(
                    timerInterval: context.state.startDate...context.state.endDate,
                    countsDown: true
                )
                .font(.system(size: 11, weight: .bold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(Color.white)
                .frame(maxWidth: 46, alignment: .trailing)
            } minimal: {
                Image(systemName: "bolt.fill")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(stateColor)
            }
            .keylineTint(stateColor)
        }
    }
}

// MARK: - Work Session Lock Screen Banner (Time Left + Time Worked + Upcoming Task)

private struct FocusLockScreenBannerView: View {
    let context: ActivityViewContext<FocusActivityAttributes>

    private var statusColor: Color {
        context.state.isPaused ? Color.dailyHex("#F59E0B") : Color.dailyHex("#34D399")
    }

    var body: some View {
        ZStack {
            Color.dailyHex("#09090D")
            RadialGradient(
                colors: [statusColor.opacity(0.18), statusColor.opacity(0.0)],
                center: .leading,
                startRadius: 4,
                endRadius: 170
            )

            HStack(spacing: 14) {
                // Left: Single Glowing 46x46pt Circular Progress Ring (Wall-Clock Continuous)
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

                // Center: Work Title + Active Worked Pill + Upcoming Task
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 7) {
                        Text(context.attributes.taskTitle)
                            .font(.system(size: 15.5, weight: .bold, design: .rounded))
                            .foregroundStyle(Color.white)
                            .lineLimit(1)

                        Text("\(context.state.workedMinutes)m worked")
                            .font(.system(size: 10.5, weight: .bold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(statusColor)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2.5)
                            .background(statusColor.opacity(0.16), in: Capsule())
                            .lineLimit(1)
                            .layoutPriority(1)
                    }

                    Text(context.state.nextTaskSummary ?? "Last block today")
                        .font(.system(size: 12, weight: .medium, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(Color.white.opacity(0.62))
                        .lineLimit(1)
                }

                Spacer(minLength: 6)

                // Right: Live-Ticking Time Remaining + Subtle `left` Label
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
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
        }
    }
}
