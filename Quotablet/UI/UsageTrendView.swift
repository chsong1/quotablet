import Charts
import SwiftUI

// One limit's trend and what it is called.
struct TrendLine: Identifiable {
    let id: String
    let title: String
    // The account's number, when the lines tell accounts apart. Nil when they are the windows of one account.
    let number: Int?
    // Now, from the latest report and not from the hourly record.
    let used: Double?
    let trend: UsageTrend

    private static let maximumWindows = 4

    // A provider's only account shows a line for each of its windows. Several accounts show one line each, for the limit that stands for the account.
    static func lines(for detail: ProviderDetail, in history: UsageHistory?, range: TrendRange, now: Date, name: (AccountDetail) -> String) -> [TrendLine] {
        guard let history else { return [] }
        let reports = detail.accounts.map(\.report)
        func trend(_ limitID: String, _ account: AccountDetail) -> UsageTrend {
            UsageTrend(samples: history.samples(ofLimit: limitID, account: account.report, among: reports), range: range, now: now)
        }
        if detail.accounts.count == 1, let account = detail.accounts.first {
            return zip(account.report.limits, account.windows).prefix(maximumWindows).map { quota, window in
                TrendLine(id: quota.limitID, title: window.name.short, number: nil, used: window.usedFraction, trend: trend(quota.limitID, account))
            }.filter { !$0.trend.points.isEmpty }
        }
        return detail.accounts.compactMap { account in
            guard let quota = detail.usage.measured.first(where: { $0.report.id == account.report.id })?.quota else { return nil }
            return TrendLine(id: "\(account.number)", title: name(account), number: account.number, used: account.capacityFraction, trend: trend(quota.limitID, account))
        }.filter { !$0.trend.points.isEmpty }
    }
}

// What OMP recorded of a provider's limits, as one small chart for each line.
struct TrendSection: View {
    let lines: [TrendLine]
    let state: HistoryState?
    @Binding var range: TrendRange
    let tone: ProviderTone
    let load: () -> Void

    // The share of a limit that was used by its reset, on average over every cycle that ended in the range.
    private var usedByReset: Double? {
        let cycles = lines.flatMap(\.trend.finishedCycles)
        return cycles.isEmpty ? nil : cycles.reduce(0, +) / Double(cycles.count)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Usage over time")
                        .font(.system(size: 13, weight: .semibold, design: .rounded))
                        .accessibilityAddTraits(.isHeader)
                    if let usedByReset {
                        Text("\(UsageFormatting.usedPercent(usedByReset)) used by each reset, on average")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .help("The rest of each limit went unused before it reset.")
                    }
                }
                Spacer(minLength: 8)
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
                    TrendRow(line: line, range: range, tone: tone, height: chartHeight, showsDays: line.id == lines.last?.id)
                }
                if case .failed(let message, _)? = state {
                    Text(message)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .task { load() }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("quotablet.trend")
    }

    // Many accounts share the page, and one or two can take more of it.
    private var chartHeight: CGFloat {
        switch lines.count {
        case ...1: 130
        case 2, 3: 72
        default: 48
        }
    }

    @ViewBuilder
    private var placeholder: some View {
        HStack(spacing: 8) {
            switch state {
            case .loading?, nil:
                ProgressView().controlSize(.small)
                Text("Reading OMP's record…")
            case .loaded?:
                Text("OMP has no record of this provider for the last \(range.label).")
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
    let tone: ProviderTone
    let height: CGFloat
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
                Spacer(minLength: 6)
                Text("peak \(UsageFormatting.usedPercent(line.trend.peak))")
                    .foregroundStyle(.secondary)
                Text("now \(UsageFormatting.usedPercent(line.used))")
                    .fontWeight(.semibold)
            }
            .font(.system(size: 10.5, design: .rounded).monospacedDigit())
            TrendChart(trend: line.trend, range: range, tone: tone, showsDays: showsDays)
                .frame(height: height + (showsDays ? 14 : 0))
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            "\(line.title), \(UsageFormatting.usedPercent(line.used)) used now, peak \(UsageFormatting.usedPercent(line.trend.peak)) in the last \(range.label)"
        )
    }
}

private struct TrendChart: View {
    let trend: UsageTrend
    let range: TrendRange
    let tone: ProviderTone
    let showsDays: Bool
    @State private var pointed: Date?

    private var dayFormat: Date.FormatStyle {
        let style = Date.FormatStyle(locale: UsageFormatting.locale)
        return range == .week ? style.weekday(.abbreviated) : style.month(.abbreviated).day()
    }

    // The last reading at or before the pointer, because a limit's use holds until the next one.
    private var pointedReading: UsageTrend.Point? {
        pointed.flatMap { date in trend.points.last { $0.at <= date } }
    }

    var body: some View {
        Chart {
            ForEach(trend.points.indices, id: \.self) { index in
                let point = trend.points[index]
                AreaMark(x: .value("Time", point.at), y: .value("Used", point.used), series: .value("Cycle", point.cycle), stacking: .unstacked)
                    .foregroundStyle(LinearGradient(colors: [tone.mid.opacity(0.5), tone.mid.opacity(0.06)], startPoint: .top, endPoint: .bottom))
                    .alignsMarkStylesWithPlotArea()
                LineMark(x: .value("Time", point.at), y: .value("Used", point.used), series: .value("Cycle", point.cycle))
                    .foregroundStyle(tone.solid)
                    .lineStyle(StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
            }
            if let reading = pointedReading {
                PointMark(x: .value("Time", reading.at), y: .value("Used", reading.used))
                    .foregroundStyle(Color.primary)
                    .symbolSize(22)
                    .annotation(position: .top, spacing: 3, overflowResolution: .init(x: .fit(to: .plot), y: .fit(to: .plot))) {
                        Text("\(reading.at.formatted(.dateTime.weekday(.abbreviated).hour().locale(UsageFormatting.locale))) · \(UsageFormatting.usedPercent(reading.used))")
                            .font(.system(size: 10, weight: .semibold, design: .rounded).monospacedDigit())
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(.background.opacity(0.92)))
                    }
            }
        }
        .chartXScale(domain: trend.range)
        .chartYScale(domain: 0...1)
        .chartYAxis {
            AxisMarks(values: [0, 0.5, 1]) { _ in
                AxisGridLine().foregroundStyle(Color.primary.opacity(0.1))
            }
        }
        .chartXAxis {
            AxisMarks(values: .stride(by: .day, count: range == .week ? 1 : 7)) { _ in
                AxisGridLine().foregroundStyle(Color.primary.opacity(0.07))
                if showsDays {
                    AxisValueLabel(format: dayFormat)
                        .font(.system(size: 9.5, weight: .medium))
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
            }
        }
    }
}
