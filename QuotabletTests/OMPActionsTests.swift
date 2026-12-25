import Darwin
import Foundation
import notify
import XCTest

final class OMPActionsTests: XCTestCase {
    func testHistoryAsksOMPForAMonthOfOneProviderAndGroupsItsReadings() async throws {
        let stub = try StubOMP("""
        [ "$*" = "usage --history --json --days 30 --provider anthropic" ] || exit 64
        cat <<'JSON'
        {"generatedAt":1800000000000,"sinceMs":1797408000000,"entries":[
          {"recordedAt":1799990000000,"provider":"anthropic","accountKey":"oauth|account:acct-1|email:one@example.com|org:org-1","email":"One@example.com","accountId":"acct-1","limitId":"anthropic:7d","label":"Claude 7 Day","windowLabel":"7 Day","usedFraction":0.4,"status":"ok","resetsAt":1800400000000},
          {"recordedAt":1799980000000,"provider":"anthropic","accountKey":"oauth|account:acct-1|email:one@example.com|org:org-1","limitId":"anthropic:7d","label":"Claude 7 Day","usedFraction":0.3},
          {"recordedAt":1799990000000,"provider":"anthropic","accountKey":"oauth|account:acct-1|email:one@example.com|org:org-1","limitId":"anthropic:5h","label":"Claude 5 Hour"},
          {"recordedAt":"unreadable","provider":"anthropic"},
          {"recordedAt":1799990000000,"provider":"openai-codex","accountKey":"oauth|account:x","limitId":"openai-codex:primary","label":"5 hours","usedFraction":0.9}
        ]}
        JSON
        """)
        defer { stub.remove() }

        let history = try await OMPClient().history(provider: "anthropic", configuration: stub.configuration)

        // The readings without a figure, the unreadable one and the other provider's are left out.
        XCTAssertEqual(history.series.count, 1)
        let series = try XCTUnwrap(history.series.first)
        XCTAssertEqual(series.limitID, "anthropic:7d")
        XCTAssertEqual(series.account, AccountFacts(accountID: "acct-1", organizationID: "org-1", email: "one@example.com"))
        XCTAssertEqual(series.samples, [
            UsageSample(at: Date(timeIntervalSince1970: 1_799_980_000), used: 0.3, resetsAt: nil),
            UsageSample(at: Date(timeIntervalSince1970: 1_799_990_000), used: 0.4, resetsAt: Date(timeIntervalSince1970: 1_800_400_000))
        ])
    }

    func testSavedResetsNameTheLoginAndTheResetToSpend() async throws {
        let stub = try StubOMP("""
        [ "$*" = "usage reset --json --provider openai-codex" ] || exit 64
        cat <<'JSON'
        {"generatedAt":1800000000000,"accounts":[
          {"provider":"openai-codex","credentialId":3,"email":"Dev@example.com","accountId":"acct-1","availableCount":2,"redeemableCount":2,"nextCreditId":"credit-a","soonestExpiry":"2027-01-20T08:00:00Z",
           "credits":[{"id":"credit-a","usable":true,"expiresAt":"2027-01-20T08:00:00Z"},{"id":"credit-b","usable":true,"expiresAt":"odd"}]},
          {"provider":"openai-codex","credentialId":4,"accountId":"acct-2","availableCount":1,"redeemableCount":0,"unavailableReason":"no window is at its limit","credits":[]},
          {"provider":"openai-codex"}
        ]}
        JSON
        """)
        defer { stub.remove() }

        let logins = try await OMPClient().savedResets(provider: "openai-codex", configuration: stub.configuration)

        XCTAssertEqual(logins.map(\.credentialID), [3, 4])
        XCTAssertEqual(logins[0].facts, AccountFacts(accountID: "acct-1", email: "dev@example.com"))
        XCTAssertEqual(try logins[0].offer.get(), SavedResetOffer(
            target: "openai-codex/3:credit-a", available: 2, clears: [], expiresAt: try Date("2027-01-20T08:00:00Z", strategy: .iso8601)
        ))
        XCTAssertEqual(logins[1].offer, .failure(.refused("No saved reset can be used now: no window is at its limit.")))
    }

