import Foundation

enum UsageUnit: Codable, Equatable, Sendable {
    case missing
    case percent
    case usd
    case tokens
    case requests
    case minutes
    case bytes
    case unknown(String)

    init(sourceValue: String?) {
        guard let sourceValue, !sourceValue.allSatisfy(\.isWhitespace) else {
            self = .missing
            return
        }
        switch sourceValue.lowercased() {
        case "percent": self = .percent
        case "usd": self = .usd
        case "tokens": self = .tokens
        case "requests": self = .requests
        case "minutes": self = .minutes
        case "bytes": self = .bytes
        default: self = .unknown(sourceValue)
        }
    }
}

enum UsageLimitStatus: Codable, Equatable, Sendable {
    case missing
    case available
    case nearLimit
    case exhausted
    case unknown(String)

    init(sourceValue: String?) {
        guard let sourceValue, !sourceValue.allSatisfy(\.isWhitespace) else {
            self = .missing
            return
        }
        switch sourceValue.lowercased().replacingOccurrences(of: "-", with: "_") {
        case "available", "ok": self = .available
        case "near_limit", "warning", "low": self = .nearLimit
        case "exhausted", "unavailable", "limited": self = .exhausted
        default: self = .unknown(sourceValue)
        }
    }
}

struct UsageAmount: Codable, Equatable, Sendable {
    let used: Double?
    let limit: Double?
    let remaining: Double?
    let usedFraction: Double?
    let remainingFraction: Double?
    let unit: UsageUnit

    var displayedRemaining: Double? {
        if let remaining { return remaining }
        if unit == .percent {
            if let remainingFraction { return remainingFraction * 100 }
            if let usedFraction { return (1 - usedFraction) * 100 }
            if let limit, let used {
                let difference = limit - used
                return limit <= 1 ? difference * 100 : difference
            }
            if let used { return 100 - used }
        }
        if let limit, let used { return limit - used }
        if let limit, let remainingFraction { return limit * remainingFraction }
        return nil
    }

    var progress: Double? {
        let value: Double?
        if let usedFraction {
            value = usedFraction
        } else if let remainingFraction {
            value = 1 - remainingFraction
        } else if let limit, limit > 0, let used {
            value = used / limit
        } else if unit == .percent, let used {
            value = used / 100
        } else {
            value = nil
        }
        guard let value, value.isFinite else { return nil }
        return min(max(value, 0), 1)
    }

    var isKnownExhausted: Bool {
        return displayedRemaining.map { $0 <= 0 } ?? false
    }
}

struct QuotaScope: Codable, Equatable, Sendable {
    let provider: String
    let accountID: String?
    let organizationID: String?
    let projectID: String?
    let tier: String?
}

struct QuotaWindowIdentity: Codable, Equatable, Sendable {
    let id: String
}

// A label such as "Weekly" names a period when a window gives no duration. A month counts as 30 days.
enum PeriodWord: String, CaseIterable, Sendable {
    case hourly
    case daily
    case weekly
    case monthly

    init?(label: String) {
        self.init(rawValue: label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }

    var milliseconds: Double {
        switch self {
        case .hourly: 3_600_000
        case .daily: 86_400_000
        case .weekly: 604_800_000
        case .monthly: 2_592_000_000
        }
    }
}

struct QuotaWindow: Codable, Equatable, Sendable {
    let identity: QuotaWindowIdentity
    let label: String
    let durationMilliseconds: Double?

    // The duration OMP reports, else the period the label names. A window that gives neither is 0, which ranks it shortest.
    var effectiveLengthMilliseconds: Double {
        if let durationMilliseconds, durationMilliseconds.isFinite, durationMilliseconds > 0 { return durationMilliseconds }
        return PeriodWord(label: label)?.milliseconds ?? 0
    }
}

struct StableAccountIdentity: Codable, Hashable, Sendable {
    let provider: String
    let accountID: String
    let organizationID: String?
    let projectID: String?

    var sortComponents: [String] {
        [provider, accountID, organizationID ?? "", projectID ?? ""]
    }
}

struct SourceAccountIdentity: Codable, Equatable, Sendable {
    let accountID: String?
    let organizationID: String?
    let projectID: String?

    func stableIdentity(provider: String) -> StableAccountIdentity? {
        guard let accountID, !accountID.allSatisfy(\.isWhitespace) else { return nil }
        return StableAccountIdentity(
            provider: provider,
            accountID: accountID,
            organizationID: organizationID,
            projectID: projectID
        )
    }

    var revealedIdentifier: String? {
        accountID ?? projectID ?? organizationID
    }
}

struct TransientAccountIdentity: Codable, Hashable, Sendable {
    let snapshotID: UUID
    let reportOrdinal: Int
}

enum AccountIdentity: Codable, Equatable, Sendable {
    case stable(StableAccountIdentity)
    case transient(TransientAccountIdentity)
}

// What OMP reports about an account's reset credits: how many it holds, how many OMP may spend now, and when the soonest one expires.
// An account can hold credits back until a window reaches its wall, so a count alone does not say what can be spent.
// A report saved before this detail existed carries only the count, as `"resetCredits": 2`.
struct ResetCredits: Codable, Equatable, Sendable {
    let available: Int
    let redeemable: Int?
    let earliestExpiry: Date?

    init(available: Int, redeemable: Int? = nil, earliestExpiry: Date? = nil) {
        self.available = available
        self.redeemable = redeemable
        self.earliestExpiry = earliestExpiry
    }

    private enum CodingKeys: String, CodingKey {
        case available, redeemable, earliestExpiry
    }

    init(from decoder: Decoder) throws {
        if let count = try? decoder.singleValueContainer().decode(Int.self) {
            self.init(available: count)
            return
        }
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            available: try container.decode(Int.self, forKey: .available),
            redeemable: try container.decodeIfPresent(Int.self, forKey: .redeemable),
            earliestExpiry: try container.decodeIfPresent(Date.self, forKey: .earliestExpiry)
        )
    }
}

struct UsageQuotaDraft: Equatable, Sendable {
    let id: String
    let label: String
    let scope: QuotaScope?
    let window: QuotaWindow?
    let amount: UsageAmount?
    let status: UsageLimitStatus
    let resetsAt: Date?
}

struct UsageReportDraft: Equatable, Sendable {
    let provider: String
    let sourceAccount: SourceAccountIdentity?
    let privateDisplayLabel: String?
    // The host of the account's email address, as `AccountEmail.domain(of:)` reads it. A draft built without one has none.
    var emailDomain: String? = nil
    let fetchedAt: Date?
    let resetCredits: ResetCredits?
    let quotas: [UsageQuotaDraft]
}

struct ReportRowID: Codable, Hashable, Sendable {
    let snapshotID: UUID
    let ordinal: Int
}

struct QuotaRowID: Codable, Hashable, Sendable {
    let snapshotID: UUID
    let reportOrdinal: Int
    let quotaOrdinal: Int
}

// The ids OMP gives the quotas of Grok's shared credit pool (OMP 18.12.3, packages/ai/src/usage/xai-oauth.ts). The pool and the row of each product
// that draws on it carry the same shared flag and the same window, so only their ids tell them apart. No other provider is known to report a pool
// this way, so no other id reads as one.
enum GrokPoolIDs {
    // The weekly credit pool. OMP's own capacity policy for the provider takes it ahead of the legacy monthly counter "xai-oauth:included:1mo".
    static let pool = "xai-oauth:credits:1w"
    // "xai-oauth:product:<product>:1w", one for each product that has drawn on the pool.
    static let productPrefix = "xai-oauth:product:"
}

// Antigravity CLI reports both native Gemini limits and third-party (Claude/GPT) limits for one account.
// Gemini's weekly bucket is the account's primary capacity quota, so exhausting third-party models does not override it.
enum AntigravityQuotaIDs {
    static let geminiWeekly = "gemini-weekly"
}

struct UsageQuota: Codable, Equatable, Identifiable, Sendable {
    let id: QuotaRowID
    let limitID: String
    let label: String
    let scope: QuotaScope?
    let window: QuotaWindow?
    let amount: UsageAmount?
    let status: UsageLimitStatus
    let resetsAt: Date?

    var isKnownExhausted: Bool {
        if case .exhausted = status { return true }
        return amount?.isKnownExhausted ?? false
    }

