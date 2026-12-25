import Darwin
import Foundation

struct CLIConfiguration: Equatable, Sendable {
    let executablePath: String?
    let homeDirectory: URL

    init(executablePath: String? = nil, homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) {
        self.executablePath = executablePath
        self.homeDirectory = homeDirectory
    }

    func processEnvironment(for executable: URL) -> [String: String] {
        let home = homeDirectory.standardizedFileURL
        let pathCandidates = [
            executable.deletingLastPathComponent().path,
            home.appendingPathComponent(".local/bin").path,
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "/opt/local/bin",
            "/usr/bin",
            "/bin",
            "/usr/sbin",
            "/sbin"
        ]
        var seen = Set<String>()
        let path = pathCandidates.filter { seen.insert($0).inserted }.joined(separator: ":")
        var environment = ProcessInfo.processInfo.environment
        environment["HOME"] = home.path
        environment["PWD"] = home.path
        environment["PATH"] = path
        return environment
    }

    static func expandingHome(in path: String, home: URL) -> String {
        guard path == "~" || path.hasPrefix("~/") else { return path }
        let suffix = path == "~" ? "" : String(path.dropFirst(2))
        return home.appending(path: suffix).standardizedFileURL.path
    }
}

enum CLIProcessError: Error, Equatable, Sendable {
    case launchFailed
    case commandFailed(Int32, stderrSnippet: Data)
    case timedOut
    case outputTooLarge
    case cancelled
}

enum OMPClientError: Error, Equatable, LocalizedError, Sendable {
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
            "OMP was not found."
        case .configuredExecutableUnavailable:
            "OMP is not where you chose it."
        case .launchFailed:
            "OMP could not be started."
        case .commandFailed(let status):
            "OMP exited with status \(status)."
        case .timedOut:
            "OMP did not finish within 30 seconds."
        case .outputTooLarge:
            "OMP returned more than 16 MiB of usage data."
        case .invalidResponse:
            "OMP returned an unreadable usage response."
        case .cancelled:
            "The OMP request was cancelled."
        }
    }

    // The command never ran, so it can have changed nothing.
    var isBeforeLaunch: Bool {
        switch self {
        case .executableNotFound, .configuredExecutableUnavailable, .launchFailed: true
        case .commandFailed, .timedOut, .outputTooLarge, .invalidResponse, .cancelled: false
        }
    }
}

struct OMPClient: Sendable {
    static let timeout: TimeInterval = 30
    static let maximumOutputBytes = 16 * 1024 * 1024

    func fetch(configuration: CLIConfiguration) async throws -> UsageSnapshot {
        let data = try await run(["usage", "--json"], configuration: configuration)
        return try Self.decode(data, receivedAt: Date())
    }

    // Sends the shortest possible request through OMP so a provider starts the window it has not begun. The provider's own account
    // selection decides which account answers, so the caller names the provider, not the account.
    func sayHello(provider: String, configuration: CLIConfiguration) async throws {
        _ = try await run(["-p", "hi", "--provider", provider, "--no-session"], configuration: configuration, maximumOutputBytes: 256 * 1024, timeout: 60)
    }

    // Runs OMP with these arguments and returns what it prints.
    func run(
        _ arguments: [String],
        configuration: CLIConfiguration,
        maximumOutputBytes: Int = OMPClient.maximumOutputBytes,
        timeout: TimeInterval = OMPClient.timeout
    ) async throws -> Data {
        do {
            return try await runProcess(arguments, configuration: configuration, maximumOutputBytes: maximumOutputBytes, timeout: timeout)
        } catch let error as CLIProcessError {
            throw OMPClientError(processError: error)
        }
    }

