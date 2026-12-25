import Foundation
import notify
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

        XCTAssertEqual(
            store.menuBarAccessibilityLabel(now: fetchedAt),
            "Claude 79% used across 5 accounts, all out; Codex 94% used across 3 accounts; Grok 1% used, 1 account; Cursor 100% used, 1 account, out. "
                + "Updated just now"
        )
        XCTAssertEqual(
            store.menuBarAccessibilityLabel(now: fetchedAt.addingTimeInterval(900)),
            "Claude 79% used across 5 accounts, all out, stale; Codex 94% used across 3 accounts, stale; Grok 1% used, 1 account, stale; "
                + "Cursor 100% used, 1 account, out, stale. Updated 15 minutes ago"
        )

        await store.shutdown()
    }

    func testAccessibilityLabelSaysHowManyAccountsTheFigureCoversWhenSomeAreUnmeasured() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("QuotabletTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = await refreshedStore(RealisticFixture.snapshot(unmeasuredClaudeAccounts: 1), directory: directory)

        XCTAssertEqual(
            store.menuBarAccessibilityLabel(now: fetchedAt),
            "Claude 74% used across 4 of 5 accounts, 4 out; Codex 94% used across 3 accounts; Grok 1% used, 1 account; Cursor 100% used, 1 account, out. "
                + "Updated just now"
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
        XCTAssertEqual(store.menuBarAccessibilityLabel(now: fetchedAt), "Quotablet. No quota is available for the menu bar. Updated just now")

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
            "Claude 79% used across 5 accounts, 1 account needs sign-in, all out; Codex 94% used across 3 accounts; Grok 1% used, 1 account; "
                + "Cursor 100% used, 1 account, out. Updated just now"
        )
        XCTAssertEqual(onlyProblems.menuBarAccessibilityLabel(now: fetchedAt), "Claude, 5 accounts need sign-in. Updated just now")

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
            "Claude 79% used across 5 accounts, all out; Codex 94% used across 3 accounts; Grok 1% used, 1 account. Updated just now"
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
            "Quotablet. Every provider is hidden from the menu bar. Updated just now"
        )

        await store.shutdown()
    }

    func testTheHeaderStatusTakesTheAgeOfTheCurrentFiguresAndTheSnapshotsOwnWhenItHoldsNoReport() async throws {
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

        func line(afterSeconds: TimeInterval, of provider: String? = nil) -> String {
            let now = fetchedAt.addingTimeInterval(afterSeconds)
            return store.collectionStatus(of: provider, now: now).text(now: now)
        }

        XCTAssertEqual(line(afterSeconds: 0), "Waiting for OMP")
        await store.refresh()
        XCTAssertEqual(line(afterSeconds: 0), "Refresh failed")
        await store.refresh()
        XCTAssertEqual(line(afterSeconds: 180), "Updated 3m ago · Claude 2 from 2h 3m ago")
        XCTAssertEqual(line(afterSeconds: 180, of: "anthropic"), "Updated 3m ago · Claude 2 from 2h 3m ago")
        await store.refresh()
        XCTAssertEqual(line(afterSeconds: 480), "Updated 3m ago")
        await store.refresh()
        XCTAssertEqual(line(afterSeconds: 480), "Refresh failed · data from 3m ago")
        // The clock was ahead when OMP made the snapshot, and it has been set right since.
        XCTAssertEqual(line(afterSeconds: -7_200), "Refresh failed · data from just now")
        XCTAssertEqual(
            store.collectionStatus(now: fetchedAt.addingTimeInterval(-7_200)).lines(now: fetchedAt.addingTimeInterval(-7_200)),
            ["Refresh failed · data from just now", "Refresh failed · under 1m old", "Refresh failed"]
        )

        await store.shutdown()
    }

    func testAFailedToolsAccountsWithoutAReportDoNotTakeTheTimeOfTheOtherTool() {
        let now = fetchedAt.addingTimeInterval(3 * 3_600)
        let signedOut = AccountProblem(provider: "anthropic", kind: .disconnected, privateDisplayLabel: nil, reason: nil, since: nil)
        func codex(_ date: Date) -> UsageReportDraft { Fixture.report("openai-codex", "a", fetchedAt: date, []) }
        func antigravity(_ date: Date) -> UsageReportDraft { Fixture.report("antigravity", nil, fetchedAt: date, []) }
        // OMP last answered three hours ago, and Antigravity just now.
        func line(_ reports: [UsageReportDraft], of provider: String? = nil) -> String {
            let snapshot = UsageSnapshot(generatedAt: now, reportDrafts: reports, accountProblems: [signedOut])
            return CollectionStatus(snapshot, origin: .live, ompFailed: true, provider: provider, now: now).text(now: now)
        }

        XCTAssertEqual(line([codex(fetchedAt), antigravity(now)]), "Refresh failed · data from 3h ago")
        XCTAssertEqual(line([codex(fetchedAt), antigravity(now)], of: "anthropic"), "Refresh failed")
        XCTAssertEqual(line([codex(fetchedAt), antigravity(now)], of: "antigravity"), "Updated just now")
        XCTAssertEqual(line([antigravity(now)]), "Refresh failed")
        // With OMP alone the time of the snapshot is OMP's.
        let alone = UsageSnapshot(generatedAt: fetchedAt, reportDrafts: [codex(fetchedAt)], accountProblems: [signedOut])
        XCTAssertEqual(CollectionStatus(alone, origin: .live, ompFailed: true, provider: "anthropic", now: now).text(now: now), "Refresh failed · data from 3h ago")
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
        for _ in 0..<3 {
            await store.refresh()
            await store.helloTask?.value
        }

        let providers = await recorder.providers
        XCTAssertEqual(providers, ["anthropic"])
        await store.shutdown()
    }

    func testTheMenuSaysHowTheLastHelloWent() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        for (error, hasFailed) in [(nil, false), (OMPClientError.timedOut, true)] {
            let fetcher = SequencedFetcher([(2.0, 0.5), (9, 0)].map { .success(weeklySnapshot(resetsAt: weekReset($0), usedFraction: $1)) })
            let store = UsageStore(persistence: AppPersistence(directoryURL: directory)) { try await fetcher.fetch($0) }
            store.helloSender = { _, _ in if let error { throw error } }

            await store.setStartsIdleWindows(true)
            await store.refresh()
            XCTAssertNil(store.lastHello)
            await store.refresh()
            await store.helloTask?.value
            XCTAssertEqual(store.lastHello?.provider, "anthropic")
            XCTAssertEqual(store.lastHello?.hasFailed, hasFailed)
            await store.shutdown()
        }

        let at = try Date("2027-01-19T14:06:00Z", strategy: .iso8601)
        func text(hasFailed: Bool) -> String {
            text(hasFailed: hasFailed, daysLater: 5)
        }
        func text(hasFailed: Bool, daysLater: Double) -> String {
            HelloResult(provider: "anthropic", at: at, hasFailed: hasFailed)
                .text(now: at.addingTimeInterval(daysLater * 86_400), locale: Locale(identifier: "en_US"), timeZone: .gmt)
        }
        XCTAssertEqual(text(hasFailed: false).replacingOccurrences(of: "\u{202F}", with: " "), "Last sent to Claude, Tue 2:06 PM")
        XCTAssertEqual(text(hasFailed: true).replacingOccurrences(of: "\u{202F}", with: " "), "Last try for Claude failed, Tue 2:06 PM")
        // A weekday would name the wrong week by then.
        XCTAssertEqual(text(hasFailed: false, daysLater: 17), "Last sent to Claude, Jan 19")
    }

    func testARefreshIsOverWhileItsHelloStillRunsAndAQuitEndsThatHello() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fetcher = SequencedFetcher([(2.0, 0.5), (9, 0)].map { .success(weeklySnapshot(resetsAt: weekReset($0), usedFraction: $1)) })
        let store = UsageStore(persistence: AppPersistence(directoryURL: directory)) { try await fetcher.fetch($0) }
        let sent = AsyncStream<Void>.makeStream()
        store.helloSender = { _, _ in
            sent.continuation.yield()
            try await Task.sleep(for: .seconds(20))
        }
        await store.setStartsIdleWindows(true)

        await store.refresh()
        await store.refresh()

        XCTAssertFalse(store.isRefreshing)
        for await _ in sent.stream { break }
        XCTAssertNil(store.lastHello)
        await store.shutdown()
        XCTAssertEqual(store.lastHello?.hasFailed, true)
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
        await store.helloTask?.value
        await store.setStartsIdleWindows(true)
        await store.refresh()
        await store.helloTask?.value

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

    func testAToolThatDisappearsIsAnErrorOnlyWhileItsAccountsAreOnThePanel() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let ompSnapshot = sampleSnapshot(accountID: "acct-omp")
        let agySnapshot = antigravitySampleSnapshot(usedFraction: 0.4)
        func store(omp: [Result<UsageSnapshot, OMPClientError>], agy: [Result<UsageSnapshot, AntigravityClientError>]) -> UsageStore {
            let omp = SequencedFetcher(omp), agy = SequencedAntigravityFetcher(agy)
            return UsageStore(
                persistence: AppPersistence(directoryURL: directory), fetcher: { try await omp.fetch($0) }, antigravityFetcher: { try await agy.fetch($0) }
            )
        }

        let withoutOMP = store(omp: [.success(ompSnapshot), .failure(.executableNotFound)], agy: [.success(agySnapshot), .success(agySnapshot)])
        await withoutOMP.refresh()
        await withoutOMP.refresh()
        XCTAssertEqual(withoutOMP.lastError, .executableNotFound)
        XCTAssertNil(withoutOMP.antigravityError)
        XCTAssertEqual(withoutOMP.snapshot?.providerUsage(now: fetchedAt).map(\.provider), ["anthropic", "antigravity"])
        await withoutOMP.shutdown()

        let withoutAntigravity = store(omp: [.success(ompSnapshot), .success(ompSnapshot)], agy: [.success(agySnapshot), .failure(.executableNotFound)])
        await withoutAntigravity.refresh()
        await withoutAntigravity.refresh()
        XCTAssertNil(withoutAntigravity.lastError)
        XCTAssertEqual(withoutAntigravity.antigravityError, .executableNotFound)
        XCTAssertEqual(withoutAntigravity.snapshot?.providerUsage(now: fetchedAt).map(\.provider), ["anthropic", "antigravity"])
        await withoutAntigravity.shutdown()

        // With no data at all the panel must say why, and OMP is what most people miss.
        let withoutBoth = store(omp: [.failure(.executableNotFound)], agy: [.failure(.executableNotFound)])
        await withoutBoth.refresh()
        XCTAssertNil(withoutBoth.snapshot)
        XCTAssertEqual(withoutBoth.lastError, .executableNotFound)
        XCTAssertNil(withoutBoth.antigravityError)
        await withoutBoth.shutdown()

        let emptyAntigravity = store(omp: [.failure(.executableNotFound)], agy: [.success(UsageSnapshot(generatedAt: fetchedAt, reportDrafts: []))])
        await emptyAntigravity.refresh()
        XCTAssertEqual(emptyAntigravity.lastError, .executableNotFound)
        await emptyAntigravity.shutdown()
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
        await store.helloTask?.value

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

        // The notice turns every kind off at once.
        await store.setAlert(.back, isOn: true)
        await store.setAlert(.signIn, isOn: true)
        await store.turnOffAlerts()
        XCTAssertEqual(store.alertKinds, [])
        XCTAssertFalse(store.alertsAreBlocked)
        let saved = await AppPersistence(directoryURL: directory).load()
        XCTAssertEqual(saved.settings.alertKinds, [])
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
        XCTAssertEqual(store.resetStage, .finished(request, message: "Codex 2 was reset.", isBack: true))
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
            XCTAssertEqual(message, "OMP lists no login that clearly matches Codex 1. No reset was used.")
            store.dismissReset()
        }
        await store.shutdown()
    }

    func testNoResetIsOfferedWhileAnotherLoginCouldBeTheAccountToo() async throws {
        // Three logins of one person. OMP does not know the organization of the first, and has no report for the third or has not listed it yet.
        let email = "a@example.invalid"
        func codex(_ used: Double, _ organization: String?) -> UsageReportDraft {
            Fixture.report("openai-codex", "acct", email: email, organizationID: organization, fetchedAt: Date(), resetCredits: ResetCredits(available: 1), [
                Fixture.quota("openai-codex", "openai-codex:secondary", "7 days", used: used, window: ("7 days", 168))
            ])
        }
        let third = AccountProblem(
            provider: "openai-codex", kind: .noUsageData, privateDisplayLabel: email,
            sourceAccount: SourceAccountIdentity(accountID: "acct", organizationID: "org-3", projectID: nil), reason: nil, since: nil
        )
        for problems in [[third], []] {
            let directory = temporaryDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let snapshot = UsageSnapshot(generatedAt: Date(), reportDrafts: [codex(100, nil), codex(10, "org-2")], accountProblems: problems)
            let store = await refreshedStore(snapshot, directory: directory)
            store.savedResetLoader = { _, _ in
                [nil, "org-2", "org-3"].enumerated().map { index, organization in
                    SavedResetLogin(
                        provider: "openai-codex", credentialID: index + 1, facts: AccountFacts(accountID: "acct", organizationID: organization, email: email),
                        available: 1, redeemable: 1, nextCreditID: nil, obstacle: nil, credits: []
                    )
                }
            }
            let detail = try XCTUnwrap(store.snapshot?.providerDetail(of: "openai-codex", now: Date()))
            await store.requestReset(for: detail.accounts[0], of: detail)

            guard case .finished(_, let message, false)? = store.resetStage else { return XCTFail("The reset on offer could be the third login's.") }
            XCTAssertEqual(message, "OMP lists no login that clearly matches Codex 1. No reset was used.")
            await store.shutdown()
        }
    }

    func testALoginThatSharesLessWithTheAccountStillLeavesADoubt() throws {
        let email = "a@example.invalid"
        func codex(_ id: String?, _ organization: String?) -> UsageReportDraft {
            Fixture.report("openai-codex", id, email: email, organizationID: organization, [
                Fixture.quota("openai-codex", "openai-codex:secondary", "7 days", used: 100, window: ("7 days", 168))
            ])
        }
        func login(_ credentialID: Int, _ facts: AccountFacts) -> SavedResetLogin {
            SavedResetLogin(provider: "openai-codex", credentialID: credentialID, facts: facts, available: 1, redeemable: 1, nextCreditID: nil, obstacle: nil, credits: [])
        }
        let detail = try XCTUnwrap(
            UsageSnapshot(generatedAt: Date(), reportDrafts: [codex("acct", "org-1"), codex("acct", "org-2")]).providerDetail(of: "openai-codex", now: Date())
        )
        let request = ResetRequest(account: detail.accounts[0], of: detail)
        // The second one shares an id with this account and with its sibling, and the first one no more than the email.
        let vague = login(1, AccountFacts(email: email)), exact = login(2, AccountFacts(accountID: "acct", organizationID: "org-1", email: email))

        XCTAssertEqual(request.login(among: [exact])?.credentialID, 2)
        XCTAssertNil(request.login(among: [vague, exact]))
    }

    func testTheLoginThatAReportNamesIsTheOnlyOneWhoseResetIsOffered() async throws {
        // Two logins of one person, and OMP does not know the organization of either.
        func snapshot(_ loginIDs: [Int]?) -> UsageSnapshot {
            func codex(_ used: Double, _ loginIDs: [Int]?) -> UsageReportDraft {
                Fixture.report(
                    "openai-codex", "acct", email: "a@example.invalid", loginIDs: loginIDs, fetchedAt: Date(), resetCredits: ResetCredits(available: 1),
                    [Fixture.quota("openai-codex", "openai-codex:secondary", "7 days", used: used, window: ("7 days", 168))]
                )
            }
            return UsageSnapshot(generatedAt: Date(), reportDrafts: [codex(100, loginIDs), codex(10, [4])])
        }
        // The logins behind the account that is out, whose login 3 is in OMP's list beside login 4, and the one whose reset the card offers.
        let cases: [(loginIDs: [Int]?, third: String, target: String?)] = [
            ([3], "acct", "openai-codex/3"), ([9], "acct", nil), ([3, 4], "acct", nil), (nil, "acct", nil),
            // The user has chosen an OMP of another profile since, and its login 3 is someone else.
            ([3], "other", nil)
        ]
        for (loginIDs, third, target) in cases {
            let directory = temporaryDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let store = await refreshedStore(snapshot(loginIDs), directory: directory)
            store.savedResetLoader = { _, _ in [Self.login(4, "acct"), Self.login(3, third)] }
            let detail = try XCTUnwrap(store.snapshot?.providerDetail(of: "openai-codex", now: Date()))
            await store.requestReset(for: detail.accounts[0], of: detail)

            let offered: String? = if case .offered(_, let offer)? = store.resetStage { offer.target } else { nil }
            XCTAssertEqual(offered, target, "\(String(describing: loginIDs)) \(third)")
            await store.shutdown()
        }
    }

    func testALoginThatFitsAnAccountWithoutAReportAsWellIsNotTakenForTheOneThatIsOut() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let email = "a@example.invalid"
        let out = Fixture.report("openai-codex", "acct-1", email: email, fetchedAt: Date(), resetCredits: ResetCredits(available: 1), [
            Fixture.quota("openai-codex", "openai-codex:secondary", "7 days", used: 100, window: ("7 days", 168))
        ])
        let signedOut = AccountProblem(
            provider: "openai-codex", kind: .disconnected, privateDisplayLabel: email,
            sourceAccount: SourceAccountIdentity(accountID: "acct-2", organizationID: nil, projectID: nil), reason: nil, since: nil
        )
        let store = await refreshedStore(UsageSnapshot(generatedAt: Date(), reportDrafts: [out], accountProblems: [signedOut]), directory: directory)
        store.savedResetLoader = { _, _ in
            [SavedResetLogin(
                provider: "openai-codex", credentialID: 2, facts: AccountFacts(email: email), available: 1, redeemable: 1, nextCreditID: nil, obstacle: nil, credits: []
            )]
        }
        let detail = try XCTUnwrap(store.snapshot?.providerDetail(of: "openai-codex", now: Date()))
        await store.requestReset(for: detail.accounts[0], of: detail)

        guard case .finished(_, _, false)? = store.resetStage else { return XCTFail("The login could be the signed-out account's.") }
        await store.shutdown()
    }

    func testAFailedSpendSaysWhetherTheResetIsUsedAndMakesNoClaimWhenNobodyKnows() async throws {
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
        let neverRan = await message(after: OMPClientError.configuredExecutableUnavailable)
        let late = await message(after: OMPClientError.timedOut)
        let unclear = await message(after: OMPClientError.invalidResponse)

        XCTAssertEqual(refused, "no saved resets available to spend.")
        XCTAssertEqual(neverRan, "\(OMPClientError.configuredExecutableUnavailable.localizedDescription) No reset was used.")
        XCTAssertEqual(late, "OMP did not answer in time, so this reset may already be used. Check Codex 1 before you use another.")
        XCTAssertEqual(
            unclear, "\(OMPClientError.invalidResponse.localizedDescription) This reset may already be used. Check Codex 1 before you use another."
        )
        await store.shutdown()
    }

    func testALookupThatFailsSaysThatNoResetWasUsed() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = await refreshedStore(resetSnapshot, directory: directory)
        let detail = try XCTUnwrap(store.snapshot?.providerDetail(of: "openai-codex", now: Date()))

        for (error, expected) in [
            (OMPClientError.timedOut, "OMP did not answer in time. No reset was used."),
            (.executableNotFound, "\(OMPClientError.executableNotFound.localizedDescription) No reset was used.")
        ] {
            store.savedResetLoader = { _, _ in throw error }
            await store.requestReset(for: detail.accounts[0], of: detail)
            guard case .finished(_, let message, false)? = store.resetStage else { return XCTFail("A failed lookup offers nothing.") }
            XCTAssertEqual(message, expected)
            store.dismissReset()
        }
        await store.shutdown()
    }

    func testASignInThatCannotOpenSaysSoAndTheNextOneClearsIt() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = UsageStore(persistence: AppPersistence(directoryURL: directory)) { _ in throw OMPClientError.invalidResponse }
        store.signInOpener = { _ in false }
        await store.setCLIPath("/bin/sh")

        store.signIn(to: "openai-codex")
        let failure = try XCTUnwrap(store.signInFailure)
        XCTAssertEqual(failure.reason, "No terminal opened.")
        XCTAssertEqual(failure.command?.line, "/bin/sh login openai-codex")
        XCTAssertEqual(store.pendingSignIns, [:])
        var opened: [String]?
        store.signInOpener = { command in
            opened = command.arguments
            return true
        }
        store.signIn(to: "openai-codex")
        XCTAssertNil(store.signInFailure)
        XCTAssertEqual(opened, ["login", "openai-codex"])

        // Nothing can run from here, so there is no command to offer either.
        await store.setCLIPath("/missing/omp")
        store.signIn(to: "anthropic")
        XCTAssertEqual(
            store.signInFailure,
            SignInFailure(
                provider: "anthropic", reason: OMPClientError.configuredExecutableUnavailable.localizedDescription, command: nil, isToolMissing: true
            )
        )
        store.signIn(to: "--all")
        XCTAssertEqual(store.signInFailure?.reason, "Quotablet passes only plain provider names to a terminal.")
        XCTAssertEqual(store.signInFailure?.isToolMissing, false)

        // Another file is another try.
        await store.setCLIPath("/bin/sh")
        XCTAssertNil(store.signInFailure)
        await store.shutdown()
    }

    func testChoosingTheSameFileAgainAsksItAgain() async {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = await signedOutStore([.failure(.configuredExecutableUnavailable), .success(signedOutSnapshot(1))], directory: directory)
        XCTAssertEqual(store.lastError, .configuredExecutableUnavailable)

        // The file is back where it was.
        await store.setCLIPath("/bin/sh")
        XCTAssertNil(store.lastError)
        XCTAssertNotNil(store.snapshot)
        await store.shutdown()
    }

    func testAFailedSignInIsSaidUntilTheNextReportsArrive() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = await signedOutStore([.success(signedOutSnapshot(1)), .failure(.timedOut), .success(signedOutSnapshot(1))], directory: directory)
        store.signInOpener = { _ in false }

        store.signIn(to: "openai-codex")
        await store.refresh()
        XCTAssertNotNil(store.signInFailure)
        await store.refresh()
        XCTAssertNil(store.signInFailure)
        await store.shutdown()
    }

    func testASignInOpensOneTerminalAndIsOverOnceItsAccountIsBack() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        // Two accounts are signed out, and the user signs one of them in between the last two reports.
        let store = await signedOutStore([2, 2, 1].map { .success(signedOutSnapshot($0)) }, directory: directory)
        var terminals = 0
        store.signInOpener = { _ in
            terminals += 1
            return true
        }

        store.signIn(to: "openai-codex")
        XCTAssertEqual(store.pendingSignIns, ["openai-codex": PendingSignIn(signedOut: 2)])
        // Until then the user can still be in the terminal, so a report without news settles nothing.
        await store.refresh()
        XCTAssertEqual(store.pendingSignIns, ["openai-codex": PendingSignIn(signedOut: 2)])
        await store.refresh()
        XCTAssertEqual(store.pendingSignIns, [:])
        XCTAssertEqual(terminals, 1)
        await store.shutdown()
    }

    func testCheckingASignInThatDidNotWorkLetsTheNextClickOpenAnother() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = await signedOutStore([1, 1].map { .success(signedOutSnapshot($0)) }, directory: directory)
        var terminals = 0
        store.signInOpener = { _ in
            terminals += 1
            return true
        }

        store.signIn(to: "openai-codex")
        store.signIn(to: "openai-codex")
        XCTAssertEqual(terminals, 1)
        await store.settleSignIn(to: "openai-codex")
        XCTAssertEqual(store.pendingSignIns, [:])
        store.signIn(to: "openai-codex")
        XCTAssertEqual(terminals, 2)
        await store.shutdown()
    }

    func testAnAnswerFromAntigravityAloneSettlesNothingAboutASignInToOMP() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let omp = SequencedFetcher([.success(signedOutSnapshot(1)), .success(signedOutSnapshot(1)), .failure(.timedOut), .failure(.timedOut), .success(signedOutSnapshot(1))])
        let antigravity = antigravitySampleSnapshot(usedFraction: 0.2)
        let store = UsageStore(
            persistence: AppPersistence(directoryURL: directory), fetcher: { try await omp.fetch($0) }, antigravityFetcher: { _ in antigravity }
        )
        await store.setCLIPath("/bin/sh")
        store.signInOpener = { $0.provider == "openai-codex" }
        store.signIn(to: "openai-codex")
        store.signIn(to: "cursor")
        XCTAssertNotNil(store.signInFailure)
        // OMP's answer settles the failed one, so it fails anew before OMP goes silent.
        await store.refresh()
        XCTAssertNil(store.signInFailure)
        store.signIn(to: "cursor")

        // The sign-in is over, and nobody could look at the account.
        await store.settleSignIn(to: "openai-codex")
        XCTAssertEqual(store.lastError, .timedOut)
        XCTAssertEqual(store.pendingSignIns, ["openai-codex": PendingSignIn(signedOut: 1, isOver: true)])
        XCTAssertNotNil(store.signInFailure)
        await store.refresh()
        XCTAssertEqual(store.pendingSignIns.count, 1)
        await store.refresh()
        XCTAssertNil(store.lastError)
        XCTAssertEqual(store.pendingSignIns, [:])
        XCTAssertNil(store.signInFailure)
        await store.shutdown()
    }

    func testTheEndOfTheScriptAndAnOpenedPanelEachLookForTheAccount() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        // A provider of its own, because the whole system hears the script.
        let provider = "synthetic-\(UUID().uuidString)"
        let snapshots = [1, 1, 1, 0].map { signedOutSnapshot($0, provider: provider) }
        let store = await signedOutStore(snapshots.map { .success($0) }, directory: directory)
        func waitFor(_ snapshot: UsageSnapshot) async throws {
            for _ in 0..<250 where store.snapshot?.revision != snapshot.revision { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertEqual(store.snapshot?.revision, snapshot.revision)
        }
        var endedNotification: String?
        store.signInOpener = { command in
            endedNotification = command.endedNotification
            return true
        }

        store.signIn(to: provider)
        notify_post(try XCTUnwrap(endedNotification))
        try await waitFor(snapshots[1])
        XCTAssertEqual(store.pendingSignIns, [:])

        // This time the script never reports, as when the Mac goes down, and the user comes back to the panel twice.
        store.signIn(to: provider)
        await store.panelOpened()
        try await waitFor(snapshots[2])
        XCTAssertEqual(store.pendingSignIns, [provider: PendingSignIn(signedOut: 1)])
        await store.panelOpened()
        try await waitFor(snapshots[3])
        XCTAssertEqual(store.pendingSignIns, [:])
        await store.shutdown()
    }

    func testAnOfferIsWithdrawnOnceAReportShowsTheAccountReadyAndFollowsItWhileItIsOut() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        func codex(_ used: Double, _ hours: Double) -> UsageSnapshot {
            UsageSnapshot(generatedAt: Date(), reportDrafts: [Fixture.report("openai-codex", "acct-1", fetchedAt: Date(), resetCredits: ResetCredits(available: 2), [
                Fixture.quota("openai-codex", "openai-codex:secondary", "7 days", used: used, window: ("7 days", 168), resetsAt: Date(timeIntervalSince1970: 1_900_000_000 + hours * 3_600))
            ])])
        }
        let fetcher = SequencedFetcher([.success(codex(100, 1)), .success(codex(100, 5)), .success(codex(0, 168))])
        let store = UsageStore(persistence: AppPersistence(directoryURL: directory)) { try await fetcher.fetch($0) }
        let spends = HelloRecorder()
        store.savedResetLoader = { _, _ in [Self.login(3, "acct-1")] }
        store.resetSpender = { target, _ in await spends.record(target) }
        await store.refresh()
        let detail = try XCTUnwrap(store.snapshot?.providerDetail(of: "openai-codex", now: Date()))
        await store.requestReset(for: detail.accounts[0], of: detail)
        XCTAssertEqual(store.resetStage?.spoken, "Use a saved reset on Codex?")

        await store.refresh()
        guard case .offered(let request, _)? = store.resetStage else { return XCTFail("An account that is still out keeps its offer.") }
        XCTAssertEqual(request.clearsAt, Date(timeIntervalSince1970: 1_900_000_000 + 5 * 3_600))
        // A voice hears of the offer once, so what it says must not change with the time.
        XCTAssertEqual(store.resetStage?.spoken, "Use a saved reset on Codex?")
        await store.refresh()
        guard case .finished(_, let message, true)? = store.resetStage else { return XCTFail("An account that is back needs no reset.") }
        XCTAssertEqual(message, "Codex is back on its own. No reset was used.")
        XCTAssertEqual(store.resetStage?.spoken, message)
        await store.spendOfferedReset()
        let spent = await spends.providers
        XCTAssertEqual(spent, [])
        await store.shutdown()
    }

    func testAReportThatComesWhileOMPLooksForASavedResetCanEndTheOfferBeforeItShows() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fetcher = SequencedFetcher([.success(resetCandidate(used: 100)), .success(resetCandidate(used: 0))])
        let store = UsageStore(persistence: AppPersistence(directoryURL: directory)) { try await fetcher.fetch($0) }
        let answer = AsyncStream<[SavedResetLogin]>.makeStream()
        store.savedResetLoader = { _, _ in
            for await logins in answer.stream { return logins }
            return []
        }
        let spends = HelloRecorder()
        store.resetSpender = { target, _ in await spends.record(target) }
        await store.refresh()
        let detail = try XCTUnwrap(store.snapshot?.providerDetail(of: "openai-codex", now: Date()))

        let request = Task { await store.requestReset(for: detail.accounts[0], of: detail) }
        while store.resetStage == nil { try await Task.sleep(for: .milliseconds(5)) }
        // The account comes back while OMP still looks.
        await store.refresh()
        answer.continuation.yield([Self.login(3, "acct-1")])
        await request.value

        guard case .finished(_, let message, true)? = store.resetStage else { return XCTFail("An account that is back gets no offer.") }
        XCTAssertEqual(message, "Codex is back on its own. No reset was used.")
        await store.spendOfferedReset()
        let spent = await spends.providers
        XCTAssertEqual(spent, [])
        await store.shutdown()
    }

    func testAnOfferFollowsItsAccountWhenAReportKnowsMoreOrLessAboutItOrHasNoFigures() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let blank = UsageSnapshot(generatedAt: Date(), reportDrafts: [Fixture.report("openai-codex", "acct-1", email: "a@example.invalid", fetchedAt: Date(), [])])
        let fetcher = SequencedFetcher([
            .success(resetCandidate(used: 100, email: "a@example.invalid")), .success(resetCandidate(used: 100, organizationID: "org-1", hours: 7)), .success(blank),
            .success(resetCandidate(used: 3, email: "a@example.invalid"))
        ])
        let store = UsageStore(persistence: AppPersistence(directoryURL: directory)) { try await fetcher.fetch($0) }
        store.savedResetLoader = { _, _ in [Self.login(3, "acct-1")] }
        await store.refresh()
        let detail = try XCTUnwrap(store.snapshot?.providerDetail(of: "openai-codex", now: Date()))
        await store.requestReset(for: detail.accounts[0], of: detail)

        await store.refresh()
        guard case .offered(let request, _)? = store.resetStage else { return XCTFail("The account is still out.") }
        XCTAssertEqual(request.clearsAt, Date(timeIntervalSince1970: 1_900_000_000 + 7 * 3_600))
        // A report without figures does not say that the account is back.
        await store.refresh()
        XCTAssertEqual(store.snapshot?.reports.first?.availability, .unknown)
        guard case .offered(let kept, _)? = store.resetStage else { return XCTFail("Nothing says that the account is back.") }
        XCTAssertEqual(kept.clearsAt, request.clearsAt)
        await store.refresh()
        guard case .finished(_, _, true)? = store.resetStage else { return XCTFail("The account is back.") }
        await store.shutdown()
    }

    func testAnOfferNeverPassesToAnotherLoginOfTheSameEmail() async throws {
        // One email in two organizations, and OMP does not always know which one the first account is in.
        func snapshot(_ first: (used: Double, organization: String?)?, _ second: (used: Double, hours: Double)) -> UsageSnapshot {
            func codex(_ used: Double, _ organization: String?, _ hours: Double) -> UsageReportDraft {
                Fixture.report(
                    "openai-codex", "acct", email: "a@example.invalid", organizationID: organization, fetchedAt: Date(), resetCredits: ResetCredits(available: 2),
                    [Fixture.quota(
                        "openai-codex", "openai-codex:secondary", "7 days", used: used, window: ("7 days", 168),
                        resetsAt: Date(timeIntervalSince1970: 1_900_000_000 + hours * 3_600)
                    )]
                )
            }
            return UsageSnapshot(generatedAt: Date(), reportDrafts: [first.map { codex($0.used, $0.organization, 5) }].compactMap { $0 } + [codex(second.used, "org-2", second.hours)])
        }
        let changed = "The accounts changed meanwhile. No reset was used.", back = "Codex 1 is back on its own. No reset was used."
        // What the reports after the offer say, and how it ends. Nil while it stands.
        let cases: [(reports: [UsageSnapshot], end: String?)] = [
            // The account is missing. Its sibling is out for longer, or ready.
            ([snapshot(nil, (100, 90))], changed),
            ([snapshot(nil, (3, 90))], changed),
            // The account is still out, or back, with its organization known or not.
            ([snapshot((100, "org-1"), (100, 90)), snapshot((100, nil), (100, 90))], nil),
            ([snapshot((3, nil), (100, 90))], back),
            ([snapshot((3, "org-1"), (100, 90))], back),
            ([snapshot((100, "org-1"), (100, 90)), snapshot((100, nil), (100, 90)), snapshot((3, "org-1"), (100, 90))], back)
        ]
        for (index, (reports, end)) in cases.enumerated() {
            let directory = temporaryDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let fetcher = SequencedFetcher(([snapshot((100, nil), (100, 90))] + reports).map { .success($0) })
            let store = UsageStore(persistence: AppPersistence(directoryURL: directory)) { try await fetcher.fetch($0) }
            store.savedResetLoader = { _, _ in
                ["org-1", "org-2"].enumerated().map { index, organization in
                    SavedResetLogin(
                        provider: "openai-codex", credentialID: index + 1,
                        facts: AccountFacts(accountID: "acct", organizationID: organization, email: "a@example.invalid"),
                        available: 2, redeemable: 2, nextCreditID: nil, obstacle: nil, credits: []
                    )
                }
            }
            await store.refresh()
            let detail = try XCTUnwrap(store.snapshot?.providerDetail(of: "openai-codex", now: Date()))
            await store.requestReset(for: detail.accounts[0], of: detail)
            for _ in reports { await store.refresh() }

            switch store.resetStage {
            case .offered(let request, let offer)?:
                XCTAssertNil(end, "case \(index)")
                XCTAssertEqual(request.accountName, "Codex 1", "case \(index)")
                XCTAssertEqual(request.clearsAt, Date(timeIntervalSince1970: 1_900_000_000 + 5 * 3_600), "case \(index)")
                XCTAssertEqual(offer.target, "openai-codex/1", "case \(index)")
            case .finished(_, let message, _)?: XCTAssertEqual(message, end, "case \(index)")
            default: XCTFail("case \(index): \(String(describing: store.resetStage))")
            }
            await store.shutdown()
        }
    }

    func testNoResetIsUsedOnceTheAccountLeavesTheListOrAnotherTakesItsNumber() async throws {
        func codex(_ id: String, _ organization: String? = nil, login: Int? = nil, used: Double = 100, hours: Double = 40) -> UsageReportDraft {
            Fixture.report(
                "openai-codex", id, organizationID: organization, loginIDs: login.map { [$0] }, fetchedAt: Date(), resetCredits: ResetCredits(available: 1),
                [Fixture.quota(
                    "openai-codex", "openai-codex:secondary", "7 days", used: used, window: ("7 days", 168),
                    resetsAt: Date(timeIntervalSince1970: 1_900_000_000 + hours * 3_600)
                )]
            )
        }
        func snapshot(_ reports: [UsageReportDraft], _ problems: [AccountProblem] = []) -> UsageSnapshot {
            UsageSnapshot(generatedAt: Date(), reportDrafts: reports, accountProblems: problems)
        }
        let newcomer = AccountProblem(
            provider: "openai-codex", kind: .noUsageData, privateDisplayLabel: nil,
            sourceAccount: SourceAccountIdentity(accountID: "b", organizationID: nil, projectID: nil), reason: nil, since: nil
        )
        let cases: [[UsageSnapshot]] = [
            // One report leaves the organization out, and the next one has another login of the same person in its place.
            [snapshot([codex("a", "org-1")]), snapshot([codex("a")]), snapshot([codex("a", "org-2", used: 5)])],
            [snapshot([codex("a", "org-1")]), snapshot([codex("a")]), snapshot([codex("a", "org-2", hours: 90)])],
            // Only OMP's number tells the other login, also when the first report gives none.
            [snapshot([codex("a", login: 1)]), snapshot([codex("a", login: 2, used: 5)])],
            [snapshot([codex("a")]), snapshot([codex("a", login: 2)])],
            // The account leaves, and a new one gets its number, with a report or without one, or no one does.
            [snapshot([codex("a", "org-1"), codex("c")]), snapshot([codex("b"), codex("c")])],
            [snapshot([codex("a", "org-1"), codex("c")]), snapshot([codex("c")], [newcomer])],
            [snapshot([codex("a", "org-1"), codex("c")]), snapshot([codex("c")])],
            [snapshot([codex("a", "org-1")]), snapshot([])],
            // One that looks the same comes once it has left.
            [snapshot([codex("a", "org-1")]), snapshot([]), snapshot([codex("a")])]
        ]
        // The lists come after the offer, or while OMP still looks for the reset.
        for (index, lists) in cases.enumerated() {
            for comesLate in [true, false] {
                let directory = temporaryDirectory()
                defer { try? FileManager.default.removeItem(at: directory) }
                let fetcher = SequencedFetcher(lists.map { .success($0) })
                let store = UsageStore(persistence: AppPersistence(directoryURL: directory)) { try await fetcher.fetch($0) }
                let answer = AsyncStream<Void>.makeStream()
                store.savedResetLoader = { _, _ in
                    for await _ in answer.stream { break }
                    return [SavedResetLogin(
                        provider: "openai-codex", credentialID: 1, facts: AccountFacts(accountID: "a", organizationID: "org-1"), available: 1, redeemable: 1,
                        nextCreditID: nil, obstacle: nil, credits: []
                    )]
                }
                let spends = HelloRecorder()
                store.resetSpender = { target, _ in await spends.record(target) }
                await store.refresh()
                let detail = try XCTUnwrap(store.snapshot?.providerDetail(of: "openai-codex", now: Date()))
                let request = Task { await store.requestReset(for: detail.accounts[0], of: detail) }
                while store.resetStage == nil { try await Task.sleep(for: .milliseconds(5)) }
                if comesLate {
                    answer.continuation.finish()
                    await request.value
                    guard case .offered? = store.resetStage else { return XCTFail("case \(index): nothing was offered") }
                }
                for _ in lists.dropFirst() { await store.refresh() }
                answer.continuation.finish()
                await request.value

                guard case .finished(_, let message, false)? = store.resetStage else { return XCTFail("case \(index): \(String(describing: store.resetStage))") }
                XCTAssertEqual(message, "The accounts changed meanwhile. No reset was used.", "case \(index)")
                await store.spendOfferedReset()
                let spent = await spends.providers
                XCTAssertEqual(spent, [], "case \(index)")
                await store.shutdown()
            }
        }
    }

    func testAWeekThatBeganWhileAnAccountWasOffTheListStillGetsItsHello() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        func claude(_ id: String, _ used: Double, _ days: Double) -> UsageReportDraft { Fixture.claude(id, week: used, weekResets: weekReset(days), fetchedAt: Date()) }
        // The second and the third account leave, and the third one returns first, as the second.
        let fetcher = SequencedFetcher([
            [claude("a", 10, 5), claude("b", 10, 5), claude("c", 60, 2)], [claude("a", 10, 5)], [claude("a", 10, 5), claude("c", 0, 9)]
        ].map { .success(UsageSnapshot(generatedAt: Date(), reportDrafts: $0)) })
        let store = UsageStore(persistence: AppPersistence(directoryURL: directory)) { try await fetcher.fetch($0) }
        let hellos = HelloRecorder()
        store.helloSender = { provider, _ in await hellos.record(provider) }
        await store.setStartsIdleWindows(true)

        for _ in 0..<3 {
            await store.refresh()
            await store.helloTask?.value
        }

        XCTAssertEqual(store.snapshot?.accountNumbers, [1, 2])
        let greeted = await hellos.providers
        XCTAssertEqual(greeted, ["anthropic"])
        await store.shutdown()
    }

    func testOMPsReportsShowWhileAntigravityStillAnswersAndEverythingElseHappensOnce() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        func claude(_ week: Double, _ days: Double) -> UsageSnapshot {
            UsageSnapshot(generatedAt: Date(), reportDrafts: [Fixture.claude("a", week: week, weekResets: weekReset(days), fetchedAt: Date())])
        }
        let first = antigravitySampleSnapshot(usedFraction: 0.2), second = antigravitySampleSnapshot(usedFraction: 0.3)
        let omp = SequencedFetcher([.success(claude(100, 2)), .success(claude(0, 9))])
        let agy = GatedFetcher(result: second)
        let calls = HelloRecorder()
        let store = UsageStore(
            persistence: AppPersistence(directoryURL: directory),
            fetcher: { try await omp.fetch($0) },
            antigravityFetcher: { configuration in
                await calls.record("agy")
                if await calls.providers.count == 1 { return first }
                return try await agy.fetch(configuration)
            }
        )
        let alerts = RecordingAlertDelivery(allows: true), hellos = HelloRecorder()
        store.alertDelivery = alerts
        store.helloSender = { provider, _ in await hellos.record(provider) }
        await store.setAlert(.back, isOn: true)
        await store.setStartsIdleWindows(true)
        await store.refresh()

        let slow = Task { await store.refresh() }
        await agy.waitForFirstCall()
        func claudeShare() -> Double? { store.snapshot?.providerUsage(now: Date()).first { $0.provider == "anthropic" }?.usedFraction }
        for _ in 0..<250 where claudeShare() != 0 { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(claudeShare(), 0)
        XCTAssertTrue(store.isRefreshing)
        // Antigravity keeps its last report until the new one lands, and nothing that must happen once has happened yet.
        XCTAssertEqual(store.snapshot?.providerUsage(now: Date()).map(\.provider), ["anthropic", "antigravity"])
        let early = await alerts.titles
        XCTAssertEqual(early, [])

        await agy.releaseFirstCall()
        await slow.value
        XCTAssertFalse(store.isRefreshing)
        XCTAssertEqual(store.snapshot?.providerUsage(now: Date()).last?.usedFraction ?? 0, 0.3, accuracy: 0.001)
        await store.helloTask?.value
        let told = await alerts.titles, greeted = await hellos.providers
        XCTAssertEqual(told, ["Claude is back"])
        XCTAssertEqual(greeted, ["anthropic"])
        await store.shutdown()
    }

    func testTheSaveWarningEndsOnceTheFileThatFailedIsSavedAndNotBefore() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        // A folder in the place of settings.json keeps only that file from being replaced.
        let settings = directory.appendingPathComponent("settings.json")
        try FileManager.default.createDirectory(at: settings.appendingPathComponent("in the way"), withIntermediateDirectories: true)
        let snapshot = resetSnapshot
        let store = UsageStore(persistence: AppPersistence(directoryURL: directory)) { _ in snapshot }
        await store.refresh()
        XCTAssertFalse(store.persistenceWarning)

        await store.setMenuBarStyle(.summary)
        XCTAssertTrue(store.persistenceWarning)
        // The snapshot saves, and the settings still do not.
        await store.refresh()
        XCTAssertNil(store.lastError)
        XCTAssertTrue(store.persistenceWarning)
        try FileManager.default.removeItem(at: settings)
        await store.refresh()
        XCTAssertFalse(store.persistenceWarning)
        let saved = await AppPersistence(directoryURL: directory).load()
        XCTAssertEqual(saved.settings.menuBarStyle, .summary)
        await store.shutdown()
    }

    func testAPermissionGivenInSystemSettingsIsNoticedTheNextTimeThePanelOpens() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = UsageStore(persistence: AppPersistence(directoryURL: directory)) { _ in throw OMPClientError.invalidResponse }
        store.alertDelivery = RecordingAlertDelivery(allows: false)
        await store.setAlert(.back, isOn: true)
        XCTAssertTrue(store.alertsAreBlocked)

        store.alertDelivery = RecordingAlertDelivery(allows: true)
        await store.panelOpened()
        XCTAssertFalse(store.alertsAreBlocked)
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

    // One Codex account with resets saved, which comes back this long after a fixed time.
    private func resetCandidate(used: Double, email: String? = nil, organizationID: String? = nil, hours: Double = 1) -> UsageSnapshot {
        UsageSnapshot(generatedAt: Date(), reportDrafts: [
            Fixture.report(
                "openai-codex", "acct-1", email: email, organizationID: organizationID, fetchedAt: Date(), resetCredits: ResetCredits(available: 2),
                [Fixture.quota(
                    "openai-codex", "openai-codex:secondary", "7 days", used: used, window: ("7 days", 168),
                    resetsAt: Date(timeIntervalSince1970: 1_900_000_000 + hours * 3_600)
                )]
            )
        ])
    }

    private func signedOutSnapshot(_ count: Int, provider: String = "openai-codex") -> UsageSnapshot {
        UsageSnapshot(
            generatedAt: Date(), reportDrafts: [Fixture.claude("a", week: 20, fetchedAt: Date())],
            accountProblems: (0..<count).map { RealisticFixture.problem(provider: provider, label: "signed-out-\($0)@example.com") }
        )
    }

    // A store with a tool that a sign-in can run. The first outcome is on the panel, and each refresh takes the next one.
    private func signedOutStore(_ outcomes: [Result<UsageSnapshot, OMPClientError>], directory: URL) async -> UsageStore {
        let fetcher = SequencedFetcher(outcomes)
        let store = UsageStore(persistence: AppPersistence(directoryURL: directory)) { try await fetcher.fetch($0) }
        await store.setCLIPath("/bin/sh")
        return store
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
