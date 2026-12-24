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
    let clearsAt: Date?
    // What tells this account's login from the provider's others.
    let facts: AccountFacts
    let allFacts: [AccountFacts]

    init(account: AccountDetail, of detail: ProviderDetail) {
        provider = detail.usage.provider
        accountName = detail.name(of: account)
        clearsAt = account.clearsAt
        facts = account.report.facts
        allFacts = detail.accounts.map(\.report.facts)
    }

    // The one login this account is. Nil when none or several could be, because spending on the wrong one cannot be undone.
    func login(among logins: [SavedResetLogin]) -> SavedResetLogin? {
        let candidates = logins.filter { $0.provider.lowercased() == provider.lowercased() }
        guard !facts.isEmpty, let index = allFacts.firstIndex(of: facts), allFacts.lastIndex(of: facts) == index else { return nil }
        let owned = zip(candidates, AccountFacts.owners(of: candidates.map(\.facts), among: allFacts)).filter { $0.1 == index }.map(\.0)
        return owned.count == 1 ? owned[0] : nil
    }
}

// Where using a saved reset stands. Nothing is spent before the user confirms the offer.
enum ResetStage: Equatable, Sendable {
    case looking(ResetRequest)
    case offered(ResetRequest, SavedResetOffer)
    case spending(ResetRequest)
    case finished(ResetRequest, message: String, didReset: Bool)

    var request: ResetRequest {
        switch self {
        case .looking(let request), .offered(let request, _), .spending(let request), .finished(let request, _, _): request
        }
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
