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
        let snap = WidgetBridge.loadSnapshot()
        completion(makeEntry(at: Date(), blocks: snap.todayScheduleBlocks))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<LockScreenScheduleEntry>) -> Void) {
        let now = Date()
        let snap = WidgetBridge.loadSnapshot()
        let blocks = snap.todayScheduleBlocks
            .filter { !$0.isCompleted && $0.endDate > now }
            .sorted { $0.startDate < $1.startDate }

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

        // Deduplicate & sort transition dates (cap at 48 entries for iOS WidgetKit budget)
        var uniqueDates: [Date] = []
        for d in instants.sorted() {
            if let last = uniqueDates.last, abs(d.timeIntervalSince(last)) < 2.0 {
                continue
            }
            uniqueDates.append(d)
            if uniqueDates.count >= 48 { break }
        }

        let entries = uniqueDates.map { instant in
            makeEntry(at: instant, blocks: blocks)
        }
        completion(Timeline(entries: entries, policy: .atEnd))
    }

    private func makeEntry(at instant: Date, blocks: [WidgetScheduleBlock]) -> LockScreenScheduleEntry {
        let active = blocks.first { !$0.isCompleted && $0.startDate <= instant && instant < $0.endDate }
        let upcoming = blocks.filter { !$0.isCompleted && $0.startDate > instant }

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
        f.timeZone = TimeZone.current
        f.dateFormat = "HH:mm"
        return f.string(from: date)
    }

    private func windowRange(_ block: WidgetScheduleBlock) -> String {
        "\(hhmm(block.startDate))–\(hhmm(block.endDate))"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            if let current = entry.currentBlock {
                // Active block right now (NO ticking countdown on Regular OR static widget)
                HStack(spacing: 4) {
                    if current.isWorkSession {
                        Image(systemName: "bolt.fill")
                            .font(.system(size: 11, weight: .bold))
                    }
                    Text(current.title)
                        .font(.system(size: 13.5, weight: .bold, design: .rounded))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text(windowRange(current))
                        .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .layoutPriority(1)
                }

                if let next = entry.nextBlock {
                    Text("Next: \(next.title) · \(hhmm(next.startDate))")
                        .font(.system(size: 11.5, weight: .medium, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else {
                    Text("All clear next")
                        .font(.system(size: 11.5, weight: .medium, design: .rounded))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            } else if let next = entry.nextBlock {
                // Between tasks
                HStack(spacing: 4) {
                    Text("Next: \(next.title)")
                        .font(.system(size: 13, weight: .bold, design: .rounded))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text(windowRange(next))
                        .font(.system(size: 11, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .layoutPriority(1)
                }

                if let thenBlock = entry.followingBlock {
                    Text("Then: \(thenBlock.title) · \(hhmm(thenBlock.startDate))")
                        .font(.system(size: 11.5, weight: .medium, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else {
                    Text("Free until \(hhmm(next.startDate))")
                        .font(.system(size: 11.5, weight: .medium, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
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
