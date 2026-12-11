import Foundation
import Observation

enum UsagePolicy {
    static let refreshIntervalSeconds: Int64 = 300
}

@MainActor
@Observable
final class UsageStore {
    private struct RefreshOutcome: Sendable {
        let omp: Result<UsageSnapshot, OMPClientError>
        let antigravity: Result<UsageSnapshot, AntigravityClientError>?
    }

    private struct CLIPaths: Equatable, Sendable {
        var omp: String?
        var antigravity: String?
    }

    private enum RefreshState {
        case idle
        case running(id: UUID, task: Task<RefreshOutcome, Never>)
        case reconfiguring(id: UUID, task: Task<RefreshOutcome, Never>?, requestedPaths: CLIPaths)
        case stopped
    }


    private(set) var snapshot: UsageSnapshot?
    private(set) var snapshotOrigin: UsageSnapshotOrigin?
    private(set) var lastError: OMPClientError?
    private(set) var antigravityError: AntigravityClientError?
    private(set) var persistenceWarning = false
    private(set) var executablePath: String?
    private(set) var antigravityExecutablePath: String?
    private(set) var hiddenMenuBarProviders: Set<String> = []
    // Whether a refresh that finds a window OMP has not started sends the hello that starts it.
    private(set) var startsIdleWindows = false
    private(set) var logos = ProviderLogoCatalog.bundled
    private(set) var revealsIdentifiers = true
    private(set) var presentationDate = Date()

    @ObservationIgnored private let persistence: AppPersistence
    @ObservationIgnored private let fetcher: @Sendable (CLIConfiguration) async throws -> UsageSnapshot
    @ObservationIgnored private let antigravityFetcher: (@Sendable (CLIConfiguration) async throws -> UsageSnapshot)?
    // The command a hello runs. A test replaces it; the app sends through OMP.
    @ObservationIgnored var helloSender: @Sendable (String, CLIConfiguration) async throws -> Void = { provider, configuration in
        try await OMPClient().sayHello(provider: provider, configuration: configuration)
    }
    // The last hello sent for each provider, so a cached report cannot ask for another one straight away.
    @ObservationIgnored private var helloAttempts: [String: Date] = [:]
    // The weekly reset time last seen for each account, so a refresh can tell a new week from the same one.
    @ObservationIgnored private var weeklyResets: [String: Date] = [:]
    private var refreshState = RefreshState.idle
    @ObservationIgnored private let schedulerInterval: Duration
    @ObservationIgnored private var schedulerTask: Task<Void, Never>?
    @ObservationIgnored private var presentationTask: Task<Void, Never>?
    @ObservationIgnored private var shutdownTask: Task<Void, Never>?
    @ObservationIgnored private var didStart = false
    @ObservationIgnored private var isShuttingDown = false
    @ObservationIgnored private var logoLibrary: ProviderLogoLibrary
    @ObservationIgnored private let presentationInterval: Duration

    init(
        persistence: AppPersistence = AppPersistence(),
        schedulerInterval: Duration = .seconds(UsagePolicy.refreshIntervalSeconds),
        presentationInterval: Duration = .seconds(30),
        fetcher: (@Sendable (CLIConfiguration) async throws -> UsageSnapshot)? = nil,
        antigravityFetcher: (@Sendable (CLIConfiguration) async throws -> UsageSnapshot)? = nil
    ) {
        self.persistence = persistence
        self.schedulerInterval = schedulerInterval
        self.presentationInterval = presentationInterval
        logoLibrary = ProviderLogoLibrary(directoryURL: persistence.logosDirectoryURL, bundled: .bundled)
        if let fetcher {
            self.fetcher = fetcher
            self.antigravityFetcher = antigravityFetcher
        } else {
            self.fetcher = { configuration in
                try await OMPClient().fetch(configuration: configuration)
            }
            self.antigravityFetcher = antigravityFetcher ?? { configuration in
                try await AntigravityClient().fetch(configuration: configuration)
            }
        }
    }

    var isRefreshing: Bool {
        switch refreshState {
        case .running(_, _), .reconfiguring(_, _, _): true
        case .idle, .stopped: false
        }
    }

    // The providers the menu bar shows: those of the snapshot that the user has not hidden, in the registry's order.
    func menuBarProviders(now: Date) -> [ProviderUsage] {
        shownInMenuBar(snapshot?.providerUsage(now: now) ?? [])
    }

