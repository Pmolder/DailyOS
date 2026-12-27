import SwiftUI
import Combine

/// High-craft GitHub-style ISO-8601 (Mon–Sun) contribution heatmap rendered cleanly
/// across Habit Feed Cards, Habit Detail, Notes Story view, and Full-Year Analytics.
struct HabitHeatmapGridView: View {
    let habit: HabitItem
    let logMap: [String: HabitLog]
    var weeksCount: Int = 28
    var yearFilter: Int? = nil
    var showAxes: Bool = false
    var highlightNoteDays: Bool = false
    var onSelectDay: ((String) -> Void)? = nil

    private let daysPerWeek = 7

    /// Builds column-major week columns (Row 0 = Monday ... Row 6 = Sunday).
    private var columns: [[Date?]] {
        let cal = ISOWeekCalendar.current
        let today = cal.startOfDay(for: Date())

        if let year = yearFilter {
            guard let jan1 = cal.date(from: DateComponents(year: year, month: 1, day: 1)),
                  let dec31 = cal.date(from: DateComponents(year: year, month: 12, day: 31)) else {
                return []
            }
            let firstMonday = ISOWeekCalendar.startOfMondayWeek(for: jan1)
            let lastMonday = ISOWeekCalendar.startOfMondayWeek(for: dec31)
            let totalWeeks = max(1, ((cal.dateComponents([.day], from: firstMonday, to: lastMonday).day ?? 0) / 7) + 1)

            var result: [[Date?]] = []
            for w in 0..<totalWeeks {
                var col: [Date?] = []
                for d in 0..<daysPerWeek {
                    if let dt = cal.date(byAdding: .day, value: w * 7 + d, to: firstMonday),
                       cal.component(.year, from: dt) == year {
                        col.append(dt)
                    } else {
                        col.append(nil)
                    }
                }
                result.append(col)
            }
            return result
        }

        let currentMonday = ISOWeekCalendar.startOfMondayWeek(for: today)
        guard let firstMonday = cal.date(byAdding: .day, value: -(weeksCount - 1) * 7, to: currentMonday) else {
            return []
        }

        var result: [[Date?]] = []
        for w in 0..<weeksCount {
            var col: [Date?] = []
            for d in 0..<daysPerWeek {
                if let dt = cal.date(byAdding: .day, value: w * 7 + d, to: firstMonday), dt <= today {
                    col.append(dt)
                } else {
                    col.append(nil)
                }
            }
            result.append(col)
        }
        return result
    }

    /// Computes approximate month label positions across columns when `showAxes == true`.
    private var monthMarkers: [(weekIndex: Int, label: String)] {
        let cal = ISOWeekCalendar.current
        let formatter = DateFormatter()
        formatter.calendar = cal
        formatter.timeZone = TimeZone.current
        formatter.dateFormat = "MMM"

        var markers: [(Int, String)] = []
        var lastMonth: Int = -1
        for (wIdx, col) in columns.enumerated() {
            guard let firstValid = col.compactMap({ $0 }).first else { continue }
            let m = cal.component(.month, from: firstValid)
            if m != lastMonth {
                lastMonth = m
                // Avoid crowding adjacent labels on the first 2 columns
                if let prev = markers.last, wIdx - prev.0 < 3 { continue }
                markers.append((wIdx, formatter.string(from: firstValid)))
            }
        }
        return markers
    }