    // The same, for a caller that reads what OMP wrote when it failed.
    func runProcess(_ arguments: [String], configuration: CLIConfiguration, maximumOutputBytes: Int, timeout: TimeInterval) async throws -> Data {
        let executable = try executableURL(configuration: configuration)
        return try await CLIProcessInvocation(
            queueLabel: "com.quotablet.omp-process",
            executableURL: executable,
            workingDirectory: configuration.homeDirectory,
            environment: configuration.processEnvironment(for: executable),
            arguments: arguments,
            maximumOutputBytes: maximumOutputBytes,
            timeout: timeout
        ).run()
    }

    static func decode(_ data: Data, receivedAt: Date = Date()) throws -> UsageSnapshot {
        let envelope: OMPWireEnvelope
        do {
            envelope = try JSONDecoder().decode(OMPWireEnvelope.self, from: data)
        } catch {
            throw OMPClientError.invalidResponse
        }

        let drafts = envelope.reports.map { report in
            let sourceAccount = Self.sourceAccount(for: report)
            let privateDisplayLabel = Self.privateDisplayLabel(of: report.metadata)
            let quotas = report.limits.map { limit in
                let window = limit.window.map {
                    QuotaWindow(
                        identity: QuotaWindowIdentity(id: $0.id),
                        label: $0.label,
                        durationMilliseconds: $0.durationMs
                    )
                }
                let scope = QuotaScope(
                    provider: limit.scope.provider,
                    accountID: limit.scope.accountID,
                    organizationID: limit.scope.organizationID,
                    projectID: limit.scope.projectID,
                    tier: limit.scope.tier
                )
                return UsageQuotaDraft(
                    id: limit.id,
                    label: limit.label,
                    scope: scope,
                    window: window,
                    amount: UsageAmount(
                        used: limit.amount.used,
                        limit: limit.amount.limit,
                        remaining: limit.amount.remaining,
                        usedFraction: limit.amount.usedFraction,
                        remainingFraction: limit.amount.remainingFraction,
                        unit: UsageUnit(sourceValue: limit.amount.unit)
                    ),
                    status: UsageLimitStatus(sourceValue: limit.status),
                    resetsAt: limit.window?.resetsAt?.date
                )
            }
            return UsageReportDraft(
                provider: report.provider,
                sourceAccount: sourceAccount,
                privateDisplayLabel: privateDisplayLabel,
                emailDomain: AccountEmail.domain(of: report.metadata?.email),
                fetchedAt: report.fetchedAt.date,
                resetCredits: resetCredits(from: report.resetCredits),
                quotas: quotas
            )
        }
        guard drafts.allSatisfy({ draft in
            !draft.provider.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && draft.quotas.allSatisfy {
                    guard let provider = $0.scope?.provider else { return false }
                    return !provider.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                }
        }) else {
            throw OMPClientError.invalidResponse
        }
        let accountProblems = envelope.disabledCredentials.compactMap { Self.accountProblem(from: $0, kind: .disconnected) }
            + envelope.accountsWithoutUsage.compactMap { Self.accountProblem(from: $0, kind: .noUsageData) }
        return UsageSnapshot(
            generatedAt: envelope.generatedAt.date,
            receivedAt: receivedAt,
            reportDrafts: drafts,
            accountProblems: accountProblems
        )
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let value, !value.allSatisfy(\.isWhitespace) else { return nil }
        return value
    }

    // Email first, then the organization's name, then the account, project and organization ids. A report and a problem account share the order.
    private static func privateDisplayLabel(of identity: OMPWireMetadata?) -> String? {
        nonEmpty(identity?.email)
            ?? nonEmpty(identity?.organizationName)
            ?? nonEmpty(identity?.accountID)
            ?? nonEmpty(identity?.projectID)
            ?? nonEmpty(identity?.organizationID)
    }

    // Only a disconnected account has a reason and a time. An entry without a provider cannot be placed on a page, so it is dropped.
    private static func accountProblem(from entry: OMPWireAccountEntry, kind: AccountProblemKind) -> AccountProblem? {
        guard let provider = nonEmpty(entry.provider) else { return nil }
        let isDisconnected = kind == .disconnected
        return AccountProblem(
            provider: provider,
            kind: kind,
            privateDisplayLabel: privateDisplayLabel(of: entry.identity),
            sourceAccount: ids(
                accountID: entry.identity.accountID,
                organizationID: entry.identity.organizationID,
                projectID: entry.identity.projectID,
                loginIDs: entry.loginIDs
            ),
            reason: isDisconnected ? disconnectReason(from: entry.cause) : nil,
            since: isDisconnected ? entry.disabledAt?.date : nil
        )
    }