    func menuBarAccessibilityLabel(now: Date) -> String {
        let age = freshness(fetchedAt: snapshot?.oldestReportFetchedAt).displayLabel(now: now)
        let providers = snapshot?.providerUsage(now: now) ?? []
        let shown = shownInMenuBar(providers)
        guard !shown.isEmpty else {
            // Every provider hidden leaves the plain symbol, the same as no provider, so the speech tells the two apart.
            let reason = providers.isEmpty ? "No quota is available for the menu bar." : "Every provider is hidden from the menu bar."
            return "Quotablet. \(reason) \(age)"
        }
        return "\(shown.spokenSummary). \(age)"
    }

    private func shownInMenuBar(_ providers: [ProviderUsage]) -> [ProviderUsage] {
        providers.filter { !hiddenMenuBarProviders.contains($0.provider) }
    }

    // The header names the age of the oldest report, or of the snapshot itself when it holds no report.
    var collectionStatus: CollectionStatus {
        guard let snapshot, let snapshotOrigin else { return .noSnapshot(refreshStatus) }
        return .snapshot(snapshotOrigin, dataDate: snapshot.oldestReportFetchedAt ?? snapshot.generatedAt, refresh: refreshStatus)
    }

    private var refreshStatus: UsageRefreshStatus {
        if isRefreshing { return .refreshing }
        return (lastError != nil || antigravityError != nil) ? .failed : .idle
    }

    private func freshness(fetchedAt: Date?) -> UsageFreshness {
        UsageFreshness(origin: snapshotOrigin, fetchedAt: fetchedAt, refreshStatus: refreshStatus)
    }

