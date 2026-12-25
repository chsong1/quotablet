import Accessibility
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
        let history = UsageHistory(provider: "cursor", loadedAt: now, series: [
            series(AccountFacts(email: "old@example.com"), [(-400, 0.9)]),
            series(AccountFacts(email: "new@example.com"), [(-2, 0.1)])
        ])
        // The record names no login, so its number in the report does not help.
        for loginIDs in [nil, [3]] as [[Int]?] {
            let quota = Fixture.quota("cursor", "anthropic:7d", "Cursor Models", used: 10)
            let snapshot = UsageSnapshot(generatedAt: now, reportDrafts: [Fixture.report("cursor", nil, loginIDs: loginIDs, [quota])])

            XCTAssertEqual(history.samples(ofLimit: "anthropic:7d", account: snapshot.reports[0], among: snapshot.reports).map(\.used), [0.1])
        }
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
        XCTAssertEqual(alone.map(\.spokenTitle), ["5 hour", "7 day"])
        XCTAssertEqual(alone.map(\.number), [nil, nil])
        XCTAssertEqual(alone.map(\.used), [0.12, 0.41])
        // Only the limit that stands for the account counts for how much of it was used by its resets.
        XCTAssertEqual(alone.map(\.isMain), [false, true])
        XCTAssertEqual(shared.map(\.title), ["Account 1", "Account 2"])
        XCTAssertEqual(shared.map(\.isMain), [true, true])
        // The record is an hour behind the report, which is the higher of the two for the first account.
        XCTAssertEqual(shared.map(\.trend.peak), [0.41, 0.6])
        XCTAssertEqual(shared.map(\.peak), [0.41, 0.6])
    }

    func testAReportThatIsNewerThanTheRecordEndsTheLine() throws {
        func line(week: Double, fetchedAt: Date) throws -> TrendLine {
            let recorded = UsageHistory.Series(
                account: AccountFacts(accountID: "acct-1"), limitID: "anthropic:7d",
                samples: [UsageSample(at: hours(-5), used: 0.6, resetsAt: hours(-1)), UsageSample(at: hours(-3), used: 0.7, resetsAt: hours(-1))]
            )
            let report = Fixture.claude("acct-1", week: week, weekResets: hours(167), fetchedAt: fetchedAt)
            let detail = try XCTUnwrap(UsageSnapshot(generatedAt: now, reportDrafts: [report]).providerDetails(now: now).first)
            let history = UsageHistory(provider: "anthropic", loadedAt: now, series: [recorded])
            return try XCTUnwrap(TrendLine.lines(for: detail, in: history, range: .week, now: now) { _ in "" }.first)
        }

        // The limit has reset since the last reading, and only the report knows.
        let fresh = try line(week: 4, fetchedAt: hours(-0.1))
        XCTAssertEqual(fresh.trend.points.last, UsageTrend.Point(at: hours(-0.1), used: 0.04, cycle: 1))
        XCTAssertEqual(fresh.trend.finishedCycles, [0.7])
        XCTAssertEqual(fresh.peak, 0.7)

        let old = try line(week: 90, fetchedAt: hours(-4))
        XCTAssertEqual(old.trend.points.map(\.used), [0.6, 0.7])
        // The figure beside the chart is the report's, so the peak never falls below it.
        XCTAssertEqual(old.peak, 0.9)
    }

    func testAPageNamesWhatOMPDidNotRecordInItsRange() throws {
        func missing(_ reports: [UsageReportDraft], _ series: [UsageHistory.Series]) throws -> [String]? {
            let detail = try XCTUnwrap(UsageSnapshot(generatedAt: now, reportDrafts: reports).providerDetails(now: now).first)
            let history = UsageHistory(provider: "anthropic", loadedAt: now, series: series)
            return TrendLine.missing(from: TrendLine.lines(for: detail, in: history, range: .week, now: now) { _ in "" }, for: detail).map { [$0.text, $0.spoken] }
        }
        let one = AccountFacts(accountID: "acct-1"), two = AccountFacts(accountID: "acct-2")
        let alone = [Fixture.claude("acct-1", fiveHour: 12, week: 41, fable: 5)]
        let several = [Fixture.claude("acct-1", week: 41), Fixture.claude("acct-2", week: 60), Fixture.claude("acct-3", week: 70)]

        XCTAssertEqual(try missing(alone, [series(one, [(-1, 0.4)])]), ["5h and 7d Fable", "5 hour and 7 day Fable"])
        // The second account was last read before the week that shows.
        XCTAssertEqual(try missing(several, [series(one, [(-1, 0.4)]), series(two, [(-200, 0.4)])]), ["Claude 2 and 3", "Claude 2 and 3"])
        XCTAssertNil(try missing(Array(several.prefix(2)), [series(one, [(-1, 0.4)]), series(two, [(-2, 0.4)])]))
    }

    func testAnAccountWhoseLastReportHasNoFigureStillShowsItsRecord() throws {
        let reports = [Fixture.claude("acct-1", week: 41), Fixture.report("anthropic", "acct-2", fetchedAt: now, [])]
        let detail = try XCTUnwrap(UsageSnapshot(generatedAt: now, reportDrafts: reports).providerDetails(now: now).first)
        let history = UsageHistory(provider: "anthropic", loadedAt: now, series: [
            series(AccountFacts(accountID: "acct-1"), [(-1, 0.4)]), series(AccountFacts(accountID: "acct-2"), [(-20, 0.5), (-10, 0.7)])
        ])

        let lines = TrendLine.lines(for: detail, in: history, range: .week, now: now) { $0.label(revealing: false) }

        XCTAssertEqual(lines.map(\.title), ["Account 1", "Account 2"])
        // The other account's figure is not this one's.
        XCTAssertNil(lines[1].used)
        XCTAssertEqual(lines[1].trend.points.map(\.used), [0.5, 0.7])
        XCTAssertNil(TrendLine.missing(from: lines, for: detail))

        // Nor does one with a figure have to stand beside it.
        let blanks = ["acct-1", "acct-2"].map { id in
            Fixture.report("anthropic", id, [
                Fixture.quota("anthropic", "anthropic:5h", "Claude 5 Hour", used: nil, window: ("5 Hour", 5)),
                Fixture.quota("anthropic", "anthropic:7d", "Claude 7 Day", used: nil, window: ("7 Day", 168))
            ])
        }
        let blank = try XCTUnwrap(UsageSnapshot(generatedAt: now, reportDrafts: blanks).providerDetails(now: now).first)
        XCTAssertEqual(TrendLine.lines(for: blank, in: history, range: .week, now: now) { _ in "" }.map(\.trend.peak), [0.4, 0.7])
    }

    func testAPageSaysHowMuchOfItsMainLimitsWasUsedByTheirResets() throws {
        // Cycles of a week that ended at these shares. The last one is still open.
        func line(_ ended: [Double], isMain: Bool) -> TrendLine {
            var samples = ended.enumerated().map { index, used in
                UsageSample(at: hours(-600 + Double(index) * 168), used: used, resetsAt: hours(-599 + Double(index) * 168))
            }
            samples.append(UsageSample(at: hours(-1), used: 0.1, resetsAt: hours(100)))
            return TrendLine(
                id: isMain ? "7d" : "5h", title: isMain ? "7d" : "5h", spokenTitle: isMain ? "7 day" : "5 hour", number: nil, used: nil, isMain: isMain,
                trend: UsageTrend(samples: samples, range: .month, now: now)
            )
        }

        // A lone account has shorter limits too, which end far more often and say little, so the line names the one it is about.
        let alone = try XCTUnwrap(TrendLine.usedByReset([line([0.1, 0.1, 0.1], isMain: false), line([0.9, 0.5], isMain: true)]))
        XCTAssertEqual(alone.text, "7d: 70% used by each reset, on average")
        XCTAssertEqual(alone.brief, "7d: 70% used by each reset")
        XCTAssertEqual(alone.spoken, "7 day: 70% used by each reset, on average")

        let several = try XCTUnwrap(TrendLine.usedByReset([line([0.9], isMain: true), line([0.5], isMain: true)]))
        XCTAssertEqual(several.text, "70% used by each reset, on average")

        // One cycle has no average.
        XCTAssertEqual(try XCTUnwrap(TrendLine.usedByReset([line([0.9], isMain: true)])).text, "90% used by the last reset")
        XCTAssertNil(TrendLine.usedByReset([line([0.9], isMain: false), line([], isMain: true)]))
    }

    func testALimitThatResetsInsideADayIsDrawnByDayWithItsHighestReadings() throws {
        // A five-hour limit that is read every hour for a week, except on the third day, and grows by a fifth more on each day.
        let samples = (0..<168).filter { !(48..<72).contains($0) }.map { hour -> UsageSample in
            let inWindow = hour % 5
            return UsageSample(
                at: hours(Double(hour - 168)), used: Double(inWindow) / 4 * Double(hour / 24 + 1) / 8, resetsAt: hours(Double(hour - 168 + 5 - inWindow))
            )
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let trend = UsageTrend(samples: samples, range: .week, windowLength: 5 * 3_600, now: now, calendar: calendar)

        let days = try XCTUnwrap(trend.days)

        XCTAssertEqual(days.map(\.start), days.map(\.start).sorted())
        XCTAssertEqual(Set(days.map(\.start)), Set(samples.map { calendar.startOfDay(for: $0.at) }))
        for day in days {
            let read = samples.filter { calendar.startOfDay(for: $0.at) == day.start }.map(\.used)
            XCTAssertEqual(day.used, try XCTUnwrap(read.max()), "\(day.start)")
            // Any moment of the day reads its bar.
            for hour in [0, 12, 23.9] {
                XCTAssertEqual(trend.reading(at: day.start.addingTimeInterval(hour * 3_600), calendar: calendar)?.used, day.used)
            }
        }
        // Not every day has a bar. 1,800,000,000 is 8 AM, so each day of the readings begins at 8 and the third one spans two days.
        XCTAssertNil(trend.reading(at: hours(-168 - 24), calendar: calendar))

        for length in [7 * 86_400, 30 * 86_400, nil] as [TimeInterval?] {
            XCTAssertNil(UsageTrend(samples: samples, range: .week, windowLength: length, now: now).days)
        }
        XCTAssertNotNil(UsageTrend(samples: samples, range: .week, windowLength: 86_400, now: now).days)
    }

    func testALineHoldsItsLastReadingUntilTheNextOne() {
        let trend = UsageTrend(samples: [
            UsageSample(at: hours(-30), used: 0.5, resetsAt: hours(50)), UsageSample(at: hours(-6), used: 0.6, resetsAt: hours(50))
        ], range: .week, now: now)

        XCTAssertNil(trend.reading(at: hours(-31))?.used)
        XCTAssertEqual(trend.reading(at: hours(-30))?.used, 0.5)
        XCTAssertEqual(trend.reading(at: hours(-7))?.used, 0.5)
        XCTAssertEqual(trend.reading(at: hours(-7))?.at, hours(-30))
        XCTAssertEqual(trend.reading(at: now)?.used, 0.6)
    }

    func testATrendSpeaksItsPeakAndItsResets() {
        func spoken(_ readings: [(hour: Double, used: Double, resets: Double)], used: Double?) -> String {
            let samples = readings.map { UsageSample(at: hours($0.hour), used: $0.used, resetsAt: hours($0.resets)) }
            return graph(UsageTrend(samples: samples, range: .month, now: now), used: used).spoken
        }

        XCTAssertEqual(spoken([(-3, 0.2, 50)], used: 0.41), "person@example.com, account 2, 41% used now, peak 41% in the last 30 days")
        XCTAssertEqual(
            spoken([(-200, 0.88, -160), (-3, 0.004, 8)], used: 0.004),
            "person@example.com, account 2, under 1 percent used now, peak 88% in the last 30 days, 1 reset, after 88%"
        )
        XCTAssertEqual(
            spoken([(-400, 0.88, -328), (-200, 0.22, -160), (-3, 0.1, 8)], used: nil),
            "person@example.com, account 2, an unknown share used now, peak 88% in the last 30 days, 2 resets, 55% used by each on average"
        )
    }

    func testAnAudioGraphPlaysWhatTheChartDraws() throws {
        let samples = (0..<72).map { hour -> UsageSample in
            let inWindow = hour % 5
            return UsageSample(at: hours(Double(hour - 72)), used: Double(inWindow) / 5, resetsAt: hours(Double(hour - 72 + 5 - inWindow)))
        }

        for (length, isDrawnByDay) in [(5 * 3_600, true), (7 * 86_400, false)] as [(TimeInterval, Bool)] {
            let trend = UsageTrend(samples: samples, range: .month, windowLength: length, now: now)
            let graph = graph(trend, used: 0.2)
            let series = try XCTUnwrap(graph.makeChartDescriptor().series.first)

            XCTAssertEqual(graph.readings.map(\.used), isDrawnByDay ? trend.days?.map(\.used) : trend.points.map(\.used))
            XCTAssertEqual(series.dataPoints.count, graph.readings.count)
            XCTAssertEqual(series.isContinuous, !isDrawnByDay)
        }
    }

    func testAnAccountsNameIsSpokenWithItsNumberAndAnAliasIsNotSpokenTwice() throws {
        let reports = [Fixture.claude("acct-1", week: 41), Fixture.claude("acct-2", week: 60)]
        let detail = try XCTUnwrap(UsageSnapshot(generatedAt: now, reportDrafts: reports).providerDetails(now: now).first)
        let history = UsageHistory(provider: "anthropic", loadedAt: now, series: [
            series(AccountFacts(accountID: "acct-1"), [(-1, 0.4)]), series(AccountFacts(accountID: "acct-2"), [(-1, 0.6)])
        ])

        let lines = TrendLine.lines(for: detail, in: history, range: .week, now: now) { $0.number == 1 ? "person@example.com" : $0.label(revealing: false) }

        XCTAssertEqual(lines.map(\.title), ["person@example.com", "Account 2"])
        XCTAssertEqual(lines.map(\.spokenTitle), ["person@example.com, account 1", "Account 2"])
    }

    private func graph(_ trend: UsageTrend, used: Double?) -> TrendGraph {
        TrendGraph(
            line: TrendLine(
                id: "2", title: "person@example.com", spokenTitle: "person@example.com, account 2", number: 2, used: used, isMain: true, trend: trend
            ),
            range: .month
        )
    }

    private func hours(_ hours: Double) -> Date { now.addingTimeInterval(hours * 3_600) }

    private func series(_ account: AccountFacts, _ readings: [(hour: Double, used: Double)], limit: String = "anthropic:7d") -> UsageHistory.Series {
        UsageHistory.Series(account: account, limitID: limit, samples: readings.map { UsageSample(at: hours($0.hour), used: $0.used, resetsAt: hours(100)) })
    }
}
