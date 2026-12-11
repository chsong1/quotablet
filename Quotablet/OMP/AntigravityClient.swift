import Foundation

enum AntigravityClientError: Error, Equatable, LocalizedError, Sendable {
    case executableNotFound
    case configuredExecutableUnavailable
    case launchFailed
    case commandFailed(Int32)
    case timedOut
    case outputTooLarge
    case invalidResponse
    case cancelled

    var errorDescription: String? {
        switch self {
        case .executableNotFound:
            "Antigravity CLI (agy) was not found."
        case .configuredExecutableUnavailable:
            "The configured Antigravity CLI path is unavailable. Choose another path or use automatic discovery."
        case .launchFailed:
            "Antigravity CLI could not be started."
        case .commandFailed(let status):
            "Antigravity CLI exited with status \(status)."
        case .timedOut:
            "Antigravity CLI did not finish within 30 seconds."
        case .outputTooLarge:
            "Antigravity CLI returned more than 16 MiB of usage data."
        case .invalidResponse:
            "Antigravity CLI returned an unreadable usage response."
        case .cancelled:
            "The Antigravity CLI request was cancelled."
        }
    }
}

struct AntigravityClient: Sendable {
    private static let timeout: TimeInterval = 30
    private static let maximumOutputBytes = 16 * 1024 * 1024

    func fetch(configuration: CLIConfiguration) async throws -> UsageSnapshot {
        let executable = try resolveExecutable(configuration: configuration)
        let environment = configuration.processEnvironment(for: executable)
        let invocation = CLIProcessInvocation(
            queueLabel: "com.quotablet.agy-process",
            executableURL: executable,
            workingDirectory: configuration.homeDirectory,
            environment: environment,
            arguments: ["usage", "--json"],
            maximumOutputBytes: Self.maximumOutputBytes,
            timeout: Self.timeout
        )
        let now = Date()
        do {
            let data = try await invocation.run()
            return try Self.decode(data, receivedAt: now)
        } catch let error as CLIProcessError {
            if case .commandFailed(_, let stderrSnippet) = error, Self.indicatesSignInRequired(stderrSnippet) {
                return Self.disconnectedSnapshot(at: now)
            }
            throw AntigravityClientError(processError: error)
        }
    }

    static func decode(_ data: Data, receivedAt: Date = Date()) throws -> UsageSnapshot {
        let envelope: AntigravityWireEnvelope
        do {
            envelope = try JSONDecoder().decode(AntigravityWireEnvelope.self, from: data)
        } catch {
            throw AntigravityClientError.invalidResponse
        }

        if let status = envelope.status, status.uppercased() != "SUCCESS" {
            if let response = envelope.response, indicatesSignInRequired(response) {
                return disconnectedSnapshot(at: receivedAt)
            }
            throw AntigravityClientError.invalidResponse
        }

        guard let command = envelope.command,
              command.name.lowercased() == "usage",
              let groups = command.data?.groups
        else {
            throw AntigravityClientError.invalidResponse
        }

        let scope = QuotaScope(
            provider: ProviderRegistry.antigravityID,
            accountID: nil,
            organizationID: nil,
            projectID: nil,
            tier: nil
        )

        var quotas: [UsageQuotaDraft] = []
        for group in groups {
            let groupName = group.name.trimmingCharacters(in: .whitespacesAndNewlines)
            for bucket in group.buckets {
                let window = Self.quotaWindow(from: bucket.window)
                let label = Self.quotaLabel(groupName: groupName, bucketName: bucket.name, window: window)
                let isDisabled = bucket.disabled ?? false
                let resetsAt = isDisabled ? nil : bucket.resetTime.flatMap(Self.parseISO8601)
                let amount: UsageAmount
                let status: UsageLimitStatus
                if !isDisabled, let rawRemaining = bucket.remainingFraction, rawRemaining.isFinite {
                    let remainingFraction = min(max(rawRemaining, 0), 1)
                    let usedFraction = 1 - remainingFraction
                    amount = UsageAmount(
                        used: usedFraction * 100,
                        limit: 100,
                        remaining: remainingFraction * 100,
                        usedFraction: usedFraction,
                        remainingFraction: remainingFraction,
                        unit: .percent
                    )
                    status = remainingFraction <= 0 ? .exhausted : .available
                } else {
                    amount = UsageAmount(
                        used: nil,
                        limit: nil,
                        remaining: nil,
                        usedFraction: nil,
                        remainingFraction: nil,
                        unit: .percent
                    )
                    status = .missing
                }
                quotas.append(UsageQuotaDraft(
                    id: bucket.id,
                    label: label,
                    scope: scope,
                    window: window,
                    amount: amount,
                    status: status,
                    resetsAt: resetsAt
                ))
            }
        }

        guard !quotas.isEmpty else {
            return UsageSnapshot(generatedAt: receivedAt, receivedAt: receivedAt, reportDrafts: [])
        }

        let report = UsageReportDraft(
            provider: ProviderRegistry.antigravityID,
            sourceAccount: nil,
            privateDisplayLabel: nil,
            emailDomain: nil,
            fetchedAt: receivedAt,
            resetCredits: nil,
            quotas: quotas
        )
        return UsageSnapshot(generatedAt: receivedAt, receivedAt: receivedAt, reportDrafts: [report])
    }

