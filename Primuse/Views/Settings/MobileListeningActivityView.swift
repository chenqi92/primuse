import SwiftUI
import PrimuseKit

#if !os(macOS)
struct MobileListeningActivityView: View {
    let counts: [(date: Date, count: Int)]
    let range: PlayHistoryStore.Range

    init(counts: [(date: Date, count: Int)], range: PlayHistoryStore.Range) {
        self.counts = range.rollingDays.map { Array(counts.suffix($0)) } ?? counts
        self.range = range
    }

    @Environment(\.locale) private var locale
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.pmHeightClass) private var heightClass
    @State private var selectedYear: Int?
    @State private var selectedDay: Date?
    @State private var expandedMonth: Date?

    var body: some View {
        let model = ListeningActivityCalendar(counts: counts, now: counts.last?.date ?? Date(), calendar: ListeningCalendar.current)
        let year = selectedYear.flatMap { model.availableYears.contains($0) ? $0 : nil }
            ?? model.calendar.component(.year, from: model.today)
        let maximum = counts.filter {
            range != .all || model.calendar.component(.year, from: $0.date) == year
        }.map(\.count).max() ?? 0
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                if range.rollingDays != nil, let start = counts.first?.date, let end = counts.last?.date {
                    Text(dateRangeLabel(from: start, through: end))
                        .font(.subheadline.weight(.medium))
                } else if range == .week {
                    let days = model.days(in: .weekOfYear, containing: model.today)
                    if let start = days.first?.date, let end = days.last?.date {
                        Text(dateRangeLabel(from: start, through: end))
                            .font(.subheadline.weight(.medium))
                    }
                } else if range == .month {
                    Text(model.today, format: .dateTime.year().month(.wide))
                        .font(.subheadline.weight(.medium))
                } else if range == .all && model.availableYears.count > 1 {
                    Text("stats_calendar_title")
                        .font(.subheadline.weight(.medium))
                } else {
                    Text(verbatim: String(year))
                        .font(.subheadline.weight(.medium).monospacedDigit())
                }
                Spacer(minLength: 8)
                if range == .all && model.availableYears.count > 1 {
                    Picker("stats_range_year", selection: Binding(
                        get: { year }, set: { selectedYear = $0; selectedDay = nil }
                    )) {
                        ForEach(model.availableYears, id: \.self) { item in
                            Text(verbatim: String(item)).tag(item)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                }
            }

            switch range {
            case .week, .last7Days:
                weekStrip(model: model, maximum: maximum)
            case .month, .last30Days:
                monthGrid(date: model.today, model: model, maximum: maximum)
                dayDetail(model: model)
            case .year, .all, .last90Days:
                let months = range == .last90Days ? rollingMonths(model) : model.months(in: year)
                eagerGrid(count: months.count, columns: dynamicTypeSize.isAccessibilitySize ? 2 : 3,
                          horizontalSpacing: 14, verticalSpacing: 16) { index in
                    let month = months[index]
                    Button { selectedDay = nil; expandedMonth = month } label: {
                        miniMonth(date: month, model: model, maximum: maximum)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(month.formatted(.dateTime.year().month(.wide).locale(locale)))
                    .accessibilityValue(playCountLabel(model.days(in: .month, containing: month).compactMap(\.count).reduce(0, +)))
                }
            }
            legend
        }
        .onChange(of: range) { _, _ in
            selectedYear = nil
            selectedDay = nil
            expandedMonth = nil
        }
        .sheet(isPresented: Binding(get: { expandedMonth != nil }, set: { if !$0 { expandedMonth = nil } })) {
            if let month = expandedMonth {
                NavigationStack {
                    Form {
                        Section {
                            monthGrid(date: month, model: model, maximum: maximum)
                            dayDetail(model: model)
                        } header: {
                            SettingsInfoHeader("stats_heatmap_title") {
                                Text("stats_heatmap_footer")
                            }
                        }
                    }
                    .navigationTitle(month.formatted(.dateTime.year().month(.wide).locale(locale)))
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("done") { expandedMonth = nil }
                        }
                    }
                }
                .presentationDetents([.medium, .large])
            }
        }
    }

    private func rollingMonths(_ model: ListeningActivityCalendar) -> [Date] {
        var months: [Date] = []
        for entry in counts {
            if let month = model.calendar.dateInterval(of: .month, for: entry.date)?.start, months.last != month {
                months.append(month)
            }
        }
        return months
    }

    private func cells(for date: Date, model: ListeningActivityCalendar) -> [ListeningActivityCalendar.Day?] {
        if range == .last30Days {
            return model.cells(from: counts.first?.date ?? model.today, through: model.today)
        }
        let cells = model.monthCells(containing: date)
        guard range == .last90Days, let start = counts.first?.date else { return cells }
        return cells.map { day in
            guard let day, day.date.timeIntervalSinceReferenceDate >= start.timeIntervalSinceReferenceDate,
                  day.date.timeIntervalSinceReferenceDate <= model.today.timeIntervalSinceReferenceDate else { return nil }
            return day
        }
    }

    private func weekStrip(model: ListeningActivityCalendar, maximum: Int) -> some View {
        let days = range == .last7Days
            ? model.cells(from: counts.first?.date ?? model.today, through: model.today).compactMap { $0 }
            : model.days(in: .weekOfYear, containing: model.today)
        return HStack(alignment: .top, spacing: 4) {
            ForEach(days) { day in
                VStack(spacing: 7) {
                    Text(day.date, format: .dateTime.weekday(.narrow))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    VStack(spacing: 6) {
                        Text(model.calendar.component(.day, from: day.date), format: .number.grouping(.never))
                            .font(.caption2)
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                        Text(day.count.map { $0.formatted(.number.locale(locale)) } ?? "—")
                            .font(.callout.weight(.semibold))
                            .lineLimit(1)
                            .minimumScaleFactor(0.6)
                    }
                    .monospacedDigit()
                    .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                    .frame(maxWidth: .infinity, minHeight: 62)
                    .background(fill(day, maximum: maximum), in: .rect(cornerRadius: 8))
                    .overlay {
                        if model.calendar.isDate(day.date, inSameDayAs: model.today) {
                            RoundedRectangle(cornerRadius: 8).strokeBorder(Color.accentColor, lineWidth: 1.5)
                        }
                    }
                }
                .frame(maxWidth: .infinity)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(day.date.formatted(.dateTime.year().month(.wide).day().locale(locale)))
                .accessibilityValue(day.count.map(playCountLabel) ?? "—")
            }
        }
    }

    private func monthGrid(date: Date, model: ListeningActivityCalendar, maximum: Int) -> some View {
        let cells = cells(for: date, model: model)
        let count = ((cells.lastIndex { $0 != nil } ?? 0) / 7 + 1) * 7
        // 六行日格加表头，40 一格在手机横屏就是一整屏。横屏每格横向反而宽得多，
        // 收高度不会让它变得难点。留白格要跟着一起收，否则整月会错位。
        let dayCellHeight = heightClass.value(40, compact: 28)
        return eagerGrid(count: count + 7, columns: 7, horizontalSpacing: 5, verticalSpacing: 5) { index in
            if index < 7 {
                Text(locale.calendar.veryShortStandaloneWeekdaySymbols[(model.calendar.firstWeekday - 1 + index) % 7])
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .accessibilityHidden(true)
            } else {
                if cells.indices.contains(index - 7), let day = cells[index - 7] {
                    Button { selectedDay = day.date } label: {
                        Text(model.calendar.component(.day, from: day.date), format: .number.grouping(.never))
                            .font(.callout.monospacedDigit())
                            .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                            .lineLimit(1)
                            .minimumScaleFactor(0.55)
                            .foregroundStyle(day.count == nil ? .secondary : .primary)
                            .frame(maxWidth: .infinity, minHeight: dayCellHeight)
                            .background(fill(day, maximum: maximum), in: .rect(cornerRadius: 7))
                            .overlay {
                                if day.date == selectedDay || (selectedDay == nil && day.date == model.today) {
                                    RoundedRectangle(cornerRadius: 7).strokeBorder(Color.accentColor, lineWidth: 1.5)
                                }
                            }
                    }
                    .buttonStyle(.plain)
                    .disabled(day.count == nil)
                    .accessibilityLabel(day.date.formatted(.dateTime.year().month(.wide).day().locale(locale)))
                    .accessibilityValue(day.count.map(playCountLabel) ?? "—")
                } else {
                    Color.clear.frame(height: dayCellHeight).accessibilityHidden(true)
                }
            }
        }
    }

    private func miniMonth(date: Date, model: ListeningActivityCalendar, maximum: Int) -> some View {
        let cells = cells(for: date, model: model)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 3) {
                Text(date, format: .dateTime.month(.abbreviated))
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            eagerGrid(count: cells.count, columns: 7, horizontalSpacing: 2, verticalSpacing: 2) { index in
                RoundedRectangle(cornerRadius: 2)
                    .fill(cells[index].map { fill($0, maximum: maximum) } ?? .clear)
                    // 年视图一屏十二个小月历，横屏下每格再收一档才看得到一整行。
                    .frame(height: heightClass.value(9, compact: 7))
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
    }

    // Form must measure every calendar row up front; lazy estimates can oscillate
    // as the enclosing collection view repeatedly asks for the cell's height.
    private func eagerGrid<Content: View>(
        count: Int, columns: Int, horizontalSpacing: CGFloat, verticalSpacing: CGFloat,
        @ViewBuilder content: @escaping (Int) -> Content
    ) -> some View {
        VStack(spacing: verticalSpacing) {
            ForEach(0..<((count + columns - 1) / columns), id: \.self) { row in
                HStack(alignment: .top, spacing: horizontalSpacing) {
                    ForEach(0..<columns, id: \.self) { column in
                        let index = row * columns + column
                        if index < count {
                            content(index).frame(maxWidth: .infinity)
                        } else {
                            Color.clear.frame(height: 0).frame(maxWidth: .infinity)
                        }
                    }
                }
            }
        }
    }

    private func dayDetail(model: ListeningActivityCalendar) -> some View {
        let fallback = expandedMonth.flatMap {
            model.days(in: .month, containing: $0).last(where: { $0.count != nil })?.date ?? $0
        } ?? model.today
        let date = selectedDay ?? fallback
        let count = model.days(in: .month, containing: date).first { $0.date == date }?.count
        return ViewThatFits(in: .horizontal) {
            HStack {
                Text(date, format: .dateTime.month().day().weekday())
                Spacer()
                Text(count.map(playCountLabel) ?? "—")
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(date, format: .dateTime.month().day().weekday())
                Text(count.map(playCountLabel) ?? "—")
                    .lineLimit(2)
                    .minimumScaleFactor(0.7)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }

    private func fill(_ day: ListeningActivityCalendar.Day, maximum: Int) -> Color {
        guard let count = day.count else { return Color.secondary.opacity(0.035) }
        guard count > 0, maximum > 0 else { return Color.secondary.opacity(0.10) }
        return Color.accentColor.opacity(0.16 + 0.44 * log(Double(count) + 1) / log(Double(maximum) + 1))
    }

    private var legend: some View {
        HStack(spacing: 4) {
            Text("stats_legend_less")
            ForEach(0..<5, id: \.self) { level in
                RoundedRectangle(cornerRadius: 2)
                    .fill(level == 0 ? Color.secondary.opacity(0.10) : Color.accentColor.opacity(0.16 + Double(level) * 0.11))
                    .frame(width: 10, height: 10)
            }
            Text("stats_legend_more")
        }
        .font(.caption2)
        .foregroundStyle(.secondary)
        .accessibilityHidden(true)
    }

    private func playCountLabel(_ count: Int) -> String {
        let format: String
        if #available(iOS 18.4, tvOS 18.4, *) {
            format = Bundle.main.localizedString(forKey: "stats_play_count_format", value: nil, table: nil, localizations: [locale.language])
        } else {
            format = String(localized: LocalizedStringResource("stats_play_count_format", locale: locale))
        }
        return String(format: format, locale: locale, count)
    }

    private func dateRangeLabel(from first: Date, through last: Date) -> String {
        let style = Date.IntervalFormatStyle().month(.abbreviated).day().locale(locale)
        return style.format(first..<max(first, last))
    }
}
#endif
