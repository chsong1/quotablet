import Foundation

// What is known about who an account is. OMP names one account in its reports, its history and its saved resets, and not every place gives every fact.
struct AccountFacts: Equatable, Sendable {
    var accountID: String?
    var organizationID: String?
    var projectID: String?
    // In lowercase.
    var email: String?

    var isEmpty: Bool { self == AccountFacts() }

    // How many facts both sides give. Nil when they differ on one, which makes them two accounts.
    func agreement(with other: AccountFacts) -> Int? {
        var shared = 0
        for path in [\AccountFacts.accountID, \.organizationID, \.projectID, \.email] {
            guard let left = self[keyPath: path], let right = other[keyPath: path] else { continue }
            guard left.caseInsensitiveCompare(right) == .orderedSame else { return nil }
            shared += 1
        }
        return shared
    }

    // For each candidate, the index of the account it describes. Nil when it shares no fact with any account, and when two accounts fit equally well:
    // a wrong match would show or spend one account's data under another's name.
    static func owners(of candidates: [AccountFacts], among accounts: [AccountFacts]) -> [Int?] {
        candidates.map { candidate in
            let scores = accounts.map { $0.agreement(with: candidate) ?? 0 }
            guard let best = scores.max(), best > 0, scores.filter({ $0 == best }).count == 1 else { return nil }
            return scores.firstIndex(of: best)
        }
    }
}

extension UsageReport {
    var facts: AccountFacts {
        AccountFacts(
            accountID: sourceAccount?.accountID,
            organizationID: sourceAccount?.organizationID,
            projectID: sourceAccount?.projectID,
            email: privateDisplayLabel.flatMap { AccountEmail.domain(of: $0) == nil ? nil : $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        )
    }

    // Names the account from one refresh to the next, for state kept about it between them.
    var trackingKey: String {
        "\(provider)|\(stableSortComponents.joined(separator: "|"))"
    }
}
