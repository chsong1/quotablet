import Foundation
import XCTest

@MainActor
final class UsageStoreTests: XCTestCase {
    func testFailureRetainsCachedSnapshotAndEmptySuccessReplacesIt() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("QuotabletTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let persistence = AppPersistence(directoryURL: directory)
        let cached = sampleSnapshot(accountID: "acct-cached")
        let savedSnapshot = await persistence.save(snapshot: cached)
        let savedSettings = await persistence.save(settings: PersistedSettings(executablePath: nil))
        XCTAssertTrue(savedSnapshot)
        XCTAssertTrue(savedSettings)
        let directoryMode = try FileManager.default.attributesOfItem(atPath: directory.path)[.posixPermissions] as? NSNumber
        let snapshotMode = try FileManager.default.attributesOfItem(atPath: directory.appendingPathComponent("usage-snapshot.json").path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(directoryMode?.intValue, 0o700)
        XCTAssertEqual(snapshotMode?.intValue, 0o600)

        let empty = UsageSnapshot(generatedAt: Date(timeIntervalSince1970: 1_800_000_100), reportDrafts: [])
        let fetcher = SequencedFetcher([.failure(.timedOut), .success(empty)])
        let store = UsageStore(persistence: persistence) { configuration in
            try await fetcher.fetch(configuration)
        }

        await store.start()
        XCTAssertEqual(store.snapshot, cached)
        XCTAssertEqual(store.snapshotOrigin, .cached)
        XCTAssertEqual(store.lastError, .timedOut)

        await store.refresh()
        XCTAssertEqual(store.snapshot, empty)
        XCTAssertEqual(store.snapshotOrigin, .live)
        XCTAssertNil(store.lastError)

        await store.shutdown()
    }

    func testConcurrentRefreshRequestsShareOneFetchAndPublishItsResult() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("QuotabletTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let persistence = AppPersistence(directoryURL: directory)
        let expected = sampleSnapshot(accountID: "acct-single-flight")
        let fetcher = GatedFetcher(result: expected)
        let store = UsageStore(persistence: persistence) { configuration in
            try await fetcher.fetch(configuration)
        }

        let first = Task { await store.refresh() }
        await fetcher.waitForFirstCall()
        let second = Task { await store.refresh() }
        try await Task.sleep(for: .milliseconds(50))
        let callsWhileFirstRequestIsBlocked = await fetcher.callCount()
        XCTAssertEqual(callsWhileFirstRequestIsBlocked, 1)

        await fetcher.releaseFirstCall()
        await first.value
        await second.value
        let completedCallCount = await fetcher.callCount()
        XCTAssertEqual(completedCallCount, 1)
        XCTAssertEqual(store.snapshot, expected)

        await store.shutdown()
    }

    func testNewestCLIChoiceWinsAcrossCancelledRefreshReconfiguration() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("QuotabletTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let persistence = AppPersistence(directoryURL: directory)
        let expected = sampleSnapshot(accountID: "acct-newest")
        let fetcher = ControlledCLIChangeFetcher(result: expected)
        let store = UsageStore(persistence: persistence) { configuration in
            try await fetcher.fetch(configuration)
        }

        let initialRefresh = Task { await store.refresh() }
        await fetcher.waitForFirstCall()
        let firstChoice = Task { await store.setCLIPath("/first-choice") }
        await fetcher.waitForFirstCancellation()
        let newestChoice = Task { await store.setCLIPath("/newest-choice") }
        await newestChoice.value

        await fetcher.cancelFirstCall()
        await firstChoice.value
        await initialRefresh.value

        let usedPaths = await fetcher.paths()
        let callCount = await fetcher.callCount()
        let stored = await persistence.load()
        XCTAssertEqual(store.executablePath, "/newest-choice")
        XCTAssertEqual(stored.settings.executablePath, "/newest-choice")
        XCTAssertEqual(usedPaths, [nil, "/newest-choice"])
        XCTAssertEqual(callCount, 2)
        XCTAssertEqual(store.snapshot, expected)

        await store.shutdown()
    }

    func testShutdownPreventsPendingCLIReconfiguration() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("QuotabletTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let persistence = AppPersistence(directoryURL: directory)
        let fetcher = ControlledCLIChangeFetcher(result: sampleSnapshot(accountID: "acct-shutdown"))
        let store = UsageStore(persistence: persistence) { configuration in
            try await fetcher.fetch(configuration)
        }

        let initialRefresh = Task { await store.refresh() }
        await fetcher.waitForFirstCall()
        let shutdown = Task { await store.shutdown() }
        await fetcher.waitForFirstCancellation()
        await store.setCLIPath("/must-not-reconfigure")
        await fetcher.cancelFirstCall()
        await shutdown.value
        await initialRefresh.value

        let callCount = await fetcher.callCount()
        let stored = await persistence.load()
        XCTAssertNil(store.executablePath)
        XCTAssertNil(stored.settings.executablePath)
        XCTAssertEqual(callCount, 1)
        XCTAssertFalse(store.isRefreshing)
    }

    func testShutdownCancelsScheduledRefreshInProgress() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("QuotabletTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let persistence = AppPersistence(directoryURL: directory)
        let fetcher = ScheduledRefreshCancellationFetcher(result: sampleSnapshot(accountID: "acct-scheduler"))
        let store = UsageStore(persistence: persistence, schedulerInterval: .milliseconds(10)) { configuration in
            try await fetcher.fetch(configuration)
        }

        await store.start()
        await fetcher.waitForSecondCall()
        await store.shutdown()

        let callCount = await fetcher.callCount()
        let cancellationCount = await fetcher.cancellationCount()
        XCTAssertEqual(callCount, 2)
        XCTAssertEqual(cancellationCount, 1)
        XCTAssertFalse(store.isRefreshing)
    }

    func testASettingsFileWithPinnedQuotasStillDecodesAndASaveNoLongerWritesThemBack() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("QuotabletTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let persistence = AppPersistence(directoryURL: directory)
        let settingsURL = directory.appendingPathComponent("settings.json")
        let pinned = #"{"executablePath":"/custom/omp","pinnedQuotas":[{"account":{"provider":"anthropic","accountID":"acct-a"},"limitID":"session","window":{"id":"5h"}}]}"#
        try Data(pinned.utf8).write(to: settingsURL)

        let loaded = await persistence.load()
        let saved = await persistence.save(settings: loaded.settings)
        let written = try JSONSerialization.jsonObject(with: Data(contentsOf: settingsURL)) as? [String: String]

        XCTAssertEqual(loaded.settings, PersistedSettings(executablePath: "/custom/omp"))
        XCTAssertTrue(saved)
        XCTAssertEqual(written, ["executablePath": "/custom/omp"])

        try Data(#"{"executablePath":"/custom/omp","pinnedQuota":"legacy"}"#.utf8).write(to: settingsURL)
        let legacy = await persistence.load()
        XCTAssertEqual(legacy.settings.executablePath, "/custom/omp")

        try Data("{}".utf8).write(to: settingsURL)
        let empty = await persistence.load()
        XCTAssertNil(empty.settings.executablePath)
    }

    func testHiddenMenuBarProvidersSurviveASaveAndALoadAndAnUnreadableListCostsNothingElse() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("QuotabletTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let persistence = AppPersistence(directoryURL: directory)
        let settingsURL = directory.appendingPathComponent("settings.json")
        let settings = PersistedSettings(executablePath: "/custom/omp", hiddenMenuBarProviders: ["cursor", "anthropic"])

        let saved = await persistence.save(settings: settings)
        let written = try JSONSerialization.jsonObject(with: Data(contentsOf: settingsURL)) as? [String: Any]
        let loaded = await persistence.load()

        XCTAssertTrue(saved)
        XCTAssertEqual(written?["hiddenMenuBarProviders"] as? [String], ["anthropic", "cursor"])
        XCTAssertEqual(loaded.settings, settings)

        try Data(#"{"executablePath":"/custom/omp","hiddenMenuBarProviders":"cursor"}"#.utf8).write(to: settingsURL)
        let unreadable = await persistence.load()
        XCTAssertEqual(unreadable.settings, PersistedSettings(executablePath: "/custom/omp"))
    }

    func testASavedSnapshotThatStillCarriesPinKeysStillLoads() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("QuotabletTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let snapshot = sampleSnapshot(accountID: "acct-a")
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(snapshot)) as? [String: Any])
        var reports = try XCTUnwrap(object["reports"] as? [[String: Any]])
        var quotas = try XCTUnwrap(reports[0]["quotas"] as? [[String: Any]])
        quotas[0]["pinKey"] = ["account": ["provider": "anthropic", "accountID": "acct-a"], "limitID": "session-limit", "window": ["id": "5h"]]
        reports[0]["quotas"] = quotas
        object["reports"] = reports
        try JSONSerialization.data(withJSONObject: object).write(to: directory.appendingPathComponent("usage-snapshot.json"))

        let loaded = await AppPersistence(directoryURL: directory).load()

        XCTAssertEqual(loaded.snapshot?.revision, snapshot.revision)
        XCTAssertEqual(loaded.snapshot?.reports.first?.quotas.first?.label, "Session")
    }

    func testASnapshotSavedBeforeProblemAccountsExistedStillLoadsWithNoProblems() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("QuotabletTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // What the build before this one wrote, so it has no accountProblems key.
        let oldFormat = #"""
        {
          "generatedAt": 821692800,
          "receivedAt": 821692801,
          "revision": "5B1C6C1E-3F6A-4E52-9B7E-0A1D2C3B4A59",
          "reports": [
            {
              "id": { "ordinal": 0, "snapshotID": "5B1C6C1E-3F6A-4E52-9B7E-0A1D2C3B4A59" },
              "provider": "anthropic",
              "accountIdentity": { "stable": { "_0": { "accountID": "synthetic-account", "provider": "anthropic" } } },
              "sourceAccount": { "accountID": "synthetic-account" },
              "privateDisplayLabel": "person@example.invalid",
              "fetchedAt": 821692700,
              "resetCredits": 2,
              "quotas": [
                {
                  "id": { "quotaOrdinal": 0, "reportOrdinal": 0, "snapshotID": "5B1C6C1E-3F6A-4E52-9B7E-0A1D2C3B4A59" },
                  "limitID": "anthropic:7d",
                  "label": "Claude 7 Day",
                  "scope": { "accountID": "synthetic-account", "provider": "anthropic", "windowID": "7d" },
                  "window": { "durationMilliseconds": 604800000, "identity": { "id": "7d" }, "label": "7 Day" },
                  "amount": { "limit": 100, "remaining": 75, "remainingFraction": 0.75, "unit": { "percent": {} }, "used": 25, "usedFraction": 0.25 },
                  "status": { "available": {} },
                  "resetsAt": 821696400
                }
              ]
            }
          ]
        }
        """#
        try Data(oldFormat.utf8).write(to: directory.appendingPathComponent("usage-snapshot.json"))

        let loaded = await AppPersistence(directoryURL: directory).load()
        let snapshot = try XCTUnwrap(loaded.snapshot)

        XCTAssertEqual(snapshot.revision, UUID(uuidString: "5B1C6C1E-3F6A-4E52-9B7E-0A1D2C3B4A59"))
        XCTAssertEqual(snapshot.generatedAt, Date(timeIntervalSince1970: 1_800_000_000))
        XCTAssertEqual(snapshot.reports.map(\.privateDisplayLabel), ["person@example.invalid"])
        XCTAssertEqual(snapshot.reports.first?.resetCredits, ResetCredits(available: 2))
        XCTAssertEqual(snapshot.reports.first?.quotas.first?.label, "Claude 7 Day")
        XCTAssertEqual(snapshot.accountProblems, [])
    }

    func testASnapshotWithProblemAccountsSurvivesASaveAndALoad() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("QuotabletTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let persistence = AppPersistence(directoryURL: directory)
        let snapshot = UsageSnapshot(
            generatedAt: fetchedAt,
            receivedAt: fetchedAt.addingTimeInterval(1),
            reportDrafts: [sampleReport(accountID: "acct-a")],
            accountProblems: [
                RealisticFixture.problem(
                    .disconnected,
                    label: "person@example.invalid",
                    reason: "Refresh token not found or invalid",
                    since: Date(timeIntervalSince1970: 1_799_996_400)
                ),
                RealisticFixture.problem(.noUsageData, provider: "openai-codex")
            ]
        )

        let saved = await persistence.save(snapshot: snapshot)
        let loaded = await persistence.load()

        XCTAssertTrue(saved)
        XCTAssertEqual(loaded.snapshot, snapshot)
        XCTAssertEqual(loaded.snapshot?.accountProblems.map(\.kind), [.disconnected, .noUsageData])
    }

    func testAccessibilityLabelNamesEachProviderWithItsCombinedUsageThenHowOldTheDataIs() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("QuotabletTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = await refreshedStore(RealisticFixture.snapshot(), directory: directory)
        let sentences = "Claude 79% used across 5 accounts; Codex 94% used across 3 accounts; Grok 1% used, 1 account; Cursor 100% used, 1 account"

        XCTAssertEqual(store.menuBarAccessibilityLabel(now: fetchedAt), "\(sentences). Provider data under 1m old")
        XCTAssertEqual(store.menuBarAccessibilityLabel(now: fetchedAt.addingTimeInterval(900)), "\(sentences). Stale · Provider data 15m old")

        await store.shutdown()
    }

    func testAccessibilityLabelSaysHowManyAccountsTheFigureCoversWhenSomeAreUnmeasured() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("QuotabletTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = await refreshedStore(RealisticFixture.snapshot(unmeasuredClaudeAccounts: 1), directory: directory)

        XCTAssertEqual(
            store.menuBarAccessibilityLabel(now: fetchedAt),
            "Claude 74% used across 4 of 5 accounts; Codex 94% used across 3 accounts; Grok 1% used, 1 account; Cursor 100% used, 1 account. "
                + "Provider data under 1m old"
        )

        await store.shutdown()
    }

    func testAccessibilityLabelIsPlainBeforeAnySnapshotAndAfterAnEmptyOne() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("QuotabletTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fetcher = SequencedFetcher([.success(UsageSnapshot(generatedAt: fetchedAt, reportDrafts: []))])
        let store = UsageStore(persistence: AppPersistence(directoryURL: directory)) { configuration in
            try await fetcher.fetch(configuration)
        }

        XCTAssertEqual(store.menuBarAccessibilityLabel(now: fetchedAt), "Quotablet. No quota is available for the menu bar. Waiting for OMP")
        await store.refresh()
        XCTAssertEqual(store.menuBarAccessibilityLabel(now: fetchedAt), "Quotablet. No quota is available for the menu bar. Provider age unknown")

        await store.shutdown()
    }

    func testAccessibilityLabelSpeaksTheProblemAccountsOfEachProvider() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("QuotabletTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let mixed = await refreshedStore(RealisticFixture.snapshot(accountProblems: [RealisticFixture.problem()]), directory: directory)
        let onlyProblems = await refreshedStore(
            UsageSnapshot(generatedAt: fetchedAt, reportDrafts: [], accountProblems: Array(repeating: RealisticFixture.problem(), count: 5)),
            directory: directory
        )

        XCTAssertEqual(
            mixed.menuBarAccessibilityLabel(now: fetchedAt),
            "Claude 79% used across 5 accounts, 1 account needs sign-in; Codex 94% used across 3 accounts; Grok 1% used, 1 account; "
                + "Cursor 100% used, 1 account. Provider data under 1m old"
        )
        XCTAssertEqual(onlyProblems.menuBarAccessibilityLabel(now: fetchedAt), "Claude, 5 accounts need sign-in. Provider age unknown")

        await mixed.shutdown()
        await onlyProblems.shutdown()
    }

    func testAHiddenProviderLeavesTheMenuBarStaysInThePanelAndStaysHiddenAfterARestart() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("QuotabletTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = await refreshedStore(RealisticFixture.snapshot(), directory: directory)

        await store.setShowsInMenuBar(false, provider: "cursor")

        XCTAssertEqual(store.menuBarProviders(now: fetchedAt).map(\.provider), ["anthropic", "openai-codex", "xai-oauth"])
        XCTAssertEqual(store.snapshot?.providerUsage(now: fetchedAt).map(\.provider), ["anthropic", "openai-codex", "xai-oauth", "cursor"])
        XCTAssertEqual(
            store.menuBarAccessibilityLabel(now: fetchedAt),
            "Claude 79% used across 5 accounts; Codex 94% used across 3 accounts; Grok 1% used, 1 account. Provider data under 1m old"
        )
        await store.shutdown()

        let fetcher = SequencedFetcher([.success(RealisticFixture.snapshot())])
        let restarted = UsageStore(persistence: AppPersistence(directoryURL: directory)) { configuration in
            try await fetcher.fetch(configuration)
        }
        await restarted.start()
        XCTAssertEqual(restarted.hiddenMenuBarProviders, ["cursor"])
        XCTAssertEqual(restarted.menuBarProviders(now: fetchedAt).map(\.provider), ["anthropic", "openai-codex", "xai-oauth"])

        await restarted.setShowsInMenuBar(true, provider: "cursor")
        let stored = await AppPersistence(directoryURL: directory).load()
        XCTAssertEqual(restarted.menuBarProviders(now: fetchedAt).map(\.provider), ["anthropic", "openai-codex", "xai-oauth", "cursor"])
        XCTAssertEqual(stored.settings, PersistedSettings(executablePath: nil))

        await restarted.shutdown()
    }

    func testWithEveryProviderHiddenTheMenuBarHasNoProviderAndSaysWhy() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("QuotabletTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = await refreshedStore(RealisticFixture.snapshot(), directory: directory)

        for provider in ["anthropic", "openai-codex", "xai-oauth", "cursor"] {
            await store.setShowsInMenuBar(false, provider: provider)
        }

        XCTAssertTrue(store.menuBarProviders(now: fetchedAt).isEmpty)
        XCTAssertEqual(
            store.menuBarAccessibilityLabel(now: fetchedAt),
            "Quotablet. Every provider is hidden from the menu bar. Provider data under 1m old"
        )

        await store.shutdown()
    }

    func testTheHeaderStatusNamesTheOldestReportsAgeAndFallsBackToTheSnapshotsOwnWhenItHoldsNoReport() async throws {
        func bareReport(_ fetchedAt: Date) -> UsageReportDraft {
            UsageReportDraft(provider: "anthropic", sourceAccount: nil, privateDisplayLabel: nil, fetchedAt: fetchedAt, resetCredits: nil, quotas: [])
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("QuotabletTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fetcher = SequencedFetcher([
            .failure(.timedOut),
            .success(UsageSnapshot(generatedAt: fetchedAt, reportDrafts: [bareReport(fetchedAt), bareReport(fetchedAt.addingTimeInterval(-7_200))])),
            .success(UsageSnapshot(generatedAt: fetchedAt.addingTimeInterval(300), reportDrafts: [], accountProblems: [RealisticFixture.problem()])),
            .failure(.timedOut)
        ])
        let store = UsageStore(persistence: AppPersistence(directoryURL: directory)) { configuration in
            try await fetcher.fetch(configuration)
        }

        XCTAssertEqual(store.collectionStatus.text(now: fetchedAt), "Waiting for OMP")
        await store.refresh()
        XCTAssertEqual(store.collectionStatus.text(now: fetchedAt), "Refresh failed")
        await store.refresh()
        XCTAssertEqual(store.collectionStatus.text(now: fetchedAt.addingTimeInterval(180)), "Updated 2h 3m ago")
        await store.refresh()
        XCTAssertEqual(store.collectionStatus.text(now: fetchedAt.addingTimeInterval(480)), "Updated 3m ago")
        await store.refresh()
        XCTAssertEqual(store.collectionStatus.text(now: fetchedAt.addingTimeInterval(480)), "Refresh failed · data from 3m ago")

        await store.shutdown()
    }

    func testASavedSnapshotKeepsItsSharedPoolAndProductUsageWhenLoadedAgain() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("QuotabletTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let persistence = AppPersistence(directoryURL: directory)
        let saved = UsageSnapshot(
            generatedAt: fetchedAt,
            reportDrafts: [RealisticFixture.sharedPoolGrok(pool: 20, products: [("Cursor", 95), ("API", 1)])]
        )

        let didSave = await persistence.save(snapshot: saved)
        let stored = await persistence.load()

        // Nothing about the pool is stored. It is read from the ids and scopes a snapshot already holds, so one saved by an earlier build reads the same way.
        let loaded = try XCTUnwrap(stored.snapshot)
        let usage = try XCTUnwrap(loaded.providerUsage(now: fetchedAt).first)
        let account = try XCTUnwrap(loaded.providerDetail(of: "xai-oauth", now: fetchedAt)).accounts[0]
        XCTAssertTrue(didSave)
        XCTAssertEqual(loaded, saved)
        XCTAssertEqual(usage.measured.map(\.quota.limitID), ["xai-oauth:credits:1w"])
        XCTAssertEqual(try XCTUnwrap(usage.usedFraction), 0.2, accuracy: 0.0001)
        XCTAssertEqual(account.productUsage.map(\.phrase), ["Cursor 95%", "API 1%"])
    }

    private func sampleSnapshot(accountID: String) -> UsageSnapshot {
        sampleSnapshot(accountIDs: [accountID])
    }

    private func sampleSnapshot(accountIDs: [String]) -> UsageSnapshot {
        UsageSnapshot(
            generatedAt: Date(timeIntervalSince1970: 1_800_000_000),
            receivedAt: Date(timeIntervalSince1970: 1_800_000_001),
            reportDrafts: accountIDs.map { sampleReport(accountID: $0) }
        )
    }

    private func sampleReport(accountID: String) -> UsageReportDraft {
        let amount = UsageAmount(used: 20, limit: 100, remaining: 80, usedFraction: 0.2, remainingFraction: 0.8, unit: .percent)
        let scope = QuotaScope(
            provider: "anthropic",
            accountID: accountID,
            organizationID: nil,
            projectID: nil,
            tier: nil
        )
        let quota = UsageQuotaDraft(
            id: "session-limit",
            label: "Session",
            scope: scope,
            window: QuotaWindow(
                identity: QuotaWindowIdentity(id: "5h"),
                label: "5 Hour",
                durationMilliseconds: 18_000_000
            ),
            amount: amount,
            status: .available,
            resetsAt: nil
        )
        return UsageReportDraft(
            provider: "anthropic",
            sourceAccount: SourceAccountIdentity(accountID: accountID, organizationID: nil, projectID: nil),
            privateDisplayLabel: "synthetic@example.invalid",
            fetchedAt: Date(timeIntervalSince1970: 1_800_000_000),
            resetCredits: ResetCredits(available: 0),
            quotas: [quota]
        )
    }

    func testANewWeeklyCycleSendsOneHelloPerProviderUntilTheNextOne() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("QuotabletTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = weeklySnapshot(resetsAt: weekReset(2), usedFraction: 0.5)
        let second = weeklySnapshot(resetsAt: weekReset(9), usedFraction: 0)
        let fetcher = SequencedFetcher([.success(first), .success(second), .success(second)])
        let recorder = HelloRecorder()
        let store = UsageStore(persistence: AppPersistence(directoryURL: directory)) { configuration in
            try await fetcher.fetch(configuration)
        }
        store.helloSender = { provider, _ in await recorder.record(provider) }

        await store.setStartsIdleWindows(true)
        await store.refresh()
        await store.refresh()
        await store.refresh()

        let providers = await recorder.providers
        XCTAssertEqual(providers, ["anthropic"])
        await store.shutdown()
    }

    func testNoHelloIsSentWhileTheChoiceIsOffOrTheNewWeekIsAlreadySpent() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("QuotabletTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = weeklySnapshot(resetsAt: weekReset(2), usedFraction: 0.5)
        let second = weeklySnapshot(resetsAt: weekReset(9), usedFraction: 0.5)
        let third = weeklySnapshot(resetsAt: weekReset(16), usedFraction: 1)
        let fetcher = SequencedFetcher([.success(first), .success(second), .success(third)])
        let recorder = HelloRecorder()
        let store = UsageStore(persistence: AppPersistence(directoryURL: directory)) { configuration in
            try await fetcher.fetch(configuration)
        }
        store.helloSender = { provider, _ in await recorder.record(provider) }

        await store.refresh()
        await store.refresh()
        await store.setStartsIdleWindows(true)
        await store.refresh()

        let providers = await recorder.providers
        XCTAssertEqual(providers, [])
        await store.shutdown()
    }

    func testTheIdleWindowChoiceSurvivesARestart() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("QuotabletTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let persistence = AppPersistence(directoryURL: directory)
        let store = UsageStore(persistence: persistence) { _ in
            throw OMPClientError.invalidResponse
        }

        await store.setStartsIdleWindows(true)
        await store.shutdown()

        let restarted = UsageStore(persistence: persistence) { _ in
            throw OMPClientError.invalidResponse
        }
        await restarted.start()
        XCTAssertTrue(restarted.startsIdleWindows)
        await restarted.shutdown()
    }

    private func weekReset(_ days: Double) -> Date {
        Date().addingTimeInterval(days * 86_400)
    }

    private func weeklySnapshot(resetsAt: Date, usedFraction: Double) -> UsageSnapshot {
        let scope = QuotaScope(provider: "anthropic", accountID: "acct-weekly", organizationID: nil, projectID: nil, tier: nil)
        let weeklyAmount = UsageAmount(
            used: usedFraction * 100,
            limit: 100,
            remaining: 100 - usedFraction * 100,
            usedFraction: usedFraction,
            remainingFraction: 1 - usedFraction,
            unit: .percent
        )
        let weekly = UsageQuotaDraft(
            id: "anthropic:7d",
            label: "Claude 7 Day",
            scope: scope,
            window: QuotaWindow(identity: QuotaWindowIdentity(id: "7d"), label: "7 Day", durationMilliseconds: 604_800_000),
            amount: weeklyAmount,
            status: usedFraction >= 1 ? .exhausted : .available,
            resetsAt: resetsAt
        )
        // A 5-hour window that has not started must not ask for a hello on its own: the weekly cycle is what a hello starts.
        let fiveHour = UsageQuotaDraft(
            id: "anthropic:5h",
            label: "Claude 5 Hour",
            scope: scope,
            window: QuotaWindow(identity: QuotaWindowIdentity(id: "5h"), label: "5 Hour", durationMilliseconds: 18_000_000),
            amount: UsageAmount(used: 0, limit: 100, remaining: 100, usedFraction: 0, remainingFraction: 1, unit: .percent),
            status: .available,
            resetsAt: nil
        )
        return UsageSnapshot(
            generatedAt: Date(),
            reportDrafts: [
                UsageReportDraft(
                    provider: "anthropic",
                    sourceAccount: SourceAccountIdentity(accountID: "acct-weekly", organizationID: nil, projectID: nil),
                    privateDisplayLabel: "weekly@example.invalid",
                    fetchedAt: Date(),
                    resetCredits: nil,
                    quotas: [weekly, fiveHour]
                )
            ]
        )
    }

    func testMergesOMPAndAntigravitySnapshotsAndTreatsMissingAntigravityAsOptional() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("QuotabletTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let ompSnapshot = sampleSnapshot(accountID: "acct-omp")
        let agySnapshot = antigravitySampleSnapshot(usedFraction: 0.75)

        let combinedStore = UsageStore(
            persistence: AppPersistence(directoryURL: directory),
            fetcher: { _ in ompSnapshot },
            antigravityFetcher: { _ in agySnapshot }
        )
        await combinedStore.refresh()

        XCTAssertEqual(combinedStore.snapshot?.providerUsage(now: fetchedAt).map(\.provider), ["anthropic", "antigravity"])
        XCTAssertNil(combinedStore.lastError)
        XCTAssertNil(combinedStore.antigravityError)
        await combinedStore.shutdown()

        let ompOnlyStore = UsageStore(
            persistence: AppPersistence(directoryURL: directory),
            fetcher: { _ in ompSnapshot },
            antigravityFetcher: { _ in throw AntigravityClientError.executableNotFound }
        )
        await ompOnlyStore.refresh()

        XCTAssertEqual(ompOnlyStore.snapshot?.providerUsage(now: fetchedAt).map(\.provider), ["anthropic"])
        XCTAssertNil(ompOnlyStore.lastError)
        XCTAssertNil(ompOnlyStore.antigravityError)
        await ompOnlyStore.shutdown()
    }

    func testAntigravityWorksWithoutOMPAndPartialFailureRetainsCachedReportsOfFailedSource() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("QuotabletTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let agySnapshot = antigravitySampleSnapshot(usedFraction: 0.4)
        let ompSnapshot = sampleSnapshot(accountID: "acct-omp")
        let agyOnlyStore = UsageStore(
            persistence: AppPersistence(directoryURL: directory),
            fetcher: { _ in throw OMPClientError.executableNotFound },
            antigravityFetcher: { _ in agySnapshot }
        )
        await agyOnlyStore.refresh()

        XCTAssertEqual(agyOnlyStore.snapshot?.providerUsage(now: fetchedAt).map(\.provider), ["antigravity"])
        XCTAssertNil(agyOnlyStore.lastError)
        XCTAssertNil(agyOnlyStore.antigravityError)
        await agyOnlyStore.shutdown()

        let agyOutcomes = SequencedAntigravityFetcher([
            .success(agySnapshot),
            .failure(.timedOut)
        ])
        let partialStore = UsageStore(
            persistence: AppPersistence(directoryURL: directory),
            fetcher: { _ in ompSnapshot },
            antigravityFetcher: { configuration in try await agyOutcomes.fetch(configuration) }
        )
        await partialStore.refresh()
        XCTAssertEqual(partialStore.snapshot?.providerUsage(now: fetchedAt).map(\.provider), ["anthropic", "antigravity"])
        XCTAssertNil(partialStore.antigravityError)

        await partialStore.refresh()
        XCTAssertEqual(partialStore.snapshot?.providerUsage(now: fetchedAt).map(\.provider), ["anthropic", "antigravity"])
        XCTAssertNil(partialStore.lastError)
        XCTAssertEqual(partialStore.antigravityError, .timedOut)
        await partialStore.shutdown()
    }

    func testAntigravityCLIPathPersistsAndDoesNotSendOMPHello() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("QuotabletTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let persistence = AppPersistence(directoryURL: directory)
        let recorder = HelloRecorder()
        let agyFirst = antigravitySampleSnapshot(usedFraction: 0.5, resetsAt: weekReset(2))
        let agySecond = antigravitySampleSnapshot(usedFraction: 0, resetsAt: weekReset(9))
        let agyOutcomes = SequencedAntigravityFetcher([.success(agyFirst), .success(agySecond), .success(agySecond)])
        let store = UsageStore(
            persistence: persistence,
            fetcher: { _ in throw OMPClientError.executableNotFound },
            antigravityFetcher: { configuration in try await agyOutcomes.fetch(configuration) }
        )
        store.helloSender = { provider, _ in await recorder.record(provider) }

        await store.setStartsIdleWindows(true)
        await store.setAntigravityCLIPath("/custom/agy")
        await store.refresh()

        let stored = await persistence.load()
        let helloProviders = await recorder.providers
        XCTAssertEqual(store.antigravityExecutablePath, "/custom/agy")
        XCTAssertEqual(stored.settings.antigravityExecutablePath, "/custom/agy")
        XCTAssertEqual(helloProviders, [])
        await store.shutdown()
    }

    private func antigravitySampleSnapshot(usedFraction: Double, resetsAt: Date? = nil) -> UsageSnapshot {
        let scope = QuotaScope(provider: "antigravity", accountID: nil, organizationID: nil, projectID: nil, tier: nil)
        let amount = UsageAmount(
            used: usedFraction * 100,
            limit: 100,
            remaining: (1 - usedFraction) * 100,
            usedFraction: usedFraction,
            remainingFraction: 1 - usedFraction,
            unit: .percent
        )
        let quota = UsageQuotaDraft(
            id: "gemini-weekly",
            label: "Gemini Models 7 Day",
            scope: scope,
            window: QuotaWindow(identity: QuotaWindowIdentity(id: "7d"), label: "7 Day", durationMilliseconds: 604_800_000),
            amount: amount,
            status: usedFraction >= 1 ? .exhausted : .available,
            resetsAt: resetsAt
        )
        return UsageSnapshot(
            generatedAt: fetchedAt,
            receivedAt: fetchedAt.addingTimeInterval(1),
            reportDrafts: [
                UsageReportDraft(
                    provider: "antigravity",
                    sourceAccount: nil,
                    privateDisplayLabel: nil,
                    fetchedAt: fetchedAt,
                    resetCredits: nil,
                    quotas: [quota]
                )
            ]
        )
    }

    private var fetchedAt: Date { Date(timeIntervalSince1970: 1_800_000_000) }

    func testTheMenuBarStyleAndTheAlertChoicesSurviveARestartAndDefaultsStayOutOfTheFile() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = UsageStore(persistence: AppPersistence(directoryURL: directory)) { _ in throw OMPClientError.invalidResponse }
        store.alertDelivery = RecordingAlertDelivery(allows: true)
        func savedKeys() throws -> Set<String> {
            let data = try Data(contentsOf: directory.appendingPathComponent("settings.json"))
            return Set(try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any]).keys)
        }

        await store.setMenuBarStyle(.summary)
        await store.setAlert(.back, isOn: true)
        await store.setAlert(.signIn, isOn: true)
        XCTAssertEqual(try savedKeys(), ["menuBarStyle", "alertKinds"])

        let restarted = UsageStore(persistence: AppPersistence(directoryURL: directory)) { _ in throw OMPClientError.invalidResponse }
        restarted.alertDelivery = RecordingAlertDelivery(allows: true)
        await restarted.start()
        XCTAssertEqual(restarted.menuBarStyle, .summary)
        XCTAssertEqual(restarted.alertKinds, [.back, .signIn])
        XCTAssertFalse(restarted.alertsAreBlocked)

        await restarted.setMenuBarStyle(.full)
        await restarted.setAlert(.back, isOn: false)
        await restarted.setAlert(.signIn, isOn: false)
        XCTAssertEqual(try savedKeys(), [])
        await restarted.shutdown()
        await store.shutdown()
    }

    func testAnUnreadableStyleOrAlertKindFallsBackWithoutCostingTheOtherSettings() async throws {
        let settings = try JSONDecoder().decode(
            PersistedSettings.self,
            from: Data(#"{"executablePath":"/x/omp","menuBarStyle":"from-the-future","alertKinds":["back","from-the-future"]}"#.utf8)
        )

        XCTAssertEqual(settings, PersistedSettings(executablePath: "/x/omp", alertKinds: [.back]))
        XCTAssertEqual(
            try JSONDecoder().decode(PersistedSettings.self, from: Data(#"{"menuBarStyle":3,"alertKinds":"back"}"#.utf8)),
            PersistedSettings(executablePath: nil)
        )
    }

    func testOnlyTheKindsTheUserTurnedOnAreDeliveredAndTurningOneOnTellsNoOldNews() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        func snapshot(week: Double, signedOut: Bool) -> UsageSnapshot {
            UsageSnapshot(
                generatedAt: Date(),
                reportDrafts: [Fixture.claude("a", week: week, fetchedAt: Date())],
                accountProblems: signedOut ? [RealisticFixture.problem(provider: "openai-codex", label: "x@example.com")] : []
            )
        }
        let fetcher = SequencedFetcher([
            .success(snapshot(week: 100, signedOut: false)),
            .success(snapshot(week: 1, signedOut: true)),
            .success(snapshot(week: 2, signedOut: true)),
            .success(snapshot(week: 100, signedOut: true)),
            .success(snapshot(week: 1, signedOut: true))
        ])
        let delivery = RecordingAlertDelivery(allows: true)
        let store = UsageStore(persistence: AppPersistence(directoryURL: directory)) { try await fetcher.fetch($0) }
        store.alertDelivery = delivery

        await store.setAlert(.back, isOn: true)
        await store.refresh()
        await store.refresh()
        let first = await delivery.titles
        await store.setAlert(.signIn, isOn: true)
        await store.refresh()
        await store.refresh()
        await store.refresh()
        let all = await delivery.titles

        XCTAssertEqual(first, ["Claude is back"])
        XCTAssertEqual(all, ["Claude is back", "Claude is back"])
        await store.shutdown()
    }

    func testAnAlertThatMacOSBlocksIsSaidInThePanel() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = UsageStore(persistence: AppPersistence(directoryURL: directory)) { _ in throw OMPClientError.invalidResponse }
        store.alertDelivery = RecordingAlertDelivery(allows: false)

        await store.setAlert(.back, isOn: true)
        XCTAssertTrue(store.alertsAreBlocked)
        await store.setAlert(.back, isOn: false)
        XCTAssertFalse(store.alertsAreBlocked)
        await store.shutdown()
    }

    func testAPermissionPromptThatNobodyAnswersNeverHoldsBackTheFirstRefresh() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let persistence = AppPersistence(directoryURL: directory)
        _ = await persistence.save(settings: PersistedSettings(executablePath: nil, alertKinds: [.back]))
        let snapshot = resetSnapshot
        let store = UsageStore(persistence: persistence) { _ in snapshot }
        let delivery = UnansweredAlertDelivery()
        store.alertDelivery = delivery

        await store.start()

        XCTAssertEqual(store.snapshot, snapshot)
        XCTAssertFalse(store.alertsAreBlocked)
        await delivery.answer(false)
        for _ in 0..<250 where !store.alertsAreBlocked { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(store.alertsAreBlocked)
        await store.shutdown()
    }

    func testARefreshThatBeganBeforeAResetIsFollowedByAnother() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let snapshot = resetSnapshot
        let fetcher = GatedFetcher(result: snapshot)
        let store = UsageStore(persistence: AppPersistence(directoryURL: directory)) { try await fetcher.fetch($0) }
        store.savedResetLoader = { _, _ in [Self.login(3, "acct-1")] }
        store.resetSpender = { _, _ in }
        let detail = try XCTUnwrap(snapshot.providerDetail(of: "openai-codex", now: Date()))
        await store.requestReset(for: detail.accounts[0], of: detail)

        let early = Task { await store.refresh() }
        await fetcher.waitForFirstCall()
        let spend = Task { await store.spendOfferedReset() }
        func hasFinished() -> Bool {
            if case .finished? = store.resetStage { true } else { false }
        }
        for _ in 0..<500 where !hasFinished() { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(hasFinished())
        await fetcher.releaseFirstCall()
        await spend.value
        await early.value

        let calls = await fetcher.callCount()
        XCTAssertEqual(calls, 2)
        await store.shutdown()
    }

    func testAHistoryLoadsOnceKeepsTheLastOneAfterAFailureAndIsNeverAskedForAntigravity() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let old = UsageHistory(provider: "anthropic", loadedAt: Date().addingTimeInterval(-3_600), series: [])
        let fresh = UsageHistory(provider: "anthropic", loadedAt: Date(), series: [])
        let loader = SequencedHistoryLoader([.success(old), .failure(.timedOut), .success(fresh)])
        let store = UsageStore(persistence: AppPersistence(directoryURL: directory)) { _ in throw OMPClientError.invalidResponse }
        store.historyLoader = { provider, _ in try await loader.load(provider) }

        await store.loadHistory(of: "anthropic")
        XCTAssertEqual(store.histories["anthropic"], .loaded(old))
        await store.loadHistory(of: "anthropic")
        XCTAssertEqual(store.histories["anthropic"], .failed(message: "OMP did not finish within 30 seconds.", last: old))
        await store.loadHistory(of: "anthropic")
        XCTAssertEqual(store.histories["anthropic"], .loaded(fresh))
        await store.loadHistory(of: "anthropic")
        await store.loadHistory(of: "antigravity")

        let providers = await loader.providers
        XCTAssertEqual(providers, ["anthropic", "anthropic", "anthropic"])
        XCTAssertNil(store.histories["antigravity"])
        await store.shutdown()
    }

    func testASavedResetIsSpentOnceOnlyAfterTheUserConfirmsTheOffer() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = await refreshedStore(resetSnapshot, directory: directory)
        let spends = HelloRecorder()
        store.savedResetLoader = { _, _ in [Self.login(3, "acct-1"), Self.login(4, "acct-2")] }
        store.resetSpender = { target, _ in await spends.record(target) }
        let detail = try XCTUnwrap(store.snapshot?.providerDetail(of: "openai-codex", now: Date()))

        await store.requestReset(for: detail.accounts[1], of: detail)
        guard case .offered(let request, let offer)? = store.resetStage else { return XCTFail("An offer must wait for the user.") }
        XCTAssertEqual(request.accountName, "Codex 2")
        XCTAssertEqual(offer.target, "openai-codex/4")
        let before = await spends.providers
        XCTAssertEqual(before, [])

        // A double click asks twice before the first spend has finished.
        let first = Task { await store.spendOfferedReset() }
        let second = Task { await store.spendOfferedReset() }
        await first.value
        await second.value

        let after = await spends.providers
        XCTAssertEqual(after, ["openai-codex/4"])
        XCTAssertEqual(store.resetStage, .finished(request, message: "Codex 2 was reset.", didReset: true))
        store.dismissReset()
        XCTAssertNil(store.resetStage)
        await store.shutdown()
    }

    func testNoResetIsOfferedWhenOMPDoesNotSayWhichLoginTheAccountIs() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = await refreshedStore(resetSnapshot, directory: directory)
        let detail = try XCTUnwrap(store.snapshot?.providerDetail(of: "openai-codex", now: Date()))

        // Nobody's login, and two logins that are the same account.
        for logins in [[Self.login(9, "acct-9")], [Self.login(3, "acct-1"), Self.login(7, "acct-1")]] {
            store.savedResetLoader = { _, _ in logins }
            await store.requestReset(for: detail.accounts[0], of: detail)
            guard case .finished(_, let message, false)? = store.resetStage else { return XCTFail("A doubtful login must not be offered a spend.") }
            XCTAssertEqual(message, "OMP does not say which login Codex 1 is, so Quotablet used nothing.")
            store.dismissReset()
        }
        await store.shutdown()
    }

    func testAFailedSpendSaysWhatOMPSaidAndMakesNoClaimWhenTheOutcomeIsUnknown() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = await refreshedStore(resetSnapshot, directory: directory)
        store.savedResetLoader = { _, _ in [Self.login(3, "acct-1")] }
        let detail = try XCTUnwrap(store.snapshot?.providerDetail(of: "openai-codex", now: Date()))
        func message(after error: any Error & Sendable) async -> String? {
            store.resetSpender = { _, _ in throw error }
            await store.requestReset(for: detail.accounts[0], of: detail)
            await store.spendOfferedReset()
            defer { store.dismissReset() }
            guard case .finished(_, let message, false)? = store.resetStage else { return nil }
            return message
        }

        let refused = await message(after: SavedResetError.refused("no saved resets available to spend."))
        let unknown = await message(after: OMPClientError.timedOut)

        XCTAssertEqual(refused, "no saved resets available to spend.")
        XCTAssertEqual(unknown, "OMP did not finish within 30 seconds. Check the account before you try again.")
        await store.shutdown()
    }

    func testASignInThatCannotOpenSaysSoAndTheNextOneClearsIt() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = UsageStore(persistence: AppPersistence(directoryURL: directory)) { _ in throw OMPClientError.invalidResponse }
        store.signInOpener = { _ in false }
        await store.setCLIPath("/bin/sh")

        store.signIn(to: "openai-codex")
        XCTAssertEqual(store.signInError, "The sign-in could not be opened in a terminal.")
        var opened: [String]?
        store.signInOpener = { command in
            opened = command.arguments
            return true
        }
        store.signIn(to: "openai-codex")
        XCTAssertNil(store.signInError)
        XCTAssertEqual(opened, ["login", "openai-codex"])
        await store.setCLIPath("/missing/omp")
        store.signIn(to: "openai-codex")
        XCTAssertEqual(store.signInError, OMPClientError.configuredExecutableUnavailable.errorDescription)
        await store.shutdown()
    }

    func testTheSummaryStyleSpeaksHowManyAccountsAreReadyFirst() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = await refreshedStore(resetSnapshot, directory: directory)

        await store.setMenuBarStyle(.summary)

        XCTAssertTrue(store.menuBarAccessibilityLabel(now: Date()).hasPrefix("1 of 3 accounts ready. Codex 73% used across 3 accounts."))
        await store.shutdown()
    }

    private func temporaryDirectory() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("QuotabletTests-\(UUID().uuidString)", isDirectory: true)
    }

    // Two Codex accounts that ran out with resets saved, and one that did not.
    private var resetSnapshot: UsageSnapshot {
        UsageSnapshot(generatedAt: Date(), reportDrafts: [("acct-1", 100.0), ("acct-2", 100), ("acct-3", 20)].map { id, used in
            Fixture.report("openai-codex", id, fetchedAt: Date(), resetCredits: ResetCredits(available: 2), [
                Fixture.quota("openai-codex", "openai-codex:secondary", "7 days", used: used, window: ("7 days", 168))
            ])
        })
    }

    nonisolated private static func login(_ credentialID: Int, _ accountID: String) -> SavedResetLogin {
        SavedResetLogin(
            provider: "openai-codex", credentialID: credentialID, facts: AccountFacts(accountID: accountID),
            available: 2, redeemable: 2, nextCreditID: nil, obstacle: nil, credits: []
        )
    }

    private func refreshedStore(_ snapshot: UsageSnapshot, directory: URL) async -> UsageStore {
        let fetcher = SequencedFetcher([.success(snapshot)])
        let store = UsageStore(persistence: AppPersistence(directoryURL: directory)) { configuration in
            try await fetcher.fetch(configuration)
        }
        await store.refresh()
        return store
    }
}

private actor SequencedFetcher {
    private var outcomes: [Result<UsageSnapshot, OMPClientError>]

    init(_ outcomes: [Result<UsageSnapshot, OMPClientError>]) {
        self.outcomes = outcomes
    }

    func fetch(_ configuration: CLIConfiguration) async throws -> UsageSnapshot {
        guard !outcomes.isEmpty else { throw OMPClientError.invalidResponse }
        return try outcomes.removeFirst().get()
    }
}

private actor GatedFetcher {
    private let result: UsageSnapshot
    private var calls = 0
    private var firstCall: CheckedContinuation<UsageSnapshot, any Error>?
    private var firstCallWaiter: CheckedContinuation<Void, Never>?

    init(result: UsageSnapshot) {
        self.result = result
    }

    func fetch(_ configuration: CLIConfiguration) async throws -> UsageSnapshot {
        calls += 1
        if calls == 1 {
            firstCallWaiter?.resume()
            firstCallWaiter = nil
            return try await withCheckedThrowingContinuation { continuation in
                firstCall = continuation
            }
        }
        return result
    }

    func waitForFirstCall() async {
        if calls > 0 { return }
        await withCheckedContinuation { continuation in
            firstCallWaiter = continuation
        }
    }

    func releaseFirstCall() {
        firstCall?.resume(returning: result)
        firstCall = nil
    }

    func callCount() -> Int { calls }
}

private actor ControlledCLIChangeFetcher {
    private let result: UsageSnapshot
    private var calls = 0
    private var firstCall: CheckedContinuation<UsageSnapshot, any Error>?
    private var firstCallWaiter: CheckedContinuation<Void, Never>?
    private var firstCancellationWaiter: CheckedContinuation<Void, Never>?
    private var firstCancellationObserved = false
    private var observedPaths: [String?] = []

    init(result: UsageSnapshot) {
        self.result = result
    }

    func fetch(_ configuration: CLIConfiguration) async throws -> UsageSnapshot {
        calls += 1
        observedPaths.append(configuration.executablePath)
        if calls == 1 {
            firstCallWaiter?.resume()
            firstCallWaiter = nil
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    firstCall = continuation
                }
            } onCancel: {
                Task { await self.recordFirstCancellation() }
            }
        }
        return result
    }

    func waitForFirstCall() async {
        if calls > 0 { return }
        await withCheckedContinuation { continuation in
            firstCallWaiter = continuation
        }
    }

    func waitForFirstCancellation() async {
        if firstCancellationObserved { return }
        await withCheckedContinuation { continuation in
            firstCancellationWaiter = continuation
        }
    }

    func cancelFirstCall() {
        firstCall?.resume(throwing: OMPClientError.cancelled)
        firstCall = nil
    }

    func paths() -> [String?] { observedPaths }

    func callCount() -> Int { calls }

    private func recordFirstCancellation() {
        firstCancellationObserved = true
        firstCancellationWaiter?.resume()
        firstCancellationWaiter = nil
    }
}

private actor ScheduledRefreshCancellationFetcher {
    private let result: UsageSnapshot
    private var calls = 0
    private var cancellations = 0
    private var secondCallWaiter: CheckedContinuation<Void, Never>?

    init(result: UsageSnapshot) {
        self.result = result
    }

    func fetch(_ configuration: CLIConfiguration) async throws -> UsageSnapshot {
        calls += 1
        guard calls > 1 else { return result }
        secondCallWaiter?.resume()
        secondCallWaiter = nil
        do {
            try await Task.sleep(for: .seconds(60))
        } catch {
            cancellations += 1
            throw OMPClientError.cancelled
        }
        return result
    }

    func waitForSecondCall() async {
        if calls > 1 { return }
        await withCheckedContinuation { continuation in
            secondCallWaiter = continuation
        }
    }

    func callCount() -> Int { calls }

    func cancellationCount() -> Int { cancellations }
}

private actor SequencedAntigravityFetcher {
    private var outcomes: [Result<UsageSnapshot, AntigravityClientError>]

    init(_ outcomes: [Result<UsageSnapshot, AntigravityClientError>]) {
        self.outcomes = outcomes
    }

    func fetch(_ configuration: CLIConfiguration) async throws -> UsageSnapshot {
        guard !outcomes.isEmpty else { throw AntigravityClientError.invalidResponse }
        return try outcomes.removeFirst().get()
    }
}

private actor HelloRecorder {
    private(set) var providers: [String] = []

    func record(_ provider: String) {
        providers.append(provider)
    }
}

private actor RecordingAlertDelivery: AlertDelivery {
    private let allows: Bool
    private(set) var titles: [String] = []

    init(allows: Bool) {
        self.allows = allows
    }

    func authorize() -> Bool { allows }

    func deliver(_ alerts: [UsageAlert]) {
        titles += alerts.map(\.title)
    }
}

// Stands in for a permission prompt that stays open until `answer`.
private actor UnansweredAlertDelivery: AlertDelivery {
    private var waiting: [CheckedContinuation<Bool, Never>] = []
    private var reply: Bool?

    func authorize() async -> Bool {
        if let reply { return reply }
        return await withCheckedContinuation { waiting.append($0) }
    }

    func answer(_ allowed: Bool) {
        reply = allowed
        waiting.forEach { $0.resume(returning: allowed) }
        waiting = []
    }

    func deliver(_ alerts: [UsageAlert]) {}
}

private actor SequencedHistoryLoader {
    private var outcomes: [Result<UsageHistory, OMPClientError>]
    private(set) var providers: [String] = []

    init(_ outcomes: [Result<UsageHistory, OMPClientError>]) {
        self.outcomes = outcomes
    }

    func load(_ provider: String) throws -> UsageHistory {
        providers.append(provider)
        guard !outcomes.isEmpty else { throw OMPClientError.invalidResponse }
        return try outcomes.removeFirst().get()
    }
}