    // The upstream error_description, else a JSON message, when the cause embeds one; else the clause after the last ": ". A clause that
    // ends in a JSON body loses its quotes and braces.
    private static func disconnectReason(from cause: String?) -> String? {
        guard let cause else { return nil }
        let described = cause.firstMatch(of: #/\\?"error_description\\?"\s*:\s*\\?"([^"\\]+)/#)?.output.1
            ?? cause.firstMatch(of: #/\\?"message\\?"\s*:\s*\\?"([^"\\]+)/#)?.output.1
        let text = described.map(String.init) ?? cause.components(separatedBy: ": ").last ?? cause
        let reason = text.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"{}")))
        return reason.isEmpty ? nil : reason
    }

    private static func sourceAccount(for report: OMPWireReport) -> SourceAccountIdentity? {
        ids(
            accountID: nonEmpty(report.metadata?.accountID) ?? uniqueNonEmpty(report.limits.map { $0.scope.accountID }),
            organizationID: report.metadata?.organizationID,
            projectID: report.metadata?.projectID,
            loginIDs: report.metadata?.loginIDs
        )
    }

    // Nil when there is none.
    private static func ids(accountID: String?, organizationID: String?, projectID: String?, loginIDs: [Int]? = nil) -> SourceAccountIdentity? {
        let ids = SourceAccountIdentity(
            accountID: nonEmpty(accountID), organizationID: nonEmpty(organizationID), projectID: nonEmpty(projectID), loginIDs: loginIDs
        )
        return ids == SourceAccountIdentity(accountID: nil, organizationID: nil, projectID: nil) ? nil : ids
    }

    // The count OMP gives, plus what it may spend now and when the soonest credit expires. A credit with an unreadable time is dropped,
    // so it never costs the report around it.
    private static func resetCredits(from wire: OMPWireResetCredits?) -> ResetCredits? {
        wire.map { credits in
            ResetCredits(
                available: credits.availableCount,
                redeemable: credits.redeemableCount,
                earliestExpiry: credits.credits?.compactMap { $0.value?.expiresAt?.date }.min()
            )
        }
    }

    private static func uniqueNonEmpty(_ values: [String?]) -> String? {
        let uniqueValues = Set(values.compactMap { Self.nonEmpty($0) })
        return uniqueValues.count == 1 ? uniqueValues.first : nil
    }

    func executableURL(configuration: CLIConfiguration) throws -> URL {
        if let configuredPath = configuration.executablePath {
            let expandedPath = CLIConfiguration.expandingHome(in: configuredPath, home: configuration.homeDirectory)
            guard FileManager.default.isExecutableFile(atPath: expandedPath) else {
                throw OMPClientError.configuredExecutableUnavailable
            }
            return URL(fileURLWithPath: expandedPath).standardizedFileURL
        }

        let candidates = [
            configuration.homeDirectory.appendingPathComponent(".local/bin/omp").path,
            "/opt/homebrew/bin/omp",
            "/usr/local/bin/omp",
            "/opt/local/bin/omp",
            "/usr/bin/omp",
            "/bin/omp"
        ]
        guard let path = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            throw OMPClientError.executableNotFound
        }
        return URL(fileURLWithPath: path).standardizedFileURL
    }
}

extension OMPClientError {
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

private struct OMPWireEnvelope: Decodable {
    let generatedAt: OMPWireDate
    let reports: [OMPWireReport]
    let disabledCredentials: [OMPWireAccountEntry]
    let accountsWithoutUsage: [OMPWireAccountEntry]

