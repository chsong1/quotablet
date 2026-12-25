import Foundation

// What is known about who an account is. OMP names one account in its reports, its history and its saved resets, and not every place gives every fact.
struct AccountFacts: Equatable, Sendable {
    var accountID: String?
    var organizationID: String?
    var projectID: String?
    // In lowercase.
    var email: String?
    // OMP's numbers of the logins behind it, of which one can stand for several after OMP joined their reports. An older OMP gives none.
    var logins: Set<Int> = []

    // Whether OMP tells nothing of the account but its login.
    var isEmpty: Bool { self == AccountFacts(logins: logins) }

    // More than all the other facts of a whole list of accounts, so nothing outweighs it.
    private static let sameLogin = 1 << 17

    // How many facts both sides give. Nil when they differ on one, which makes them two accounts. A login that both have settles it, whatever else OMP says
    // of it, unless all of that differs: each profile of OMP counts its logins from 1, so another profile has the same number for another account.
    // Another login says nothing, because an account gets a new one when it signs in again.
    func agreement(with other: AccountFacts) -> Int? {
        var shared = 0, differing = 0
        for path in [\AccountFacts.accountID, \.organizationID, \.projectID, \.email] {
            guard let left = self[keyPath: path], let right = other[keyPath: path] else { continue }
            if left.caseInsensitiveCompare(right) == .orderedSame { shared += 1 } else { differing += 1 }
        }
        if !logins.isDisjoint(with: other.logins), shared > 0 || differing == 0 { return Self.sameLogin + shared }
        return differing == 0 ? shared : nil
    }

