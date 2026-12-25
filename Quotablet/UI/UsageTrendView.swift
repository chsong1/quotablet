import Charts
import SwiftUI

// One limit's trend and what it is called.
struct TrendLine: Identifiable {
    let id: String
    let title: String
    // The title for a voice, which would read "7d" as letters and does not see the number beside an account's name.
    let spokenTitle: String
    // The account's number, when the lines tell accounts apart. Nil when they are the windows of one account.
    let number: Int?
    // Now, from the latest report.
    let used: Double?
    // The limit that stands for its account. A lone account also draws its shorter and narrower ones.
    let isMain: Bool
    let trend: UsageTrend

    // The highest reading in the range, and never less than now, which can come from a report that the record does not hold.
    var peak: Double? { [trend.peak, used].compactMap { $0 }.max() }

    private static let maximumWindows = 4

    // A provider's only account shows a line for each of its windows. Several accounts show one line each, for the limit that stands for the account.
    static func lines(for detail: ProviderDetail, in history: UsageHistory?, range: TrendRange, now: Date, name: (AccountDetail) -> String) -> [TrendLine] {
        guard let history else { return [] }
        let reports = detail.accounts.map(\.report)
        // Nil when OMP recorded nothing of the limit in the range. A limit that is not the account's own says nothing about it now.
        func trend(_ quota: UsageQuota, _ account: AccountDetail, isOwn: Bool = true) -> UsageTrend? {
            var samples = history.samples(ofLimit: quota.limitID, account: account.report, among: reports)
            guard let recorded = samples.last, recorded.at >= now.addingTimeInterval(-range.span) else { return nil }
            // OMP records one reading an hour at most, and an hour is a fifth of a five-hour window. So a newer report counts as the last reading.
            if isOwn, let used = quota.usedShare, let at = account.report.fetchedAt, at > recorded.at {
                samples.append(UsageSample(at: at, used: used, resetsAt: quota.resetsAt))
            }
            return UsageTrend(samples: samples, range: range, windowLength: quota.window?.durationMilliseconds.map { $0 / 1_000 }, now: now)
        }
        if detail.accounts.count == 1, let account = detail.accounts.first {
            let main = detail.usage.measured.first?.quota.id
            return zip(account.report.limits, account.windows).prefix(maximumWindows).compactMap { quota, window in
                trend(quota, account).map {
                    TrendLine(
                        id: quota.limitID, title: window.name.short, spokenTitle: window.name.spoken, number: nil, used: window.usedFraction,
                        isMain: quota.id == main, trend: $0
                    )
                }
            }
        }
        // No account may have a figure now. The longest limit over a whole account is then the likeliest.
        let main = detail.usage.measured.first?.quota ?? reports.flatMap(\.limits).filter { !$0.isScoped }.max {
            ($0.window?.effectiveLengthMilliseconds ?? 0) < ($1.window?.effectiveLengthMilliseconds ?? 0)
        }
        return detail.accounts.compactMap { account in
            let own = detail.usage.measured.first { $0.report.id == account.report.id }?.quota
            // The last report of an account can lack its figure. Its record then shows for the limit that stands for the provider's other accounts.
            guard let quota = own ?? main, let trend = trend(quota, account, isOwn: own != nil) else { return nil }
            let title = name(account), alias = UsageFormatting.accountAlias(account.number)
            return TrendLine(
                id: "\(account.number)", title: title, spokenTitle: title == alias ? title : "\(title), \(alias.lowercased())", number: account.number,
                used: account.capacityFraction, isMain: true, trend: trend
            )
        }
    }

    // What has no line because OMP recorded nothing of it in the range: accounts, such as "Codex 3", or windows of a lone account, such as "7d Fable".
    // Nil when every one has a line.
    static func missing(from lines: [TrendLine], for detail: ProviderDetail) -> (text: String, spoken: String)? {
        if detail.accounts.count == 1 {
            let names = detail.accounts[0].windows.prefix(maximumWindows).map(\.name).filter { name in !lines.contains { $0.title == name.short } }
            return names.isEmpty ? nil : (UsageFormatting.list(names.map(\.short)), UsageFormatting.list(names.map(\.spoken)))
        }
        let numbers = detail.accounts.map(\.number).filter { number in !lines.contains { $0.number == number } }
        guard !numbers.isEmpty else { return nil }
        let names = detail.name(ofAccounts: numbers)
        return (names, names)
    }