    private enum CodingKeys: String, CodingKey {
        case generatedAt, reports, disabledCredentials, accountsWithoutUsage
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        generatedAt = try container.decode(OMPWireDate.self, forKey: .generatedAt)
        reports = try container.decode([OMPWireReport].self, forKey: .reports)
        disabledCredentials = Self.readableEntries(in: container, forKey: .disabledCredentials)
        accountsWithoutUsage = Self.readableEntries(in: container, forKey: .accountsWithoutUsage)
    }

    // Older OMP output has neither list. A list or an entry that cannot be read is dropped, so it never costs the reports.
    private static func readableEntries(in container: KeyedDecodingContainer<CodingKeys>, forKey key: CodingKeys) -> [OMPWireAccountEntry] {
        let entries = try? container.decodeIfPresent([Readable<OMPWireAccountEntry>].self, forKey: key)
        return (entries ?? []).compactMap(\.value)
    }
}

// Decodes to nil in place of throwing, so one unreadable element does not fail the array that holds it.
struct Readable<Value: Decodable>: Decodable {
    let value: Value?

    init(from decoder: Decoder) {
        value = try? Value(from: decoder)
    }
}

// An account listed beside the reports, either a disabled credential or an account that has no report. Its identity keys
// sit in the entry itself, under the names a report's metadata uses.
private struct OMPWireAccountEntry: Decodable {
    let provider: String
    let identity: OMPWireMetadata
    let cause: String?
    let disabledAt: OMPWireDate?
    // A disabled credential gives the number of its login under this name. An account without a report gives none.
    private let id: Readable<Int>?

    var loginIDs: [Int]? { identity.loginIDs ?? id?.value.map { [$0] } }

    private enum CodingKeys: String, CodingKey {
        case provider, cause, id
        case disabledAt = "disabledAtMs"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        provider = try container.decode(String.self, forKey: .provider)
        cause = try container.decodeIfPresent(String.self, forKey: .cause)
        disabledAt = try container.decodeIfPresent(OMPWireDate.self, forKey: .disabledAt)
        id = try container.decodeIfPresent(Readable<Int>.self, forKey: .id)
        identity = try OMPWireMetadata(from: decoder)
    }
}

private struct OMPWireReport: Decodable {
    let provider: String
    let fetchedAt: OMPWireDate
    let limits: [OMPWireLimit]
    let metadata: OMPWireMetadata?
    let resetCredits: OMPWireResetCredits?
}

private struct OMPWireMetadata: Decodable {
    let email: String?
    let accountID: String?
    let organizationID: String?
    let organizationName: String?
    let projectID: String?
    // Which login the report is of, and all of them when OMP joined the reports of several.
    let credentialId: Readable<Int>?
    let credentialIds: Readable<[Int]>?

    var loginIDs: [Int]? { credentialIds?.value ?? credentialId?.value.map { [$0] } }

    private enum CodingKeys: String, CodingKey {
        case email
        case accountID = "accountId"
        case organizationID = "orgId"
        case organizationName = "orgName"
        case projectID = "projectId"
        case credentialId, credentialIds
    }
}

private struct OMPWireLimit: Decodable {
    let id: String
    let label: String
    let scope: OMPWireScope
    let window: OMPWireWindow?
    let amount: OMPWireAmount
    let status: String?
}

private struct OMPWireScope: Decodable {
    let provider: String
    let accountID: String?
    let organizationID: String?
    let projectID: String?
    let tier: String?