    // These facts, with those of `other` where one is missing here.
    func adding(_ other: AccountFacts) -> AccountFacts {
        AccountFacts(
            accountID: accountID ?? other.accountID, organizationID: organizationID ?? other.organizationID, projectID: projectID ?? other.projectID,
            email: email ?? other.email, logins: logins.isEmpty ? other.logins : logins
        )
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

extension AccountFacts {
    // The ids an account comes with, and what its label gives away, which is an email or nothing.
    init(label: String?, ids: SourceAccountIdentity? = nil) {
        self.init(
            accountID: ids?.accountID, organizationID: ids?.organizationID, projectID: ids?.projectID,
            email: label.flatMap { AccountEmail.domain(of: $0) == nil ? nil : $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() },
            logins: Set(ids?.loginIDs ?? [])
        )
    }
}

extension UsageReport {
    var facts: AccountFacts { AccountFacts(label: privateDisplayLabel, ids: sourceAccount) }
}

extension AccountProblem {
    var facts: AccountFacts { AccountFacts(label: privateDisplayLabel, ids: sourceAccount) }
}

// An account as one refresh lists it, with a report or without one.
struct ListedAccount: Sendable {
    let provider: String
    let facts: AccountFacts
    let label: String?

    // For each account of one provider, the index of the one it was in the last list, or nil for a new account. One account can fit several others while
    // another fits only one of them, so the lists are paired as a whole: as many accounts as have something in common, because a new number for one that
    // was there is wrong for sure, then those with the most in common, and then those whose facts have not changed. The rest pair up too, unless they
    // differ on a fact, and at last the order decides.
    static func predecessors(of accounts: [ListedAccount], among earlier: [ListedAccount]) -> [Int?] {
        Pairing.best(accounts.enumerated().map { row, account in
            earlier.enumerated().map { column, other in
                account.likeness(to: other).map { likeness in
                    // Each reason outweighs all that come after it, summed over a whole list.
                    let base = likeness > 0 ? 1 << 46 : 1 << 20
                    let unchanged = account.facts == other.facts ? 1 << 27 : 0
                    let distance = row - column
                    return base + (likeness << 34) + unchanged - distance * distance
                }
            }
        })
    }

    // The same account with what was known of it before and is missing now.
    func remembering(_ earlier: ListedAccount) -> ListedAccount {
        ListedAccount(provider: provider, facts: facts.adding(earlier.facts), label: label ?? earlier.label)
    }

    // How much says that both are one account. Nil when they differ on a fact, and 0 when nothing says anything.
    func likeness(to other: ListedAccount) -> Int? {
        guard let shared = facts.agreement(with: other.facts) else { return nil }
        // An email counts as a fact already. Any other label, such as an organization's name, says less than a fact, and so does that neither has one.
        let isAlike = facts.email == nil && label == other.label && (label != nil || (facts.isEmpty && other.facts.isEmpty))
        return 2 * shared + (isAlike ? 1 : 0)
    }
}

// Pairs the rows of a table with its columns, each with one at most.
enum Pairing {
    // The column of each row, or nil. The table holds what each pair is worth, and nil where there can be none. Of all the ways to pair them this is the one
    // that is worth the most.
    static func best(_ table: [[Int?]]) -> [Int?] {
        var columns = [Int?](repeating: nil, count: table.count)
        var rows = [Int?](repeating: nil, count: table.first?.count ?? 0)
        // Each turn pairs one more row. The column it takes can have a row already, which then moves on to another one, and so on, so a turn looks for the
        // chain of moves that gains the most. No later turn can gain more than an earlier one, so the first that gains nothing ends it.
        while true {
            // For each column the best chain that ends with it: what that gains, and the row that takes the column.
            var chains = [(gain: Int, row: Int)?](repeating: nil, count: rows.count)
            var moving = columns.indices.filter { columns[$0] == nil }.map { (row: $0, gain: 0) }
            while !moving.isEmpty {
                let (row, gain) = moving.removeFirst()
                for (column, worth) in table[row].enumerated() where column != columns[row] {
                    guard let worth, gain + worth > chains[column]?.gain ?? .min else { continue }
                    chains[column] = (gain + worth, row)
                    if let holder = rows[column], let held = table[holder][column] { moving.append((holder, gain + worth - held)) }
                }
            }
            let ends = rows.indices.filter { rows[$0] == nil && chains[$0]?.gain ?? 0 > 0 }
            var end = ends.max { chains[$0]?.gain ?? 0 < chains[$1]?.gain ?? 0 }
            guard end != nil else { return columns }
            while let column = end, let row = chains[column]?.row {
                end = columns[row]
                columns[row] = column
                rows[column] = row
            }
        }
    }
}

// Knows accounts again, for what is kept about them from one snapshot to a later one. While OMP lists an account, its number says which one it is, as it does
// on the panel. Once it has left, what is known of it does, also when it comes back under another number. Nothing of this is saved.
struct AccountMemory: Sendable {
    // The accounts of the last snapshot with their numbers, and then those that have left, the latest first.
    private var known: [(key: Int, account: ListedAccount, number: Int?)] = []
    private var nextKey = 0

    // The key of each report's account, by the id of the report. The snapshot is numbered after the one before it.
    mutating func keys(for snapshot: UsageSnapshot) -> [ReportRowID: Int] {
        let listed = Array(zip(snapshot.listedAccounts, snapshot.accountNumbers))
        let owners = Pairing.best(listed.map { account, number in
            let likeness = known.map { $0.account.provider == account.provider ? account.likeness(to: $0.account) ?? 0 : 0 }
            if let same = known.indices.first(where: { known[$0].number == number && likeness[$0] > 0 }) {
                return known.indices.map { $0 == same ? 1 << 40 : nil }
            }
            return known.indices.map { likeness[$0] > 0 ? (likeness[$0] << 20) - $0 : nil }
        })
        var seen: [(key: Int, account: ListedAccount, number: Int?)] = []
        var keys: [ReportRowID: Int] = [:]
        for (index, (account, number)) in listed.enumerated() {
            let old = owners[index].map { known[$0] }
            let key = old?.key ?? nextKey
            if old == nil { nextKey += 1 }
            seen.append((key, old.map { account.remembering($0.account) } ?? account, number))
            // The reports lead the list, and the problem accounts follow.
            if index < snapshot.reports.count { keys[snapshot.reports[index].id] = key }
        }
        let paired = Set(owners.compactMap { $0 })
        known = seen + known.indices.filter { !paired.contains($0) }.map { (known[$0].key, known[$0].account, nil) }
        return keys
    }
}