    // The share of a limit that was used by its reset, on average over every cycle that ended in the range. Only the limits that stand for an
    // account count: a five-hour limit ends thirty times as often as a weekly one and would drown it. `brief` is for a place too narrow for `text`.
    // Nil when no cycle ended.
    static func usedByReset(_ lines: [TrendLine]) -> (text: String, brief: String, spoken: String)? {
        let main = lines.filter(\.isMain)
        let cycles = main.flatMap(\.trend.finishedCycles)
        guard !cycles.isEmpty else { return nil }
        let share = UsageFormatting.usedPercent(cycles.reduce(0, +) / Double(cycles.count))
        let brief = "\(share) used by \(cycles.count == 1 ? "the last" : "each") reset"
        let text = cycles.count == 1 ? brief : "\(brief), on average"
        // Beside other limits of the same account, the one it is about needs its name.
        guard lines.count > main.count else { return (text, brief, text) }
        return ("\(main[0].title): \(text)", "\(main[0].title): \(brief)", "\(main[0].spokenTitle): \(text)")
    }
}

// What OMP recorded of a provider's limits, as one small chart for each line.
struct TrendSection: View {
    let lines: [TrendLine]
    let state: HistoryState?
    @Binding var range: TrendRange
    let tone: ProviderTone
    let now: Date
    // The charts have the page to themselves, without cards above them.
    let fillsPage: Bool
    // What the record says nothing about, such as "Codex 3". Nil when it covers everything.
    let missing: (text: String, spoken: String)?
    // False when no account's last report names a limit, so nothing says what of the record to draw.
    let hasLimits: Bool
    let load: () -> Void

    // How old the curves on screen are, once a reload has failed. They stay meanwhile.
    private var age: TimeInterval? {
        guard !lines.isEmpty, case .failed(_, let last?)? = state else { return nil }
        return now.timeIntervalSince(last.loadedAt)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Usage over time")
                        .font(.system(size: 13, weight: .semibold, design: .rounded))
                        .accessibilityAddTraits(.isHeader)
                    if let age {
                        outdated(since: age)
                    } else if let usedByReset = TrendLine.usedByReset(lines) {
                        ViewThatFits(in: .horizontal) {
                            Text(usedByReset.text)
                            Text(usedByReset.brief)
                        }
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .help("The rest of each limit went unused before it reset.")
                        .accessibilityLabel(usedByReset.spoken)
                    }
                }
                .lineLimit(1)
                Spacer(minLength: 0)
                Picker("Range", selection: $range) {
                    ForEach(TrendRange.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .controlSize(.small)
                .fixedSize()
            }
            if lines.isEmpty {
                placeholder
            } else {
                ForEach(lines) { line in
                    TrendRow(line: line, range: range, domain: domain, tone: tone, height: chartHeight, showsDays: line.id == lines.first?.id)
                }
                if let missing {
                    Text("OMP has no record of \(missing.text) for the last \(range.label).")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .accessibilityLabel("OMP has no record of \(missing.spoken) for the last \(range.label).")
                }
            }
        }
        .task { load() }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("quotablet.trend")
    }

    private func outdated(since age: TimeInterval) -> some View {
        HStack(spacing: 6) {
            Text("Couldn't update · read \(UsageFormatting.roughSpan(age)) ago")
                .font(.system(size: 11))
                .foregroundStyle(StatusInk.color(for: .nearLimit))
                .accessibilityLabel("Couldn't update, read \(UsageFormatting.roughSpokenSpan(age)) ago")
            Button("Try Again", action: load)
                .buttonStyle(QuietCapsuleStyle(height: 18, fontSize: 10.5))
                // The line keeps its height, so the charts stay where they were.
                .padding(.vertical, -2)
        }
    }

    // The same for every chart, because one row of day names serves them all. A bar stands for a whole day, so beside bars the days are whole.
    private var domain: ClosedRange<Date> {
        let range = lines[0].trend.range
        guard lines.contains(where: { $0.trend.days != nil }) else { return range }
        let calendar = Calendar.current
        return calendar.startOfDay(for: range.lowerBound)...calendar.startOfDay(for: range.upperBound.addingTimeInterval(86_400))
    }

    // A few charts take the room there is. More of them keep a height that can still be read, and the page scrolls.
    private var chartHeight: CGFloat {
        switch lines.count {
        case 1: 130
        case 2: fillsPage ? 120 : 88
        case 3: fillsPage ? 120 : 64
        case 4: fillsPage ? 84 : 48
        case 5: 60
        default: 48
        }
    }

    private var placeholder: some View {
        HStack(spacing: 8) {
            switch state {
            case .loading?, nil:
                ProgressView().controlSize(.small).accessibilityHidden(true)
                Text("Reading OMP's record…")
            case .loaded?:
                Text(hasLimits ? "OMP has no record of this provider for the last \(range.label)." : "The last report has no limits, so there is nothing to draw.")
            case .failed(let message, _)?:
                Text(message)
                Button("Try Again", action: load)
                    .buttonStyle(QuietCapsuleStyle(height: 22, fontSize: 11))
            }
        }
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, minHeight: 60)
    }
}