    private enum CodingKeys: String, CodingKey {
        case provider
        case accountID = "accountId"
        case organizationID = "orgId"
        case projectID = "projectId"
        case tier
    }
}

private struct OMPWireWindow: Decodable {
    let id: String
    let label: String
    let durationMs: Double?
    let resetsAt: OMPWireDate?
}

private struct OMPWireAmount: Decodable {
    let used: Double?
    let limit: Double?
    let remaining: Double?
    let usedFraction: Double?
    let remainingFraction: Double?
    let unit: String
}

private struct OMPWireResetCredits: Decodable {
    let availableCount: Int
    let redeemableCount: Int?
    let credits: [Readable<OMPWireResetCredit>]?
}

private struct OMPWireResetCredit: Decodable {
    let expiresAt: OMPWireInstant?
}

struct OMPWireDate: Decodable {
    let date: Date

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let milliseconds = try container.decode(Double.self)
        guard milliseconds.isFinite else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid OMP timestamp")
        }
        date = Date(timeIntervalSince1970: milliseconds / 1_000)
    }
}

// A reset credit's time, which OMP writes as an ISO 8601 string unlike the snapshot's epoch milliseconds. A number is read as milliseconds too.
struct OMPWireInstant: Decodable {
    let date: Date

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let milliseconds = try? container.decode(Double.self) {
            guard milliseconds.isFinite else {
                throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid OMP timestamp")
            }
            date = Date(timeIntervalSince1970: milliseconds / 1_000)
            return
        }
        let text = try container.decode(String.self)
        if let parsed = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(text) {
            date = parsed
        } else if let parsed = try? Date.ISO8601FormatStyle().parse(text) {
            date = parsed
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid OMP timestamp")
        }
    }
}

final class CLIProcessInvocation: @unchecked Sendable {
    private static let maximumStderrSnippetBytes = 4 * 1024

    private let queue: DispatchQueue
    private let cancellationLock = NSLock()
    private let executableURL: URL
    private let workingDirectory: URL
    private let environment: [String: String]
    private let arguments: [String]
    private let maximumOutputBytes: Int
    private let timeout: TimeInterval

    private var cancellationRequested = false
    private var process: Process?
    private var stdoutPipe: Pipe?
    private var stderrPipe: Pipe?
    private var continuation: CheckedContinuation<Data, Error>?
    private var timeoutSource: DispatchSourceTimer?
    private var escalationSource: DispatchSourceTimer?
    private var output = Data()
    private var stderrSnippet = Data()
    private var exitStatus: Int32?
    private var stdoutEOF = false
    private var stderrEOF = false
    private var failure: CLIProcessError?
    private var didStart = false
    private var didFinish = false

    init(
        queueLabel: String,
        executableURL: URL,
        workingDirectory: URL,
        environment: [String: String],
        arguments: [String],
        maximumOutputBytes: Int,
        timeout: TimeInterval
    ) {
        self.queue = DispatchQueue(label: queueLabel, qos: .utility)
        self.executableURL = executableURL
        self.workingDirectory = workingDirectory
        self.environment = environment
        self.arguments = arguments
        self.maximumOutputBytes = maximumOutputBytes
        self.timeout = timeout
    }

