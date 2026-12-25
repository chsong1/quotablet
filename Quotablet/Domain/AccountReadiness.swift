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

    // When an account that is out has room again. Nil when it has room now, and when OMP does not say.
    var backAt: Date? {
        guard case .out(let backAt) = availability else { return nil }
        return backAt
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
        // Accounts whose reset time has passed since their report. They are likely back, and no report says so yet.
        case due(accounts: String)
        // The first account to come back, of those that ran out.
        case back(account: String, at: Date)
        // The first account whose main limit will not last until its reset at the pace so far.
        case runsOutEarly(account: String, at: Date, shortfall: TimeInterval)
        case reset(account: String, at: Date)
    }

    let readiness: AccountReadiness
    let next: Next?
    // When the newest report was read, once every one of them is stale. The answer is then about that time and not about now.
    let staleSince: Date?

    init(_ details: [ProviderDetail], now: Date) {
        readiness = details.map(\.usage.readiness).reduce(.none, +)
        let accounts = details.flatMap { detail in detail.accounts.map { (name: detail.name(of: $0), account: $0) } }
        staleSince = accounts.allSatisfy(\.account.isStale) ? accounts.compactMap(\.account.report.fetchedAt).max() : nil
        let due = details.compactMap { detail in
            let numbers = detail.accounts.filter { ($0.clearsAt ?? .distantFuture) <= now }.map(\.number)
            return numbers.isEmpty ? nil : detail.name(ofAccounts: numbers)
        }
        let returns = accounts.compactMap { entry in entry.account.clearsAt.map { (name: entry.name, at: $0) } }.filter { $0.at > now }
        let shortages = accounts.compactMap { entry -> (name: String, at: Date, shortfall: TimeInterval)? in
            // An account that is out by a shorter limit has nothing left to run out.
            guard
                entry.account.status != .exhausted,
                let pace = entry.account.capacity?.pace, let runsOutAt = pace.runsOutAt, let shortfall = pace.shortfall
            else { return nil }
            return (entry.name, runsOutAt, shortfall)
        }
        let resets = accounts.compactMap { entry in entry.account.capacity?.resetsAt.map { (name: entry.name, at: $0) } }.filter { $0.at > now }
        if !due.isEmpty {
            next = .due(accounts: UsageFormatting.list(due))
        } else if let first = returns.min(by: { $0.at < $1.at }) {
            next = .back(account: first.name, at: first.at)
        } else if let first = shortages.min(by: { $0.at < $1.at }) {
            next = .runsOutEarly(account: first.name, at: first.at, shortfall: first.shortfall)
        } else if let first = resets.min(by: { $0.at < $1.at }) {
            next = .reset(account: first.name, at: first.at)
        } else {
            next = nil
        }
    }

    // The count of ready accounts. With none ready the only question left is when work can go on, so the time leads and the count follows it.
    // Nil when no account says.
    func headline(now: Date) -> (text: String, spoken: String)? {
        if let staleSince, readiness.known > 0 {
            let age = now.timeIntervalSince(staleSince)
            let count = "\(readiness.ready) of \(readiness.known)"
            let verb = "\(readiness.known == 1 ? "was" : "were") ready"
            return (
                "\(count) \(verb) \(UsageFormatting.roughSpan(age)) ago",
                "\(count) account\(readiness.known == 1 ? "" : "s") \(verb) \(UsageFormatting.roughSpokenSpan(age)) ago"
            )
        }
        if let wait = wait(now: now) { return ("Back in \(wait.compact)", "Back in \(wait.spoken)") }
        return readiness.phrase.map { ($0, $0) }
    }

    // How long until the first account returns, while none is ready. An old report says too little about now for the time to stand alone.
    private func wait(now: Date) -> (compact: String, spoken: String)? {
        guard staleSince == nil, readiness.known > 0, readiness.ready == 0, case .back(_, let date)? = next else { return nil }
        guard case .remaining(let compact, let spoken) = UsageFormatting.countdown(to: date, now: now) else { return nil }
        return (compact, spoken)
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
        case .due(let accounts)?: return Line(lead: "Due back now: ", time: accounts, tail: "", spoken: "Due back now: \(accounts)")
        case .back(let account, _)? where wait(now: now) != nil:
            let text = readiness.known == 1 ? "\(account) is out." : "No account ready. \(account) is first."
            return Line(lead: text, time: "", tail: "", spoken: text)
        case .back(let account, let date)?: return Self.countdown("Next back: \(account) in ", to: date, now: now)
        case .reset(let account, let date)?: return Self.countdown("Next reset: \(account) in ", to: date, now: now)
        case .runsOutEarly(let account, let date, let shortfall)?:
            // The bold time counts down, as in the other lines. How early that is follows in its largest unit.
            guard case .remaining(let compact, let spoken) = UsageFormatting.countdown(to: date, now: now) else {
                return Line(lead: "\(account) may be ", time: "out", tail: " by now", spoken: "\(account) may be out by now")
            }
            return Line(
                lead: "\(account) runs out in ", time: compact, tail: ", \(UsageFormatting.roughSpan(shortfall)) early",
                spoken: "\(account) runs out in \(spoken) at this pace, \(UsageFormatting.span(shortfall).spoken) before its reset"
            )
        case nil: return nil
        }
    }

    private static func countdown(_ lead: String, to date: Date, now: Date) -> Line? {
        guard case .remaining(let compact, let spoken) = UsageFormatting.countdown(to: date, now: now) else { return nil }
        return Line(lead: lead, time: compact, tail: "", spoken: lead + spoken)
    }
}