    var urgency: QuotaUrgency? {
        if isKnownExhausted { return .exhausted }
        if case .nearLimit = status { return .nearLimit }
        return nil
    }

    // An exhausted quota is full whatever its amount says, so it counts as used up even when the amount is unknown.
    var usedShare: Double? {
        if isKnownExhausted { return 1 }
        return amount?.progress
    }

    // The parenthetical a label ends in when it narrows the quota below its window, such as "Fable" in "Claude 7 Day (Fable)".
    // One that only restates the window, such as "(Weekly)", narrows nothing.
    var scopeDetail: String? {
        guard
            let close = label.lastIndex(of: ")"),
            let open = label[..<close].lastIndex(of: "(")
        else { return nil }
        let detail = label[label.index(after: open)..<close].trimmingCharacters(in: .whitespacesAndNewlines)
        let windowLabel = window?.label.trimmingCharacters(in: .whitespacesAndNewlines)
        let restatesWindow = detail.isEmpty
            || PeriodWord(label: detail) != nil
            || windowLabel.map { detail.caseInsensitiveCompare($0) == .orderedSame } == true
        return restatesWindow ? nil : detail
    }

    // OMP's own capacity roll-up reads the tier in the scope of a Claude or Codex quota as a meter of its own
    // (OMP 18.12.3, packages/coding-agent/src/cli/usage-cli.ts), as in "Claude 7 Day (Fable)" beside the whole "Claude 7 Day".
    // A Codex meter is flagged shared like its whole window (packages/ai/src/usage/openai-codex.ts), so the flag does not tell them apart.
    // Other providers use the tier for something else, such as the name of a plan, so the tier narrows a quota only for these two.
    private static let tierMeterProviders: Set<String> = ["anthropic", "openai-codex"]

    private var isTierMeter: Bool {
        guard let scope, Self.tierMeterProviders.contains(scope.provider), let tier = scope.tier else { return false }
        return !tier.allSatisfy(\.isWhitespace)
    }

    // Narrower than the whole limit of its window: its label names a scope, or OMP gives it a meter of its own.
    var isScoped: Bool { scopeDetail != nil || isTierMeter }

    // The weekly credit pool that Grok's products share.
    var isSharedPool: Bool { limitID == GrokPoolIDs.pool }

    // Antigravity's native Gemini weekly limit, which stands as the provider's default capacity quota ahead of third-party buckets.
    var isAntigravityPrimary: Bool {
        limitID == AntigravityQuotaIDs.geminiWeekly && scope?.provider.lowercased() == ProviderRegistry.antigravityID
    }

    // One product's use of the shared pool, such as "Cursor (Weekly)". The product draws on the pool and has no limit of its own. OMP gives the row
    // a remaining amount too, but that is only the rest of 100%, so nothing reads it: what is left belongs to the pool.
    var isProductUsage: Bool { limitID.hasPrefix(GrokPoolIDs.productPrefix) }

    // The product's name as the label says it, without the parenthetical that restates the window: "Cursor" for "Cursor (Weekly)".
    var productName: String {
        guard
            scopeDetail == nil,
            let close = label.lastIndex(of: ")"),
            let open = label[..<close].lastIndex(of: "(")
        else { return label }
        let name = label[..<open].trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? label : name
    }
}

struct UsageReport: Codable, Equatable, Identifiable, Sendable {
    let id: ReportRowID
    let provider: String
    let accountIdentity: AccountIdentity
    let sourceAccount: SourceAccountIdentity?
    let privateDisplayLabel: String?
    // The host of the account's email address. The badge reads it only while identifiers are revealed. A report saved before it existed has none.
    let emailDomain: String?
    let fetchedAt: Date?
    let resetCredits: ResetCredits?
    let quotas: [UsageQuota]

    var revealedAccountLabel: String? {
        privateDisplayLabel ?? sourceAccount?.revealedIdentifier
    }

    var stableSortComponents: [String] {
        switch accountIdentity {
        case .stable(let identity): ["0"] + identity.sortComponents
        case .transient(let identity): ["1", String(identity.reportOrdinal)]
        }
    }

    // The quotas that are limits of the account, in report order. A product's use of the shared pool is no limit,
    // so it never stands for the account and never flags it.
    var limits: [UsageQuota] {
        quotas.filter { !$0.isProductUsage }
    }

    // What each product has used of the shared pool, as OMP reports it, in report order.
    var productUsage: [UsageQuota] {
        quotas.filter(\.isProductUsage)
    }

    func isStale(at now: Date) -> Bool {
        UsageFreshness(origin: nil, fetchedAt: fetchedAt, refreshStatus: .idle).isStale(at: now)
    }

    var asDraft: UsageReportDraft {
        UsageReportDraft(
            provider: provider,
            sourceAccount: sourceAccount,
            privateDisplayLabel: privateDisplayLabel,
            emailDomain: emailDomain,
            fetchedAt: fetchedAt,
            resetCredits: resetCredits,
            quotas: quotas.map {
                UsageQuotaDraft(
                    id: $0.limitID,
                    label: $0.label,
                    scope: $0.scope,
                    window: $0.window,
                    amount: $0.amount,
                    status: $0.status,
                    resetsAt: $0.resetsAt
                )
            }
        )
    }
}

// Why an account that OMP lists has no report on the panel.
enum AccountProblemKind: String, Codable, Equatable, Sendable {
    // OMP disabled the account's credentials, so the user must sign in again.
    case disconnected
    // The account is signed in, but OMP returned no usage report for it.
    case noUsageData

    var title: String {
        switch self {
        case .disconnected: "Disconnected account"
        case .noUsageData: "Account without usage data"
        }
    }

    var hint: String {
        switch self {
        case .disconnected: "Sign in again in OMP"
        case .noUsageData: "Signed in, but OMP returned no usage"
        }
    }

    func hint(for provider: String) -> String {
        guard provider.lowercased() == ProviderRegistry.antigravityID else { return hint }
        return switch self {
        case .disconnected: "Sign in again in Antigravity CLI"
        case .noUsageData: "Signed in, but Antigravity CLI returned no usage"
        }
    }
}

// An account that OMP lists without a report. It has no figure, so it counts toward no provider's figure.
struct AccountProblem: Codable, Equatable, Sendable {
    let provider: String
    let kind: AccountProblemKind
    // Follows a report's label and is shown only when identifiers are revealed.
    let privateDisplayLabel: String?
    // A short cause. Only a disconnected account has one.
    let reason: String?
    // When OMP disabled the account. Only a disconnected account has one.
    let since: Date?
}

struct SelectedQuota: Equatable, Sendable {
    let report: UsageReport
    let quota: UsageQuota
}

// Declaration order is rank order, so a lower case sorts first.
enum QuotaUrgency: Comparable, Sendable {
    case exhausted
    case nearLimit
    // OMP flags nothing yet, but at the pace so far the quota runs out well before its reset.
    case runsOutEarly
}

// The status of an account or a window. Declaration order is rank order, and one with nothing to flag is ok.
enum AccountStatus: Comparable, CaseIterable, Sendable {
    // Nothing is left to use until a reset.
    case exhausted
    // A limit over part of the account ran out, such as one model family's, and the rest still works. A window has no parts, so it never takes this.
    case partlyExhausted
    case nearLimit
    case runsOutEarly
    case ok

    init(topUrgency: QuotaUrgency?) {
        switch topUrgency {
        case .exhausted?: self = .exhausted
        case .nearLimit?: self = .nearLimit
        case .runsOutEarly?: self = .runsOutEarly
        case nil: self = .ok
        }
    }

    // Nil when there is nothing to flag.
    var label: String? {
        switch self {
        case .exhausted: "Exhausted"
        case .partlyExhausted: "Partly exhausted"
        case .nearLimit: "Near limit"
        case .runsOutEarly: "Runs out early"
        case .ok: nil
        }
    }
}

struct AttentionBadge: Equatable, Sendable {
    let status: AccountStatus
    let count: Int
}

// How many of a provider's accounts need attention, by the status each of them takes.
struct ProviderAttention: Equatable, Sendable {
    // Accounts with nothing left to use.
    let exhaustedAccounts: Int
    let nearLimitAccounts: Int
    // Accounts that still work, except for a part that ran out.
    var partlyExhaustedAccounts = 0
    var earlyAccounts = 0

