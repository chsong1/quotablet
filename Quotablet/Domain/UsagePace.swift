import Foundation

extension QuotaWindow {
    private static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .current
        return calendar
    }()

    // When the window that ends at `reset` began. A label such as "Weekly" stands in for a missing duration. A window labeled "Monthly" is a
    // calendar month, because a monthly allowance comes back on the same day of the next month. Nil when nothing says how long the window is.
    func start(endingAt reset: Date) -> Date? {
        if let durationMilliseconds, durationMilliseconds.isFinite, durationMilliseconds > 0 {
            return reset.addingTimeInterval(-durationMilliseconds / 1_000)
        }
        switch PeriodWord(label: label) {
        case .monthly?: return Self.calendar.date(byAdding: .month, value: -1, to: reset)
        case let word?: return reset.addingTimeInterval(-word.milliseconds / 1_000)
        case nil: return nil
        }
    }
}

// How a quota's use compares with the time that has passed in its window. The rate is the average since the window began, so what it says about
// the rest of the window is an estimate and never a promise.
struct UsagePace: Equatable, Sendable {
    // Less of a window than this says too little about the rest of it.
    private static let minimumElapsedShare = 0.2
    // Running out this much of the window before the reset is worth a warning. Anything closer is within the noise of an average.
    private static let minimumShortfallShare = 0.1
    // A window that has just begun can seem to start a little after now, because OMP and the provider read different clocks.
    private static let clockTolerance: TimeInterval = 300

    // The share of the window that has passed, which is the share that even use would have spent by now.
    let elapsedShare: Double
    let resetsAt: Date
    // How long the whole window is.
    let length: TimeInterval
    // When the quota runs out at the average rate so far. Nil unless that is well before the reset.
    let runsOutAt: Date?

    init?(window: QuotaWindow?, usedShare: Double?, resetsAt: Date?, measuredAt: Date) {
        guard let resetsAt, let start = window?.start(endingAt: resetsAt), start < resetsAt else { return nil }
        length = resetsAt.timeIntervalSince(start)
        let passed = measuredAt.timeIntervalSince(start)
        guard passed > -Self.clockTolerance, passed < length else { return nil }
        elapsedShare = max(passed, 0) / length
        self.resetsAt = resetsAt
        guard elapsedShare >= Self.minimumElapsedShare, let usedShare, usedShare > 0, usedShare < 1 else {
            runsOutAt = nil
            return
        }
        let runsOutAt = start.addingTimeInterval(passed / usedShare)
        self.runsOutAt = resetsAt.timeIntervalSince(runsOutAt) >= Self.minimumShortfallShare * length ? runsOutAt : nil
    }

    // How long the account would go without this quota.
    var shortfall: TimeInterval? { runsOutAt.map { resetsAt.timeIntervalSince($0) } }

    // The same reading with no forecast, for a report too old to forecast from.
    var withoutForecast: UsagePace { UsagePace(elapsedShare: elapsedShare, resetsAt: resetsAt, length: length) }

    private init(elapsedShare: Double, resetsAt: Date, length: TimeInterval) {
        self.elapsedShare = elapsedShare
        self.resetsAt = resetsAt
        self.length = length
        runsOutAt = nil
    }
}