// What a provider's page answers before its rows: the account with the most room now, and the next one to come back or to reset.
struct PageAnswer: Equatable, Sendable {
    let title: String
    let account: AccountDetail
    // Such as "13% used" or "in 1h 24m".
    let value: String
    let spoken: String
    // The account is out until then.
    var isReturn = false
}

extension ProviderDetail {
    func answers(now: Date) -> [PageAnswer] {
        [mostRoom, nextChange(now: now)].compactMap { $0 }
    }

    private var mostRoom: PageAnswer? {
        let ready = accounts.filter { $0.report.availability == .ready && !$0.isStale && $0.tightestShare != nil }
        guard
            let best = ready.min(by: { ($0.tightestShare ?? 1, $0.number) < ($1.tightestShare ?? 1, $1.number) }),
            let share = best.tightestShare
        else { return nil }
        return PageAnswer(
            title: "Most room", account: best, value: "\(UsageFormatting.usedPercent(share)) used",
            spoken: "Most room: \(name(of: best)), \(UsageFormatting.spokenPercent(share)) used"
        )
    }

    private func nextChange(now: Date) -> PageAnswer? {
        if let due = accounts.first(where: { ($0.clearsAt ?? .distantFuture) <= now }) {
            return PageAnswer(title: "Due back", account: due, value: "now", spoken: "Due back now: \(name(of: due))", isReturn: true)
        }
        func next(_ title: String, _ date: KeyPath<AccountDetail, Date?>, isReturn: Bool) -> PageAnswer? {
            let coming = accounts.filter { ($0[keyPath: date] ?? .distantPast) > now }
            guard
                let first = coming.min(by: { ($0[keyPath: date] ?? .distantFuture) < ($1[keyPath: date] ?? .distantFuture) }),
                case .remaining(let compact, let spoken) = UsageFormatting.countdown(to: first[keyPath: date], now: now)
            else { return nil }
            return PageAnswer(title: title, account: first, value: "in \(compact)", spoken: "\(title): \(name(of: first)) in \(spoken)", isReturn: isReturn)
        }
        return next("Next back", \.clearsAt, isReturn: true) ?? next("Next reset", \.capacity?.resetsAt, isReturn: false)
    }
}

