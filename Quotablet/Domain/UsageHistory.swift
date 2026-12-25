import Foundation

// One reading of one limit.
struct UsageSample: Equatable, Sendable {
    let at: Date
    // From 0 to 1.
    let used: Double
    let resetsAt: Date?
}

// What OMP has recorded of one provider's limits: at most one reading an hour for each limit of each account.
struct UsageHistory: Equatable, Sendable {
    struct Series: Equatable, Sendable {
        let account: AccountFacts
        let limitID: String
        // Oldest first.
        let samples: [UsageSample]
    }

    let provider: String
    let loadedAt: Date
    let series: [Series]

    // The readings of one limit of one account. OMP can record an account under several names over time, for example once its organization is known,
    // so every series that names this account and no other counts.
    func samples(ofLimit limitID: String, account: UsageReport, among accounts: [UsageReport]) -> [UsageSample] {
        let candidates = series.filter { $0.limitID == limitID }
        let facts = accounts.map(\.facts)
        guard let index = accounts.firstIndex(where: { $0.id == account.id }) else { return [] }
        // A provider's only account can come without any fact, as one with an API key does, and the record names no login. The account that OMP recorded last
        // is then the one.
        if accounts.count == 1, facts[0].isEmpty {
            return candidates.max { ($0.samples.last?.at ?? .distantPast) < ($1.samples.last?.at ?? .distantPast) }?.samples ?? []
        }
        let owners = AccountFacts.owners(of: candidates.map(\.account), among: facts)
        return zip(candidates, owners).filter { $0.1 == index }.flatMap(\.0.samples).sorted { $0.at < $1.at }
    }
}

// How far back a trend reaches.
enum TrendRange: Int, CaseIterable, Sendable {
    case week = 7
    case month = 30

    var span: TimeInterval { TimeInterval(rawValue) * 86_400 }
    var label: String { "\(rawValue) days" }
}

// A limit's use over the last days, ready to draw. Use only grows within a cycle of the limit's window, so a line joins the readings of one cycle
// across any gap, and it breaks where the window resets.
struct UsageTrend: Equatable, Sendable {
    struct Point: Equatable, Sendable {
        let at: Date
        let used: Double
        let cycle: Int
    }

    // The highest reading of one day.
    struct Day: Equatable, Sendable {
        let start: Date
        let used: Double
    }

    // A smaller drop than this is rounding and no reset.
    private static let resetDrop = 0.01

    let range: ClosedRange<Date>
    let points: [Point]
    // The days with a reading, oldest first, for a limit whose window lasts no longer than a day. A line through a cycle or more a day would be a
    // comb, so such a limit is drawn as a bar for each day. Nil for every other limit.
    let days: [Day]?
    // The share used when each finished cycle ended.
    let finishedCycles: [Double]

    var peak: Double? { points.map(\.used).max() }

    // What the chart shows at a moment: the highest reading of its day for a limit drawn by day, else the last reading before it, because a limit's
    // use holds until the next one. Nil where nothing was read.
    func reading(at date: Date, calendar: Calendar = .current) -> (at: Date, used: Double)? {
        if let days {
            let start = calendar.startOfDay(for: date)
            return days.first { $0.start == start }.map { ($0.start, $0.used) }
        }
        return points.last { $0.at <= date }.map { ($0.at, $0.used) }
    }

    // `windowLength` is how long the limit's window lasts, and nil when nothing says.
    init(
        samples: [UsageSample], range reach: TrendRange, windowLength: TimeInterval? = nil, now: Date, calendar: Calendar = .current, maximumPoints: Int = 240
    ) {
        let range = now.addingTimeInterval(-reach.span)...now
        let samples = samples.filter { range.contains($0.at) }
        self.range = range
        days = windowLength.flatMap { $0 <= 86_400 ? Self.days(of: samples, calendar: calendar) : nil }
        var points: [Point] = []
        var finished: [Double] = []
        var cycle = 0
        var previous: UsageSample?
        for sample in samples {
            if let last = previous {
                if let reset = last.resetsAt, reset > last.at, reset <= sample.at {
                    // The last reading stands until the reset, and the next cycle starts there from nothing.
                    points.append(Point(at: reset, used: last.used, cycle: cycle))
                    finished.append(last.used)
                    cycle += 1
                    points.append(Point(at: reset, used: 0, cycle: cycle))
                } else if sample.used < last.used - Self.resetDrop {
                    // The provider gave quota back in the middle of a cycle, as a saved reset does.
                    cycle += 1
                }
            }
            points.append(Point(at: sample.at, used: sample.used, cycle: cycle))
            previous = sample
        }
        self.points = Self.thinned(points, over: reach.span / Double(max(maximumPoints, 1)))
        finishedCycles = finished
    }

    private static func days(of samples: [UsageSample], calendar: Calendar) -> [Day] {
        Dictionary(grouping: samples) { calendar.startOfDay(for: $0.at) }
            .map { Day(start: $0.key, used: $0.value.map(\.used).max() ?? 0) }
            .sorted { $0.start < $1.start }
    }

    // Keeps the last point of each stretch of `step` seconds, which is the highest one, and both ends of every cycle.
    private static func thinned(_ points: [Point], over step: TimeInterval) -> [Point] {
        points.indices.filter { index in
            guard index > points.startIndex, index < points.endIndex - 1 else { return true }
            let point = points[index]
            let next = points[index + 1]
            return points[index - 1].cycle != point.cycle
                || next.cycle != point.cycle
                || Int(point.at.timeIntervalSince1970 / step) != Int(next.at.timeIntervalSince1970 / step)
        }.map { points[$0] }
    }
}
