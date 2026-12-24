import Foundation

// What a quota limits: the whole account, or one part of it, such as a model family or a pool of its own.
enum QuotaCoverage: Hashable, Sendable {
    case account
    case part(String)
}

// Whether an account can take a request now, as far as its limits say.
enum AccountAvailability: Equatable, Sendable {
    case ready
    // Nothing the account covers has room. `backAt` is when the first of it returns, and nil when OMP does not say.
    case out(backAt: Date?)
    // No limit has a figure or a status, so nothing says whether the account has room. Unknown is never counted as ready.
    case unknown
}

extension UsageReport {
    // The windows of one part stack, so each of them must have room. Different parts stand side by side, so one part with room is enough.
    // When some windows cover the whole account, they alone decide, and a part that ran out leaves the account ready. This is how OMP picks accounts
    // too (OMP 19.8.12, packages/ai/src/usage/openai-codex.ts and claude.ts): a spent model meter never blocks the rest of an account, and a spend
    // cap blocks one only when the account has no plan windows.
    var availability: AccountAvailability {
        let known = limits.filter { $0.usedShare != nil || $0.urgency != nil }
        guard !known.isEmpty else { return .unknown }
        let parts = Dictionary(grouping: known) { UsageFormatting.coverage(of: $0, provider: provider) }
        let gates = parts[.account].map { [$0] } ?? Array(parts.values)

        var returns: [Date?] = []
        for gate in gates {
            let exhausted = gate.filter(\.isKnownExhausted)
            guard !exhausted.isEmpty else { return .ready }
            let resets = exhausted.compactMap(\.resetsAt)
            returns.append(resets.count == exhausted.count ? resets.max() : nil)
        }
        return .out(backAt: returns.compactMap { $0 }.min())
    }

    // How each limit's use compares with the time passed in its window. A stale report keeps the reading and loses the forecast.
    func pace(of quota: UsageQuota, at now: Date) -> UsagePace? {
        let pace = UsagePace(window: quota.window, usedShare: quota.usedShare, resetsAt: quota.resetsAt, measuredAt: min(fetchedAt ?? now, now))
        return isStale(at: now) ? pace?.withoutForecast : pace
    }

    // What OMP flags comes first. A quota that OMP calls fine still needs attention when it will not last until its reset.
    func urgency(of quota: UsageQuota, at now: Date) -> QuotaUrgency? {
        quota.urgency ?? (pace(of: quota, at: now)?.runsOutAt == nil ? nil : .runsOutEarly)
    }

    // An account takes the status of its most urgent limit, except that only one with nothing left is exhausted.
    func status(at now: Date) -> AccountStatus {
        if case .out = availability { return .exhausted }
        let urgencies = limits.compactMap { urgency(of: $0, at: now) }
        return urgencies.contains(.exhausted) ? .partlyExhausted : AccountStatus(topUrgency: urgencies.min())
    }
}

// How many accounts can take a request now, among those whose limits say.
struct AccountReadiness: Equatable, Sendable {
    static let none = AccountReadiness(ready: 0, known: 0)

    let ready: Int
    let known: Int

    init(ready: Int, known: Int) {
        self.ready = ready
        self.known = known
    }

    init(_ availabilities: [AccountAvailability]) {
        let known = availabilities.filter { $0 != .unknown }
        self.init(ready: known.filter { $0 == .ready }.count, known: known.count)
    }

    static func + (left: AccountReadiness, right: AccountReadiness) -> AccountReadiness {
        AccountReadiness(ready: left.ready + right.ready, known: left.known + right.known)
    }

    // For example "10 of 12 accounts ready". Nil when no account says.
    var phrase: String? {
        guard known > 0 else { return nil }
        if ready == 0 { return "No account ready" }
        if ready == known { return known == 1 ? "1 account ready" : "All \(known) accounts ready" }
        return "\(ready) of \(known) accounts ready"
    }
}

// The front page's answer: how many accounts can work now, and the one thing worth knowing next.
struct ReadyAnswer: Equatable, Sendable {
    enum Next: Equatable, Sendable {
        // The first account to come back, of those that ran out.
        case back(account: String, at: Date)
        // The account that will wait longest for its reset at the pace so far.
        case runsOutEarly(account: String, shortfall: TimeInterval)
        case reset(account: String, at: Date)
    }

    let readiness: AccountReadiness
    let next: Next?