    // Exhausted wins, because an account that ran out matters more than ones that still work. The others share one badge.
    var badge: AttentionBadge? {
        if exhaustedAccounts > 0 { return AttentionBadge(status: .exhausted, count: exhaustedAccounts) }
        let rest = partlyExhaustedAccounts + nearLimitAccounts + earlyAccounts
        guard rest > 0 else { return nil }
        return AttentionBadge(status: partlyExhaustedAccounts > 0 ? .partlyExhausted : nearLimitAccounts > 0 ? .nearLimit : .runsOutEarly, count: rest)
    }

    // For example "1 exhausted" and "2 near limit". Unlike the badge, speech keeps every count.
    var spokenParts: [String] {
        [
            (exhaustedAccounts, "exhausted"),
            (partlyExhaustedAccounts, "partly exhausted"),
            (nearLimitAccounts, "near limit"),
            (earlyAccounts, "running out early")
        ].filter { $0.0 > 0 }.map { "\($0.0) \($0.1)" }
    }
}

extension ProviderAttention {
    init(accountStatuses: [AccountStatus]) {
        func count(_ status: AccountStatus) -> Int { accountStatuses.filter { $0 == status }.count }
        self.init(
            exhaustedAccounts: count(.exhausted),
            nearLimitAccounts: count(.nearLimit),
            partlyExhaustedAccounts: count(.partlyExhausted),
            earlyAccounts: count(.runsOutEarly)
        )
    }
}

struct ProviderUsage: Equatable, Sendable {
    let provider: String
    // Reports of this provider, whether or not a figure could be read from them. Zero when only problem accounts name the provider.
    let accountCount: Int
    // Each measured account's capacity quota, in report order.
    let measured: [SelectedQuota]
    // The used share of the combined limit. Nil when no account is measured.
    let usedFraction: Double?
    // Every measured account's report is stale. One stale account among fresh ones leaves its provider fresh,
    // and the provider's page marks that account.
    let isStale: Bool
    let attention: ProviderAttention
    // Accounts OMP disabled, so the user must sign in again. A problem account has no report and adds nothing to the figure.
    let disconnectedCount: Int
    // Signed-in accounts for which OMP returned no report.
    let noUsageDataCount: Int
    // How many of the accounts can take a request now.
    var readiness = AccountReadiness.none

    // What the sign-in badge counts.
    var problemCount: Int { disconnectedCount + noUsageDataCount }

    // For example "5 accounts" or "1 account". When only some accounts are measured, the count says how many the figure covers: "4 of 5 accounts".
    var accountsPhrase: String {
        guard accountCount != 1 else { return "1 account" }
        let isPartial = measured.count > 0 && measured.count < accountCount
        return "\(isPartial ? "\(measured.count) of \(accountCount)" : "\(accountCount)") accounts"
    }

    // For example "1 account needs sign-in" and "2 accounts without usage data". Empty when no account has a problem.
    var problemPhrases: [String] {
        func accounts(_ count: Int) -> String { "\(count) \(count == 1 ? "account" : "accounts")" }
        var phrases: [String] = []
        if disconnectedCount > 0 { phrases.append("\(accounts(disconnectedCount)) \(disconnectedCount == 1 ? "needs" : "need") sign-in") }
        if noUsageDataCount > 0 { phrases.append("\(accounts(noUsageDataCount)) without usage data") }
        return phrases
    }

    // What a list row says under the provider's name, such as "4 of 5 accounts, 1 account needs sign-in". With no report it says only the problems.
    var accountsLine: String {
        ((accountCount > 0 ? [accountsPhrase] : []) + problemPhrases).joined(separator: ", ")
    }

    // The one wording of a provider that the petal, the menu bar item and the provider page speak. For example
    // "Claude 79% used across 5 accounts, 1 account needs sign-in", "Grok 1% used, 1 account", or "Claude, 5 accounts need sign-in" when no account has a report.
    var spokenSummary: String {
        let name = ProviderRegistry.displayName(for: provider)
        let lead = usedFraction == nil ? "\(name) usage unknown" : "\(name) \(UsageFormatting.usedPercent(usedFraction)) used"
        let accounts: String
        switch accountCount {
        case 0: accounts = name
        case 1: accounts = "\(lead), \(accountsPhrase)"
        default: accounts = "\(lead) across \(accountsPhrase)"
        }
        return ([accounts] + problemPhrases).joined(separator: ", ")
    }

    // What a list row speaks, and what an emblem's speech starts with, such as "Claude 79% used across 5 accounts, 1 exhausted, 2 near limit, stale".
    var petalAccessibilityLabel: String {
        ([spokenSummary] + attention.spokenParts + (isStale ? ["stale"] : [])).joined(separator: ", ")
    }
}

extension Array where Element == ProviderUsage {
    // Every provider's sentence in one, for the menu bar item.
    var spokenSummary: String {
        map(\.spokenSummary).joined(separator: "; ")
    }
}

struct UsageSnapshot: Codable, Equatable, Sendable {
    let revision: UUID
    let generatedAt: Date
    let receivedAt: Date
    let reports: [UsageReport]
    // Accounts OMP lists without a report, disabled ones first and each kind in the order OMP listed it.
    // A snapshot saved before this list existed has none.
    let accountProblems: [AccountProblem]

    init(
        generatedAt: Date,
        receivedAt: Date = Date(),
        revision: UUID = UUID(),
        reportDrafts: [UsageReportDraft],
        accountProblems: [AccountProblem] = []
    ) {
        self.revision = revision
        self.generatedAt = generatedAt
        self.receivedAt = receivedAt
        self.accountProblems = accountProblems

        let stableCandidates = reportDrafts.map { draft in
            draft.sourceAccount?.stableIdentity(provider: draft.provider)
        }
        let stableCounts = Dictionary(grouping: stableCandidates.compactMap { $0 }, by: { $0 }).mapValues(\.count)

        self.reports = reportDrafts.enumerated().map { reportOrdinal, draft in
            let candidate = stableCandidates[reportOrdinal]
            let accountIdentity: AccountIdentity
            if let candidate, stableCounts[candidate] == 1 {
                accountIdentity = .stable(candidate)
            } else {
                accountIdentity = .transient(TransientAccountIdentity(snapshotID: revision, reportOrdinal: reportOrdinal))
            }
            let quotas = draft.quotas.enumerated().map { quotaOrdinal, quotaDraft in
                UsageQuota(
                    id: QuotaRowID(snapshotID: revision, reportOrdinal: reportOrdinal, quotaOrdinal: quotaOrdinal),
                    limitID: quotaDraft.id,
                    label: quotaDraft.label,
                    scope: quotaDraft.scope,
                    window: quotaDraft.window,
                    amount: quotaDraft.amount,
                    status: quotaDraft.status,
                    resetsAt: quotaDraft.resetsAt
                )
            }
            return UsageReport(
                id: ReportRowID(snapshotID: revision, ordinal: reportOrdinal),
                provider: draft.provider,
                accountIdentity: accountIdentity,
                sourceAccount: draft.sourceAccount,
                privateDisplayLabel: draft.privateDisplayLabel,
                emailDomain: draft.emailDomain,
                fetchedAt: draft.fetchedAt,
                resetCredits: draft.resetCredits,
                quotas: quotas
            )
        }
    }

    private enum CodingKeys: String, CodingKey {
        case revision, generatedAt, receivedAt, reports, accountProblems
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        revision = try container.decode(UUID.self, forKey: .revision)
        generatedAt = try container.decode(Date.self, forKey: .generatedAt)
        receivedAt = try container.decode(Date.self, forKey: .receivedAt)
        reports = try container.decode([UsageReport].self, forKey: .reports)
        accountProblems = try container.decodeIfPresent([AccountProblem].self, forKey: .accountProblems) ?? []
    }