    var body: some View {
        let cols = columns
        let colCount = max(1, cols.count)
        let accent = habit.accentColor
        let spacing: CGFloat = yearFilter != nil ? 2.0 : 2.5

        VStack(alignment: .leading, spacing: 4) {
            if showAxes {
                HStack(spacing: 0) {
                    Spacer().frame(width: 24)
                    GeometryReader { geo in
                        let stepX = geo.size.width / CGFloat(colCount)
                        ZStack(alignment: .leading) {
                            ForEach(monthMarkers, id: \.weekIndex) { marker in
                                Text(marker.label)
                                    .font(.system(size: 9, weight: .medium, design: .rounded))
                                    .foregroundStyle(DailyOSTheme.eyebrow)
                                    .offset(x: CGFloat(marker.weekIndex) * stepX)
                            }
                        }
                    }
                    .frame(height: 12)
                }
            }

            HStack(alignment: .top, spacing: 4) {
                if showAxes {
                    GeometryReader { geo in
                        let rowH = (geo.size.height - spacing * 6) / 7.0
                        ZStack(alignment: .topLeading) {
                            axisLabel("Tue", y: (rowH + spacing) * 1)
                            axisLabel("Thu", y: (rowH + spacing) * 3)
                            axisLabel("Sat", y: (rowH + spacing) * 5)
                        }
                    }
                    .frame(width: 20, height: gridHeight(forColumns: colCount))
                }

                GeometryReader { geo in
                    let totalSpacingX = spacing * CGFloat(max(0, colCount - 1))
                    let cellW = max(2.0, (geo.size.width - totalSpacingX) / CGFloat(colCount))
                    let cellSize = min(cellW, yearFilter != nil ? 7.5 : 10.5)
                    let actualGridW = (cellSize * CGFloat(colCount)) + totalSpacingX
                    let xOffset = max(0, (geo.size.width - actualGridW) / 2.0)

                    ZStack(alignment: .topLeading) {
                        Canvas { context, _ in
                            let corner = max(1.5, cellSize * 0.28)
                            for w in 0..<cols.count {
                                let x = xOffset + CGFloat(w) * (cellSize + spacing)
                                for d in 0..<daysPerWeek {
                                    let y = CGFloat(d) * (cellSize + spacing)
                                    let rect = CGRect(x: x, y: y, width: cellSize, height: cellSize)

                                    guard let date = cols[w][d] else {
                                        continue
                                    }

                                    let ratio = HabitMetricsEngine.progressRatio(for: habit, on: date, logMap: logMap)
                                    let fill = cellColor(for: ratio, accent: accent)
                                    let rounded = Path(roundedRect: rect, cornerRadius: corner)
                                    context.fill(rounded, with: .color(fill))

                                    if highlightNoteDays {
                                        let key = HabitItem.dateKey(for: date)
                                        if logMap[key]?.hasNote == true {
                                            // Hollow dark center dot indicating a written story note on this day
                                            let dotSize = max(2.4, cellSize * 0.42)
                                            let dotRect = CGRect(
                                                x: rect.midX - dotSize / 2,
                                                y: rect.midY - dotSize / 2,
                                                width: dotSize,
                                                height: dotSize
                                            )
                                            context.fill(Path(ellipseIn: dotRect), with: .color(DailyOSTheme.canvas))
                                            context.stroke(
                                                Path(roundedRect: rect.insetBy(dx: 0.4, dy: 0.4), cornerRadius: corner),
                                                with: .color(Color.white.opacity(0.65)),
                                                lineWidth: 0.8
                                            )
                                        }
                                    }
                                }
                            }
                        }

                        if let onSelectDay {
                            Color.clear
                                .contentShape(Rectangle())
                                .gesture(
                                    SpatialTapGesture()
                                        .onEnded { value in
                                            let localX = value.location.x - xOffset
                                            let localY = value.location.y
                                            let w = Int(localX / (cellSize + spacing))
                                            let d = Int(localY / (cellSize + spacing))
                                            if w >= 0 && w < cols.count && d >= 0 && d < daysPerWeek,
                                               let tappedDate = cols[w][d] {
                                                onSelectDay(HabitItem.dateKey(for: tappedDate))
                                            }
                                        }
                                )
                        }
                    }
                }
                .frame(height: gridHeight(forColumns: colCount))
            }
        }
    }

    private func gridHeight(forColumns colCount: Int) -> CGFloat {
        let cell: CGFloat = yearFilter != nil ? 6.5 : 9.5
        let spacing: CGFloat = yearFilter != nil ? 2.0 : 2.5
        return (cell * 7.0) + (spacing * 6.0)
    }

    private func axisLabel(_ text: String, y: CGFloat) -> some View {
        Text(text)
            .font(.system(size: 8.5, weight: .medium, design: .rounded))
            .foregroundStyle(DailyOSTheme.eyebrow)
            .offset(y: y - 1)
    }

    private func cellColor(for ratio: Double, accent: Color) -> Color {
        switch ratio {
        case ..<0.01:
            return DailyOSTheme.emptyCell
        case 0.01..<0.34:
            return accent.opacity(0.30)
        case 0.34..<0.67:
            return accent.opacity(0.55)
        case 0.67..<0.99:
            return accent.opacity(0.80)
        default:
            return accent
        }
    }
}

// MARK: - Persisted Habits Display Preferences (Rings Collapse & Per-Habit 14 <-> 365 Mode)

enum HabitDisplayPreferences {
    static let habitRingsCollapsedKey = "dailyos_habit_rings_collapsed"
    static let habitCardExpandedMapKey = "dailyos_habit_card_expanded_map"
}

@MainActor
final class HabitCardExpansionStore: ObservableObject {
    static let shared = HabitCardExpansionStore()

    @Published private(set) var expandedMap: [String: Bool]

