import Foundation
import XCTest

@MainActor
final class PanelMessageTests: XCTestCase {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent("QuotabletTests-\(UUID().uuidString)", isDirectory: true)

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
    }

    func testAToolThatFailsBesideItsAccountsIsOneNoticeWithWhatToDo() async {
        let omp: [(OMPClientError, PanelMessage)] = [
            (.executableNotFound, message(
                .tool(.omp), "OMP not found", "It is no longer in the folders Quotablet searches, so these are its last figures.", [.choose(.omp), .lookAgain]
            )),
            (.configuredExecutableUnavailable, message(
                .tool(.omp), "OMP is not where you chose it", "Nothing can run at that path, so these are its last figures.", [.choose(.omp), .find(.omp)]
            )),
            (.timedOut, message(.tool(.omp), "OMP did not answer", "OMP did not finish within 30 seconds, so these are its last figures.", [.tryAgain])),
            (.commandFailed(3), message(.tool(.omp), "OMP did not answer", "OMP exited with status 3, so these are its last figures.", [.tryAgain]))
        ]
        for (error, expected) in omp {
            let store = await store(omp: [.success(accounts("anthropic")), .failure(error)], antigravity: [.success(accounts("antigravity")), .success(accounts("antigravity"))])
            XCTAssertEqual(store.notices, [expected])
            XCTAssertNil(store.emptyPage)
        }

        let antigravity: [(AntigravityClientError, PanelMessage)] = [
            (.executableNotFound, message(
                .tool(.antigravity), "Antigravity CLI not found", "It is no longer in the folders Quotablet searches, so these are its last figures.",
                [.choose(.antigravity), .lookAgain]
            )),
            (.configuredExecutableUnavailable, message(
                .tool(.antigravity), "Antigravity CLI is not where you chose it", "Nothing can run at that path, so these are its last figures.",
                [.choose(.antigravity), .find(.antigravity)]
            )),
            (.timedOut, message(
                .tool(.antigravity), "Antigravity CLI did not answer", "Antigravity CLI did not finish within 30 seconds, so these are its last figures.", [.tryAgain]
            ))
        ]
        for (error, expected) in antigravity {
            let store = await store(omp: [.success(accounts("anthropic")), .success(accounts("anthropic"))], antigravity: [.success(accounts("antigravity")), .failure(error)])
            XCTAssertEqual(store.notices, [expected])
        }
    }

    func testAToolThatNeverAnsweredHasNoLastFigures() async {
        let withoutOMP = await store(omp: [.failure(.timedOut)], antigravity: [.success(accounts("antigravity"))])
        let withoutAntigravity = await store(omp: [.success(accounts("anthropic"))], antigravity: [.failure(.timedOut)])

        XCTAssertEqual(withoutOMP.notices.map(\.detail), ["OMP did not finish within 30 seconds, so its accounts are missing."])
        XCTAssertEqual(withoutAntigravity.notices.map(\.detail), ["Antigravity CLI did not finish within 30 seconds, so its accounts are missing."])
    }

    func testTheResultOfAClickLeadsAndEveryCauseIsListedOnce() async throws {
        let store = await store(omp: [.success(accounts("anthropic")), .failure(.timedOut)], antigravity: [.success(accounts("antigravity")), .failure(.timedOut)])
        XCTAssertEqual(store.notices.map(\.id), [.tool(.omp), .tool(.antigravity)])

        store.signInOpener = { _ in false }
        await store.setCLIPath("/bin/sh")
        store.signIn(to: "openai-codex")
        await store.setAlert(.back, isOn: true)
        // A folder in the place of settings.json keeps the file from being replaced.
        let settings = directory.appendingPathComponent("settings.json")
        try? FileManager.default.removeItem(at: settings)
        try FileManager.default.createDirectory(at: settings.appendingPathComponent("in the way"), withIntermediateDirectories: true)
        await store.setMenuBarStyle(.summary)

        XCTAssertEqual(store.notices.map(\.id), [.signIn, .tool(.omp), .tool(.antigravity), .notifications, .saving])
        XCTAssertEqual(store.notices[0].title, "The sign-in did not open")
        XCTAssertEqual(store.notices[0].detail, "Run sh login openai-codex in a terminal instead.")
        XCTAssertEqual(store.notices[0].actions, [.copy("/bin/sh login openai-codex")])
        XCTAssertEqual(store.notices[0].spoken, "The sign-in did not open. Run sh login openai-codex in a terminal instead.")
        XCTAssertEqual(store.notices[3].actions, [.openNotificationSettings, .turnOffNotifications])
        XCTAssertEqual(store.notices[4].actions, [])

        // Nothing can open without the tool. Then the one notice about the tool says so, because it has the buttons that help.
        await store.setCLIPath("/missing/omp")
        store.signIn(to: "openai-codex")
        XCTAssertEqual(store.notices.map(\.id), [.tool(.omp), .tool(.antigravity), .notifications, .saving])
        XCTAssertEqual(store.notices.first, message(
            .tool(.omp), "OMP is not where you chose it", "Nothing can run at that path, so the sign-in did not open.", [.choose(.omp), .find(.omp)]
        ))
        await store.setAntigravityCLIPath("/missing/agy")
        store.signIn(to: "antigravity")
        XCTAssertEqual(store.notices.map(\.id), [.tool(.antigravity), .tool(.omp), .notifications, .saving])
        XCTAssertEqual(store.notices.first, message(
            .tool(.antigravity), "Antigravity CLI is not where you chose it", "Nothing can run at that path, so the sign-in did not open.",
            [.choose(.antigravity), .find(.antigravity)]
        ))

        // A provider's name that a terminal could take for something else has no command and misses no tool.
        store.signIn(to: "--all")
        XCTAssertEqual(store.notices.first?.detail, "Quotablet passes only plain provider names to a terminal.")
        XCTAssertEqual(store.notices.first?.actions, [])
    }

    func testWithoutAccountsThePageSaysWhyAndNoNoticeRepeatsIt() async {
        let nothing = UsageSnapshot(generatedAt: Date(), reportDrafts: [])
        let causes: [(Result<UsageSnapshot, OMPClientError>, PanelMessage)] = [
            (.failure(.executableNotFound), message(
                .tool(.omp), symbol: "terminal", "OMP not found",
                "Quotablet reads your accounts through the omp command. It looked in ~/.local/bin, Homebrew's folders and the system folders.",
                [.choose(.omp), .lookAgain, .choose(.antigravity)]
            )),
            (.failure(.timedOut), message(
                .tool(.omp), symbol: "exclamationmark.triangle", "OMP did not answer", "OMP did not finish within 30 seconds. Quotablet tries again every 5 minutes.",
                [.tryAgain, .choose(.omp)]
            )),
            (.success(nothing), message(
                .noAccounts, symbol: "person.crop.circle.badge.plus", "No accounts yet", "Sign in to an account with OMP or the Antigravity CLI, then refresh.",
                [.refresh]
            ))
        ]
        for (outcome, expected) in causes {
            let store = await store(omp: [outcome], antigravity: [.failure(.executableNotFound)])
            XCTAssertEqual(store.emptyPage, expected)
            XCTAssertEqual(store.notices, [])
        }

        let moved = await store(omp: [.failure(.configuredExecutableUnavailable)], antigravity: [.failure(.executableNotFound)], path: "/missing/omp")
        XCTAssertEqual(moved.emptyPage, message(.tool(.omp), symbol: "terminal", "OMP is not where you chose it", "/missing/omp", [.find(.omp), .choose(.omp)]))
        let onlyAntigravityFails = await store(omp: [.success(nothing)], antigravity: [.failure(.timedOut)])
        XCTAssertEqual(onlyAntigravityFails.emptyPage?.title, "Antigravity CLI did not answer")
        XCTAssertEqual(onlyAntigravityFails.emptyPage?.actions, [.tryAgain, .choose(.antigravity)])
    }

    func testThePageWaitsThenLoadsThenGivesWayToTheAccounts() async throws {
        let answer = AsyncStream<UsageSnapshot>.makeStream()
        let store = UsageStore(persistence: AppPersistence(directoryURL: directory)) { _ in
            for await snapshot in answer.stream { return snapshot }
            throw OMPClientError.cancelled
        }
        XCTAssertEqual(store.emptyPage?.id, .waiting)

        let refresh = Task { await store.refresh() }
        while !store.isRefreshing { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(store.emptyPage?.id, .loading)
        XCTAssertNil(store.emptyPage?.symbol)
        answer.continuation.yield(accounts("anthropic"))
        await refresh.value
        XCTAssertNil(store.emptyPage)
        XCTAssertTrue(store.hasAccounts)
    }

    func testAnAnswerWithoutAccountsIsDatedUntilARefreshFails() async {
        let nothing = UsageSnapshot(generatedAt: Date(), reportDrafts: [])
        let answered = await store(omp: [.success(nothing)], antigravity: [.failure(.executableNotFound)])
        let failed = await store(omp: [.success(nothing), .failure(.timedOut)], antigravity: [.failure(.executableNotFound)])

        XCTAssertEqual(answered.collectionStatus(now: Date()).text(now: Date()), "Updated just now")
        XCTAssertEqual(failed.collectionStatus(now: Date()).text(now: Date()), "Refresh failed")
        XCTAssertEqual(failed.emptyPage?.title, "OMP did not answer")
    }

    func testTheHeaderLineCountsTheNoticesUnlessItSaysItselfWhatTheOneIsAbout() {
        func notices(_ topics: PanelMessage.Topic...) -> [PanelMessage] { topics.map { message($0, "", "", []) } }
        let lines = ["60% used · updated 3m ago", "60% used"]

        XCTAssertEqual(HeaderStatusLine.wordings(lines, refresh: .idle, notices: []), lines)
        XCTAssertEqual(
            HeaderStatusLine.wordings(lines, refresh: .idle, notices: notices(.saving, .notifications, .signIn)),
            ["60% used · updated 3m ago · 3 notices", "60% used · 3 notices"] + lines
        )
        // Nothing else in the line says that there is something to open.
        for topic in [.signIn, .saving, .notifications, .tool(.antigravity)] as [PanelMessage.Topic] {
            XCTAssertEqual(HeaderStatusLine.wordings(lines, refresh: .idle, notices: notices(topic)).first, "60% used · updated 3m ago · 1 notice")
        }
        // A failed refresh stands in the line itself. While the next one runs the line has other things to say.
        XCTAssertEqual(HeaderStatusLine.wordings(["Refresh failed"], refresh: .failed, notices: notices(.tool(.omp))), ["Refresh failed"])
        XCTAssertEqual(HeaderStatusLine.wordings(lines, refresh: .refreshing, notices: notices(.tool(.omp))).first, "60% used · updated 3m ago · 1 notice")
        XCTAssertEqual(HeaderStatusLine.wordings(["Refresh failed"], refresh: .failed, notices: notices(.saving)).first, "Refresh failed · 1 notice")
        XCTAssertEqual(HeaderStatusLine.wordings(["Refresh failed"], refresh: .failed, notices: notices(.tool(.omp), .saving)).first, "Refresh failed · 2 notices")
    }

    func testTheNoticeAboutSavingNamesWhatWasNotSaved() async throws {
        let store = await store(omp: [.success(accounts("anthropic"))], antigravity: [.failure(.executableNotFound)])
        XCTAssertEqual(store.notices, [])
        // A folder in the place of a file keeps the file from being replaced.
        func block(_ name: String) throws {
            let file = directory.appendingPathComponent(name)
            try? FileManager.default.removeItem(at: file)
            try FileManager.default.createDirectory(at: file.appendingPathComponent("in the way"), withIntermediateDirectories: true)
        }

        try block("usage-snapshot.json")
        await store.refresh()
        XCTAssertEqual(store.notices.map(\.spoken), ["Usage is not being saved. The last usage could not be saved on this Mac."])

        try block("settings.json")
        await store.setMenuBarStyle(.summary)
        XCTAssertEqual(store.notices.map(\.spoken), ["Nothing is being saved. Settings and the last usage could not be saved on this Mac."])

        try FileManager.default.removeItem(at: directory.appendingPathComponent("usage-snapshot.json"))
        await store.refresh()
        XCTAssertEqual(store.notices.map(\.spoken), ["Settings are not being saved. The last change to them could not be saved on this Mac."])
    }

    func testEveryButtonOfANoticeHasANameOfItsOwnForAVoice() async {
        let store = await store(omp: [.success(accounts("anthropic")), .failure(.configuredExecutableUnavailable)], antigravity: [
            .success(accounts("antigravity")), .failure(.configuredExecutableUnavailable)
        ])
        let actions = store.notices.flatMap(\.actions)

        XCTAssertEqual(actions.map(\.title), ["Choose OMP…", "Use Automatic Discovery", "Choose Antigravity CLI…", "Use Automatic Discovery"])
        XCTAssertEqual(actions.map(\.spokenTitle), [
            "Choose OMP…", "Use Automatic Discovery for OMP", "Choose Antigravity CLI…", "Use Automatic Discovery for Antigravity CLI"
        ])
    }

    func testTheMenuSaysWhereAToolComesFromAndWhenItIsMissing() async {
        let store = await store(omp: [.success(accounts("anthropic"))], antigravity: [.failure(.executableNotFound)])

        await store.setCLIPath("/bin/sh")
        await store.setAntigravityCLIPath("/missing/agy")
        XCTAssertEqual(store.source(of: .omp), "OMP: chosen by you")
        XCTAssertEqual(store.source(of: .antigravity), "Antigravity CLI: not found")

        await store.setCLIPath("/missing/omp")
        await store.setAntigravityCLIPath("/bin/sh")
        XCTAssertEqual(store.source(of: .omp), "OMP: not found")
        XCTAssertEqual(store.source(of: .antigravity), "Antigravity CLI: chosen by you")
    }

    func testOnlyTheButtonsThatAskAgainWaitForARefresh() {
        let actions: [PanelAction] = [
            .tryAgain, .lookAgain, .refresh, .choose(.omp), .choose(.antigravity), .find(.omp), .find(.antigravity), .copy("omp login"), .openNotificationSettings,
            .turnOffNotifications
        ]

        XCTAssertEqual(actions.filter(\.isRefresh), [.tryAgain, .lookAgain, .refresh])
    }

    private func message(
        _ id: PanelMessage.Topic, symbol: String = "exclamationmark.triangle.fill", _ title: String, _ detail: String, _ actions: [PanelAction]
    ) -> PanelMessage {
        PanelMessage(id: id, symbol: symbol, title: title, detail: detail, actions: actions)
    }

    private func accounts(_ provider: String) -> UsageSnapshot {
        UsageSnapshot(generatedAt: Date(), reportDrafts: [
            Fixture.report(provider, "acct-1", fetchedAt: Date(), [Fixture.quota(provider, "\(provider):7d", "7 Day", used: 40, window: ("7 Day", 168))])
        ])
    }

    // A store that has refreshed once for each of OMP's outcomes. macOS shows none of its alerts.
    private func store(
        omp: [Result<UsageSnapshot, OMPClientError>], antigravity: [Result<UsageSnapshot, AntigravityClientError>], path: String? = nil
    ) async -> UsageStore {
        let ompOutcomes = Outcomes(omp), antigravityOutcomes = Outcomes(antigravity)
        let store = UsageStore(
            persistence: AppPersistence(directoryURL: directory),
            fetcher: { _ in try await ompOutcomes.next() }, antigravityFetcher: { _ in try await antigravityOutcomes.next() }
        )
        // This refreshes too, also when the path stays the same.
        await store.setCLIPath(path)
        for _ in omp.dropFirst() { await store.refresh() }
        return store
    }
}

// The answers of a tool, one after another. The last one stands.
private actor Outcomes<Failure: Error> {
    private var rest: [Result<UsageSnapshot, Failure>]

    init(_ outcomes: [Result<UsageSnapshot, Failure>]) { rest = outcomes }

    func next() throws -> UsageSnapshot {
        try (rest.count > 1 ? rest.removeFirst() : rest[0]).get()
    }
}