    func start() async {
        guard !didStart, !isShuttingDown else { return }
        didStart = true
        let stored = await persistence.load()
        guard !isShuttingDown else { return }

        executablePath = Self.normalizedPath(stored.settings.executablePath)
        antigravityExecutablePath = Self.normalizedPath(stored.settings.antigravityExecutablePath)
        hiddenMenuBarProviders = stored.settings.hiddenMenuBarProviders
        startsIdleWindows = stored.settings.startsIdleWindows
        reloadLogosIfChanged()
        snapshot = stored.snapshot
        snapshotOrigin = stored.snapshot == nil ? nil : .cached
        if let snapshot = stored.snapshot {
            recordWeeklyResets(in: snapshot, now: presentationDate)
        }
        let interval = presentationInterval
        presentationTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: interval)
                } catch {
                    return
                }
                guard let self, !self.isShuttingDown else { return }
                self.presentationDate = Date()
                self.reloadLogosIfChanged()
            }
        }

        await refresh()
        guard !isShuttingDown else { return }
        schedulerTask = Task { @MainActor [weak self] in
            while let self, !Task.isCancelled, !self.isShuttingDown {
                do {
                    try await Task.sleep(for: schedulerInterval)
                } catch {
                    return
                }
                await self.refresh()
            }
        }
    }

    func refresh() async {
        guard !isShuttingDown else { return }
        switch refreshState {
        case .running(let id, let task):
            let outcome = await task.value
            await accept(outcome, for: id)
        case .idle:
            let id = UUID()
            let ompConfiguration = CLIConfiguration(executablePath: executablePath)
            let agyConfiguration = CLIConfiguration(executablePath: antigravityExecutablePath)
            let fetcher = self.fetcher
            let antigravityFetcher = self.antigravityFetcher
            let task = Task.detached(priority: .utility) { () -> RefreshOutcome in
                if let antigravityFetcher {
                    async let ompResult: Result<UsageSnapshot, OMPClientError> = {
                        do {
                            return .success(try await fetcher(ompConfiguration))
                        } catch let error as OMPClientError {
                            return .failure(error)
                        } catch {
                            return .failure(.invalidResponse)
                        }
                    }()
                    async let agyResult: Result<UsageSnapshot, AntigravityClientError> = {
                        do {
                            return .success(try await antigravityFetcher(agyConfiguration))
                        } catch let error as AntigravityClientError {
                            return .failure(error)
                        } catch {
                            return .failure(.invalidResponse)
                        }
                    }()
                    return RefreshOutcome(omp: await ompResult, antigravity: await agyResult)
                } else {
                    let ompResult: Result<UsageSnapshot, OMPClientError>
                    do {
                        ompResult = .success(try await fetcher(ompConfiguration))
                    } catch let error as OMPClientError {
                        ompResult = .failure(error)
                    } catch {
                        ompResult = .failure(.invalidResponse)
                    }
                    return RefreshOutcome(omp: ompResult, antigravity: nil)
                }
            }
            refreshState = .running(id: id, task: task)
            let outcome = await task.value
            await accept(outcome, for: id)
        case .reconfiguring, .stopped:
            return
        }
    }

    func setRevealsIdentifiers(_ reveals: Bool) {
        revealsIdentifiers = reveals
    }

    // Takes a provider out of the menu bar or puts it back. Only the menu bar changes: the panel keeps the provider, and OMP's accounts stay as they are.
    func setShowsInMenuBar(_ shows: Bool, provider: String) async {
        guard !isShuttingDown else { return }
        let hidden = shows ? hiddenMenuBarProviders.subtracting([provider]) : hiddenMenuBarProviders.union([provider])
        guard hidden != hiddenMenuBarProviders else { return }
        hiddenMenuBarProviders = hidden
        await persistSettings()
    }

    // Turns the hello on or off. The next refresh acts on the new choice, so the panel never has to trigger one itself.
    func setStartsIdleWindows(_ starts: Bool) async {
        guard !isShuttingDown, starts != startsIdleWindows else { return }
        startsIdleWindows = starts
        await persistSettings()
    }

    func setCLIPath(_ path: String?) async {
        let normalized = Self.normalizedPath(path)
        await reconfigureCLIPaths { $0.omp = normalized }
    }

    func setAntigravityCLIPath(_ path: String?) async {
        let normalized = Self.normalizedPath(path)
        await reconfigureCLIPaths { $0.antigravity = normalized }
    }

    private func reconfigureCLIPaths(_ mutate: (inout CLIPaths) -> Void) async {
        guard !isShuttingDown else { return }
        let currentPaths = CLIPaths(omp: executablePath, antigravity: antigravityExecutablePath)

        let changeID: UUID
        let activeTask: Task<RefreshOutcome, Never>?
        switch refreshState {
        case .running(_, let task):
            var requested = currentPaths
            mutate(&requested)
            guard requested != currentPaths else { return }
            changeID = UUID()
            activeTask = task
            refreshState = .reconfiguring(id: changeID, task: task, requestedPaths: requested)
        case .idle:
            var requested = currentPaths
            mutate(&requested)
            guard requested != currentPaths else { return }
            changeID = UUID()
            activeTask = nil
            refreshState = .reconfiguring(id: changeID, task: nil, requestedPaths: requested)
        case .reconfiguring(let currentID, let task, var requested):
            mutate(&requested)
            refreshState = .reconfiguring(id: currentID, task: task, requestedPaths: requested)
            return
        case .stopped:
            return
        }

        activeTask?.cancel()
        if let activeTask { _ = await activeTask.value }
        guard !isShuttingDown else { return }

        while case .reconfiguring(let currentID, _, let requestedPaths) = refreshState, currentID == changeID {
            executablePath = requestedPaths.omp
            antigravityExecutablePath = requestedPaths.antigravity
            await persistSettings()
            guard !isShuttingDown,
                  case .reconfiguring(let latestID, _, let latestPaths) = refreshState,
                  latestID == changeID
            else { return }
            guard latestPaths == requestedPaths else { continue }
            refreshState = .idle
            await refresh()
            return
        }
    }

    func shutdown() async {
        if let shutdownTask {
            await shutdownTask.value
            return
        }
        guard !isShuttingDown else { return }
        isShuttingDown = true
        let scheduledTask = schedulerTask
        scheduledTask?.cancel()
        schedulerTask = nil
        let clockTask = presentationTask
        clockTask?.cancel()
        presentationTask = nil

        let activeTask: Task<RefreshOutcome, Never>?
        switch refreshState {
        case .running(_, let task):
            activeTask = task
        case .reconfiguring(_, let task, _):
            activeTask = task
        case .idle, .stopped:
            activeTask = nil
        }
        refreshState = .stopped
        activeTask?.cancel()

        let task = Task { @MainActor [persistence] in
            if let clockTask { await clockTask.value }
            if let scheduledTask { await scheduledTask.value }
            if let activeTask { _ = await activeTask.value }
            await persistence.flush()
        }
        shutdownTask = task
        await task.value
    }

    private func accept(_ outcome: RefreshOutcome, for id: UUID) async {
        guard case .running(let activeID, _) = refreshState, activeID == id else { return }
        refreshState = .idle
        presentationDate = Date()
        let now = presentationDate

        guard let antigravity = outcome.antigravity else {
            switch outcome.omp {
            case .success(let snapshot):
                self.snapshot = snapshot
                snapshotOrigin = .live
                lastError = nil
                antigravityError = nil
                if !(await persistence.save(snapshot: snapshot)) {
                    persistenceWarning = true
                }
                await startNewWeeks(in: snapshot, now: now)
            case .failure(let error):
                guard error != .cancelled else { return }
                lastError = error
            }
            return
        }

        if case .failure(.cancelled) = outcome.omp { return }
        if case .failure(.cancelled) = antigravity { return }

        let nextSnapshot: UsageSnapshot?
        switch (outcome.omp, antigravity) {
        case (.success(let ompSnapshot), .success(let agySnapshot)):
            nextSnapshot = agySnapshot.isEmpty ? ompSnapshot : UsageSnapshot.merging([ompSnapshot, agySnapshot])
            lastError = nil
            antigravityError = nil
        case (.success(let ompSnapshot), .failure(.executableNotFound)):
            nextSnapshot = ompSnapshot
            lastError = nil
            antigravityError = nil
        case (.success(let ompSnapshot), .failure(let agyError)):
            let cachedAgy = self.snapshot?.filteringProviders { $0.lowercased() == ProviderRegistry.antigravityID }
            if let cachedAgy, !cachedAgy.isEmpty {
                nextSnapshot = UsageSnapshot.merging([ompSnapshot, cachedAgy])
            } else {
                nextSnapshot = ompSnapshot
            }
            lastError = nil
            antigravityError = agyError
        case (.failure(.executableNotFound), .success(let agySnapshot)):
            nextSnapshot = agySnapshot
            lastError = nil
            antigravityError = nil
        case (.failure(let ompError), .success(let agySnapshot)):
            let cachedOMP = self.snapshot?.filteringProviders { $0.lowercased() != ProviderRegistry.antigravityID }
            if let cachedOMP, !cachedOMP.isEmpty {
                nextSnapshot = agySnapshot.isEmpty ? cachedOMP : UsageSnapshot.merging([cachedOMP, agySnapshot])
            } else {
                nextSnapshot = agySnapshot
            }
            lastError = ompError
            antigravityError = nil
        case (.failure(let ompError), .failure(let agyError)):
            nextSnapshot = nil
            lastError = ompError
            antigravityError = agyError == .executableNotFound ? nil : agyError
        }

        if let nextSnapshot {
            self.snapshot = nextSnapshot
            snapshotOrigin = .live
            if !(await persistence.save(snapshot: nextSnapshot)) {
                persistenceWarning = true
            }
            await startNewWeeks(in: nextSnapshot, now: now)
        }
    }

    private func persistSettings() async {
        let settings = PersistedSettings(
            executablePath: executablePath,
            antigravityExecutablePath: antigravityExecutablePath,
            hiddenMenuBarProviders: hiddenMenuBarProviders,
            startsIdleWindows: startsIdleWindows
        )
        if !(await persistence.save(settings: settings)) {
            persistenceWarning = true
        }
    }

    // Sends one hello per provider whose account has just moved into a new week and has not used it yet. One provider answers one hello,
    // so a cooldown keeps several accounts that roll together from asking for several, and OMP decides which account spends it.
    private func startNewWeeks(in snapshot: UsageSnapshot, now: Date) async {
        guard startsIdleWindows else { return }
        let configuration = CLIConfiguration(executablePath: executablePath)
        for usage in snapshot.providerUsage(now: now) {
            guard usage.provider.lowercased() != ProviderRegistry.antigravityID else { continue }
            guard let detail = snapshot.providerDetail(of: usage.provider, now: now) else { continue }
            var rolledOver = false
            for account in detail.accounts {
                let key = weekKey(provider: usage.provider, account: account)
                if account.startsNewWeek(after: weeklyResets[key]) {
                    rolledOver = true
                }
                if let reset = account.weeklyWindow?.resetsAt {
                    weeklyResets[key] = reset
                }
            }
            guard rolledOver else { continue }
            if let last = helloAttempts[usage.provider], now.timeIntervalSince(last) < Self.helloRetryInterval { continue }
            helloAttempts[usage.provider] = now
            try? await helloSender(usage.provider, configuration)
        }
    }

    // Remembers the weekly cycle each account is in, so the next refresh can tell a new week from the same one.
    private func recordWeeklyResets(in snapshot: UsageSnapshot, now: Date) {
        for usage in snapshot.providerUsage(now: now) {
            guard let detail = snapshot.providerDetail(of: usage.provider, now: now) else { continue }
            for account in detail.accounts {
                guard let reset = account.weeklyWindow?.resetsAt else { continue }
                weeklyResets[weekKey(provider: usage.provider, account: account)] = reset
            }
        }
    }

    private func weekKey(provider: String, account: AccountDetail) -> String {
        "\(provider)|\(account.report.stableSortComponents.joined(separator: "|"))"
    }

    // Long enough for a cached report to settle after the hello; one hello per provider is enough for any week.
    private static let helloRetryInterval: TimeInterval = 30 * 60

    private func reloadLogosIfChanged() {
        if logoLibrary.reloadIfChanged() {
            logos = logoLibrary.catalog
        }
    }

    private static func normalizedPath(_ path: String?) -> String? {
        guard let path else { return nil }
        let value = path.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }
}
