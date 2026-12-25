import Foundation
import notify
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

    enum SavedFile {
        case settings
        case snapshot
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
    // What could not be written last time. The notice goes away once it can.
    private(set) var unsaved: Set<SavedFile> = []
    var persistenceWarning: Bool { !unsaved.isEmpty }
    private(set) var executablePath: String?
    private(set) var antigravityExecutablePath: String?
    private(set) var hiddenMenuBarProviders: Set<String> = []
    // Whether a refresh that finds a window OMP has not started sends the hello that starts it.
    private(set) var startsIdleWindows = false
    private(set) var menuBarStyle = MenuBarStyle.full
    // What the user wants to be notified about.
    private(set) var alertKinds: Set<UsageAlertKind> = []
    // The user turned an alert on, and macOS does not let Quotablet show it.
    private(set) var alertsAreBlocked = false
    // What OMP recorded of each provider whose trend was opened, by provider id.
    private(set) var histories: [String: HistoryState] = [:]
    // The saved reset the user is about to use. One account at a time.
    private(set) var resetStage: ResetStage?
    // The sign-ins that are open in a terminal, by provider id.
    private(set) var pendingSignIns: [String: PendingSignIn] = [:]
    private(set) var signInFailure: SignInFailure?
    private(set) var lastHello: HelloResult?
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
    // The commands behind the trend, the saved resets and the sign-in. A test replaces them; the app runs OMP or the Antigravity CLI.
    @ObservationIgnored var historyLoader: @Sendable (String, CLIConfiguration) async throws -> UsageHistory = { provider, configuration in
        try await OMPClient().history(provider: provider, configuration: configuration)
    }
    @ObservationIgnored var savedResetLoader: @Sendable (String, CLIConfiguration) async throws -> [SavedResetLogin] = { provider, configuration in
        try await OMPClient().savedResets(provider: provider, configuration: configuration)
    }
    @ObservationIgnored var resetSpender: @Sendable (String, CLIConfiguration) async throws -> Void = { target, configuration in
        try await OMPClient().spendReset(target, configuration: configuration)
    }
    @ObservationIgnored var signInOpener: @MainActor (SignInCommand) -> Bool = { $0.open() }
    // The providers whose sign-in scripts are listened to. One registration serves every later sign-in of the same provider.
    @ObservationIgnored private var heardProviders: Set<String> = []
    @ObservationIgnored var alertDelivery: any AlertDelivery = SilentAlertDelivery()
    @ObservationIgnored private var alertTracker = UsageAlertTracker()
    // The last hello sent for each provider, so a cached report cannot ask for another one straight away.
    @ObservationIgnored private var helloAttempts: [String: Date] = [:]
    // The hellos under way. A refresh does not wait for them, because each can take a minute.
    @ObservationIgnored private(set) var helloTask: Task<Void, Never>?
    // The weekly reset time last seen for each account, so a refresh can tell a new week from the same one.
    @ObservationIgnored private var weeklyResets: [Int: Date] = [:]
    @ObservationIgnored private var weeklyAccounts = AccountMemory()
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
        let age = collectionStatus(now: now).spoken(now: now)
        let providers = snapshot?.providerUsage(now: now) ?? []
        let shown = shownInMenuBar(providers)
        guard !shown.isEmpty else {
            // Every provider hidden leaves the plain symbol, the same as no provider, so the speech tells the two apart.
            let reason = providers.isEmpty ? "No quota is available for the menu bar." : "Every provider is hidden from the menu bar."
            return "Quotablet. \(reason) \(age)"
        }
        let lead = menuBarStyle == .summary ? shown.map(\.readiness).reduce(.none, +).phrase.map { "\($0). " } ?? "" : ""
        return "\(lead)\(shown.menuBarSentence(now: now)). \(age)"
    }

    private func shownInMenuBar(_ providers: [ProviderUsage]) -> [ProviderUsage] {
        providers.filter { !hiddenMenuBarProviders.contains($0.provider) }
    }

    // What the header says about the data on screen, or a provider's page about that provider's.
    func collectionStatus(of provider: String? = nil, now: Date) -> CollectionStatus {
        let hasFailed = lastError != nil || antigravityError != nil
        // An answer without accounts leaves nothing to date once a refresh has failed.
        guard let snapshot, let snapshotOrigin, !snapshot.isEmpty || !hasFailed else {
            return .noSnapshot(isRefreshing ? .refreshing : hasFailed ? .failed : .idle)
        }
        return CollectionStatus(
            snapshot, origin: snapshotOrigin, isRefreshing: isRefreshing, ompFailed: lastError != nil, antigravityFailed: antigravityError != nil,
            provider: provider, now: now
        )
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
        menuBarStyle = stored.settings.menuBarStyle
        alertKinds = stored.settings.alertKinds
        reloadLogosIfChanged()
        snapshot = stored.snapshot
        snapshotOrigin = stored.snapshot == nil ? nil : .cached
        if let snapshot = stored.snapshot {
            recordWeeklyResets(in: snapshot, now: presentationDate)
            // Read as of when it was saved, so what was already true then raises no alert now.
            alertTracker.prime(with: snapshot, now: snapshot.generatedAt)
        }
        // macOS can hold its answer until the user replies to a prompt, so the first refresh does not wait for it.
        if !alertKinds.isEmpty { Task { await checkAlertPermission() } }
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
            let task = Task.detached(priority: .utility) { [weak self] () -> RefreshOutcome in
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
                    let omp = await ompResult
                    await self?.showEarly(omp, for: id)
                    return RefreshOutcome(omp: omp, antigravity: await agyResult)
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

    func setMenuBarStyle(_ style: MenuBarStyle) async {
        guard !isShuttingDown, style != menuBarStyle else { return }
        menuBarStyle = style
        await persistSettings()
    }

    // Turns one kind of alert on or off. Turning one on asks macOS for permission the first time.
    func setAlert(_ kind: UsageAlertKind, isOn: Bool) async {
        guard !isShuttingDown, alertKinds.contains(kind) != isOn else { return }
        if isOn { alertKinds.insert(kind) } else { alertKinds.remove(kind) }
        await persistSettings()
        if isOn {
            await checkAlertPermission()
        } else if alertKinds.isEmpty {
            alertsAreBlocked = false
        }
    }

    func turnOffAlerts() async {
        guard !isShuttingDown, !alertKinds.isEmpty else { return }
        alertKinds = []
        alertsAreBlocked = false
        await persistSettings()
    }

    // The user comes back to the panel from a terminal or from System Settings, so what they may have done there is looked up.
    func panelOpened() async {
        if !pendingSignIns.isEmpty { Task { await refresh() } }
        await checkAlertPermission()
    }

    // The user can turn every alert off while macOS still asks. macOS prompts only the first time, so asking again says what holds now.
    private func checkAlertPermission() async {
        guard !alertKinds.isEmpty else { return }
        let isAllowed = await alertDelivery.authorize()
        alertsAreBlocked = !isAllowed && !alertKinds.isEmpty
    }

    // Loads what OMP recorded of a provider, unless a recent load already has it.
    func loadHistory(of provider: String) async {
        guard !isShuttingDown, ProviderRegistry.tool(for: provider) == .omp else { return }
        switch histories[provider] {
        case .loading?: return
        case .loaded(let history)? where Date().timeIntervalSince(history.loadedAt) < Self.historyLifetime: return
        default: break
        }
        let last = histories[provider]?.history
        histories[provider] = .loading(last: last)
        do {
            histories[provider] = .loaded(try await historyLoader(provider, CLIConfiguration(executablePath: executablePath)))
        } catch {
            histories[provider] = .failed(message: error.localizedDescription, last: last)
        }
    }

    // Opens the account's sign-in in a terminal window. One is enough: while it is open, `settleSignIn` asks whether it is done.
    func signIn(to provider: String) {
        guard !isShuttingDown, pendingSignIns[provider] == nil else { return }
        signInFailure = nil
        do {
            let command = try SignInCommand(
                provider: provider,
                omp: CLIConfiguration(executablePath: executablePath),
                antigravity: CLIConfiguration(executablePath: antigravityExecutablePath)
            )
            guard let command else {
                signInFailure = SignInFailure(provider: provider, reason: "Quotablet passes only plain provider names to a terminal.", command: nil)
                return
            }
            guard signInOpener(command) else {
                signInFailure = SignInFailure(provider: provider, reason: "No terminal opened.", command: command)
                return
            }
            pendingSignIns[provider] = PendingSignIn(signedOut: snapshot?.signedOutCount(of: provider) ?? 0)
            listenForEnd(of: command)
        } catch {
            signInFailure = SignInFailure(provider: provider, reason: error.localizedDescription, command: nil, isToolMissing: true)
        }
    }

    private func listenForEnd(of command: SignInCommand) {
        let provider = command.provider
        guard heardProviders.insert(provider).inserted else { return }
        var token: Int32 = 0
        notify_register_dispatch(command.endedNotification, &token, .main) { [weak self] _ in
            guard let self else { return }
            Task { await self.settleSignIn(to: provider) }
        }
    }

    // The sign-in is over, so the next report settles it: either the account is back, or its button opens a terminal again.
    func settleSignIn(to provider: String) async {
        // A refresh already under way can have read the account before the sign-in ended, so it does not count.
        if isRefreshing { await refresh() }
        guard pendingSignIns[provider] != nil else { return }
        pendingSignIns[provider]?.isOver = true
        await refresh()
    }

    // Asks OMP which saved reset the account could use. Nothing is spent until `spendOfferedReset`.
    func requestReset(for account: AccountDetail, of detail: ProviderDetail) async {
        guard !isShuttingDown, resetStage == nil else { return }
        let request = ResetRequest(account: account, of: detail)
        resetStage = .looking(request)
        let stage: ResetStage
        do {
            let logins = try await savedResetLoader(request.provider, CLIConfiguration(executablePath: executablePath))
            guard let login = request.login(among: logins) else {
                throw SavedResetError.refused("OMP lists no login that clearly matches \(request.accountName). No reset was used.")
            }
            stage = .offered(request.knowing(login), try login.offer.get())
        } catch SavedResetError.refused(let message) {
            stage = .finished(request, message: message, isBack: false)
        } catch OMPClientError.timedOut {
            stage = .finished(request, message: "OMP did not answer in time. No reset was used.", isBack: false)
        } catch {
            stage = .finished(request, message: "\(error.localizedDescription) No reset was used.", isBack: false)
        }
        // The user can leave while OMP looks.
        guard resetStage == .looking(request) else { return }
        resetStage = stage
        // A report that came in meanwhile can show the account ready.
        if let snapshot { updateReset(from: snapshot) }
    }

    // Spends the reset on offer. The stage moves on before the first await, so a second click finds nothing to spend.
    func spendOfferedReset() async {
        guard !isShuttingDown, case .offered(let request, let offer)? = resetStage else { return }
        resetStage = .spending(request)
        do {
            try await resetSpender(offer.target, CLIConfiguration(executablePath: executablePath))
            resetStage = .finished(request, message: "\(request.accountName) was reset.", isBack: true)
        } catch SavedResetError.refused(let message) {
            resetStage = .finished(request, message: message, isBack: false)
        } catch let error as OMPClientError where error.isBeforeLaunch {
            resetStage = .finished(request, message: "\(error.localizedDescription) No reset was used.", isBack: false)
        } catch {
            // OMP may have spent it before the error, so the text makes no claim either way and asks for a look first.
            let cause = error as? OMPClientError == .timedOut ? "OMP did not answer in time, so this reset" : "\(error.localizedDescription) This reset"
            resetStage = .finished(
                request, message: "\(cause) may already be used. Check \(request.accountName) before you use another.", isBack: false
            )
        }
        // A refresh already under way can have read the account before the reset, so it does not count.
        if isRefreshing { await refresh() }
        await refresh()
    }

    // Closes the reset card. A spend in progress stays, because it can no longer be called off.
    func dismissReset() {
        if case .spending? = resetStage { return }
        resetStage = nil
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
            // The user chose the same file again, which can be back by now.
            guard requested != currentPaths else { return await refresh() }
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
            // A sign-in that failed did so with the tool at the old path.
            signInFailure = nil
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
        helloTask?.cancel()

        let task = Task { @MainActor [persistence, helloTask] in
            if let clockTask { await clockTask.value }
            if let scheduledTask { await scheduledTask.value }
            if let activeTask { _ = await activeTask.value }
            if let helloTask { await helloTask.value }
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
                lastError = nil
                antigravityError = nil
                await publish(snapshot, from: [.omp, .antigravity], now: now)
            case .failure(let error):
                guard error != .cancelled else { return }
                lastError = error
            }
            return
        }

        if case .failure(.cancelled) = outcome.omp { return }
        if case .failure(.cancelled) = antigravity { return }

        let nextSnapshot: UsageSnapshot?
        let answered: Set<UsageTool>
        switch (outcome.omp, antigravity) {
        case (.success(let ompSnapshot), .success(let agySnapshot)):
            nextSnapshot = agySnapshot.isEmpty ? ompSnapshot : UsageSnapshot.merging([ompSnapshot, agySnapshot])
            answered = [.omp, .antigravity]
            lastError = nil
            antigravityError = nil
        case (.success(let ompSnapshot), .failure(let agyError)):
            let cachedAgy = self.snapshot?.filteringProviders(Self.isAntigravity)
            if let cachedAgy, !cachedAgy.isEmpty {
                nextSnapshot = UsageSnapshot.merging([ompSnapshot, cachedAgy])
            } else {
                nextSnapshot = ompSnapshot
            }
            answered = [.omp]
            lastError = nil
            antigravityError = Self.reported(agyError, beside: nextSnapshot)
        case (.failure(let ompError), .success(let agySnapshot)):
            let cachedOMP = self.snapshot?.filteringProviders { !Self.isAntigravity($0) }
            if let cachedOMP, !cachedOMP.isEmpty {
                nextSnapshot = agySnapshot.isEmpty ? cachedOMP : UsageSnapshot.merging([cachedOMP, agySnapshot])
            } else {
                nextSnapshot = agySnapshot
            }
            answered = [.antigravity]
            lastError = Self.reported(ompError, beside: nextSnapshot)
            antigravityError = nil
        case (.failure(let ompError), .failure(let agyError)):
            nextSnapshot = nil
            answered = []
            lastError = Self.reported(ompError, beside: snapshot)
            antigravityError = Self.reported(agyError, beside: snapshot)
        }

        if let nextSnapshot { await publish(nextSnapshot, from: answered, now: now) }
    }

    nonisolated private static func isAntigravity(_ provider: String) -> Bool { ProviderRegistry.tool(for: provider) == .antigravity }

    // A missing OMP is no error for someone who only uses Antigravity: the panel has accounts to show, and none of them came from OMP.
    private static func reported(_ error: OMPClientError, beside snapshot: UsageSnapshot?) -> OMPClientError? {
        guard error == .executableNotFound, let snapshot, !snapshot.isEmpty else { return error }
        return snapshot.filteringProviders { !isAntigravity($0) }.isEmpty ? nil : error
    }

    // Most people never had the Antigravity CLI, so its absence is an error only once one of its accounts is on the panel.
    private static func reported(_ error: AntigravityClientError, beside snapshot: UsageSnapshot?) -> AntigravityClientError? {
        guard error == .executableNotFound else { return error }
        return snapshot?.filteringProviders(isAntigravity).isEmpty == false ? error : nil
    }

    // What every refresh that brought data does once. A tool that did not answer has its last reports in the snapshot, and those settle nothing.
    private func publish(_ snapshot: UsageSnapshot, from tools: Set<UsageTool>, now: Date) async {
        // Numbered before anything names an account, so the panel, the alerts and the saved file agree.
        let snapshot = snapshot.numbered(after: self.snapshot)
        show(snapshot)
        func hasAnswer(about provider: String) -> Bool { tools.contains(ProviderRegistry.tool(for: provider)) }
        // The message is about one click, and the data on screen is newer than it.
        if let signInFailure, hasAnswer(about: signInFailure.provider) { self.signInFailure = nil }
        // An account that is back needs no terminal any more, and one that is still signed out after its sign-in ended needs a new one.
        pendingSignIns = pendingSignIns.filter { provider, signIn in
            !hasAnswer(about: provider) || (!signIn.isOver && snapshot.signedOutCount(of: provider) >= signIn.signedOut)
        }
        note(.snapshot, didSave: await persistence.save(snapshot: snapshot))
        if unsaved.contains(.settings) { await persistSettings() }
        await raiseAlerts(for: snapshot, now: now)
        startNewWeeks(in: snapshot, now: now)
    }

    private func show(_ snapshot: UsageSnapshot) {
        self.snapshot = snapshot
        snapshotOrigin = .live
        updateReset(from: snapshot)
    }

    // OMP can answer long before the Antigravity CLI does, so its reports show at once beside the last ones of Antigravity. Errors, alerts, hellos and
    // the save wait for `accept`, so each of them still happens once for a refresh.
    private func showEarly(_ omp: Result<UsageSnapshot, OMPClientError>, for id: UUID) {
        guard case .running(let activeID, _) = refreshState, activeID == id, case .success(let fresh) = omp else { return }
        lastError = nil
        presentationDate = Date()
        let old = snapshot?.filteringProviders(Self.isAntigravity)
        show((old.flatMap { $0.isEmpty ? nil : UsageSnapshot.merging([fresh, $0]) } ?? fresh).numbered(after: snapshot))
    }

    // An offer stands on its account being out. Once a report shows it has room, a spend could only waste the reset, and while it is out the card
    // follows the newest reset time.
    private func updateReset(from snapshot: UsageSnapshot) {
        let request: ResetRequest
        switch resetStage {
        case .looking(let asked)?, .offered(let asked, _)?: request = asked
        case .spending?, .finished?, nil: return
        }
        let detail = snapshot.providerDetail(of: request.provider, now: presentationDate)
        let account = detail?.accounts.first { $0.number == request.number }
        // The card names the account by its number. Once OMP does not list it any more, another one can take the number over, and then the card would name one
        // account and spend the reset of the other.
        guard
            let facts = account?.report.facts ?? detail?.problems.first(where: { $0.number == request.number })?.problem.facts, request.isAbout(facts)
        else {
            resetStage = .finished(request, message: "The accounts changed meanwhile. No reset was used.", isBack: false)
            return
        }
        guard case .offered(_, let offer)? = resetStage, let detail, let account else { return }
        switch account.report.availability {
        case .out: resetStage = .offered(ResetRequest(account: account, of: detail, knowing: request.facts), offer)
        case .ready: resetStage = .finished(request, message: "\(request.accountName) is back on its own. No reset was used.", isBack: true)
        // A report without figures takes nothing back of what the last one said.
        case .unknown: break
        }
    }

    // The tracker sees every snapshot, whatever the choices, so turning a kind on never tells old news.
    private func raiseAlerts(for snapshot: UsageSnapshot, now: Date) async {
        let alerts = alertTracker.alerts(for: snapshot, now: now).filter { alertKinds.contains($0.kind) }
        guard !alerts.isEmpty else { return }
        await alertDelivery.deliver(alerts)
    }

    private func persistSettings() async {
        let settings = PersistedSettings(
            executablePath: executablePath,
            antigravityExecutablePath: antigravityExecutablePath,
            hiddenMenuBarProviders: hiddenMenuBarProviders,
            startsIdleWindows: startsIdleWindows,
            menuBarStyle: menuBarStyle,
            alertKinds: alertKinds
        )
        note(.settings, didSave: await persistence.save(settings: settings))
    }

    private func note(_ file: SavedFile, didSave: Bool) {
        if didSave { unsaved.remove(file) } else { unsaved.insert(file) }
    }

    // Sends one hello per provider whose account has just moved into a new week and has not used it yet. One provider answers one hello,
    // so a cooldown keeps several accounts that roll together from asking for several, and OMP decides which account spends it.
    private func startNewWeeks(in snapshot: UsageSnapshot, now: Date) {
        guard startsIdleWindows else { return }
        let keys = weeklyAccounts.keys(for: snapshot)
        var due: [String] = []
        for usage in snapshot.providerUsage(now: now) {
            guard ProviderRegistry.tool(for: usage.provider) == .omp else { continue }
            guard let detail = snapshot.providerDetail(of: usage.provider, now: now) else { continue }
            var rolledOver = false
            for account in detail.accounts {
                guard let key = keys[account.report.id] else { continue }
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
            due.append(usage.provider)
        }
        guard !due.isEmpty else { return }
        let configuration = CLIConfiguration(executablePath: executablePath)
        helloTask = Task {
            for provider in due where !isShuttingDown {
                do {
                    try await helloSender(provider, configuration)
                    lastHello = HelloResult(provider: provider, at: now, hasFailed: false)
                } catch {
                    lastHello = HelloResult(provider: provider, at: now, hasFailed: true)
                }
            }
        }
    }

    // Remembers the weekly cycle each account is in, so the next refresh can tell a new week from the same one.
    private func recordWeeklyResets(in snapshot: UsageSnapshot, now: Date) {
        let keys = weeklyAccounts.keys(for: snapshot)
        for account in snapshot.providerDetails(now: now).flatMap(\.accounts) {
            guard let key = keys[account.report.id], let reset = account.weeklyWindow?.resetsAt else { continue }
            weeklyResets[key] = reset
        }
    }

    // Long enough for a cached report to settle after the hello; one hello per provider is enough for any week.
    private static let helloRetryInterval: TimeInterval = 30 * 60

    // OMP records one reading an hour, so a history stays good for a while.
    private static let historyLifetime: TimeInterval = 10 * 60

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