    init(_ details: [ProviderDetail], now: Date) {
        readiness = details.map(\.usage.readiness).reduce(.none, +)
        let accounts = details.flatMap { detail in detail.accounts.map { (name: detail.name(of: $0), account: $0) } }
        let returns = accounts.compactMap { entry in entry.account.clearsAt.map { (name: entry.name, at: $0) } }.filter { $0.at > now }
        let shortfalls = accounts.compactMap { entry in entry.account.capacityPace?.shortfall.map { (name: entry.name, shortfall: $0) } }
        let resets = accounts.compactMap { entry in entry.account.capacityResetsAt.map { (name: entry.name, at: $0) } }.filter { $0.at > now }
        if let first = returns.min(by: { $0.at < $1.at }) {
            next = .back(account: first.name, at: first.at)
        } else if let worst = shortfalls.max(by: { $0.shortfall < $1.shortfall }) {
            next = .runsOutEarly(account: worst.name, shortfall: worst.shortfall)
        } else if let first = resets.min(by: { $0.at < $1.at }) {
            next = .reset(account: first.name, at: first.at)
        } else {
            next = nil
        }
    }

    // The second line in three pieces, such as "Next back: Codex 1 in ", "48m" and "", so the time can stand out.
    struct Line: Equatable, Sendable {
        let lead: String
        let time: String
        let tail: String
        let spoken: String
    }

    func line(now: Date) -> Line? {
        switch next {
        case .back(let account, let date)?: return Self.countdown("Next back: \(account) in ", to: date, now: now)
        case .reset(let account, let date)?: return Self.countdown("Next reset: \(account) in ", to: date, now: now)
        case .runsOutEarly(let account, let shortfall)?:
            let span = UsageFormatting.span(shortfall)
            return Line(lead: "\(account) runs out ", time: span.compact, tail: " early", spoken: "\(account) runs out \(span.spoken) before its reset at this pace")
        case nil: return nil
        }
    }

    private static func countdown(_ lead: String, to date: Date, now: Date) -> Line? {
        guard case .remaining(let compact, let spoken) = UsageFormatting.countdown(to: date, now: now) else { return nil }
        return Line(lead: lead, time: compact, tail: "", spoken: lead + spoken)
    }
}

// The one line under a provider's name on the front page: the most urgent status any of its accounts has, else its next reset.
enum ProviderOutlook: Equatable, Sendable {
    case out(count: Int, total: Int, backAt: Date?)
    // Accounts that still work and share the most urgent status, which is partly exhausted or near limit.
    case attention(AccountStatus, count: Int, total: Int)
    // `shortfall` is the longest wait any of the accounts would face.
    case runsOutEarly(count: Int, total: Int, shortfall: TimeInterval)
    case resets(at: Date)
    case problem(String)

    init?(_ detail: ProviderDetail, now: Date) {
        let accounts = detail.accounts
        guard let status = accounts.map(\.status).min() else {
            guard detail.usage.problemCount > 0 else { return nil }
            self = .problem(detail.usage.disconnectedCount > 0 ? "needs sign-in" : "no usage data")
            return
        }
        let flagged = accounts.filter { $0.status == status }
        switch status {
        case .exhausted:
            self = .out(count: flagged.count, total: accounts.count, backAt: flagged.compactMap(\.clearsAt).filter { $0 > now }.min())
        case .partlyExhausted, .nearLimit:
            self = .attention(status, count: flagged.count, total: accounts.count)
        case .runsOutEarly:
            self = .runsOutEarly(count: flagged.count, total: accounts.count, shortfall: flagged.compactMap { $0.shortage?.pace?.shortfall }.max() ?? 0)
        case .ok:
            if let reset = accounts.compactMap(\.capacityResetsAt).filter({ $0 > now }).min() {
                self = .resets(at: reset)
            } else if detail.usage.readiness.known == 0 {
                self = .problem("usage unknown")
            } else {
                return nil
            }
        }
    }

    // Short enough for the width of an emblem, such as "1 out · back 48m". A provider with one account needs no count.
    func text(now: Date) -> String {
        switch self {
        case .out(let count, let total, let backAt):
            let back = Self.compact(to: backAt, now: now)
            if total == 1 { return back.map { "back in \($0)" } ?? "used up" }
            let lead = count == total ? "all out" : "\(count) out"
            return back.map { "\(lead) · back \($0)" } ?? lead
        case .attention(let status, let count, let total):
            let text = status == .partlyExhausted ? "partly used up" : "near limit"
            return total == 1 ? text : "\(count) \(text)"
        case .runsOutEarly(let count, let total, let shortfall):
            return total == 1 ? "runs out \(UsageFormatting.roughSpan(shortfall)) early" : "\(count) \(count == 1 ? "runs" : "run") out early"
        case .resets(let date):
            return Self.compact(to: date, now: now).map { "resets in \($0)" } ?? "recheck"
        case .problem(let text):
            return text
        }
    }

