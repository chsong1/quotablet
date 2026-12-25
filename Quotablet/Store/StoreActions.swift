import Foundation

// How much the menu bar item says. Each style says less than the one before it, in less room.
enum MenuBarStyle: String, CaseIterable, Sendable {
    // Each provider's logo and percent.
    case full
    // Each provider's logo and a small bar.
    case compact
    // One mark for all providers, and how many accounts are ready.
    case summary

    var title: String {
        switch self {
        case .full: "Logo and Percent"
        case .compact: "Logo and Bar"
        case .summary: "Accounts Ready"
        }
    }
}

// A provider's history as the trend shows it. A reload keeps the last one on screen.
enum HistoryState: Equatable, Sendable {
    case loading(last: UsageHistory?)
    case loaded(UsageHistory)
    case failed(message: String, last: UsageHistory?)

    var history: UsageHistory? {
        switch self {
        case .loading(let last), .failed(_, let last): last
        case .loaded(let history): history
        }
    }
}

// The account a saved reset is for.
struct ResetRequest: Equatable, Sendable {
    let provider: String
    // For example "Codex 1". The account's number and never its email.
    let accountName: String
    let number: Int
    let clearsAt: Date?
    // All that is known of the account, which tells its login from the provider's others.
    private(set) var facts: AccountFacts
    // Those of every account of the provider, because one without a report has a login too.
    let allFacts: [AccountFacts]

    var question: String { "Use a saved reset on \(accountName)?" }

    // `known` is what was known of the account before this report, with the login whose reset is on offer.
    init(account: AccountDetail, of detail: ProviderDetail, knowing known: AccountFacts = AccountFacts()) {
        provider = detail.usage.provider
        accountName = detail.name(of: account)
        number = account.number
        clearsAt = account.clearsAt
        facts = known.adding(account.report.facts)
        allFacts = detail.accounts.map(\.report.facts) + detail.problems.map(\.problem.facts)
    }

    // With what OMP says of the login that was found, which can be more than the report said. It helps to know the account again.
    func knowing(_ login: SavedResetLogin) -> ResetRequest {
        var request = self
        request.facts = facts.adding(login.account)
        return request
    }

    // Whether an account that goes by these facts now can still be the one that was asked about.
    func isAbout(_ current: AccountFacts) -> Bool {
        // Two logins of one person can look alike in everything else.
        if !facts.logins.isEmpty, !current.logins.isEmpty, facts.logins.isDisjoint(with: current.logins) { return false }
        return facts.agreement(with: current) ?? 0 > 0
    }

    // The one login this account is. Nil when none or several could be, because spending on the wrong one cannot be undone.
    func login(among logins: [SavedResetLogin]) -> SavedResetLogin? {
        let candidates = logins.filter { $0.provider.lowercased() == provider.lowercased() }
        // A report that names its login leaves no doubt, unless the user has chosen another OMP since, whose login of that number is someone else. An older OMP
        // names none, and then the facts have to tell.
        guard facts.logins.isEmpty else {
            let own = candidates.filter { facts.logins.contains($0.credentialID) }
            return own.count == 1 && isAbout(own[0].account) ? own[0] : nil
        }
        guard !facts.isEmpty, let index = allFacts.firstIndex(of: facts), allFacts.lastIndex(of: facts) == index else { return nil }
        let owners = AccountFacts.owners(of: candidates.map(\.facts), among: allFacts)
        // A login that fits several accounts alike has no owner, and it can still be this one's.
        let possible = candidates.indices.filter { owners[$0] == index || (owners[$0] == nil && facts.agreement(with: candidates[$0].facts) ?? 0 > 0) }
        return possible.count == 1 && owners[possible[0]] == index ? candidates[possible[0]] : nil
    }
}

// Where using a saved reset stands. Nothing is spent before the user confirms the offer.
enum ResetStage: Equatable, Sendable {
    case looking(ResetRequest)
    case offered(ResetRequest, SavedResetOffer)
    case spending(ResetRequest)
    // `isBack` says that the account has room again, by the reset or on its own.
    case finished(ResetRequest, message: String, isBack: Bool)

    var request: ResetRequest {
        switch self {
        case .looking(let request), .offered(let request, _), .spending(let request), .finished(let request, _, _): request
        }
    }

    // What a voice says when the card gets here. Nil while OMP works on it, and the same when only the account's reset time moves.
    var spoken: String? {
        switch self {
        case .offered(let request, _): request.question
        case .finished(_, let message, _): message
        case .looking, .spending: nil
        }
    }
}

// A sign-in that is open in a terminal, until a report says how it ended.
struct PendingSignIn: Equatable, Sendable {
    // How many of the provider's accounts were signed out when it opened. Fewer of them mean that it worked.
    let signedOut: Int
    // The user or the script says it is over, so the next report settles it, whatever it says.
    var isOver = false
}

// A sign-in that did not open.
struct SignInFailure: Equatable, Sendable {
    let provider: String
    let reason: String
    // What the user can run instead. Nil when there is nothing to run.
    let command: SignInCommand?
    // The tool that it needs is not there. The notice about the tool says so, because that one has the buttons that help.
    var isToolMissing = false
}

// The button of a signed-out account. While its sign-in is open in a terminal the button asks whether that is done, so a second click opens no second
// terminal.
enum SignInButton {
    static func title(for provider: String? = nil, isPending: Bool) -> String {
        if isPending { return "Check Sign-In" }
        return provider.map { "Sign In to \(ProviderRegistry.displayName(for: $0))…" } ?? "Sign In…"
    }

    static func help(isPending: Bool) -> String {
        isPending ? "Looks whether the account is signed in now." : "Opens the sign-in in a terminal window."
    }
}

// How the last hello for a new week went.
struct HelloResult: Equatable, Sendable {
    let provider: String
    let at: Date
    let hasFailed: Bool

    // For example "Last sent to Claude, Tue 2:06 PM", and after a week "Last sent to Claude, Dec 8".
    func text(now: Date, locale: Locale = UsageFormatting.locale, timeZone: TimeZone = .current) -> String {
        let name = ProviderRegistry.displayName(for: provider)
        let style = Date.FormatStyle(locale: locale, timeZone: timeZone)
        let time = at.formatted(now.timeIntervalSince(at) <= UsageFormatting.weekdayReach ? style.weekday(.abbreviated).hour().minute() : style.month(.abbreviated).day())
        return hasFailed ? "Last try for \(name) failed, \(time)" : "Last sent to \(name), \(time)"
    }
}

// Shows alerts to the user. The app sends them to Notification Center, and a test records them.
protocol AlertDelivery: Sendable {
    // Asks the user the first time. Says whether alerts can show.
    func authorize() async -> Bool
    func deliver(_ alerts: [UsageAlert]) async
}

struct SilentAlertDelivery: AlertDelivery {
    func authorize() async -> Bool { false }
    func deliver(_ alerts: [UsageAlert]) async {}
}