// The one line under a provider's name on the front page: the most urgent status any of its accounts has, else its next reset.
enum ProviderOutlook: Equatable, Sendable {
    case out(count: Int, total: Int, backAt: Date?)
    // Accounts that still work and share the most urgent status, which is partly out or near limit. `limit` is the one meant, for a provider with one
    // account when it is not the limit whose percent stands above the line. Of several accounts, each can mean another limit.
    case attention(AccountStatus, count: Int, total: Int, limit: WindowName? = nil)
    // When the first of them runs out. `shortfall` is how long before the reset that is.
    case runsOutEarly(count: Int, total: Int, at: Date, shortfall: TimeInterval, limit: WindowName? = nil)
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
        func limit(_ window: WindowEntry?) -> WindowName? {
            accounts.count == 1 && window?.name != accounts[0].capacity?.name ? window?.name : nil
        }
        switch status {
        case .exhausted:
            // A time that has passed stays first: the account is due, and nothing says yet that it is back.
            self = .out(count: flagged.count, total: accounts.count, backAt: flagged.compactMap(\.clearsAt).min())
        case .partlyExhausted, .nearLimit:
            let urgency: QuotaUrgency = status == .partlyExhausted ? .exhausted : .nearLimit
            self = .attention(status, count: flagged.count, total: accounts.count, limit: limit(flagged[0].windows.first { $0.urgency == urgency }))
        case .runsOutEarly:
            let first = flagged.compactMap(\.shortage).min { ($0.pace?.runsOutAt ?? .distantFuture) < ($1.pace?.runsOutAt ?? .distantFuture) }
            guard let pace = first?.pace, let at = pace.runsOutAt, let shortfall = pace.shortfall else { return nil }
            self = .runsOutEarly(count: flagged.count, total: accounts.count, at: at, shortfall: shortfall, limit: limit(first))
        case .ok:
            if let reset = accounts.compactMap(\.capacity?.resetsAt).filter({ $0 > now }).min() {
                self = .resets(at: reset)
            } else if detail.usage.readiness.known == 0 {
                self = .problem("usage unknown")
            } else {
                return nil
            }
        }
    }

    var limit: WindowName? {
        switch self {
        case .attention(_, _, _, let limit), .runsOutEarly(_, _, _, _, let limit): limit
        case .out, .resets, .problem: nil
        }
    }

    // Short enough for the width of an emblem, such as "1 out · back 48m". A provider with one account needs no count.
    func text(now: Date) -> String {
        switch self {
        case .out(let count, let total, let backAt):
            let back = Self.compact(to: backAt, now: now)
            let isDue = backAt.map { $0 <= now } ?? false
            if total == 1 { return back.map { "back in \($0)" } ?? (isDue ? "due back" : "out") }
            let lead = count == total ? "all out" : "\(count) out"
            return isDue ? "\(lead) · due back" : back.map { "\(lead) · back \($0)" } ?? lead
        case .attention(let status, let count, let total, let limit):
            if let limit { return "\(limit.short) \(status == .partlyExhausted ? "out" : "near limit")" }
            let text = status == .partlyExhausted ? "partly out" : "near limit"
            return total == 1 ? text : "\(count) \(text)"
        case .runsOutEarly(let count, let total, let date, _, let limit):
            guard count == 1 else { return "\(count) run out early" }
            let lead = total > 1 ? "1 " : limit.map { "\($0.short) " } ?? ""
            return lead + (Self.compact(to: date, now: now).map { "runs out in \($0)" } ?? "may be out by now")
        case .resets(let date):
            return Self.compact(to: date, now: now).map { "resets in \($0)" } ?? "due to reset"
        case .problem(let text):
            return text
        }
    }

    // The line without its limit's name, for a caption too narrow for both. Nil when the line names none.
    func shortText(now: Date) -> String? {
        switch self {
        case .attention(let status, let count, let total, _?):
            Self.attention(status, count: count, total: total).text(now: now)
        case .runsOutEarly(let count, let total, let date, let shortfall, _?):
            Self.runsOutEarly(count: count, total: total, at: date, shortfall: shortfall).text(now: now)
        default: nil
        }
    }

    // What the line adds for a screen reader to the counts that a provider's summary already speaks. Nil when it adds nothing.
    func spoken(now: Date) -> String? {
        switch self {
        case .out(let count, _, let backAt):
            let lead = count == 1 ? "" : "first "
            switch UsageFormatting.countdown(to: backAt, now: now) {
            case .remaining(_, let spoken): return "\(lead)back in \(spoken)"
            case .passed: return "\(lead)due back"
            case .unknown: return nil
            }
        case .attention(let status, _, _, let limit):
            return limit.map { "\($0.spoken) \(status == .partlyExhausted ? "out" : "near limit")" }
        case .runsOutEarly(let count, _, let date, let shortfall, let limit):
            let lead = limit.map { "\($0.spoken) " } ?? (count == 1 ? "" : "the first ")
            guard case .remaining(_, let spoken) = UsageFormatting.countdown(to: date, now: now) else { return "\(lead)may be out by now at this pace" }
            return "\(lead)runs out in \(spoken) at this pace, \(UsageFormatting.span(shortfall).spoken) before the reset"
        case .resets(let date):
            guard case .remaining(_, let spoken) = UsageFormatting.countdown(to: date, now: now) else { return nil }
            return "next reset in \(spoken)"
        case .problem:
            return nil
        }
    }

    // The status whose color and symbol the line takes.
    var status: AccountStatus {
        switch self {
        case .out: .exhausted
        case .attention(let status, _, _, _): status
        case .runsOutEarly: .runsOutEarly
        case .resets, .problem: .ok
        }
    }

    // Minutes say little about a wait of ten hours or more, and the line has no room for them.
    static func compact(to date: Date?, now: Date) -> String? {
        guard let date, case .remaining(let compact, _) = UsageFormatting.countdown(to: date, now: now) else { return nil }
        // Cut and not rounded, so the hours are the ones the answer and the provider's page print for the same wait.
        let hours = Int(date.timeIntervalSince(now) / 3_600)
        return (10..<24).contains(hours) ? "\(hours)h" : compact
    }
}

