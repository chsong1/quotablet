import Foundation

// What Quotablet can notify about. The user turns each kind on.
enum UsageAlertKind: String, CaseIterable, Sendable {
    case back
    case runsOutEarly
    case signIn

    var title: String {
        switch self {
        case .back: "An Account Is Back"
        case .runsOutEarly: "An Account Will Run Out Early"
        case .signIn: "An Account Needs Sign-In"
        }
    }
}

struct UsageAlert: Equatable, Sendable {
    let kind: UsageAlertKind
    // An alert with the same id replaces the earlier one in Notification Center.
    let id: String
    let title: String
    let body: String
}

// Finds what changed between two snapshots, so each event is told once. Accounts appear by number and never by email, because a notification can show
// on a locked screen.
struct UsageAlertTracker: Sendable {
    // A shorter window refills within hours, so running it out is not worth an interruption.
    private static let shortestForecastWindow: TimeInterval = 86_400

    private var accounts = AccountMemory()
    // Accounts seen without room and not yet seen with it.
    private var out: Set<Int> = []
    // Windows already warned about, with the time each resets.
    private var warned: [String: Date] = [:]
    // A reset time can move a little from report to report, and in a new cycle it moves by days.
    private static let sameCycle: TimeInterval = 3_600
    private var signedOut: Set<String> = []

    // Takes in a snapshot whose state is old news, such as the one saved before a launch.
    mutating func prime(with snapshot: UsageSnapshot, now: Date) {
        _ = alerts(for: snapshot, now: now)
    }

    mutating func alerts(
        for snapshot: UsageSnapshot,
        now: Date,
        locale: Locale = UsageFormatting.locale,
        timeZone: TimeZone = .current
    ) -> [UsageAlert] {
        warned = warned.filter { $0.value > now }
        let keys = accounts.keys(for: snapshot)
        return snapshot.providerDetails(now: now).flatMap { detail in
            returns(in: detail, keys: keys) + shortages(in: detail, keys: keys, now: now, locale: locale, timeZone: timeZone) + signOuts(in: detail)
        }
    }

    // An account that is missing from a snapshot keeps its state, so a provider that skips one report raises nothing when it returns.
    private mutating func returns(in detail: ProviderDetail, keys: [ReportRowID: Int]) -> [UsageAlert] {
        var back: [Int] = []
        for account in detail.accounts {
            guard let key = keys[account.report.id] else { continue }
            switch account.report.availability {
            case .out: out.insert(key)
            case .ready: if out.remove(key) != nil { back.append(account.number) }
            case .unknown: break
            }
        }
        guard !back.isEmpty else { return [] }
        return [UsageAlert(
            kind: .back,
            id: "back.\(detail.usage.provider)",
            title: "\(detail.name(ofAccounts: back)) \(back.count == 1 ? "is" : "are") back",
            body: detail.accounts.count == 1 ? "Ready to use again." : detail.usage.readiness.phrase.map { "\($0)." } ?? "Ready to use again."
        )]
    }

    private mutating func shortages(
        in detail: ProviderDetail, keys: [ReportRowID: Int], now: Date, locale: Locale, timeZone: TimeZone
    ) -> [UsageAlert] {
        detail.accounts.compactMap { account in
            guard
                let key = keys[account.report.id],
                account.status != .exhausted,
                let window = account.shortage,
                let pace = window.pace, let runsOutAt = pace.runsOutAt, let shortfall = pace.shortfall,
                // The shortfall is part of the window, so a window that short cannot hold a longer one.
                pace.length >= Self.shortestForecastWindow
            else { return nil }
            // One warning for each cycle.
            if let last = warned.updateValue(pace.resetsAt, forKey: "\(key)|\(window.name.short)"), abs(pace.resetsAt.timeIntervalSince(last)) < Self.sameCycle { return nil }
            // It is an estimate, so the hour is as exact as it gets.
            let style = Date.FormatStyle(locale: locale, timeZone: timeZone)
            let hour = UsageFormatting.nearestHour(to: runsOutAt, timeZone: timeZone)
            let when = runsOutAt.timeIntervalSince(now) <= UsageFormatting.weekdayReach
                ? "\(hour.formatted(style.weekday(.abbreviated))) around \(UsageFormatting.hour(hour, locale: locale, timeZone: timeZone))"
                : "around \(runsOutAt.formatted(style.month(.abbreviated).day()))"
            // A banner has no page around it, so the window's length is spelled out.
            return UsageAlert(
                kind: .runsOutEarly,
                id: "early.\(detail.usage.provider)|\(account.number)|\(window.name.short)",
                title: "\(detail.name(of: account)) will run out early",
                body: "At this pace its \(window.name.spoken) limit runs out \(when), \(UsageFormatting.roughSpokenSpan(shortfall)) before it resets."
            )
        }
    }

    private mutating func signOuts(in detail: ProviderDetail) -> [UsageAlert] {
        let provider = detail.usage.provider
        let problems = detail.problems.map(\.problem).filter { $0.kind == .disconnected }
        let keys = problems.map { "\(provider)|\($0.privateDisplayLabel ?? "")|\($0.since?.timeIntervalSince1970 ?? 0)" }
        let new = zip(keys, problems).filter { !signedOut.contains($0.0) }.map(\.1)
        signedOut = signedOut.filter { !$0.hasPrefix("\(provider)|") }.union(keys)
        guard let first = new.first else { return [] }
        let name = ProviderRegistry.displayName(for: provider)
        let article = "aeiou".contains(name.lowercased().prefix(1)) ? "An" : "A"
        let reason = new.count == 1 ? first.reason.map { "\(UsageFormatting.sentence($0)) " } ?? "" : ""
        return [UsageAlert(
            kind: .signIn,
            id: "signIn.\(provider)",
            title: new.count == 1 ? "\(article) \(name) account needs sign-in" : "\(new.count) \(name) accounts need sign-in",
            body: "\(reason)Open Quotablet to sign in."
        )]
    }
}