private struct TrendRow: View {
    let line: TrendLine
    let range: TrendRange
    let domain: ClosedRange<Date>
    let tone: ProviderTone
    let height: CGFloat
    // One row of day names serves all the charts under it.
    let showsDays: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                if let number = line.number {
                    AccountChip(number: number, company: nil, color: tone.solid, isStale: false)
                        .scaleEffect(0.75)
                        .frame(width: 18, height: 18)
                }
                Text(line.title)
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(line.title)
                Spacer(minLength: 6)
                Group {
                    Text("peak \(UsageFormatting.usedPercent(line.peak))")
                        .foregroundStyle(.secondary)
                    Text("now \(UsageFormatting.usedPercent(line.used))")
                        .fontWeight(.semibold)
                }
                .fixedSize()
            }
            .font(.system(size: 10.5, design: .rounded).monospacedDigit())
            TrendChart(trend: line.trend, range: range, domain: domain, tone: tone, showsDays: showsDays)
                .frame(height: height + (showsDays ? 14 : 0))
        }
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isImage)
        .accessibilityLabel(TrendGraph(line: line, range: range).spoken)
        .accessibilityChartDescriptor(TrendGraph(line: line, range: range))
    }
}

// When a reading was taken, such as "Dec 3, 3:10 PM".
private func moment(_ date: Date, day: Date.FormatStyle) -> String {
    "\(date.formatted(day)), \(date.formatted(Date.FormatStyle(locale: UsageFormatting.locale).hour().minute()))"
}

// What VoiceOver gets of a trend: a sentence, and the line as an audio graph with the readings that the pointer gets by hovering.
// It is no view, because SwiftUI asks for the descriptor off the main actor.
struct TrendGraph: AXChartDescriptorRepresentable {
    let line: TrendLine
    let range: TrendRange

    // For example "7 day, 41% used now, peak 88% in the last 30 days, 4 resets, 55% used by each on average".
    var spoken: String {
        func percent(_ share: Double?) -> String { share.map(UsageFormatting.spokenPercent) ?? "an unknown share" }
        var parts = ["\(line.spokenTitle), \(percent(line.used)) used now", "peak \(percent(line.peak)) in the last \(range.label)"]
        let cycles = line.trend.finishedCycles
        if cycles.count == 1 { parts.append("1 reset, after \(percent(cycles[0]))") }
        if cycles.count > 1 { parts.append("\(cycles.count) resets, \(percent(cycles.reduce(0, +) / Double(cycles.count))) used by each on average") }
        return parts.joined(separator: ", ")
    }

    // What the chart draws: the bars of a limit drawn by day, else the points of its line.
    var readings: [(at: Date, used: Double)] {
        line.trend.days?.map { ($0.start, $0.used) } ?? line.trend.points.map { ($0.at, $0.used) }
    }

    func makeChartDescriptor() -> AXChartDescriptor {
        let trend = line.trend
        let readings = readings
        let isByDay = trend.days != nil
        let day = Date.FormatStyle(locale: UsageFormatting.locale).month(.abbreviated).day()
        // The first bar can begin before the range does.
        let start = min(trend.range.lowerBound, readings.first?.at ?? .distantFuture)
        let time = AXNumericDataAxisDescriptor(
            title: "Time", range: start.timeIntervalSince1970...trend.range.upperBound.timeIntervalSince1970, gridlinePositions: []
        ) {
            let date = Date(timeIntervalSince1970: $0)
            return isByDay ? date.formatted(day) : moment(date, day: day)
        }
        let used = AXNumericDataAxisDescriptor(title: "Used", range: 0...1, gridlinePositions: [0.5]) { UsageFormatting.usedPercent($0) }
        return AXChartDescriptor(
            title: "\(line.spokenTitle), usage over the last \(range.label)", summary: spoken, xAxis: time, yAxis: used,
            series: [
                AXDataSeriesDescriptor(
                    name: line.spokenTitle, isContinuous: !isByDay, dataPoints: readings.map { AXDataPoint(x: $0.at.timeIntervalSince1970, y: $0.used) }
                )
            ]
        )
    }
}

private struct TrendChart: View {
    private static let labelInk = Color.primary.opacity(0.7)
    private static let lineWidth: CGFloat = 1.5

    let trend: UsageTrend
    let range: TrendRange
    let domain: ClosedRange<Date>
    let tone: ProviderTone
    let showsDays: Bool
    @State private var pointed: Date?

