import WidgetKit
import SwiftUI

// MARK: - Zero-Touch Multi-Task Lock Screen Schedule Widget (.accessoryRectangular)

struct LockScreenScheduleEntry: TimelineEntry {
    let date: Date
    /// All currently overlapping active blocks sorted by `endDate` ascending (soonest-ending first).
    let activeBlocks: [WidgetScheduleBlock]
    let nextBlock: WidgetScheduleBlock?
    let followingBlock: WidgetScheduleBlock?
}

struct LockScreenScheduleProvider: TimelineProvider {
    func placeholder(in context: Context) -> LockScreenScheduleEntry {
        let now = Date()
        return LockScreenScheduleEntry(
            date: now,
            activeBlocks: [
                WidgetScheduleBlock(
                    id: "sample-now",
                    title: "Study",
                    startDate: now,
                    endDate: now.addingTimeInterval(3600),
                    isWorkSession: true,
                    isCompleted: false
                )
            ],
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

        // Exact zero-touch transition instants: now + every block's startDate & endDate over the next 24h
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
        // Exact Date comparisons only; sort overlapping active blocks by endDate ascending (soonest-ending first)
        let valid = blocks.filter { !$0.isCompleted && $0.endDate > instant }
        let activeNow = valid
            .filter { $0.startDate <= instant && instant < $0.endDate }
            .sorted { lhs, rhs in
                if lhs.endDate != rhs.endDate { return lhs.endDate < rhs.endDate }
                return lhs.startDate < rhs.startDate
            }
        let activeIDs = Set(activeNow.map(\.id))
        let upcoming = valid.filter { $0.startDate > instant && !activeIDs.contains($0.id) }

        if !activeNow.isEmpty {
            return LockScreenScheduleEntry(
                date: instant,
                activeBlocks: activeNow,
                nextBlock: upcoming.first,
                followingBlock: nil
            )
        } else {
            return LockScreenScheduleEntry(
                date: instant,
                activeBlocks: [],
                nextBlock: upcoming.first,
                followingBlock: upcoming.dropFirst().first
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

    @ViewBuilder
    private func activeRow(_ block: WidgetScheduleBlock, isPrimary: Bool, extraCount: Int = 0) -> some View {
        HStack(spacing: 3) {
            Text(block.isWorkSession ? "⚡ \(block.title)" : block.title)
                .font(.system(size: isPrimary ? 12.5 : 11.5, weight: isPrimary ? .bold : .semibold, design: .rounded))
                .foregroundStyle(isPrimary ? .primary : .secondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .layoutPriority(0)

            Text("· \(windowRange(block))")
                .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .layoutPriority(1)

            if extraCount > 0 {
                Text("+\(extraCount)")
                    .font(.system(size: 9.5, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: true, vertical: false)
                    .layoutPriority(1)
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2.5) {
            if entry.activeBlocks.count >= 2 {
                // Dual-row overlapping active tasks: Row 1 = soonest-ending, Row 2 = longer outer block (+N if 3+)
                activeRow(entry.activeBlocks[0], isPrimary: true)
                activeRow(entry.activeBlocks[1], isPrimary: false, extraCount: max(0, entry.activeBlocks.count - 2))
            } else if let current = entry.activeBlocks.first {
                // Single active block: Row 1 = active task + window, Row 2 = Next: [title] · [HH:mm]
                activeRow(current, isPrimary: true)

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
                // Between tasks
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
        .description("Zero-touch Lock Screen schedule flipping cleanly between single and overlapping blocks.")
        .supportedFamilies([.accessoryRectangular])
    }
}