    private func resolveExecutable(configuration: CLIConfiguration) throws -> URL {
        if let configuredPath = configuration.executablePath {
            let expandedPath = CLIConfiguration.expandingHome(in: configuredPath, home: configuration.homeDirectory)
            guard FileManager.default.isExecutableFile(atPath: expandedPath) else {
                throw AntigravityClientError.configuredExecutableUnavailable
            }
            return URL(fileURLWithPath: expandedPath).standardizedFileURL
        }

        let candidates = [
            configuration.homeDirectory.appendingPathComponent(".local/bin/agy").path,
            configuration.homeDirectory.appendingPathComponent(".gemini/antigravity-cli/bin/agy").path,
            "/opt/homebrew/bin/agy",
            "/usr/local/bin/agy",
            "/opt/local/bin/agy",
            "/usr/bin/agy",
            "/bin/agy"
        ]
        guard let path = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            throw AntigravityClientError.executableNotFound
        }
        return URL(fileURLWithPath: path).standardizedFileURL
    }

    private static func disconnectedSnapshot(at date: Date) -> UsageSnapshot {
        UsageSnapshot(
            generatedAt: date,
            receivedAt: date,
            reportDrafts: [],
            accountProblems: [
                AccountProblem(
                    provider: ProviderRegistry.antigravityID,
                    kind: .disconnected,
                    privateDisplayLabel: nil,
                    reason: "Sign in required",
                    since: nil
                )
            ]
        )
    }

    private static func indicatesSignInRequired(_ data: Data) -> Bool {
        guard let text = String(data: data, encoding: .utf8) else { return false }
        return indicatesSignInRequired(text)
    }

    private static func indicatesSignInRequired(_ text: String) -> Bool {
        let lower = text.lowercased()
        return lower.contains("please sign in")
            || lower.contains("not signed in")
            || lower.contains("not logged in")
            || lower.contains("sign in to view")
    }

    private static func quotaWindow(from rawWindow: String?) -> QuotaWindow? {
        guard let rawWindow else { return nil }
        let trimmed = rawWindow.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let normalized = trimmed.lowercased()
        switch normalized {
        case "weekly", "7d", "1w":
            return QuotaWindow(identity: QuotaWindowIdentity(id: "7d"), label: "7 Day", durationMilliseconds: 604_800_000)
        case "5h":
            return QuotaWindow(identity: QuotaWindowIdentity(id: "5h"), label: "5 Hour", durationMilliseconds: 18_000_000)
        case "daily", "1d", "24h":
            return QuotaWindow(identity: QuotaWindowIdentity(id: "1d"), label: "1 Day", durationMilliseconds: 86_400_000)
        case "hourly", "1h":
            return QuotaWindow(identity: QuotaWindowIdentity(id: "1h"), label: "1 Hour", durationMilliseconds: 3_600_000)
        case "monthly", "30d":
            return QuotaWindow(identity: QuotaWindowIdentity(id: "30d"), label: "30 Day", durationMilliseconds: 2_592_000_000)
        default:
            if let parsed = parseDurationWindow(normalized) {
                return parsed
            }
            return QuotaWindow(identity: QuotaWindowIdentity(id: normalized), label: trimmed, durationMilliseconds: nil)
        }
    }

    private static func parseDurationWindow(_ text: String) -> QuotaWindow? {
        guard let match = text.wholeMatch(of: #/^(\d+)([dhms])$/#),
              let count = Double(match.output.1),
              count > 0
        else { return nil }
        switch match.output.2 {
        case "d":
            return QuotaWindow(identity: QuotaWindowIdentity(id: text), label: "\(Int(count)) Day", durationMilliseconds: count * 86_400_000)
        case "h":
            return QuotaWindow(identity: QuotaWindowIdentity(id: text), label: "\(Int(count)) Hour", durationMilliseconds: count * 3_600_000)
        case "m":
            return QuotaWindow(identity: QuotaWindowIdentity(id: text), label: "\(Int(count)) Minute", durationMilliseconds: count * 60_000)
        case "s":
            return QuotaWindow(identity: QuotaWindowIdentity(id: text), label: "\(Int(count)) Second", durationMilliseconds: count * 1_000)
        default:
            return nil
        }
    }

    private static func quotaLabel(groupName: String, bucketName: String, window: QuotaWindow?) -> String {
        let suffix = window?.label ?? bucketName.trimmingCharacters(in: .whitespacesAndNewlines)
        if groupName.isEmpty { return suffix }
        if suffix.isEmpty { return groupName }
        return "\(groupName) \(suffix)"
    }

    private static func parseISO8601(_ text: String) -> Date? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let parsed = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(trimmed) {
            return parsed
        }
        return try? Date.ISO8601FormatStyle().parse(trimmed)
    }
}

private extension AntigravityClientError {
    init(processError: CLIProcessError) {
        switch processError {
        case .launchFailed: self = .launchFailed
        case .commandFailed(let status, _): self = .commandFailed(status)
        case .timedOut: self = .timedOut
        case .outputTooLarge: self = .outputTooLarge
        case .cancelled: self = .cancelled
        }
    }
}

private struct AntigravityWireEnvelope: Decodable {
    let status: String?
    let response: String?
    let command: AntigravityWireCommand?
}

private struct AntigravityWireCommand: Decodable {
    let name: String
    let data: AntigravityWireData?
}

private struct AntigravityWireData: Decodable {
    let groups: [AntigravityWireGroup]?
}

private struct AntigravityWireGroup: Decodable {
    let name: String
    let buckets: [AntigravityWireBucket]
}

private struct AntigravityWireBucket: Decodable {
    let id: String
    let name: String
    let window: String?
    let disabled: Bool?
    let remainingFraction: Double?
    let resetTime: String?

    private enum CodingKeys: String, CodingKey {
        case id, name, window, disabled
        case remainingFraction = "remaining_fraction"
        case resetTime = "reset_time"
    }
}
