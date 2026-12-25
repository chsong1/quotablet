import Foundation

extension OMPClient {
    // What OMP recorded of a provider's limits over the longest range a trend shows. OMP reads its own record for this and asks no provider.
    func history(provider: String, configuration: CLIConfiguration) async throws -> UsageHistory {
        let days = TrendRange.allCases.map(\.rawValue).max() ?? TrendRange.month.rawValue
        let data = try await run(["usage", "--history", "--json", "--days", String(days), "--provider", provider], configuration: configuration)
        return try Self.decodeHistory(data, provider: provider, loadedAt: Date())
    }

    // The saved resets of each login of a provider. OMP asks the provider for them.
    func savedResets(provider: String, configuration: CLIConfiguration) async throws -> [SavedResetLogin] {
        let data = try await run(["usage", "reset", "--json", "--provider", provider], configuration: configuration, timeout: 60)
        return try Self.decodeSavedResets(data)
    }

    // Spends one saved reset, which nothing can undo. The time limit is far above the ones OMP sets on its own requests, so Quotablet never stops
    // OMP halfway through a spend. OMP masks the account in its message, so the text can show while identifiers are hidden.
    func spendReset(_ target: String, configuration: CLIConfiguration) async throws {
        do {
            _ = try await runProcess(["usage", "reset", target, "--redact"], configuration: configuration, maximumOutputBytes: 256 * 1024, timeout: 120)
        } catch CLIProcessError.commandFailed(_, let stderr) {
            throw SavedResetError.refused(Self.plainText(stderr) ?? "OMP did not use the reset.")
        } catch let error as CLIProcessError {
            throw OMPClientError(processError: error)
        }
    }

    static func decodeHistory(_ data: Data, provider: String, loadedAt: Date) throws -> UsageHistory {
        struct Key: Hashable {
            let account: String
            let limitID: String
        }
        guard let envelope = try? JSONDecoder().decode(HistoryWireEnvelope.self, from: data) else { throw OMPClientError.invalidResponse }
        var accounts: [String: AccountFacts] = [:]
        var samples: [Key: [UsageSample]] = [:]
        for entry in envelope.entries.compactMap(\.value) where entry.provider.lowercased() == provider.lowercased() {
            guard let used = entry.usedFraction, used.isFinite else { continue }
            accounts[entry.accountKey] = entry.facts
            samples[Key(account: entry.accountKey, limitID: entry.limitId), default: []]
                .append(UsageSample(at: entry.recordedAt.date, used: min(max(used, 0), 1), resetsAt: entry.resetsAt?.date))
        }
        let series = samples
            .map { UsageHistory.Series(account: accounts[$0.key.account] ?? AccountFacts(), limitID: $0.key.limitID, samples: $0.value.sorted { $0.at < $1.at }) }
            .sorted { ($0.limitID, $0.samples.first?.at ?? .distantPast) < ($1.limitID, $1.samples.first?.at ?? .distantPast) }
        return UsageHistory(provider: provider, loadedAt: loadedAt, series: series)
    }

    static func decodeSavedResets(_ data: Data) throws -> [SavedResetLogin] {
        guard let envelope = try? JSONDecoder().decode(SavedResetWireEnvelope.self, from: data) else { throw OMPClientError.invalidResponse }
        return envelope.accounts.compactMap(\.value).map { account in
            SavedResetLogin(
                provider: account.provider,
                credentialID: account.credentialId,
                facts: AccountFacts(accountID: account.accountId, organizationID: account.orgId, email: account.email?.lowercased()),
                available: account.availableCount ?? 0,
                redeemable: account.redeemableCount ?? 0,
                nextCreditID: account.nextCreditId,
                obstacle: account.error ?? account.unavailableReason,
                credits: (account.credits ?? []).compactMap(\.value).map {
                    SavedResetLogin.Credit(id: $0.id, clears: $0.clears ?? [], isUsable: $0.usable != false, expiresAt: $0.expiresAt?.value?.date)
                }
            )
        }
    }

    // The first line of OMP's message, without the color codes it can carry. OMP explains a refusal there, and anything longer is not written for
    // the user.
    private static func plainText(_ data: Data) -> String? {
        String(decoding: data, as: UTF8.self)
            .replacing(#/\u{1B}\[[0-9;]*m/#, with: "")
            .split(whereSeparator: \.isNewline)
            .lazy
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty }
            .map { $0.count > 240 ? "\($0.prefix(240))…" : $0 }
    }
}

enum SavedResetError: Error, Equatable, LocalizedError, Sendable {
    // OMP's own words for why it spent nothing, or why it cannot tell.
    case refused(String)

    var errorDescription: String? {
        switch self {
        case .refused(let message): message
        }
    }
}