    private static func isStablyBefore(_ left: SelectedQuota, _ right: SelectedQuota) -> Bool {
        if left.report.provider != right.report.provider {
            return left.report.provider.localizedStandardCompare(right.report.provider) == .orderedAscending
        }
        if left.report.stableSortComponents != right.report.stableSortComponents {
            return left.report.stableSortComponents.lexicographicallyPrecedes(right.report.stableSortComponents)
        }
        let leftWindowID = left.quota.window?.identity.id ?? ""
        let rightWindowID = right.quota.window?.identity.id ?? ""
        if leftWindowID != rightWindowID {
            return leftWindowID.localizedStandardCompare(rightWindowID) == .orderedAscending
        }
        if left.quota.label != right.quota.label {
            return left.quota.label.localizedStandardCompare(right.quota.label) == .orderedAscending
        }
        if left.quota.id.reportOrdinal != right.quota.id.reportOrdinal {
            return left.quota.id.reportOrdinal < right.quota.id.reportOrdinal
        }
        return left.quota.id.quotaOrdinal < right.quota.id.quotaOrdinal
    }
}

extension UsageSnapshot {
    // Nothing to show: no report and no problem account.
    var isEmpty: Bool { reports.isEmpty && accountProblems.isEmpty }

    // A provider has a page when a report or a problem account names it.
    func hasProvider(_ provider: String) -> Bool {
        reports.contains { $0.provider == provider } || accountProblems.contains { $0.provider == provider }
    }

    // When the oldest report was fetched, which makes it the oldest figure the panel shows. Nil when no report says.
    var oldestReportFetchedAt: Date? { reports.compactMap(\.fetchedAt).min() }

    // Combines snapshots from separate sources (such as OMP and Antigravity CLI) into one snapshot with consistent row identities.
    static func merging(_ snapshots: [UsageSnapshot]) -> UsageSnapshot? {
        guard let first = snapshots.first else { return nil }
        if snapshots.count == 1 { return first }
        let generatedAt = snapshots.map(\.generatedAt).max() ?? first.generatedAt
        let receivedAt = snapshots.map(\.receivedAt).max() ?? first.receivedAt
        let drafts = snapshots.flatMap { $0.reports.map(\.asDraft) }
        let problems = snapshots.flatMap(\.accountProblems)
        return UsageSnapshot(
            generatedAt: generatedAt,
            receivedAt: receivedAt,
            reportDrafts: drafts,
            accountProblems: problems
        )
    }

    // Keeps only reports and problem accounts whose provider satisfies `predicate`, preserving timestamps.
    func filteringProviders(_ predicate: (String) -> Bool) -> UsageSnapshot {
        UsageSnapshot(
            generatedAt: generatedAt,
            receivedAt: receivedAt,
            reportDrafts: reports.filter { predicate($0.provider) }.map(\.asDraft),
            accountProblems: accountProblems.filter { predicate($0.provider) }
        )
    }

    // One entry for each provider that has a report or a problem account, in the registry's order.
    func providerUsage(now: Date) -> [ProviderUsage] {
        let accountsByProvider = Dictionary(grouping: reports, by: \.provider)
        let problemsByProvider = Dictionary(grouping: accountProblems, by: \.provider)
        return Set(accountsByProvider.keys).union(problemsByProvider.keys)
            .map { provider in
                let accounts = accountsByProvider[provider] ?? []
                let problems = problemsByProvider[provider] ?? []
                let measured = accounts.compactMap(capacityQuota(of:))
                return ProviderUsage(
                    provider: provider,
                    accountCount: accounts.count,
                    measured: measured,
                    usedFraction: Self.combinedUsedFraction(of: measured.compactMap(\.quota.amount)),
                    isStale: !measured.isEmpty && measured.allSatisfy { $0.report.isStale(at: now) },
                    attention: ProviderAttention(accountStatuses: accounts.map { $0.status(at: now) }),
                    disconnectedCount: problems.filter { $0.kind == .disconnected }.count,
                    noUsageDataCount: problems.filter { $0.kind == .noUsageData }.count,
                    readiness: AccountReadiness(accounts.map(\.availability))
                )
            }
            .sorted { ProviderRegistry.ranksBefore($0.provider, $1.provider) }
    }

    // The one quota that stands for an account's whole limit: the longest window that is not narrowed to a scope such as a model.
    // A product's use of the shared pool is no limit, so it is never picked, whatever its share. Grok's weekly pool comes ahead of every other quota,
    // as in OMP's own capacity policy for the provider, so the legacy monthly counter that can stand beside it does not outrank it by being longer.
    // Likewise, Antigravity's Gemini weekly bucket stands as its primary capacity quota ahead of third-party (Claude/GPT) buckets.
    private func capacityQuota(of report: UsageReport) -> SelectedQuota? {
        let candidates = report.limits
            .filter { $0.amount?.progress != nil && !$0.isScoped }
            .map { SelectedQuota(report: report, quota: $0) }
        return candidates.first { $0.quota.isSharedPool }
            ?? candidates.first { $0.quota.isAntigravityPrimary }
            ?? candidates.min(by: Self.isBetterCapacityQuota)
    }

    // The longest window wins. Windows of one length go to the most used quota, then to the stable order.
    private static func isBetterCapacityQuota(_ left: SelectedQuota, _ right: SelectedQuota) -> Bool {
        let leftLength = left.quota.window?.effectiveLengthMilliseconds ?? 0
        let rightLength = right.quota.window?.effectiveLengthMilliseconds ?? 0
        if leftLength != rightLength { return leftLength > rightLength }
        let leftUsed = left.quota.amount?.progress ?? 0
        let rightUsed = right.quota.amount?.progress ?? 0
        if leftUsed != rightUsed { return leftUsed > rightUsed }
        return isStablyBefore(left, right)
    }

    // Each account counts as one equal part of 100%. When every account reports a positive limit in one unit, the limits pool instead,
    // so the figure is the used share of the capacity the accounts really have.
    private static func combinedUsedFraction(of amounts: [UsageAmount]) -> Double? {
        let measured = amounts.compactMap { amount in amount.progress.map { (limit: amount.limit, unit: amount.unit, share: $0) } }
        guard let first = measured.first else { return nil }
        let limits = measured.compactMap { entry in entry.limit.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } }
        // A missing unit names nothing, so two of them need not match.
        let poolsLimits = limits.count == measured.count
            && first.unit != .percent
            && first.unit != .missing
            && measured.allSatisfy { $0.unit == first.unit }
        let fraction: Double
        if poolsLimits {
            // The used amount comes from the clamped share, so a quota that reports only what remains still counts.
            let used = zip(measured, limits).reduce(0) { $0 + $1.0.share * $1.1 }
            fraction = used / limits.reduce(0, +)
        } else {
            fraction = measured.reduce(0) { $0 + $1.share } / Double(measured.count)
        }
        return min(max(fraction, 0), 1)
    }
}

// Which page of the panel is showing. It is view state, so it is never saved.
enum PanelRoute: Equatable, Sendable {
    case flower
    case provider(String)

    // A refresh can drop the provider whose page is open. That page has nothing left to show, so the route returns to the flower.
    func resolved(in snapshot: UsageSnapshot?) -> PanelRoute {
        guard case .provider(let id) = self else { return self }
        return snapshot?.hasProvider(id) == true ? self : .flower
    }
}

// What a window is called on its provider's page.
struct WindowName: Equatable, Sendable {
    // Heads the window's column, such as "5h" or "7d Fable".
    let short: String
    // The same name with its window length in words, for a screen reader.
    let spoken: String
}

// One quota of an account as its provider's page shows it.
struct WindowEntry: Equatable, Sendable {
    let name: WindowName
    // Nil when the quota reports no usable figure. An exhausted quota is full whatever its amount says.
    let usedFraction: Double?
    let urgency: QuotaUrgency?
    let resetsAt: Date?
    // What the quota has used in dollars, when it counts money. Nil for a quota that is only a share. The amount stands beside the share and is never added to it.
    var money: MoneyUsage?
    // How the use compares with the time passed in the window. Nil when the window has no known length or no reset time.
    var pace: UsagePace?
}

// What a quota in US dollars has used and may use. A budget in dollars and a share of a pool are different quantities, so a page shows both
// side by side and nothing adds one to the other. Only a unit that OMP names USD reads as money: any other unit has no known currency.
struct MoneyUsage: Equatable, Sendable {
    let used: Double
    // Nil when OMP gives no budget.
    let limit: Double?

    init?(_ amount: UsageAmount?) {
        guard let amount, amount.unit == .usd else { return nil }
        let limit = amount.limit.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        // A quota that reports only what remains still says what it used.
        guard
            let used = amount.used ?? limit.flatMap({ limit in amount.remaining.map { limit - $0 } }),
            used.isFinite, used >= 0
        else { return nil }
        self.used = used
        self.limit = limit
    }

