import Foundation
import XCTest

final class AccountFactsTests: XCTestCase {
    func testACandidateBelongsToTheOneAccountItSharesTheMostFactsWith() {
        let accounts = [
            AccountFacts(accountID: "acct-1", organizationID: "org-1", email: "person@example.com"),
            AccountFacts(accountID: "acct-1", organizationID: "org-2", email: "person@example.com"),
            AccountFacts(email: "other@example.com")
        ]
        let candidates = [
            AccountFacts(accountID: "acct-1", organizationID: "org-2", email: "PERSON@example.com"),
            AccountFacts(email: "other@example.com"),
            // Fits the first two accounts equally well, so it is taken for neither.
            AccountFacts(accountID: "acct-1", email: "person@example.com"),
            // Shares an email with the first and differs in its account.
            AccountFacts(accountID: "acct-9", email: "person@example.com"),
            AccountFacts()
        ]

        XCTAssertEqual(AccountFacts.owners(of: candidates, among: accounts), [1, 2, nil, nil, nil])
        XCTAssertEqual(AccountFacts.owners(of: candidates, among: []), [nil, nil, nil, nil, nil])
    }
}

final class UsageHistoryTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testEachAccountFindsItsOwnReadingsUnderEveryNameOMPRecordedItBy() throws {
        let snapshot = UsageSnapshot(generatedAt: now, reportDrafts: [
            Fixture.claude("acct-1", email: "one@example.com", week: 40),
            Fixture.claude("acct-2", email: "two@example.com", week: 60)
        ])
        let history = UsageHistory(provider: "anthropic", loadedAt: now, series: [
            series(AccountFacts(accountID: "acct-1", organizationID: "org-1", email: "one@example.com"), [(-1, 0.4)]),
            // Recorded before OMP knew the organization.
            series(AccountFacts(accountID: "acct-1", email: "one@example.com"), [(-3, 0.2), (-2, 0.3)]),
            series(AccountFacts(accountID: "acct-2"), [(-1, 0.6)]),
            series(AccountFacts(accountID: "acct-1"), [(-1, 0.9)], limit: "anthropic:5h"),
            series(AccountFacts(accountID: "acct-3"), [(-1, 0.7)])
        ])

        func used(_ index: Int) -> [Double] {
            history.samples(ofLimit: "anthropic:7d", account: snapshot.reports[index], among: snapshot.reports).map(\.used)
        }