    private init() {
        if let saved = UserDefaults.standard.dictionary(forKey: HabitDisplayPreferences.habitCardExpandedMapKey) as? [String: Bool] {
            self.expandedMap = saved
        } else {
            self.expandedMap = [:]
        }
    }

    func isExpanded(_ habitID: UUID) -> Bool {
        expandedMap[habitID.uuidString] ?? false
    }

    func toggle(_ habitID: UUID) {
        let key = habitID.uuidString
        expandedMap[key] = !(expandedMap[key] ?? false)
        UserDefaults.standard.set(expandedMap, forKey: HabitDisplayPreferences.habitCardExpandedMapKey)
    }

    func resetAll() {
        expandedMap = [:]
        UserDefaults.standard.removeObject(forKey: HabitDisplayPreferences.habitCardExpandedMapKey)
    }
}

// MARK: - Precomputed Left-to-Right Habit Box Data (14-Box Compact & 365-Box Expanded)

struct HabitBoxCell: Sendable, Equatable {
    let ratio: Double
    let isToday: Bool
    let isFuture: Bool
}

enum HabitBoxGridEngine {
    static let compactBoxCount = 14
    static let expandedBoxCount = 365

    /// Computes the anchor start date for a habit: `min(createdAt, earliestCompletion)` clamped to `<= today`.
    static func anchorStartDate(
        for habit: HabitItem,
        logMap: [String: HabitLog],
        legacyCompleted: Set<String>,
        calendar: Calendar,
        today: Date
    ) -> Date {
        var earliest = calendar.startOfDay(for: habit.createdAt)

        for (key, log) in logMap {
            let hasProgress = habit.kind == .quit ? (log.value >= 0) : (log.value > 0)
            guard hasProgress else { continue }
            let logDay = fastDate(from: key, calendar: calendar).map { calendar.startOfDay(for: $0) }
                ?? calendar.startOfDay(for: log.date)
            if logDay < earliest {
                earliest = logDay
            }
        }

        for key in legacyCompleted {
            if let legacyDate = fastDate(from: key, calendar: calendar) {
                let legacyDay = calendar.startOfDay(for: legacyDate)
                if legacyDay < earliest {
                    earliest = legacyDay
                }
            }
        }

        return min(earliest, today)
    }

    private static func fastDate(from key: String, calendar: Calendar) -> Date? {
        let parts = key.split(separator: "-")
        guard parts.count == 3,
              let y = Int(parts[0]),
              let m = Int(parts[1]),
              let d = Int(parts[2]) else {
            return nil
        }
        var comps = DateComponents()
        comps.year = y
        comps.month = m
        comps.day = d
        return calendar.date(from: comps)
    }

    /// Precomputes strictly left-to-right box states outside SwiftUI `Canvas` / `body`.
    /// - Compact mode (`isExpanded == false`): 14-day block anchored to `anchorStartDate` (Day 1 = index 0 far-left).
    /// - Expanded mode (`isExpanded == true`): 365-day cycle anchored to `anchorStartDate` in row-major order.
    static func buildCells(
        for habit: HabitItem,
        logMap: [String: HabitLog],
        isExpanded: Bool,
        referenceDate: Date = Date()
    ) -> [HabitBoxCell] {
        let cal = ISOWeekCalendar.current
        let today = cal.startOfDay(for: referenceDate)
        let createdStart = cal.startOfDay(for: habit.createdAt)
        let legacyCompleted = habit.completedDateStrings
        let target = habit.effectiveDailyTarget
        let isQuit = habit.kind == .quit

        let anchor = anchorStartDate(
            for: habit,
            logMap: logMap,
            legacyCompleted: legacyCompleted,
            calendar: cal,
            today: today
        )

        let totalBoxes = isExpanded ? expandedBoxCount : compactBoxCount
        let daysSinceStart = max(0, cal.dateComponents([.day], from: anchor, to: today).day ?? 0)
        let blockIndex = daysSinceStart / totalBoxes
        let todayIndex = daysSinceStart % totalBoxes
        let windowStart = cal.date(byAdding: .day, value: blockIndex * totalBoxes, to: anchor) ?? anchor

        var cells: [HabitBoxCell] = []
        cells.reserveCapacity(totalBoxes)

        for index in 0..<totalBoxes {
            if index > todayIndex {
                cells.append(HabitBoxCell(ratio: 0.0, isToday: false, isFuture: true))
                continue
            }

            let isToday = (index == todayIndex)
            let day = cal.date(byAdding: .day, value: index, to: windowStart) ?? today
            let key = fastDateKey(for: day, calendar: cal)

            let ratio: Double
            if let log = logMap[key] {
                ratio = isQuit ? (log.value >= 0 ? 1.0 : 0.0) : min(1.0, max(0.0, log.value / target))
            } else if legacyCompleted.contains(key) {
                ratio = 1.0
            } else if isQuit && day >= createdStart && !isToday {
                ratio = 1.0
            } else {
                ratio = 0.0
            }

            cells.append(HabitBoxCell(ratio: ratio, isToday: isToday, isFuture: false))
        }

        return cells
    }