    // For example "$12.40 of $553.95", or "$12.40 used" when OMP gives no budget.
    func text(locale: Locale = .current) -> String {
        let spent = UsageFormatting.dollars(used, locale: locale)
        return limit.map { "\(spent) of \(UsageFormatting.dollars($0, locale: locale))" } ?? "\(spent) used"
    }
}

// What one product has used of the shared pool, as OMP reports it. OMP does not say what the percent is a percent of, so the figure stands alone:
// nothing adds the products up, sets them against the pool, or works out what is left.
struct ProductUsageEntry: Equatable, Sendable {
    let name: String
    // Nil when the quota reports no usable figure.
    let usedFraction: Double?

    // For example "Cursor 22%".
    var phrase: String { "\(name) \(UsageFormatting.usedPercent(usedFraction))" }
}

// What a window's cell says. The rule lives here so the compact row and the roomy card cannot disagree.
enum WindowReading: Equatable, Sendable {
    // The used percent, or a dash when the figure is unknown, and the time until the window resets when it has a reset time.
    case used(percent: String, resetsIn: String?)
    // An exhausted window that has a reset time. It says when the window comes back, in place of its percent.
    case exhausted(resetsIn: String)
}

extension WindowEntry {
    func reading(now: Date) -> WindowReading {
        let resetsIn: String?
        switch UsageFormatting.countdown(to: resetsAt, now: now) {
        case .remaining(let compact, _): resetsIn = compact
        case .passed: resetsIn = "Recheck"
        case .unknown: resetsIn = nil
        }
        if urgency == .exhausted, let resetsIn { return .exhausted(resetsIn: resetsIn) }
        return .used(percent: usedFraction.map { UsageFormatting.usedPercent($0) } ?? "—", resetsIn: resetsIn)
    }

    // For example "7 day 91% used, resets in 3 days 23 hours".
    func spokenSummary(now: Date) -> String {
        var parts = ["\(name.spoken) \(usedFraction.map { "\(UsageFormatting.usedPercent($0)) used" } ?? "usage unknown")"]
        if let money { parts.append(money.text()) }
        switch UsageFormatting.countdown(to: resetsAt, now: now) {
        case .remaining(_, let spoken): parts.append("resets in \(spoken)")
        case .passed: parts.append("reset passed, recheck")
        case .unknown: break
        }
        if let shortage = shortageText(now: now) { parts.append(shortage.spoken) }
        return parts.joined(separator: ", ")
    }

    // For example "runs out in 1d 6h, 3d 4h early". Nil when the quota lasts until its reset at the pace so far, or ran out already.
    func shortageText(now: Date) -> (compact: String, spoken: String)? {
        guard urgency != .exhausted, let pace, let runsOutAt = pace.runsOutAt, let shortfall = pace.shortfall else { return nil }
        let early = UsageFormatting.span(shortfall)
        guard case .remaining(let compact, let spoken) = UsageFormatting.countdown(to: runsOutAt, now: now) else {
            return ("runs out \(early.compact) early", "runs out \(early.spoken) before the reset at this pace")
        }
        return ("runs out in \(compact), \(early.compact) early", "runs out in \(spoken) at this pace, \(early.spoken) before the reset")
    }
}

// One account on its provider's page: its petal, its row, every window it reports, and what its products have used of the shared pool.
struct AccountDetail: Equatable, Sendable {
    let report: UsageReport
    // Report order within the provider, counted from 1.
    let number: Int
    // The used share of the one quota the provider's figure counts for this account, so the account's petal and the provider's petal agree.
    // Nil when the account is not measured.
    let capacityFraction: Double?
    // When that quota resets, and how its use compares with the time passed.
    let capacityResetsAt: Date?
    let capacityPace: UsagePace?
    let isStale: Bool
    let status: AccountStatus
    let windows: [WindowEntry]
    // What the account's products have used of the shared pool, as OMP reports it, in report order. Empty for an account that reports none.
    let productUsage: [ProductUsageEntry]

    // The account's weekly window, when OMP reports one. Its reset time moves forward when a new week begins.
    var weeklyWindow: WindowEntry? {
        windows.first { $0.name.short == "7d" }
    }

    // True when the weekly window has moved into a new cycle since the last report, still has room, and no request has used it yet.
    // That moment is when a hello starts the new week's clock rather than leaving it to the first real request.
    func startsNewWeek(after previousReset: Date?) -> Bool {
        guard
            !isStale,
            let weekly = weeklyWindow,
            let reset = weekly.resetsAt,
            let previousReset,
            (capacityFraction ?? 1) < 1,
            (weekly.usedFraction ?? 1) < 0.001
        else { return false }
        // A refreshed report moves the reset by whole days. Anything smaller is the same cycle.
        return reset.timeIntervalSince(previousReset) > 60
    }

    // Credits that reset a quota, as the account's capsule counts them. Nil when OMP reports none.
    var resetCredits: ResetCredits? { report.resetCredits.flatMap { $0.available > 0 ? $0 : nil } }

    // Whether to offer one of them. An account that still works would waste it, and OMP says when none can be used now.
    var canUseReset: Bool {
        guard status == .exhausted, let resetCredits else { return false }
        return (resetCredits.redeemable ?? resetCredits.available) > 0
    }

    // For example "2 reset credits available", plus what can be spent now and when the soonest expires when OMP says.
    func resetCreditsPhrase(now: Date) -> String? {
        guard let resetCredits else { return nil }
        let count = resetCredits.available
        var parts = ["\(count) reset credit\(count == 1 ? "" : "s") available"]
        if let redeemable = resetCredits.redeemable, redeemable < count {
            parts.append(redeemable == 0 ? "none usable now" : "\(redeemable) usable now")
        }
        if let earliestExpiry = resetCredits.earliestExpiry {
            switch UsageFormatting.countdown(to: earliestExpiry, now: now) {
            case .remaining(_, let spoken): parts.append("soonest expires in \(spoken)")
            case .passed: parts.append("soonest reset expired")
            case .unknown: break
            }
        }
        return parts.joined(separator: ", ")
    }

    // The wording of product usage. OMP reports the figures and says nothing about what they are a share of, so the page names the source and no more.
    static let productUsageTitle = "Product usage"
    static let productUsageSource = "Reported by OMP"

    // For example "Cursor 22% · GrokBot 1% · API 1%". Nil when the account reports no product usage.
    var productUsageSummary: String? {
        productUsage.isEmpty ? nil : productUsage.map(\.phrase).joined(separator: " · ")
    }

    // The used share of the window closest to running out. Nil when no window has a figure.
    var mostUsedFraction: Double? { windows.compactMap(\.usedFraction).max() }

    // When an exhausted account has room again. Nil when it has room now, and when OMP does not say.
    var clearsAt: Date? {
        guard case .out(let backAt) = report.availability else { return nil }
        return backAt
    }

    // The window that would leave the account waiting longest at the pace so far. Nil when every window lasts.
    var shortage: WindowEntry? {
        windows
            .filter { $0.urgency != .exhausted && $0.pace?.runsOutAt != nil }
            .max { ($0.pace?.shortfall ?? 0) < ($1.pace?.shortfall ?? 0) }
    }

    // For example "7d runs out in 1d 6h, 3d 4h early". An exhausted account says when it comes back and not what else would run out.
    func shortageText(now: Date) -> String? {
        guard status != .exhausted, let shortage, let text = shortage.shortageText(now: now) else { return nil }
        return "\(shortage.name.short) \(text.compact)"
    }

    // An exhausted account leads, and the one that clears first comes first. Partly exhausted, near-limit and early accounts follow, then the rest,
    // each by most used. The account number breaks ties.
    static func ranksBefore(_ left: AccountDetail, _ right: AccountDetail) -> Bool {
        if left.status != right.status { return left.status < right.status }
        if left.status == .exhausted, let order = ordered(left.clearsAt, right.clearsAt, ascending: true) { return order }
        if let order = ordered(left.mostUsedFraction, right.mostUsedFraction, ascending: false) { return order }
        return left.number < right.number
    }

    // A tie is nil, so the caller falls through to its next key. A missing value comes after every known one.
    private static func ordered<Value: Comparable>(_ left: Value?, _ right: Value?, ascending: Bool) -> Bool? {
        guard left != right else { return nil }
        guard let left else { return false }
        guard let right else { return true }
        return ascending ? left < right : left > right
    }