        XCTAssertEqual(used(0), [0.2, 0.3, 0.4])
        XCTAssertEqual(used(1), [0.6])
    }

    func testAProvidersOnlyAccountWithoutAnyFactTakesTheOneRecordedLast() {
        let snapshot = UsageSnapshot(generatedAt: now, reportDrafts: [Fixture.report("cursor", nil, [Fixture.quota("cursor", "anthropic:7d", "Cursor Models", used: 10)])])
        let history = UsageHistory(provider: "cursor", loadedAt: now, series: [
            series(AccountFacts(email: "old@example.com"), [(-400, 0.9)]),
            series(AccountFacts(email: "new@example.com"), [(-2, 0.1)])
        ])

        XCTAssertEqual(history.samples(ofLimit: "anthropic:7d", account: snapshot.reports[0], among: snapshot.reports).map(\.used), [0.1])
    }

    func testATrendBreaksAtAResetAndHoldsTheLastReadingUntilIt() throws {
        let reset = hours(-10)
        let trend = UsageTrend(samples: [
            UsageSample(at: hours(-30), used: 0.5, resetsAt: reset),
            // Nothing was read for the twelve hours before the reset, and use can only have grown or stayed.
            UsageSample(at: hours(-22), used: 0.7, resetsAt: reset),
            UsageSample(at: hours(-6), used: 0.1, resetsAt: hours(158))
        ], range: .week, now: now)

        XCTAssertEqual(trend.points, [
            UsageTrend.Point(at: hours(-30), used: 0.5, cycle: 0),
            UsageTrend.Point(at: hours(-22), used: 0.7, cycle: 0),
            UsageTrend.Point(at: reset, used: 0.7, cycle: 0),
            UsageTrend.Point(at: reset, used: 0, cycle: 1),
            UsageTrend.Point(at: hours(-6), used: 0.1, cycle: 1)
        ])
        XCTAssertEqual(trend.finishedCycles, [0.7])
        XCTAssertEqual(trend.peak, 0.7)
    }

    func testQuotaGivenBackInsideACycleBreaksTheLineAndFinishesNoCycle() {
        let trend = UsageTrend(samples: [
            UsageSample(at: hours(-5), used: 0.9, resetsAt: hours(50)),
            UsageSample(at: hours(-4), used: 0.895, resetsAt: hours(50)),
            UsageSample(at: hours(-3), used: 0.05, resetsAt: hours(50))
        ], range: .week, now: now)

        XCTAssertEqual(trend.points.map(\.cycle), [0, 0, 1])
        XCTAssertTrue(trend.finishedCycles.isEmpty)
    }

    func testATrendKeepsToItsRangeAndThinsManyReadingsWithoutLosingACyclesEnds() {
        let samples = (0..<720).map { hour -> UsageSample in
            let inWeek = hour % 168
            return UsageSample(at: hours(Double(hour - 720)), used: Double(inWeek) / 200, resetsAt: hours(Double(hour - 720 + 168 - inWeek)))
        }

        let week = UsageTrend(samples: samples, range: .week, now: now)
        let month = UsageTrend(samples: samples, range: .month, now: now, maximumPoints: 60)

        XCTAssertGreaterThanOrEqual(week.points[0].at, hours(-168))
        XCTAssertEqual(month.finishedCycles, [Double](repeating: 167.0 / 200, count: 4))
        XCTAssertLessThan(month.points.count, 90)
        XCTAssertEqual(month.peak, 167.0 / 200)
        XCTAssertEqual(month.points.last?.at, samples.last?.at)
        XCTAssertTrue(UsageTrend(samples: [], range: .week, now: now).points.isEmpty)
    }

    func testSeveralAccountsShareAPageWithOneLineEachAndALoneOneShowsItsWindows() throws {
        func lines(_ reports: [UsageReportDraft], _ history: UsageHistory) throws -> [TrendLine] {
            let detail = try XCTUnwrap(UsageSnapshot(generatedAt: now, reportDrafts: reports).providerDetails(now: now).first)
            return TrendLine.lines(for: detail, in: history, range: .week, now: now) { "Account \($0.number)" }
        }
        let one = AccountFacts(accountID: "acct-1")
        let history = UsageHistory(provider: "anthropic", loadedAt: now, series: [
            series(one, [(-1, 0.4)]), series(one, [(-1, 0.1)], limit: "anthropic:5h"), series(AccountFacts(accountID: "acct-2"), [(-1, 0.6)])
        ])
        let first = Fixture.claude("acct-1", fiveHour: 12, week: 41, fable: 5)

        let alone = try lines([first], history)
        let shared = try lines([first, Fixture.claude("acct-2", week: 60), Fixture.claude("acct-3", week: 70)], history)

        // The Fable window has no reading, and neither has the third account.
        XCTAssertEqual(alone.map(\.title), ["5h", "7d"])
        XCTAssertEqual(alone.map(\.number), [nil, nil])
        XCTAssertEqual(alone.map(\.used), [0.12, 0.41])
        XCTAssertEqual(shared.map(\.title), ["Account 1", "Account 2"])
        XCTAssertEqual(shared.map(\.trend.peak), [0.4, 0.6])
    }

    private func hours(_ hours: Double) -> Date { now.addingTimeInterval(hours * 3_600) }

    private func series(_ account: AccountFacts, _ readings: [(hour: Double, used: Double)], limit: String = "anthropic:7d") -> UsageHistory.Series {
        UsageHistory.Series(account: account, limitID: limit, samples: readings.map { UsageSample(at: hours($0.hour), used: $0.used, resetsAt: hours(100)) })
    }
}