// The coming week: when each account's main limit resets, and when an account that ran out comes back.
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

    // What one provider has on one day: its accounts that come back, or its accounts that reset.
    struct Entry: Equatable, Sendable {
        let provider: String
        let isReturn: Bool
        // In time order.
        let marks: [Mark]

        var count: Int { marks.reduce(0) { $0 + $1.numbers.count } }
    }

    struct Day: Equatable, Sendable {
        let start: Date
        // Accounts that come back first, then by time.
        let entries: [Entry]
    }

    static let span: TimeInterval = 7 * 86_400

    // Accounts that reset within this long of each other share a mark. A return is what a person waits for, so only returns at one moment share a time.
    private static func mergeInterval(isReturn: Bool) -> TimeInterval { isReturn ? 60 : 3_600 }

    let marks: [Mark]
    // With one provider on the page every mark would wear the same logo, so its accounts' numbers say more.
    let showsNumbers: Bool

    init(_ details: [ProviderDetail], now: Date) {
        showsNumbers = details.count == 1 && details[0].accounts.count > 1
        var marks: [Mark] = []
        for detail in details {
            for isReturn in [true, false] {
                let resets = detail.accounts
                    .filter { ($0.status == .exhausted) == isReturn }
                    .compactMap { account in (isReturn ? account.clearsAt : account.capacity?.resetsAt).map { (number: account.number, at: $0) } }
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
                    if let first = group.first, reset.at.timeIntervalSince(first.at) > Self.mergeInterval(isReturn: isReturn) { close() }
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

    // Today and each day after it that the span reaches, with or without a mark.
    func days(from now: Date, calendar: Calendar = .current) -> [Day] {
        let today = calendar.startOfDay(for: now)
        return (0...7).compactMap { offset in
            guard
                let start = calendar.date(byAdding: .day, value: offset, to: today),
                let end = calendar.date(byAdding: .day, value: offset + 1, to: today),
                start.timeIntervalSince(now) < Self.span
            else { return nil }
            var entries: [Entry] = []
            for mark in marks.filter({ $0.at >= start && $0.at < end }) {
                if let index = entries.firstIndex(where: { $0.provider == mark.provider && $0.isReturn == mark.isReturn }) {
                    entries[index] = Entry(provider: mark.provider, isReturn: mark.isReturn, marks: entries[index].marks + [mark])
                } else {
                    entries.append(Entry(provider: mark.provider, isReturn: mark.isReturn, marks: [mark]))
                }
            }
            return Day(start: start, entries: entries.filter(\.isReturn) + entries.filter { !$0.isReturn })
        }
    }
}