    private var dayFormat: Date.FormatStyle {
        let style = Date.FormatStyle(locale: UsageFormatting.locale)
        return range == .week ? style.weekday(.abbreviated) : style.month(.abbreviated).day()
    }

    // The pale body under a line, or of a day's bar.
    private var bodyFill: LinearGradient {
        LinearGradient(colors: [tone.mid.opacity(0.5), tone.mid.opacity(0.06)], startPoint: .top, endPoint: .bottom)
    }

    // For example "Dec 3, 3:10 PM · 62%", or "Dec 3 · up to 62%" for a day's bar.
    private func caption(of reading: (at: Date, used: Double)) -> String {
        let share = UsageFormatting.usedPercent(reading.used)
        return trend.days == nil ? "\(moment(reading.at, day: dayFormat)) · \(share)" : "\(reading.at.formatted(dayFormat)) · up to \(share)"
    }

    var body: some View {
        Chart {
            if let days = trend.days {
                ForEach(days, id: \.start) { day in
                    BarMark(x: .value("Day", day.start, unit: .day), y: .value("Used", day.used), width: .ratio(0.75))
                        .foregroundStyle(bodyFill)
                        .alignsMarkStylesWithPlotArea()
                    RectangleMark(x: .value("Day", day.start, unit: .day), y: .value("Used", day.used), width: .ratio(0.75), height: .fixed(Self.lineWidth))
                        .foregroundStyle(tone.line)
                }
            } else {
                ForEach(trend.points.indices, id: \.self) { index in
                    let point = trend.points[index]
                    AreaMark(x: .value("Time", point.at), y: .value("Used", point.used), series: .value("Cycle", point.cycle), stacking: .unstacked)
                        .foregroundStyle(bodyFill)
                        .alignsMarkStylesWithPlotArea()
                    LineMark(x: .value("Time", point.at), y: .value("Used", point.used), series: .value("Cycle", point.cycle))
                        .foregroundStyle(tone.line)
                        .lineStyle(StrokeStyle(lineWidth: Self.lineWidth, lineCap: .round, lineJoin: .round))
                }
                // Where the line has got to. A record that has only begun is no more than this.
                if let last = trend.points.last {
                    PointMark(x: .value("Time", last.at), y: .value("Used", last.used))
                        .foregroundStyle(tone.line)
                        .symbolSize(14)
                }
            }
            if let reading = pointed.flatMap({ trend.reading(at: $0) }) {
                // Noon is the middle of a day's bar.
                PointMark(x: .value("Time", trend.days == nil ? reading.at : reading.at.addingTimeInterval(43_200)), y: .value("Used", reading.used))
                    .foregroundStyle(Color.primary)
                    .symbolSize(22)
                    // On the side with more room, so it never lies over its own point.
                    .annotation(
                        position: reading.used > 0.5 ? .bottom : .top, spacing: 3, overflowResolution: .init(x: .fit(to: .plot), y: .fit(to: .plot))
                    ) {
                        Text(caption(of: reading))
                            .font(.system(size: 10, weight: .semibold, design: .rounded).monospacedDigit())
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(.background.opacity(0.92)))
                    }
            }
        }
        .chartXScale(domain: domain)
        .chartYScale(domain: 0...1)
        .chartYAxis {
            AxisMarks(position: .trailing, values: [0, 0.5, 1]) { value in
                AxisGridLine().foregroundStyle(Color.primary.opacity(value.index == 2 ? 0.22 : 0.1))
                if value.index > 0 {
                    AxisValueLabel(anchor: .leading) {
                        Text(value.index == 2 ? "100%" : "50%")
                            .font(.system(size: 9, weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(Self.labelInk)
                            .fixedSize()
                    }
                }
            }
        }
        .chartXAxis {
            AxisMarks(position: .top, values: .stride(by: .day, count: range == .week ? 1 : 7)) { _ in
                AxisGridLine().foregroundStyle(Color.primary.opacity(0.07))
                if showsDays {
                    AxisValueLabel(format: dayFormat)
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(Self.labelInk)
                }
            }
        }
        .chartOverlay { proxy in
            GeometryReader { geometry in
                Rectangle()
                    .fill(.clear)
                    .contentShape(Rectangle())
                    .onContinuousHover { phase in
                        guard case .active(let location) = phase, let plot = proxy.plotFrame.map({ geometry[$0] }) else {
                            pointed = nil
                            return
                        }
                        pointed = proxy.value(atX: location.x - plot.minX, as: Date.self)
                    }
                    // A panel that closes under the pointer never hears that it left.
                    .onDisappear { pointed = nil }
            }
        }
    }
}