    func testAnOfferExplainsWhatTheUserGivesUp() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let login = SavedResetLogin(
            provider: "anthropic", credentialID: 5, facts: AccountFacts(), available: 1, redeemable: 1, nextCreditID: nil, obstacle: nil,
            credits: [.init(id: "a", clears: ["anthropic:5h", "anthropic:7d:fable"], isUsable: true, expiresAt: now.addingTimeInterval(86_400))]
        )

        let offer = try? login.offer.get()

        XCTAssertEqual(offer?.target, "anthropic/5")
        XCTAssertEqual(offer?.explanation(clearsAt: now.addingTimeInterval(2_880), now: now), [
            "It clears the 5-hour and 7-day Fable limits.",
            "Without it, the account is back in 48 minutes.",
            "You have 1 saved reset. It expires in 1 day."
        ])
        XCTAssertEqual(SavedResetOffer(target: "x/1", available: 2, clears: [], expiresAt: nil).explanation(clearsAt: nil, now: now), [
            "The provider decides which limits it clears.",
            "You have 2 saved resets."
        ])
        // Past its reset time the account may be back, and a used reset would be wasted on it.
        XCTAssertEqual(SavedResetOffer(target: "x/1", available: 2, clears: ["5-hour"], expiresAt: now.addingTimeInterval(86_400)).explanation(clearsAt: now, now: now), [
            "It clears the 5-hour limit.",
            "Its reset time has passed, so it may be back already. Refresh before you use one.",
            "You have 2 saved resets. This one expires in 1 day."
        ])
    }

    func testSpendingNamesTheTargetMasksTheAccountAndPassesOnOMPsRefusal() async throws {
        let accepting = try StubOMP(#"[ "$*" = "usage reset openai-codex/3:credit-a --redact" ] || exit 64"#)
        let refusing = try StubOMP(#"printf '\033[31mper… (Codex): no saved resets available to spend.\033[39m\n  at internal.ts:12\n' >&2; exit 1"#)
        let silent = try StubOMP("exit 1")
        defer { [accepting, refusing, silent].forEach { $0.remove() } }

        try await OMPClient().spendReset("openai-codex/3:credit-a", configuration: accepting.configuration)

        for (stub, message) in [(refusing, "per… (Codex): no saved resets available to spend."), (silent, "OMP did not use the reset.")] {
            do {
                try await OMPClient().spendReset("openai-codex/3", configuration: stub.configuration)
                XCTFail("A refused spend must not read as done.")
            } catch let error as SavedResetError {
                XCTAssertEqual(error, .refused(message))
            }
        }
    }

    func testASignInRunsTheProvidersOwnCLIInAScriptThatRemovesItself() throws {
        let stub = try StubOMP("exit 0", name: "it's omp")
        defer { stub.remove() }

        let omp = try XCTUnwrap(SignInCommand(provider: "openai-codex", omp: stub.configuration, antigravity: CLIConfiguration(executablePath: "/missing")))
        let agy = try XCTUnwrap(SignInCommand(provider: "antigravity", omp: CLIConfiguration(executablePath: "/missing"), antigravity: stub.configuration))

        XCTAssertEqual(omp.arguments, ["login", "openai-codex"])
        XCTAssertEqual(agy.arguments, ["login"])
        XCTAssertTrue(omp.script.hasPrefix("#!/bin/zsh\nrm -f -- \"$0\""))
        XCTAssertTrue(omp.script.contains("/it'\\''s omp' 'login' 'openai-codex'"))
        // What a message names, and what the user can paste into a terminal.
        XCTAssertEqual(omp.name, "it's omp login openai-codex")
        XCTAssertEqual(omp.line, "'\(stub.executable.path.replacingOccurrences(of: "'", with: "'\\''"))' login openai-codex")
        XCTAssertEqual([omp, agy].map(\.endedNotification), ["com.quotablet.sign-in-ended.openai-codex", "com.quotablet.sign-in-ended.antigravity"])
        XCTAssertThrowsError(try SignInCommand(provider: "anthropic", omp: CLIConfiguration(executablePath: "/missing"), antigravity: stub.configuration))
    }

    func testAProviderIdThatIsNotAPlainNameIsNeverPassedOn() throws {
        let stub = try StubOMP("exit 0")
        defer { stub.remove() }

        for id in ["", "--api-key", "a b", "x;rm", "$(id)", "a'b", "../x", "a\nb"] {
            XCTAssertNil(try SignInCommand(provider: id, omp: stub.configuration, antigravity: stub.configuration), id)
        }
    }

    // The script is run as the terminal would run it, with a stand-in for OMP that writes down how it was called.
    func testTheSignInScriptRunsTheCommandAndLeavesNothingBehind() throws {
        let stub = try StubOMP(#"printf '%s\n' "$@" > "$(dirname "$0")/called""#, name: "it's omp")
        defer { stub.remove() }
        let command = try XCTUnwrap(SignInCommand(provider: "xai-oauth", omp: stub.configuration, antigravity: stub.configuration))
        let folder = stub.directory.appendingPathComponent("script", isDirectory: true)
        let file = folder.appendingPathComponent("Sign In.command")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try command.script.write(to: file, atomically: true, encoding: .utf8)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-f", file.path]
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()

        XCTAssertEqual(process.terminationStatus, 0)
        XCTAssertEqual(try String(contentsOf: stub.directory.appendingPathComponent("called"), encoding: .utf8), "login\nxai-oauth\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
    }

    // However the script ends, the system tells whoever listens. A closed terminal window hangs the script up.
    func testTheSignInScriptReportsItsEndAlsoWhenItsWindowCloses() async throws {
        let stub = try StubOMP(#"touch "$(dirname "$0")/started"; sleep 0.4"#)
        defer { stub.remove() }
        // A provider of its own, so no other test hears it and it hears none.
        let command = try XCTUnwrap(SignInCommand(provider: "synthetic-\(UUID().uuidString)", omp: stub.configuration, antigravity: stub.configuration))
        var token: Int32 = 0
        XCTAssertEqual(notify_register_check(command.endedNotification, &token), UInt32(NOTIFY_STATUS_OK))
        defer { notify_cancel(token) }
        func reportsAnEnd() -> Bool {
            var isNew: Int32 = 0
            notify_check(token, &isNew)
            return isNew != 0
        }
        // The first check after a registration always says yes.
        _ = reportsAnEnd()

        for isClosed in [false, true] {
            let folder = stub.directory.appendingPathComponent("script-\(isClosed)", isDirectory: true)
            let file = folder.appendingPathComponent("Sign In.command")
            let started = stub.directory.appendingPathComponent("started")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try command.script.write(to: file, atomically: true, encoding: .utf8)
            try? FileManager.default.removeItem(at: started)

            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/zsh")
            process.arguments = ["-f", file.path]
            process.standardOutput = FileHandle.nullDevice
            try process.run()
            while !FileManager.default.fileExists(atPath: started.path) { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertFalse(reportsAnEnd())
            if isClosed { Darwin.kill(process.processIdentifier, SIGHUP) }
            // Not waitUntilExit, which can wait forever when the test resumes on another thread than the one that started the script.
            while process.isRunning { try await Task.sleep(for: .milliseconds(5)) }

            XCTAssertTrue(reportsAnEnd(), "window closed: \(isClosed)")
        }
    }
}

// A shell script that stands in for the omp executable.
private struct StubOMP {
    let directory: URL
    let executable: URL

    var configuration: CLIConfiguration { CLIConfiguration(executablePath: executable.path, homeDirectory: directory) }

    init(_ body: String, name: String = "synthetic-omp") throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("QuotabletOMPTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        executable = directory.appendingPathComponent(name)
        try "#!/bin/sh\n\(body)\n".write(to: executable, atomically: true, encoding: .utf8)
        guard Darwin.chmod(executable.path, mode_t(S_IRUSR | S_IWUSR | S_IXUSR)) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
    }

    func remove() {
        try? FileManager.default.removeItem(at: directory)
    }
}