    private static func fastDateKey(for date: Date, calendar: Calendar) -> String {
        let comps = calendar.dateComponents([.year, .month, .day], from: date)
        let y = comps.year ?? 2026
        let m = comps.month ?? 1
        let d = comps.day ?? 1
        return String(format: "%04d-%02d-%02d", y, m, d)
    }
}

// MARK: - 120fps GPU Canvas Box Strip (14-Box Compact Row) & 365-Box Expanded Grid

struct HabitProgressBoxesView: View, Equatable {
    let cells: [HabitBoxCell]
    let accent: Color
    let isExpanded: Bool

    private static let compactColumns = 14
    private static let compactRows = 1
    private static let expandedColumns = 31 // 11 full rows of 31 + 24 on row 12 = 365
    private static let expandedRows = 12
    private static let gapRatio: CGFloat = 0.25

    private var columns: Int { isExpanded ? Self.expandedColumns : Self.compactColumns }
    private var rows: Int { isExpanded ? Self.expandedRows : Self.compactRows }

    private var widthUnits: CGFloat {
        CGFloat(columns) + CGFloat(columns - 1) * Self.gapRatio
    }

    private var heightUnits: CGFloat {
        CGFloat(rows) + CGFloat(rows - 1) * Self.gapRatio
    }

    var body: some View {
        let cols = columns
        let wUnits = widthUnits
        let gRatio = Self.gapRatio
        let expanded = isExpanded
        let snapshotCells = cells
        let fillAccent = accent

        Canvas(opaque: false, rendersAsynchronously: false) { context, size in
            guard size.width > 0, wUnits > 0 else { return }
            let cellSize = size.width / wUnits
            let spacing = cellSize * gRatio
            let corner = max(expanded ? 1.6 : 3.0, cellSize * 0.26)
            let count = min(snapshotCells.count, expanded ? HabitBoxGridEngine.expandedBoxCount : HabitBoxGridEngine.compactBoxCount)

            for index in 0..<count {
                let row = expanded ? (index / cols) : 0
                let col = expanded ? (index % cols) : index
                let x = CGFloat(col) * (cellSize + spacing)
                let y = CGFloat(row) * (cellSize + spacing)
                let rect = CGRect(x: x, y: y, width: cellSize, height: cellSize)
                let rounded = Path(roundedRect: rect, cornerRadius: corner)
                let cell = snapshotCells[index]

                if cell.isFuture {
                    context.fill(rounded, with: .color(DailyOSTheme.emptyCell.opacity(0.38)))
                } else if cell.ratio >= 0.01 {
                    context.fill(rounded, with: .color(Self.fillColor(for: cell.ratio, accent: fillAccent)))
                    if cell.isToday && cell.ratio < 0.99 {
                        let strokeWidth: CGFloat = expanded ? 0.9 : 1.4
                        let insetRect = rect.insetBy(dx: strokeWidth / 2, dy: strokeWidth / 2)
                        context.stroke(
                            Path(roundedRect: insetRect, cornerRadius: max(1.0, corner - strokeWidth / 2)),
                            with: .color(fillAccent.opacity(0.85)),
                            lineWidth: strokeWidth
                        )
                    }
                } else if cell.isToday {
                    context.fill(rounded, with: .color(fillAccent.opacity(0.16)))
                    let strokeWidth: CGFloat = expanded ? 1.0 : 1.5
                    let insetRect = rect.insetBy(dx: strokeWidth / 2, dy: strokeWidth / 2)
                    context.stroke(
                        Path(roundedRect: insetRect, cornerRadius: max(1.0, corner - strokeWidth / 2)),
                        with: .color(fillAccent.opacity(0.80)),
                        lineWidth: strokeWidth
                    )
                } else {
                    context.fill(rounded, with: .color(DailyOSTheme.emptyCell.opacity(0.85)))
                }
            }
        }
        .aspectRatio(widthUnits / heightUnits, contentMode: .fit)
        .frame(maxWidth: .infinity)
    }

    private static func fillColor(for ratio: Double, accent: Color) -> Color {
        switch ratio {
        case 0.99...:
            return accent
        case 0.67..<0.99:
            return accent.opacity(0.80)
        case 0.34..<0.67:
            return accent.opacity(0.55)
        default:
            return accent.opacity(0.30)
        }
    }
}