    // For example "Account 2, near limit, 7 day 91% used, resets in 3 days 23 hours; 5 hour 0% used, 2 reset credits available".
    // Windows that need attention come first. A badge that wears a logo says so right after the account's name, with what the logo is, as in
    // "person@gmail.com, Gmail email provider, account 2, near limit, ...", so the label never says more than the badge shows.
    func accessibilityLabel(accountLabel: String, now: Date, company: AccountCompany? = nil) -> String {
        var parts = [accountLabel]
        if let company { parts.append(company.spokenBadge(number: number)) }
        if let label = status.label { parts.append(label.lowercased()) }
        if !windows.isEmpty {
            let urgencies: [QuotaUrgency?] = [.exhausted, .nearLimit, .runsOutEarly, nil]
            let ranked = urgencies.flatMap { urgency in windows.filter { $0.urgency == urgency } }
            parts.append(ranked.map { $0.spokenSummary(now: now) }.joined(separator: "; "))
        }
        if !productUsage.isEmpty {
            parts.append("product usage reported by OMP: \(productUsage.map(\.phrase).joined(separator: "; "))")
        }
        if isStale { parts.append("stale") }
        if let phrase = resetCreditsPhrase(now: now) { parts.append(phrase) }
        return parts.joined(separator: ", ")
    }
}

// One account problem on its provider's page: a row with no windows and no bar.
struct ProblemDetail: Equatable, Sendable {
    var hint: String { problem.kind.hint(for: problem.provider) }

    let problem: AccountProblem
    // Order among the provider's problems as OMP listed them, counted from 1.
    let number: Int
    // Position among the provider's problems of the same kind, counted from 1. Nil for the only one of its kind, which needs no number.
    let kindNumber: Int?

    // The kind's name, numbered when the provider has several of the kind. When identifiers are revealed, the account's own label replaces it.
    func label(revealing: Bool) -> String {
        if revealing, let own = problem.privateDisplayLabel { return own }
        return kindNumber.map { "\(problem.kind.title) \($0)" } ?? problem.kind.title
    }

    // For example "since 3h 12m ago". Nil when OMP does not say when the account was disabled.
    func sinceText(now: Date) -> String? {
        problem.since.map { "since \(UsageFormatting.agoPhrase(now.timeIntervalSince($0)))" }
    }

    // For example "Disconnected account 2, Refresh token not found or invalid, since 3h 12m ago, Sign in again in OMP".
    func accessibilityLabel(label: String, now: Date) -> String {
        [label, problem.reason, sinceText(now: now), hint].compactMap { $0 }.joined(separator: ", ")
    }
}

// One provider's emblem and page: the provider's figures, each of its accounts, and each account that has a problem.
struct ProviderDetail: Equatable, Sendable {
    let usage: ProviderUsage
    // In account-number order, so an account's petal keeps its place from one refresh to the next.
    let accounts: [AccountDetail]
    // In the order OMP listed them. A problem account has no figure, so its row follows the account rows.
    let problems: [ProblemDetail]

    // Most urgent first, which is the order of the rows.
    var accountsByUrgency: [AccountDetail] { accounts.sorted(by: AccountDetail.ranksBefore) }

    // Every window name that any account reports, in the order they first appear, so each row lines its windows up under one heading.
    var windowColumns: [String] {
        var names: [String] = []
        for name in accounts.flatMap(\.windows).map(\.name.short) where !names.contains(name) {
            names.append(name)
        }
        return names
    }

    var hasStaleAccount: Bool { accounts.contains(where: \.isStale) }

    // The provider's summary, then what the line under its name says, so the emblem speaks what it shows.
    func emblemAccessibilityLabel(now: Date) -> String {
        ([usage.petalAccessibilityLabel] + [ProviderOutlook(self, now: now)?.spoken(now: now)].compactMap { $0 }).joined(separator: ", ")
    }

    // For example "Claude 3", or "Grok" for a provider with one account, which needs no number.
    func name(of account: AccountDetail) -> String {
        name(ofAccounts: [account.number])
    }

    // For example "Claude 1 and 3" or "Claude 1, 3 and 4".
    func name(ofAccounts numbers: [Int]) -> String {
        let provider = ProviderRegistry.displayName(for: usage.provider)
        guard accounts.count > 1, !numbers.isEmpty else { return provider }
        return "\(provider) \(UsageFormatting.list(numbers.map(String.init)))"
    }
}

extension UsageSnapshot {
    // Every provider's accounts, in the registry's order: what the front page's emblems draw.
    func providerDetails(now: Date) -> [ProviderDetail] {
        providerUsage(now: now).map { detail(of: $0, now: now) }
    }

    // One provider's accounts as its page shows them. Nil when no report and no problem account names the provider.
    func providerDetail(of provider: String, now: Date) -> ProviderDetail? {
        providerUsage(now: now).first { $0.provider == provider }.map { detail(of: $0, now: now) }
    }

    private func detail(of usage: ProviderUsage, now: Date) -> ProviderDetail {
        let capacity = Dictionary(uniqueKeysWithValues: usage.measured.map { ($0.report.id, $0.quota) })
        let accounts = reports
            .filter { $0.provider == usage.provider }
            .enumerated()
            .map { offset, report in
                let main = capacity[report.id]
                return AccountDetail(
                    report: report,
                    number: offset + 1,
                    capacityFraction: main?.amount?.progress,
                    capacityResetsAt: main?.resetsAt,
                    capacityPace: main.flatMap { report.pace(of: $0, at: now) },
                    isStale: report.isStale(at: now),
                    status: report.status(at: now),
                    windows: Self.windowEntries(of: report, now: now),
                    productUsage: report.productUsage.map { ProductUsageEntry(name: $0.productName, usedFraction: $0.amount?.progress) }
                )
            }
        return ProviderDetail(usage: usage, accounts: accounts, problems: problemDetails(of: usage.provider))
    }

    private static func windowEntries(of report: UsageReport, now: Date) -> [WindowEntry] {
        let limits = report.limits
        let names = UsageFormatting.windowNames(for: limits, provider: report.provider)
        return zip(limits, names).map { quota, name in
            WindowEntry(
                name: quota.isSharedPool ? UsageFormatting.sharedPoolName(of: quota) : name,
                usedFraction: quota.usedShare,
                urgency: report.urgency(of: quota, at: now),
                resetsAt: quota.resetsAt,
                money: MoneyUsage(quota.amount),
                pace: report.pace(of: quota, at: now)
            )
        }
    }

    private func problemDetails(of provider: String) -> [ProblemDetail] {
        let problems = accountProblems.filter { $0.provider == provider }
        let totals = Dictionary(grouping: problems, by: \.kind).mapValues(\.count)
        var seen: [AccountProblemKind: Int] = [:]
        return problems.enumerated().map { offset, problem in
            seen[problem.kind, default: 0] += 1
            return ProblemDetail(
                problem: problem,
                number: offset + 1,
                kindNumber: totals[problem.kind, default: 0] > 1 ? seen[problem.kind] : nil
            )
        }
    }
}

enum UsageSnapshotOrigin: Equatable, Sendable {
    case cached
    case live
}

enum UsageRefreshStatus: Equatable, Sendable {
    case idle
    case refreshing
    case failed
}

struct UsageFreshness: Equatable, Sendable {
    static let staleAfterSeconds: TimeInterval = 15 * 60

    let origin: UsageSnapshotOrigin?
    let fetchedAt: Date?
    let refreshStatus: UsageRefreshStatus

    func isStale(at now: Date) -> Bool {
        ageSeconds(at: now).map { $0 >= Self.staleAfterSeconds } ?? false
    }

    func displayLabel(now: Date) -> String {
        if origin == nil, refreshStatus == .idle { return "Waiting for OMP" }
        if origin == nil, refreshStatus == .refreshing { return "Connecting to OMP" }

        var parts: [String] = []
        if refreshStatus == .failed { parts.append("Refresh failed") }
        if refreshStatus == .refreshing { parts.append("Refreshing") }
        if origin == .cached { parts.append("Saved") }
        if isStale(at: now) { parts.append("Stale") }
        if let age = ageSeconds(at: now) {
            parts.append("Provider data \(UsageFormatting.ageDescription(age)) old")
        } else if origin != nil || refreshStatus != .idle {
            parts.append("Provider age unknown")
        }
        return parts.isEmpty ? "Waiting for OMP" : parts.joined(separator: " · ")
    }

