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
        // A provider's only account can come without any fact, as Cursor's does. The account that OMP recorded last is then the one.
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

    // A smaller drop than this is rounding and no reset.
    private static let resetDrop = 0.01

    let range: ClosedRange<Date>
    let points: [Point]
    // The share used when each finished cycle ended.
    let finishedCycles: [Double]

    var peak: Double? { points.map(\.used).max() }

    init(samples: [UsageSample], range days: TrendRange, now: Date, maximumPoints: Int = 240) {
        range = now.addingTimeInterval(-days.span)...now
        var points: [Point] = []
        var finished: [Double] = []
        var cycle = 0
        var previous: UsageSample?
        for sample in samples where range.contains(sample.at) {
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
        self.points = Self.thinned(points, over: days.span / Double(max(maximumPoints, 1)))
        finishedCycles = finished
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
