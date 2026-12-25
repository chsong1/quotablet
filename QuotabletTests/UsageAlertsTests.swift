import Foundation
import XCTest

final class UsageAlertsTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testAnAccountIsBackOnceAfterItWasOut() {
        var tracker = UsageAlertTracker()
        let out = [Fixture.claude("a", week: 100, weekResets: hours(1)), Fixture.claude("b", week: 40)]
        let ready = [Fixture.claude("a", week: 0, weekResets: hours(168)), Fixture.claude("b", week: 41)]

        XCTAssertEqual(alerts(&tracker, ready), [])
        XCTAssertEqual(alerts(&tracker, out), [])
        XCTAssertEqual(alerts(&tracker, ready).map { [$0.title, $0.body] }, [["Claude 1 is back", "All 2 accounts ready."]])
        XCTAssertEqual(alerts(&tracker, ready), [])
    }

    func testAccountsOfOneProviderThatComeBackTogetherShareAnAlert() {
        var tracker = UsageAlertTracker()

        _ = alerts(&tracker, [Fixture.claude("a", week: 100), Fixture.claude("b", week: 100), Fixture.claude("c", week: 100)])
        let back = alerts(&tracker, [Fixture.claude("a", week: 1), Fixture.claude("b", week: 100), Fixture.claude("c", week: 1)])

        XCTAssertEqual(back.map { [$0.title, $0.body] }, [["Claude 1 and 3 are back", "2 of 3 accounts ready."]])
    }

    func testAProviderMissingFromOneSnapshotIsNotTakenForAReturn() {
        var tracker = UsageAlertTracker()
        let out = Fixture.claude("a", week: 100)

        XCTAssertEqual(alerts(&tracker, [out]), [])
        XCTAssertEqual(alerts(&tracker, []), [])
        XCTAssertEqual(alerts(&tracker, [out]), [])
        XCTAssertEqual(alerts(&tracker, [Fixture.claude("a", week: 2)]).map(\.title), ["Claude is back"])
    }

    func testAProvidersOnlyAccountIsReadyToUseAgainAndNeedsNoCount() {
        var tracker = UsageAlertTracker()

        _ = alerts(&tracker, [Fixture.claude("a", week: 100)])

        XCTAssertEqual(alerts(&tracker, [Fixture.claude("a", week: 2)]).map(\.body), ["Ready to use again."])
    }

    func testAShortageIsToldOnceForEachCycleOfALongWindow() throws {
        var tracker = UsageAlertTracker()
        func fast(_ used: Double, resetsIn: Double) -> [UsageReportDraft] { [Fixture.claude("a", week: used, weekResets: hours(resetsIn)), Fixture.claude("b", week: 1)] }

        let first = alerts(&tracker, fast(67, resetsIn: 107))

        XCTAssertEqual(first.map(\.kind), [.runsOutEarly])
        XCTAssertEqual(try XCTUnwrap(first.first).title, "Claude 1 will run out early")
        // 1.8 billion seconds is Friday 08:00 UTC, and the quota runs out 30 hours later.
        XCTAssertEqual(
            try XCTUnwrap(first.first).body.replacingOccurrences(of: "\u{202F}", with: " "),
            "At this pace its 7 day limit runs out Sat around 2 PM, 3 days before it resets."
        )
        // The reset time can move by seconds from one report to the next.
        XCTAssertEqual(alerts(&tracker, fast(68, resetsIn: 107.002)), [])
        XCTAssertEqual(alerts(&tracker, fast(20, resetsIn: 107)), [])
        XCTAssertEqual(alerts(&tracker, fast(70, resetsIn: 107)), [])
        XCTAssertEqual(alerts(&tracker, fast(67, resetsIn: 107 + 24)).map(\.kind), [.runsOutEarly])
    }

    func testAnEstimateIsToldToTheNearestHourOnTheClockOfTheRegion() throws {
        // 1.8 billion seconds is Friday 08:00 UTC. A week that is used this evenly runs out this many hours later.
        func body(_ region: String, runsOutInHours: Double) throws -> String {
            var tracker = UsageAlertTracker()
            let passed = 168.0 - 107
            let used = 100 * passed / (passed + runsOutInHours)
            let snapshot = UsageSnapshot(generatedAt: now, reportDrafts: [Fixture.claude("a", week: used, weekResets: hours(107))])
            let alert = tracker.alerts(for: snapshot, now: now, locale: Locale(identifier: region), timeZone: .gmt).first
            return try XCTUnwrap(alert).body.replacingOccurrences(of: "\u{202F}", with: " ")
        }

        XCTAssertTrue(try body("en_US", runsOutInHours: 30.2).contains("runs out Sat around 2 PM, "))
        // A bare "14" would read as a day of the month.
        XCTAssertTrue(try body("en_GB", runsOutInHours: 30.2).contains("runs out Sat around 14:00, "))
        XCTAssertTrue(try body("en_DE", runsOutInHours: 30.8).contains("runs out Sat around 15:00, "))
        // The nearest hour can be on the next day.
        XCTAssertTrue(try body("en_GB", runsOutInHours: 39.8).contains("runs out Sun around 00:00, "))
    }

    func testAnAlertComesOnceThoughAReportLeavesOutAnAccountOrAFactAboutOne() {
        // Follows the snapshots as the store does, so each account keeps its number.
        func titles(_ lists: [[UsageReportDraft]]) -> [[String]] {
            var tracker = UsageAlertTracker()
            var last: UsageSnapshot?
            return lists.map { reports in
                let snapshot = UsageSnapshot(generatedAt: now, reportDrafts: reports).numbered(after: last)
                last = snapshot
                return tracker.alerts(for: snapshot, now: now).map(\.title)
            }
        }
        // Antigravity names no account, and it comes last in the list.
        func antigravity(_ used: Double) -> UsageReportDraft {
            Fixture.report("antigravity", nil, [Fixture.quota("antigravity", "gemini-weekly", "Gemini Models Weekly", used: used, window: ("Weekly", 168))])
        }
        let one = Fixture.claude("a", week: 10), two = Fixture.claude("b", week: 10)
        XCTAssertEqual(
            titles([[one, two, antigravity(100)], [one, antigravity(100)], [one, antigravity(5)], [one, two, antigravity(5)]]), [[], [], ["Antigravity is back"], []]
        )

        // OMP learns an account's organization from a look that does not always answer.
        func claude(_ organization: String?) -> UsageReportDraft {
            Fixture.report("anthropic", "a", organizationID: organization, [
                Fixture.quota("anthropic", "anthropic:7d", "Claude 7 Day", used: 67, window: ("7 Day", 168), resetsAt: hours(107))
            ])
        }
        XCTAssertEqual(titles([[claude("org")], [claude(nil)], [claude("org")]]), [["Claude will run out early"], [], []])
        // An account that takes the number of one that was out is not back.
        XCTAssertEqual(titles([[Fixture.claude("a", week: 100), two], [two], [Fixture.claude("c", week: 1), two]]), [[], [], []])
        // Its id can be missing too, and then the email says who it is.
        func early(_ id: String?) -> UsageReportDraft {
            Fixture.report("anthropic", id, email: "a@example.invalid", [
                Fixture.quota("anthropic", "anthropic:7d", "Claude 7 Day", used: 67, window: ("7 Day", 168), resetsAt: hours(107))
            ])
        }
        XCTAssertEqual(titles([[early("a"), two], [early(nil), two], [early("a"), two]]), [["Claude 1 will run out early"], [], []])
        // Two accounts leave the list, and the third one returns first, as the second.
        let fast = Fixture.claude("c", week: 67, weekResets: hours(107)), out = Fixture.claude("c", week: 100)
        XCTAssertEqual(titles([[one, two, fast], [one], [one, fast]]), [["Claude 3 will run out early"], [], []])
        XCTAssertEqual(titles([[one, two, out], [one], [one, Fixture.claude("c", week: 2)]]), [[], [], ["Claude 2 is back"]])
        // Two logins of one person, always in the same order, and OMP knows the organization of only one.
        func login(_ organization: String?, _ used: Double) -> UsageReportDraft {
            Fixture.report("anthropic", "a", email: "a@example.invalid", organizationID: organization, [
                Fixture.quota("anthropic", "anthropic:7d", "Claude 7 Day", used: used, window: ("7 Day", 168))
            ])
        }
        // One report leaves the organization out. The first login is still out, and the second never was.
        XCTAssertEqual(titles([[login("1", 100), login(nil, 20)], [login(nil, 100), login(nil, 20)], [login("1", 100), login(nil, 20)]]), [[], [], []])
        // The first login leaves while it is out. A report without the organization of the other one does not turn that into the first.
        XCTAssertEqual(titles([[login(nil, 100), login("2", 20)], [login("2", 20)], [login(nil, 20)]]), [[], [], []])
        // The second is back, and keeps its number when the first leaves in its place.
        XCTAssertEqual(titles([[login("1", 100), login("2", 100)], [login("1", 100), login(nil, 20)], [login(nil, 20)]]), [[], ["Claude 2 is back"], []])
        // Nothing is told of an account that the panel showed as ready under the same number a report ago.
        XCTAssertEqual(titles([[login("1", 20), login(nil, 20)], [login(nil, 100), login(nil, 20)], [login("1", 100), login(nil, 20)]]), [[], [], []])
    }

    func testOMPsNumberForALoginTellsWhoAnAccountIs() {
        func titles(_ reports: [UsageReportDraft]) -> [[String]] {
            var tracker = UsageAlertTracker()
            return reports.map { alerts(&tracker, [$0]).map(\.title) }
        }
        func codex(_ id: String?, email: String? = nil, logins: [Int]?, _ used: Double) -> UsageReportDraft {
            Fixture.report("openai-codex", id, email: email, loginIDs: logins, [
                Fixture.quota("openai-codex", "openai-codex:secondary", "7 days", used: used, window: ("7 days", 168), resetsAt: hours(107))
            ])
        }
        let early = "Codex will run out early", back = "Codex is back"
        // An account with an API key has nothing but its login. A snapshot from before the numbers has not even that, and signing in again gives a new one.
        for logins in [[nil, 5, 5], [5, 5, 9], [5, 9, 9]] as [[Int?]] {
            func reports(_ used: [Double]) -> [UsageReportDraft] { zip(logins, used).map { login, used in codex(nil, logins: login.map { [$0] }, used) } }
            XCTAssertEqual(titles(reports([67, 67, 67])), [[early], [], []], "\(logins)")
            XCTAssertEqual(titles(reports([100, 100, 5])), [[], [], [back]], "\(logins)")
            XCTAssertEqual(titles(reports([100, 5, 5])), [[], [back], []], "\(logins)")
        }
        // OMP joins the reports of two logins of one email, and gives the id of the one that it read last.
        func joined(_ id: String, _ used: Double) -> UsageReportDraft { codex(id, email: "a@example.invalid", logins: [3, 4], used) }
        XCTAssertEqual(titles([joined("a", 67), joined("b", 67), joined("a", 67)]), [[early], [], []])
        XCTAssertEqual(titles([joined("a", 100), joined("b", 5)]), [[], [back]])
        // Another profile of OMP has the same number for another account.
        XCTAssertEqual(titles([
            codex("home", email: "home@example.invalid", logins: [1], 100), codex("work", email: "work@example.invalid", logins: [1], 5)
        ]), [[], []])
    }

    func testACycleThatEndsHalfPastAnHourIsStillToldOnce() {
        var tracker = UsageAlertTracker()
        func fast(resetsIn: Double) -> [UsageReportDraft] { [Fixture.claude("a", week: 67, weekResets: hours(resetsIn))] }

        XCTAssertEqual(alerts(&tracker, fast(resetsIn: 107.5)).map(\.title), ["Claude will run out early"])
        // A tenth of a second earlier.
        XCTAssertEqual(alerts(&tracker, fast(resetsIn: 107.5 - 0.1 / 3_600)), [])
    }

    func testAFiveHourWindowThatWillRunOutIsNotWorthAnAlert() {
        var tracker = UsageAlertTracker()

        XCTAssertEqual(alerts(&tracker, [Fixture.claude("a", fiveHour: 70, fiveHourResets: hours(3), week: 5, weekResets: hours(100))]), [])
    }

    func testASignOutIsToldOnceAndAgainWhenItHappensAnew() {
        var tracker = UsageAlertTracker()
        func signedOut(_ label: String, at hour: Double) -> AccountProblem {
            RealisticFixture.problem(provider: "openai-codex", label: label, reason: "Refresh token not found or invalid", since: hours(hour))
        }
        let first = signedOut("one@example.com", at: -3)

        XCTAssertEqual(
            alerts(&tracker, [], [first]).map { [$0.title, $0.body] },
            [["A Codex account needs sign-in", "Refresh token not found or invalid. Open Quotablet to sign in."]]
        )
        XCTAssertEqual(alerts(&tracker, [], [first]), [])
        XCTAssertEqual(
            alerts(&tracker, [], [first, signedOut("two@example.com", at: -1), signedOut("three@example.com", at: -1)]).map { [$0.title, $0.body] },
            [["2 Codex accounts need sign-in", "Open Quotablet to sign in."]]
        )
        XCTAssertEqual(alerts(&tracker, [], [signedOut("one@example.com", at: -0.5)]).map(\.title), ["A Codex account needs sign-in"])
        // An account that is signed in and only lacks a report needs nothing from the user.
        XCTAssertEqual(alerts(&tracker, [], [RealisticFixture.problem(.noUsageData)]), [])
    }

    func testNoAlertNamesAnEmailBecauseItCanShowOnALockedScreen() {
        var tracker = UsageAlertTracker()
        let email = "person@example.com"

        _ = alerts(&tracker, [Fixture.claude("a", email: email, week: 100), Fixture.claude("b", email: "b@example.com", week: 1)])
        let told = alerts(&tracker, [Fixture.claude("a", email: email, week: 67, weekResets: hours(107)), Fixture.claude("b", email: "b@example.com", week: 1)], [
            RealisticFixture.problem(label: email, reason: "Refresh token not found or invalid", since: hours(-1))
        ])

        XCTAssertEqual(Set(told.map(\.kind)), Set(UsageAlertKind.allCases))
        XCTAssertFalse(told.contains { "\($0.title) \($0.body)".contains("@") })
    }

    func testWhatWasTrueInTheSavedSnapshotIsOldNews() {
        var tracker = UsageAlertTracker()
        let reports = [Fixture.claude("a", week: 67, weekResets: hours(107)), Fixture.claude("b", week: 100, weekResets: hours(30))]
        let problems = [RealisticFixture.problem(label: "x@example.com", since: hours(-5))]

        tracker.prime(with: UsageSnapshot(generatedAt: now, reportDrafts: reports, accountProblems: problems), now: now)

        XCTAssertEqual(alerts(&tracker, reports, problems), [])
        // The account that was out before the launch is news when it returns.
        XCTAssertEqual(alerts(&tracker, [reports[0], Fixture.claude("b", week: 3)], problems).map(\.title), ["Claude 2 is back"])
    }

    private func hours(_ hours: Double) -> Date { now.addingTimeInterval(hours * 3_600) }

    private func alerts(_ tracker: inout UsageAlertTracker, _ reports: [UsageReportDraft], _ problems: [AccountProblem] = []) -> [UsageAlert] {
        tracker.alerts(
            for: UsageSnapshot(generatedAt: now, reportDrafts: reports, accountProblems: problems),
            now: now,
            locale: Locale(identifier: "en_US"),
            timeZone: TimeZone(identifier: "UTC") ?? .current
        )
    }
}