    private func ageSeconds(at now: Date) -> TimeInterval? {
        guard let fetchedAt else { return nil }
        let age = max(0, now.timeIntervalSince(fetchedAt))
        return age.isFinite ? age : nil
    }
}

// What the panel header's second line says about the data on screen.
enum CollectionStatus: Equatable, Sendable {
    case noSnapshot(UsageRefreshStatus)
    // `dataDate` is when the snapshot's oldest figure was fetched.
    case snapshot(UsageSnapshotOrigin, dataDate: Date, refresh: UsageRefreshStatus)

    func text(now: Date) -> String {
        switch self {
        case .noSnapshot(.refreshing): return "Refreshing OMP"
        case .noSnapshot(.failed): return "Refresh failed"
        case .noSnapshot(.idle): return "Waiting for OMP"
        case .snapshot(let origin, let dataDate, let refresh):
            let age = UsageFormatting.agoPhrase(now.timeIntervalSince(dataDate))
            switch refresh {
            case .refreshing: return "Refreshing · updated \(age)"
            case .failed: return "Refresh failed · data from \(age)"
            case .idle: return origin == .cached ? "Saved snapshot · updated \(age)" : "Updated \(age)"
            }
        }
    }
}

enum ResetCountdown: Equatable, Sendable {
    // The time left in two forms, for the caller to put in its own sentence: printed such as "9h 21m", and spoken such as "9 hours 21 minutes".
    case remaining(compact: String, spoken: String)
    case passed
    case unknown
}

enum UsageFormatting {
    // The panel is in English, so its day names are too. Hours follow the user's region.
    static let locale: Locale = {
        var components = Locale.Components(locale: .current)
        components.languageComponents = Locale.Language.Components(languageCode: .english)
        return Locale(components: components)
    }()

    static func accountAlias(_ number: Int) -> String {
        "Account \(number)"
    }

    private enum DurationUnit {
        case day
        case hour
        case minute
        case second

        var letter: String {
            switch self {
            case .day: "d"
            case .hour: "h"
            case .minute: "m"
            case .second: "s"
            }
        }

        var word: String {
            switch self {
            case .day: "day"
            case .hour: "hour"
            case .minute: "minute"
            case .second: "second"
            }
        }
    }

    // A window's length in the largest unit that holds it. Only whole days count as days, so 36 hours stays 36 hours.
    private static func durationParts(milliseconds: Double?) -> (value: String, unit: DurationUnit)? {
        guard let milliseconds, milliseconds.isFinite, milliseconds > 0 else { return nil }
        let hours = milliseconds / 3_600_000
        if hours >= 24 {
            let days = hours / 24
            if abs(days.rounded() - days) < 0.000_001 { return (formatNumber(days), .day) }
        }
        if hours >= 1 { return (formatNumber(hours), .hour) }
        let minutes = milliseconds / 60_000
        if minutes >= 1 { return (formatNumber(minutes), .minute) }
        return (formatNumber(milliseconds / 1_000), .second)
    }

    static func compactDuration(milliseconds: Double?) -> String? {
        durationParts(milliseconds: milliseconds).map { "\($0.value)\($0.unit.letter)" }
    }

    // A window's length with its unit spelled out, such as "7 day", for speech.
    static func spokenDuration(milliseconds: Double?) -> String? {
        durationParts(milliseconds: milliseconds).map { "\($0.value) \($0.unit.word)" }
    }

    // The window length names a quota more briefly than its label does, so "Claude 7 Day (Fable)" becomes "7d Fable".
    // A parenthetical that only restates the window, such as "Grok Build (Weekly)", repeats the length and is dropped.
    static func shortLabel(for quota: UsageQuota) -> String {
        windowLabel(of: quota, length: compactDuration(milliseconds:))
    }

    // The short label with its window length in words, such as "7 day Fable".
    static func spokenLabel(for quota: UsageQuota) -> String {
        windowLabel(of: quota, length: spokenDuration(milliseconds:))
    }

    private static func windowLabel(of quota: UsageQuota, length: (Double?) -> String?) -> String {
        guard let window = quota.window, let duration = length(window.durationMilliseconds) else { return quota.label }
        return quota.scopeDetail.map { "\(duration) \($0)" } ?? duration
    }

    // Names the quotas of one account for its provider's page. A quota keeps its short name. Quotas that would share one, such as the weekly
    // pools of Grok that all read "7d", take what their labels say besides the provider and the window. Quotas that still share a name
    // after that are counted, so every quota keeps a column of its own.
    static func windowNames(for quotas: [UsageQuota], provider: String) -> [WindowName] {
        let initial: [WindowName]
        if provider.lowercased() == ProviderRegistry.antigravityID {
            initial = quotas.map(antigravityWindowName(for:))
        } else {
            let shorts = quotas.map { compactWindowLabel(for: $0, provider: provider) }
            initial = zip(quotas, shorts).map { quota, short in
                if shorts.filter({ $0 == short }).count > 1, let distinct = distinctName(of: quota, provider: provider) {
                    return WindowName(short: distinct, spoken: distinct)
                }
                return WindowName(short: short, spoken: spokenLabel(for: quota))
            }
        }
        // A count must not land on a name a later quota already has, such as "Build 2", so every first name is reserved up front.
        var taken = Set(initial.map(\.short))
        var kept: Set<String> = []
        return initial.map { name in
            if kept.insert(name.short).inserted { return name }
            var count = 2
            while taken.contains("\(name.short) \(count)") { count += 1 }
            taken.insert("\(name.short) \(count)")
            return WindowName(short: "\(name.short) \(count)", spoken: "\(name.spoken) \(count)")
        }
    }

    // Antigravity CLI groups models (such as "Gemini Models" and "Claude and GPT models"), each with its own weekly and 5-hour buckets.
    // Keeping both the shortened group name and the window length (such as "Gemini 7d" and "Claude/GPT 5h") prevents equal-length windows
    // across groups from colliding while keeping every card label compact and VoiceOver descriptive.
    private static func antigravityWindowName(for quota: UsageQuota) -> WindowName {
        let group = antigravityGroupPrefix(of: quota)
        let compactGroup = compactAntigravityGroup(group)
        let compactWindow = compactDuration(milliseconds: quota.window?.durationMilliseconds)
        let spokenWindow = spokenDuration(milliseconds: quota.window?.durationMilliseconds)
        let short = [compactGroup, compactWindow].compactMap { $0 }.joined(separator: " ")
        let spoken = [group, spokenWindow].compactMap { $0 }.joined(separator: " ")
        return WindowName(
            short: short.isEmpty ? quota.label : short,
            spoken: spoken.isEmpty ? quota.label : spoken
        )
    }

