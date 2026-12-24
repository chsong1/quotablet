import Foundation

// What Quotablet can notify about. The user turns each kind on.
enum UsageAlertKind: String, CaseIterable, Sendable {
    case back
    case runsOutEarly
    case signIn

    var title: String {
        switch self {
        case .back: "An account is back"
        case .runsOutEarly: "An account will run out early"
        case .signIn: "An account needs sign-in"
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

    // Accounts seen without room and not yet seen with it.
    private var out: Set<String> = []
    // Windows already warned about, with the time each resets.
    private var warned: [String: Date] = [:]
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
        return snapshot.providerDetails(now: now).flatMap { detail in
            returns(in: detail) + shortages(in: detail, locale: locale, timeZone: timeZone) + signOuts(in: detail)
        }
    }

    // An account that is missing from a snapshot keeps its state, so a provider that skips one report raises nothing when it returns.
    private mutating func returns(in detail: ProviderDetail) -> [UsageAlert] {
        var back: [Int] = []
        for account in detail.accounts {
            let key = account.report.trackingKey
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
            body: detail.usage.readiness.phrase.map { "\($0)." } ?? "Ready to use again."
        )]
    }

    private mutating func shortages(in detail: ProviderDetail, locale: Locale, timeZone: TimeZone) -> [UsageAlert] {
        detail.accounts.compactMap { account in
            guard
                account.status != .exhausted,
                let window = account.shortage,
                let pace = window.pace, let runsOutAt = pace.runsOutAt, let shortfall = pace.shortfall,
                // The shortfall is part of the window, so a window that short cannot hold a longer one.
                pace.length >= Self.shortestForecastWindow
            else { return nil }
            // One warning for each cycle. A reset time can move by seconds from report to report, so the key holds the hour.
            let cycle = Int((pace.resetsAt.timeIntervalSince1970 / 3_600).rounded())
            let key = "\(account.report.trackingKey)|\(window.name.short)|\(cycle)"
            guard warned.updateValue(pace.resetsAt, forKey: key) == nil else { return nil }
            var style = Date.FormatStyle(locale: locale, timeZone: timeZone)
            style = style.weekday(.abbreviated).hour().minute()
            return UsageAlert(
                kind: .runsOutEarly,
                id: "early.\(key)",
                title: "\(detail.name(of: account)) will run out early",
                body: "At this pace \(window.name.short) runs out \(runsOutAt.formatted(style)), \(UsageFormatting.span(shortfall).compact) before it resets."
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
        return [UsageAlert(
            kind: .signIn,
            id: "signIn.\(provider)",
            title: "\(ProviderRegistry.displayName(for: provider)) needs sign-in",
            body: new.count == 1 ? "\(first.reason ?? "An account was signed out")." : "\(new.count) accounts were signed out."
        )]
    }
}
