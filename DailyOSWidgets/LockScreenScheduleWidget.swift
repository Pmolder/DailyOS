import WidgetKit
import SwiftUI

// MARK: - Zero-Touch Lock Screen Schedule Widget (.accessoryRectangular)

struct LockScreenScheduleEntry: TimelineEntry {
    let date: Date
    let currentBlock: WidgetScheduleBlock?
    let nextBlock: WidgetScheduleBlock?
    let followingBlock: WidgetScheduleBlock?
}

struct LockScreenScheduleProvider: TimelineProvider {
    func placeholder(in context: Context) -> LockScreenScheduleEntry {
        let now = Date()
        return LockScreenScheduleEntry(
            date: now,
            currentBlock: WidgetScheduleBlock(
                id: "sample-now",
                title: "Study",
                startDate: now,
                endDate: now.addingTimeInterval(3600),
                isWorkSession: true,
                isCompleted: false
            ),
            nextBlock: WidgetScheduleBlock(
                id: "sample-next",
                title: "Gym",
                startDate: now.addingTimeInterval(5400),
                endDate: now.addingTimeInterval(9000),
                isWorkSession: false,
                isCompleted: false
            ),
            followingBlock: nil
        )
    }

    func getSnapshot(in context: Context, completion: @escaping (LockScreenScheduleEntry) -> Void) {
        if context.isPreview {
            completion(placeholder(in: context))
            return
        }
        let now = Date()
        let snap = WidgetBridge.loadSnapshot()
        let blocks = Self.activeAndUpcomingBlocks(from: snap.todayScheduleBlocks, after: now)
        completion(makeEntry(at: now, blocks: blocks))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<LockScreenScheduleEntry>) -> Void) {
        let now = Date()
        let snap = WidgetBridge.loadSnapshot()
        let blocks = Self.activeAndUpcomingBlocks(from: snap.todayScheduleBlocks, after: now)

        // Build exact zero-touch transition instants: now + every startDate & endDate in the next 24h
        let horizon = now.addingTimeInterval(24 * 3600)
        var instants: [Date] = [now]
        for b in blocks {
            if b.startDate > now && b.startDate <= horizon {
                instants.append(b.startDate)
            }
            if b.endDate > now && b.endDate <= horizon {
                instants.append(b.endDate)
            }
        }

        // Deduplicate & sort transition dates (cap safely at 48 entries for iOS WidgetKit budget)
        var uniqueDates: [Date] = []
        for d in instants.sorted() {
            if let last = uniqueDates.last, abs(d.timeIntervalSince(last)) < 1.0 {
                continue
            }
            uniqueDates.append(d)
            if uniqueDates.count >= 48 { break }
        }

        // When no transition exists yet, schedule a gentle 15-minute refresh check
        if uniqueDates.count == 1 {
            uniqueDates.append(now.addingTimeInterval(15 * 60))
        }

        let entries = uniqueDates.map { instant in
            makeEntry(at: instant, blocks: blocks)
        }
        completion(Timeline(entries: entries, policy: .atEnd))
    }

    private static func activeAndUpcomingBlocks(
        from rawBlocks: [WidgetScheduleBlock],
        after referenceDate: Date
    ) -> [WidgetScheduleBlock] {
        rawBlocks
            .filter { !$0.isCompleted && $0.endDate > referenceDate }
            .sorted { lhs, rhs in
                if lhs.startDate != rhs.startDate { return lhs.startDate < rhs.startDate }
                return lhs.endDate < rhs.endDate
            }
    }

    private func makeEntry(at instant: Date, blocks: [WidgetScheduleBlock]) -> LockScreenScheduleEntry {
        // Exact Date comparisons only (never fragile day-key string filters)
        let valid = blocks.filter { !$0.isCompleted && $0.endDate > instant }
        let ongoing = valid.filter { $0.startDate <= instant && instant < $0.endDate }
        let active = ongoing.first(where: \.isWorkSession) ?? ongoing.first
        let upcoming = valid.filter { $0.startDate > instant }

        if let active {
            let next = upcoming.first(where: { $0.id != active.id })
            return LockScreenScheduleEntry(
                date: instant,
                currentBlock: active,
                nextBlock: next,
                followingBlock: nil
            )
        } else {
            let firstUp = upcoming.first
            let secondUp = upcoming.dropFirst().first
            return LockScreenScheduleEntry(
                date: instant,
                currentBlock: nil,
                nextBlock: firstUp,
                followingBlock: secondUp
            )
        }
    }
}

struct LockScreenScheduleWidgetView: View {
    let entry: LockScreenScheduleEntry

    private func hhmm(_ date: Date) -> String {
        let f = DateFormatter()
        f.calendar = WidgetBridge.isoCalendar
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone.current
        f.dateFormat = "HH:mm"
        return f.string(from: date)
    }

    private func windowRange(_ block: WidgetScheduleBlock) -> String {
        "\(hhmm(block.startDate))–\(hhmm(block.endDate))"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2.5) {
            if let current = entry.currentBlock {
                // Row 1: Active Regular (`[title] · 06:15–07:00`) or Active Work (`⚡ [title] · 13:30–14:30`)
                HStack(spacing: 3) {
                    Text(current.isWorkSession ? "⚡ \(current.title)" : current.title)
                        .font(.system(size: 13, weight: .bold, design: .rounded))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .layoutPriority(0)

                    Text("· \(windowRange(current))")
                        .font(.system(size: 11, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .layoutPriority(1)
                }

                // Row 2: Untruncated `Next: [nextTitle] · [HH:mm]`
                if let next = entry.nextBlock {
                    HStack(spacing: 3) {
                        Text("Next: \(next.title)")
                            .font(.system(size: 11.5, weight: .medium, design: .rounded))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .layoutPriority(0)

                        Text("· \(hhmm(next.startDate))")
                            .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .layoutPriority(1)
                    }
                } else {
                    Text("All clear next")
                        .font(.system(size: 11.5, weight: .medium, design: .rounded))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            } else if let next = entry.nextBlock {
                // Between tasks: Row 1 = `Next: [nextTitle]`, Row 2 = `07:00–07:30`, Row 3 (optional) = `Then: [title] · [HH:mm]`
                Text(next.isWorkSession ? "Next: ⚡ \(next.title)" : "Next: \(next.title)")
                    .font(.system(size: 13, weight: .bold, design: .rounded))
                    .lineLimit(1)
                    .truncationMode(.tail)

                Text(windowRange(next))
                    .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)

                if let thenBlock = entry.followingBlock {
                    HStack(spacing: 3) {
                        Text("Then: \(thenBlock.title)")
                            .font(.system(size: 11, weight: .medium, design: .rounded))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .layoutPriority(0)

                        Text("· \(hhmm(thenBlock.startDate))")
                            .font(.system(size: 11, weight: .semibold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .layoutPriority(1)
                    }
                }
            } else {
                Text("DailyOS")
                    .font(.system(size: 13, weight: .bold, design: .rounded))
                Text("All clear today")
                    .font(.system(size: 11.5, weight: .medium, design: .rounded))
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .containerBackground(.clear, for: .widget)
    }
}

struct LockScreenScheduleWidget: Widget {
    let kind: String = "LockScreenScheduleWidget"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: LockScreenScheduleProvider()) { entry in
            LockScreenScheduleWidgetView(entry: entry)
        }
        .configurationDisplayName("Up Next Schedule")
        .description("Zero-touch Lock Screen schedule flipping cleanly at each block's exact start time.")
        .supportedFamilies([.accessoryRectangular])
    }
}
