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

    func testAShortageIsToldOnceForEachCycleOfALongWindow() throws {
        var tracker = UsageAlertTracker()
        func fast(_ used: Double, resetsIn: Double) -> [UsageReportDraft] { [Fixture.claude("a", week: used, weekResets: hours(resetsIn)), Fixture.claude("b", week: 1)] }

        let first = alerts(&tracker, fast(67, resetsIn: 107))

        XCTAssertEqual(first.map(\.kind), [.runsOutEarly])
        XCTAssertEqual(try XCTUnwrap(first.first).title, "Claude 1 will run out early")
        // 1.8 billion seconds is Friday 08:00 UTC, and the quota runs out 30 hours later.
        XCTAssertEqual(
            try XCTUnwrap(first.first).body.replacingOccurrences(of: "\u{202F}", with: " "),
            "At this pace 7d runs out Sat 2:02 PM, 3d 4h before it resets."
        )
        // The reset time can move by seconds from one report to the next.
        XCTAssertEqual(alerts(&tracker, fast(68, resetsIn: 107.002)), [])
        XCTAssertEqual(alerts(&tracker, fast(20, resetsIn: 107)), [])
        XCTAssertEqual(alerts(&tracker, fast(70, resetsIn: 107)), [])
        XCTAssertEqual(alerts(&tracker, fast(67, resetsIn: 107 + 24)).map(\.kind), [.runsOutEarly])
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
            [["Codex needs sign-in", "Refresh token not found or invalid."]]
        )
        XCTAssertEqual(alerts(&tracker, [], [first]), [])
        XCTAssertEqual(alerts(&tracker, [], [first, signedOut("two@example.com", at: -1), signedOut("three@example.com", at: -1)]).map(\.body), ["2 accounts were signed out."])
        XCTAssertEqual(alerts(&tracker, [], [signedOut("one@example.com", at: -0.5)]).map(\.title), ["Codex needs sign-in"])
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