// The saved resets of one login, as `omp usage reset --json` lists them (OMP 19.8.12, packages/coding-agent/src/cli/usage-cli.ts).
struct SavedResetLogin: Equatable, Sendable {
    struct Credit: Equatable, Sendable {
        let id: String
        // The windows it clears, such as "anthropic:5h". Empty when the provider does not say, as Codex does not.
        let clears: [String]
        let isUsable: Bool
        let expiresAt: Date?
    }

    let provider: String
    // OMP's number for the login, which is how a spend names it.
    let credentialID: Int
    let facts: AccountFacts
    let available: Int
    let redeemable: Int
    // The reset the provider would spend next. Claude spends no other.
    let nextCreditID: String?
    // Why nothing can be spent now, in OMP's words.
    let obstacle: String?
    let credits: [Credit]

    // Whose login it is, as a report that names it would say.
    var account: AccountFacts {
        var account = facts
        account.logins = [credentialID]
        return account
    }

    // What spending would do, or why it cannot be done. Quotablet names the reset whenever OMP names one, so OMP spends that one or none.
    var offer: Result<SavedResetOffer, SavedResetError> {
        guard redeemable > 0 else {
            return .failure(.refused(obstacle.map { "No saved reset can be used now: \(UsageFormatting.sentence($0))" } ?? "No saved reset can be used now."))
        }
        let credit = credits.first { $0.id == nextCreditID } ?? credits.first(where: \.isUsable)
        return .success(SavedResetOffer(
            target: "\(provider)/\(credentialID)\(nextCreditID.map { ":\($0)" } ?? "")",
            available: available,
            clears: (credit?.clears ?? []).map(UsageFormatting.inWords(windowID:)).filter { !$0.isEmpty },
            expiresAt: credit?.expiresAt
        ))
    }
}

// One reset the user can choose to spend.
struct SavedResetOffer: Equatable, Sendable {
    // What `omp usage reset` takes, such as "openai-codex/3".
    let target: String
    let available: Int
    // Window names in words, such as "5-hour". Empty when the provider does not say.
    let clears: [String]
    let expiresAt: Date?

    // The last thing to read before a spend, so it stands apart from the explanation.
    static let warning = "A used reset cannot be taken back."

    // What the reset would do and what the user would have without it. The times are in words, because a voice reads "7d" as two letters.
    func explanation(clearsAt: Date?, now: Date) -> [String] {
        var lines = [clears.isEmpty ? "The provider decides which limits it clears." : "It clears the \(UsageFormatting.list(clears)) limit\(clears.count == 1 ? "" : "s")."]
        switch UsageFormatting.countdown(to: clearsAt, now: now) {
        case .remaining(_, let words): lines.append("Without it, the account is back in \(words).")
        case .passed: lines.append("Its reset time has passed, so it may be back already. Refresh before you use one.")
        case .unknown: break
        }
        var stock = "You have \(UsageFormatting.savedResets(available))."
        if case .remaining(_, let words) = UsageFormatting.countdown(to: expiresAt, now: now) { stock += " \(available == 1 ? "It" : "This one") expires in \(words)." }
        lines.append(stock)
        return lines
    }
}

private struct HistoryWireEnvelope: Decodable {
    let entries: [Readable<HistoryWireEntry>]
}

private struct HistoryWireEntry: Decodable {
    let recordedAt: OMPWireDate
    let provider: String
    let accountKey: String
    let email: String?
    let accountId: String?
    let limitId: String
    let usedFraction: Double?
    let resetsAt: OMPWireDate?

    // The key adds what the entry itself leaves out. OMP builds it from the login's facts, as in "oauth|account:acct-1|email:person@example.com|org:org-1"
    // (OMP 19.8.12, packages/ai/src/auth/usage-cache.ts).
    var facts: AccountFacts {
        var facts = AccountFacts(accountID: accountId, email: email?.lowercased())
        for part in accountKey.split(separator: "|") {
            guard let colon = part.firstIndex(of: ":") else { continue }
            let value = String(part[part.index(after: colon)...])
            switch part[..<colon] {
            case "account": facts.accountID = facts.accountID ?? value
            case "email": facts.email = facts.email ?? value.lowercased()
            case "org": facts.organizationID = value
            case "project": facts.projectID = value
            default: break
            }
        }
        return facts
    }
}

private struct SavedResetWireEnvelope: Decodable {
    let accounts: [Readable<SavedResetWireAccount>]
}

private struct SavedResetWireAccount: Decodable {
    let provider: String
    let credentialId: Int
    let email: String?
    let accountId: String?
    let orgId: String?
    let availableCount: Int?
    let redeemableCount: Int?
    let nextCreditId: String?
    let unavailableReason: String?
    let error: String?
    let credits: [Readable<SavedResetWireCredit>]?
}

private struct SavedResetWireCredit: Decodable {
    let id: String
    let clears: [String]?
    let usable: Bool?
    let expiresAt: Readable<OMPWireInstant>?
}