    // What the line adds for a screen reader to the counts that a provider's summary already speaks. Nil when it adds nothing.
    func spoken(now: Date) -> String? {
        switch self {
        case .out(let count, _, let backAt):
            guard case .remaining(_, let spoken) = UsageFormatting.countdown(to: backAt, now: now) else { return nil }
            return "\(count == 1 ? "back" : "first back") in \(spoken)"
        case .runsOutEarly(_, let total, let shortfall):
            return "\(total == 1 ? "runs out" : "up to") \(UsageFormatting.span(shortfall).spoken) before the reset at this pace"
        case .resets(let date):
            guard case .remaining(_, let spoken) = UsageFormatting.countdown(to: date, now: now) else { return nil }
            return "next reset in \(spoken)"
        case .attention, .problem:
            return nil
        }
    }

    // The status whose color and symbol the line takes.
    var status: AccountStatus {
        switch self {
        case .out: .exhausted
        case .attention(let status, _, _): status
        case .runsOutEarly: .runsOutEarly
        case .resets, .problem: .ok
        }
    }

    // Minutes say little about a wait of ten hours or more, and the line has no room for them.
    private static func compact(to date: Date?, now: Date) -> String? {
        guard let date, case .remaining(let compact, _) = UsageFormatting.countdown(to: date, now: now) else { return nil }
        let hours = (date.timeIntervalSince(now) / 3_600).rounded()
        return (10..<24).contains(hours) ? "\(Int(hours))h" : compact
    }
}

// The coming week on one line: when each account's main limit resets, and when an account that ran out comes back.
struct ResetSchedule: Equatable, Sendable {
    struct Mark: Equatable, Sendable {
        let provider: String
        // The provider's accounts that reset together, by number.
        let numbers: [Int]
        let at: Date
        // The accounts are out until then.
        let isReturn: Bool
        // For example "Codex 1" or "Claude 1 and 3".
        let name: String
    }

    static let span: TimeInterval = 7 * 86_400
    // Accounts that reset within this long of each other share a mark.
    private static let mergeInterval: TimeInterval = 3_600

    let marks: [Mark]

    init(_ details: [ProviderDetail], now: Date) {
        var marks: [Mark] = []
        for detail in details {
            for isReturn in [true, false] {
                let resets = detail.accounts
                    .filter { ($0.status == .exhausted) == isReturn }
                    .compactMap { account in (isReturn ? account.clearsAt : account.capacityResetsAt).map { (number: account.number, at: $0) } }
                    .filter { $0.at > now && $0.at.timeIntervalSince(now) <= Self.span }
                    .sorted { $0.at < $1.at }
                var group: [(number: Int, at: Date)] = []
                func close() {
                    guard let first = group.first else { return }
                    let numbers = group.map(\.number).sorted()
                    marks.append(Mark(provider: detail.usage.provider, numbers: numbers, at: first.at, isReturn: isReturn, name: detail.name(ofAccounts: numbers)))
                    group = []
                }
                for reset in resets {
                    if let first = group.first, reset.at.timeIntervalSince(first.at) > Self.mergeInterval { close() }
                    group.append(reset)
                }
                close()
            }
        }
        self.marks = marks.sorted { ($0.at, $0.provider) < ($1.at, $1.provider) }
    }

    // For example "Codex 1 back in 48 minutes; Claude 3 resets in 4 days 11 hours".
    func spokenSummary(now: Date) -> String {
        marks.compactMap { mark in
            guard case .remaining(_, let spoken) = UsageFormatting.countdown(to: mark.at, now: now) else { return nil }
            return "\(mark.name) \(mark.isReturn ? "back" : mark.numbers.count == 1 ? "resets" : "reset") in \(spoken)"
        }.joined(separator: "; ")
    }

    struct Place: Equatable, Sendable {
        let lane: Int
        let position: Double
    }

    // Puts each mark on the lowest lane where it does not touch the mark before it. When every lane is taken there, the mark moves on to the first
    // free spot, so no mark ever covers another. `positions` and `widths` share one unit and run in order.
    static func places(positions: [Double], widths: [Double], gap: Double, lanes: Int) -> [Place] {
        var free = [Double](repeating: -.infinity, count: max(lanes, 1))
        return zip(positions, widths).map { position, width in
            let lane = free.firstIndex { $0 <= position } ?? free.indices.min { free[$0] < free[$1] } ?? 0
            let place = Place(lane: lane, position: max(position, free[lane]))
            free[lane] = place.position + width + gap
            return place
        }
    }
}