    private static func antigravityGroupPrefix(of quota: UsageQuota) -> String? {
        var text = quota.label.trimmingCharacters(in: .whitespacesAndNewlines)
        if let windowLabel = quota.window?.label.trimmingCharacters(in: .whitespacesAndNewlines),
           !windowLabel.isEmpty,
           let range = text.range(of: " \(windowLabel)", options: [.anchored, .backwards, .caseInsensitive]) {
            text = String(text[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return text.isEmpty ? nil : text
    }

    private static func compactAntigravityGroup(_ group: String?) -> String? {
        guard var text = group else { return nil }
        if let suffix = text.range(of: " models", options: [.anchored, .backwards, .caseInsensitive]) {
            let trimmed = String(text[..<suffix.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { text = trimmed }
        }
        text = text.replacingOccurrences(of: " and ", with: "/", options: .caseInsensitive)
        return text.isEmpty ? nil : text
    }

    // OMP reports Google AI Ultra's monthly allowance per bundled model with no window duration, naming each row after the model
    // (OMP packages/ai/src/usage/google-ai-ultra.ts), such as "Gemini 4 Hydrogen" or "Gemini 3.5 Flash-Lite". On the Gemini page,
    // dropping the repeated leading "Gemini " keeps each card line and compact column legible while VoiceOver still reads the full model name.
    private static func compactWindowLabel(for quota: UsageQuota, provider: String) -> String {
        let short = shortLabel(for: quota)
        guard
            provider.lowercased() == "google-ai-ultra",
            quota.window?.durationMilliseconds == nil
        else { return short }
        return strippingLeadingWord(ProviderRegistry.displayName(for: provider), from: short) ?? short
    }

    private static func strippingLeadingWord(_ word: String, from label: String) -> String? {
        guard
            let prefix = label.range(of: word, options: [.anchored, .caseInsensitive]),
            prefix.upperBound < label.endIndex,
            label[prefix.upperBound].isWhitespace
        else { return nil }
        let remainder = label[prefix.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        return remainder.isEmpty ? nil : remainder
    }

    // The shared pool is named for what it is. Its window length stays in the spoken name, and its reset time is on its row.
    static func sharedPoolName(of quota: UsageQuota) -> WindowName {
        let length = spokenDuration(milliseconds: quota.window?.durationMilliseconds)
        return WindowName(short: "Shared pool", spoken: [length, "shared pool"].compactMap { $0 }.joined(separator: " "))
    }

    // Money in US dollars as the reader's locale writes it, such as "$553.95".
    static func dollars(_ value: Double, locale: Locale = .current) -> String {
        value.formatted(.currency(code: "USD").locale(locale))
    }

    // What a label says besides the provider and its window, such as "Credits" in "SuperGrok Weekly Credits". A word fused to the
    // provider's name goes with it, so "SuperGrok" drops whole and "GrokTasks" leaves "Tasks".
    private static func distinctName(of quota: UsageQuota, provider: String) -> String? {
        let providerName = ProviderRegistry.displayName(for: provider)
        let windowWords = Set(PeriodWord.allCases.map(\.rawValue) + (quota.window?.label.lowercased().split(separator: " ").map(String.init) ?? []))
        let words = quota.label
            .split(whereSeparator: { $0.isWhitespace || $0 == "(" || $0 == ")" })
            .compactMap { word -> String? in
                var text = String(word)
                if let name = text.range(of: providerName, options: [.caseInsensitive, .backwards]) {
                    text = String(text[name.upperBound...])
                }
                return text.isEmpty || windowWords.contains(text.lowercased()) ? nil : text
            }
        return words.isEmpty ? nil : words.joined(separator: " ")
    }

    // Words that name a limit without saying what it covers, such as "Monthly allowance" or "Primary window".
    private static let limitWords: Set<String> = ["allowance", "limit", "primary", "quota", "secondary", "session", "window"]

    // What a quota limits. A Claude or Codex window covers the whole account unless it is scoped, and so does Grok's shared pool. For every other
    // quota the label tells: one that names nothing besides the provider and the window covers the account, and one that names more covers that part.
    static func coverage(of quota: UsageQuota, provider: String) -> QuotaCoverage {
        if quota.isSharedPool { return .account }
        if let detail = quota.scopeDetail { return .part(detail) }
        if quota.isScoped { return .part(quota.scope?.tier ?? quota.label) }
        if ["anthropic", "openai-codex"].contains(provider.lowercased()), quota.window?.durationMilliseconds != nil { return .account }
        let words = (distinctName(of: quota, provider: provider) ?? "").split(separator: " ").filter { !limitWords.contains($0.lowercased()) }
        return words.isEmpty ? .account : .part(words.joined(separator: " "))
    }

    // Whole digits and a percent sign. An en dash stands for a share that is unknown.
    static func usedPercent(_ fraction: Double?) -> String {
        guard let fraction, fraction.isFinite else { return "–" }
        return "\(Int((min(max(fraction, 0), 1) * 100).rounded()))%"
    }

    static func countdown(to resetsAt: Date?, now: Date) -> ResetCountdown {
        guard let resetsAt else { return .unknown }
        let interval = resetsAt.timeIntervalSince(now)
        guard interval > 0 else { return .passed }
        guard interval.isFinite, interval < Double(Int.max) else { return .unknown }
        let span = span(interval)
        return .remaining(compact: span.compact, spoken: span.spoken)
    }

    // A length of time in its two largest units, printed such as "3d 4h" and spoken such as "3 days 4 hours". Never less than a minute.
    static func span(_ seconds: TimeInterval) -> (compact: String, spoken: String) {
        let minutes = Int(min(max(seconds, 0), 1e12) / 60)
        if minutes < 60 {
            let shown = max(1, minutes)
            return ("\(shown)m", spokenSpan((shown, "minute")))
        }
        let hours = minutes / 60
        if hours < 24 {
            return ("\(hours)h \(minutes % 60)m", spokenSpan((hours, "hour"), (minutes % 60, "minute")))
        }
        return ("\(hours / 24)d \(hours % 24)h", spokenSpan((hours / 24, "day"), (hours % 24, "hour")))
    }

    // For example "5h", "5h and 7d", or "1, 3 and 4".
    static func list(_ items: [String]) -> String {
        guard items.count > 1, let last = items.last else { return items.first ?? "" }
        return "\(items.dropLast().joined(separator: ", ")) and \(last)"
    }

    // Only the largest unit, such as "3d", where there is no room for two.
    static func roughSpan(_ seconds: TimeInterval) -> String {
        String(span(seconds).compact.prefix { $0 != " " })
    }

    // For example "3 days 23 hours". A part that is zero is left out, so exactly one hour reads "1 hour".
    private static func spokenSpan(_ parts: (value: Int, unit: String)...) -> String {
        parts
            .filter { $0.value > 0 }
            .map { "\($0.value) \($0.unit)\($0.value == 1 ? "" : "s")" }
            .joined(separator: " ")
    }

    static func ageDescription(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds >= 0, seconds < Double(Int.max) else { return "age unknown" }
        if seconds < 60 { return "under 1m" }
        let minutes = Int(seconds / 60)
        if minutes < 60 { return "\(minutes)m" }
        let hours = minutes / 60
        if hours < 24 { return minutes % 60 == 0 ? "\(hours)h" : "\(hours)h \(minutes % 60)m" }
        let days = hours / 24
        return hours % 24 == 0 ? "\(days)d" : "\(days)d \(hours % 24)h"
    }

    // For example "just now" and "3m ago". An age under a minute reads "just now", and any other age reuses `ageDescription`.
    static func agoPhrase(_ seconds: TimeInterval) -> String {
        seconds < 60 ? "just now" : "\(ageDescription(seconds)) ago"
    }

    private static func formatNumber(_ value: Double) -> String {
        guard value.isFinite else { return "Unknown" }
        return value.formatted(.number.grouping(.automatic).precision(.fractionLength(0...2)))
    }
}

enum ProviderRegistry {
    static let antigravityID = "antigravity"

    private struct Entry: Sendable {
        let id: String
        let displayName: String
        let badgeLetter: String
    }

    // The menu bar lists providers in this order, so each keeps its place from one refresh to the next.
    private static let entries = [
        Entry(id: "anthropic", displayName: "Claude", badgeLetter: "C"),
        Entry(id: "openai-codex", displayName: "Codex", badgeLetter: "O"),
        Entry(id: "xai-oauth", displayName: "Grok", badgeLetter: "G"),
        Entry(id: "cursor", displayName: "Cursor", badgeLetter: "U"),
        Entry(id: "google-ai-ultra", displayName: "Gemini", badgeLetter: "E"),
        Entry(id: antigravityID, displayName: "Antigravity", badgeLetter: "A"),
    ]

    static func displayName(for providerID: String) -> String {
        entry(for: providerID).displayName
    }

    static func badgeLetter(for providerID: String) -> String {
        entry(for: providerID).badgeLetter
    }

    // Known providers come first in registry order, and unknown ones follow alphabetically.
    static func ranksBefore(_ left: String, _ right: String) -> Bool {
        let leftRank = rank(of: left)
        let rightRank = rank(of: right)
        if leftRank != rightRank { return leftRank < rightRank }
        return left.localizedStandardCompare(right) == .orderedAscending
    }

    private static func rank(of providerID: String) -> Int {
        entries.firstIndex { $0.id == providerID.lowercased() } ?? entries.count
    }

    private static func entry(for providerID: String) -> Entry {
        entries.first { $0.id == providerID.lowercased() }
            ?? Entry(id: providerID, displayName: providerID, badgeLetter: String(providerID.prefix(1)).uppercased())
    }
}