    func run() async throws -> Data {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    self.start(continuation)
                }
            }
        } onCancel: {
            self.requestCancellation()
        }
    }

    private func start(_ continuation: CheckedContinuation<Data, Error>) {
        self.continuation = continuation
        guard !wasCancellationRequested else {
            finish(.failure(.cancelled))
            return
        }

        let process = Process()
        let stdout = Pipe()
        let stderr = Pipe()
        process.executableURL = executableURL
        process.arguments = arguments
        process.environment = environment
        process.currentDirectoryURL = workingDirectory
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = stdout
        process.standardError = stderr
        self.process = process
        stdoutPipe = stdout
        stderrPipe = stderr

        stdout.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard let self else { return }
            self.queue.async { self.receiveStdout(data) }
        }
        stderr.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard let self else { return }
            self.queue.async { self.receiveStderr(data) }
        }
        process.terminationHandler = { [weak self] process in
            let status = process.terminationStatus
            guard let self else { return }
            self.queue.async { self.receiveExit(status) }
        }

        let timeoutSource = DispatchSource.makeTimerSource(queue: queue)
        timeoutSource.schedule(deadline: .now() + timeout)
        timeoutSource.setEventHandler { [weak self] in self?.abort(.timedOut) }
        self.timeoutSource = timeoutSource
        timeoutSource.resume()

        do {
            try process.run()
            try? stdout.fileHandleForWriting.close()
            try? stderr.fileHandleForWriting.close()
            didStart = true
            if wasCancellationRequested { abort(.cancelled) }
        } catch {
            finish(.failure(.launchFailed))
        }
    }

    private func receiveStdout(_ data: Data) {
        guard !didFinish, !stdoutEOF else { return }
        guard !data.isEmpty else {
            stdoutEOF = true
            stdoutPipe?.fileHandleForReading.readabilityHandler = nil
            finishIfComplete()
            return
        }
        guard failure == nil else { return }
        guard data.count <= maximumOutputBytes - output.count else {
            abort(.outputTooLarge)
            return
        }
        output.append(data)
    }

    private func receiveStderr(_ data: Data) {
        guard !didFinish, !stderrEOF else { return }
        guard !data.isEmpty else {
            stderrEOF = true
            stderrPipe?.fileHandleForReading.readabilityHandler = nil
            finishIfComplete()
            return
        }
        let remaining = Self.maximumStderrSnippetBytes - stderrSnippet.count
        if remaining > 0 {
            stderrSnippet.append(data.prefix(remaining))
        }
    }

    private func receiveExit(_ status: Int32) {
        guard !didFinish else { return }
        exitStatus = status
        escalationSource?.cancel()
        escalationSource = nil
        finishIfComplete()
    }

    private func finishIfComplete() {
        guard !didFinish else { return }
        if let failure {
            if !didStart || exitStatus != nil {
                finish(.failure(failure))
            }
            return
        }
        guard exitStatus != nil, stdoutEOF, stderrEOF else { return }
        guard let exitStatus else { return }
        if exitStatus == 0 {
            finish(.success(output))
        } else {
            finish(.failure(.commandFailed(exitStatus, stderrSnippet: stderrSnippet)))
        }
    }

    private func abort(_ error: CLIProcessError) {
        guard !didFinish else { return }
        if failure == nil { failure = error }
        guard didStart, let process else {
            if continuation != nil { finish(.failure(failure ?? error)) }
            return
        }
        if exitStatus != nil || !process.isRunning {
            finish(.failure(failure ?? error))
            return
        }
        process.terminate()
        guard escalationSource == nil else { return }
        let source = DispatchSource.makeTimerSource(queue: queue)
        source.schedule(deadline: .now() + 1)
        source.setEventHandler { [weak self] in
            guard let self, !self.didFinish, let process = self.process, process.isRunning else { return }
            _ = kill(process.processIdentifier, SIGKILL)
        }
        escalationSource = source
        source.resume()
    }

    private func requestCancellation() {
        cancellationLock.lock()
        cancellationRequested = true
        cancellationLock.unlock()
        queue.async { self.abort(.cancelled) }
    }

    private var wasCancellationRequested: Bool {
        cancellationLock.lock()
        defer { cancellationLock.unlock() }
        return cancellationRequested
    }

    private func finish(_ result: Result<Data, CLIProcessError>) {
        guard !didFinish else { return }
        didFinish = true
        timeoutSource?.cancel()
        escalationSource?.cancel()
        timeoutSource = nil
        escalationSource = nil
        process?.terminationHandler = nil
        stdoutPipe?.fileHandleForReading.readabilityHandler = nil
        stderrPipe?.fileHandleForReading.readabilityHandler = nil
        try? stdoutPipe?.fileHandleForReading.close()
        try? stderrPipe?.fileHandleForReading.close()
        try? stdoutPipe?.fileHandleForWriting.close()
        try? stderrPipe?.fileHandleForWriting.close()
        stdoutPipe = nil
        stderrPipe = nil
        process = nil

        guard let continuation else { return }
        self.continuation = nil
        switch result {
        case .success(let data): continuation.resume(returning: data)
        case .failure(let error): continuation.resume(throwing: error)
        }
    }
}
