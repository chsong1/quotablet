import Foundation
import XCTest

final class AccountReadinessTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testAnAccountIsOutWhenAWindowOverAllOfItRanOutAndBackWhenTheLastOneResets() {
        XCTAssertEqual(availability(Fixture.claude("a", fiveHour: 40, week: 80)), .ready)
        XCTAssertEqual(availability(Fixture.claude("a", fiveHour: 100, fiveHourResets: hours(2), week: 80, weekResets: hours(50))), .out(backAt: hours(2)))
        XCTAssertEqual(availability(Fixture.claude("a", fiveHour: 100, fiveHourResets: hours(2), week: 100, weekResets: hours(50))), .out(backAt: hours(50)))
        XCTAssertEqual(availability(Fixture.claude("a", fiveHour: 100, week: 100, weekResets: hours(50))), .out(backAt: nil))
    }

    func testAPartThatRanOutLeavesTheRestOfTheAccountReady() {
        XCTAssertEqual(availability(Fixture.claude("a", week: 40, fable: 100)), .ready)
        // Extra usage is a wallet beside the plan's windows, and so is a Codex spend cap.
        XCTAssertEqual(availability(Fixture.report("anthropic", "a", [
            Fixture.quota("anthropic", "anthropic:7d", "Claude 7 Day", used: 40, window: ("7 Day", 168)),
            Fixture.quota("anthropic", "anthropic:extra", "Claude Extra Usage", used: 100)
        ])), .ready)
        XCTAssertEqual(availability(Fixture.report("openai-codex", "a", [
            Fixture.quota("openai-codex", "openai-codex:primary", "5 hours", used: 40, window: ("5 hours", 5)),
            Fixture.quota("openai-codex", "openai-codex:spend-cap", "Spend cap", used: 100, window: ("Spend cap", nil), tier: "credits")
        ])), .ready)
        // Prepaid credit that is off reads as used up, and Cursor's own models still work.
        XCTAssertEqual(availability(Fixture.report("cursor", nil, [
            Fixture.quota("cursor", "cursor:usd:individual-auto", "Cursor Models", used: 10, window: ("Weekly", 168)),
            Fixture.quota("cursor", "cursor:usd:individual-api", "Other Models (prepaid credit)", used: 100, window: ("Prepaid credit", nil))
        ])), .ready)
    }

    func testAnAccountMadeOnlyOfPartsIsOutWhenEveryPartRanOutAndBackWithTheFirst() {
        func antigravity(gemini: Double, geminiFiveHour: Double, other: Double) -> UsageReportDraft {
            Fixture.report("antigravity", nil, [
                Fixture.quota("antigravity", "gemini-weekly", "Gemini Models 7 Day", used: gemini, window: ("7 Day", 168), resetsAt: hours(60)),
                Fixture.quota("antigravity", "gemini-5h", "Gemini Models 5 Hour", used: geminiFiveHour, window: ("5 Hour", 5), resetsAt: hours(3)),
                Fixture.quota("antigravity", "3p-weekly", "Claude and GPT models 7 Day", used: other, window: ("7 Day", 168), resetsAt: hours(80))
            ])
        }

        XCTAssertEqual(availability(antigravity(gemini: 50, geminiFiveHour: 100, other: 20)), .ready)
        XCTAssertEqual(availability(antigravity(gemini: 50, geminiFiveHour: 100, other: 100)), .out(backAt: hours(3)))
        // Gemini's two windows stack, so the longer one holds it back.
        XCTAssertEqual(availability(antigravity(gemini: 100, geminiFiveHour: 100, other: 100)), .out(backAt: hours(60)))
        // A spend cap with no plan windows beside it is the account's only limit.
        XCTAssertEqual(availability(Fixture.report("openai-codex", "a", [
            Fixture.quota("openai-codex", "openai-codex:spend-cap", "Spend cap", used: 100, window: ("Spend cap", nil), resetsAt: hours(9), tier: "credits")
        ])), .out(backAt: hours(9)))
    }

    func testGroksPoolAndGeminisMonthlyAllowanceCoverTheWholeAccount() {
        XCTAssertEqual(availability(RealisticFixture.sharedPoolGrok(pool: 100, products: [("Cursor", 60)])), .out(backAt: hours(138)))
        XCTAssertEqual(availability(RealisticFixture.sharedPoolGrok(pool: 40, products: [("Cursor", 100)])), .ready)
        XCTAssertEqual(availability(Fixture.report("google-ai-ultra", "a", [
            Fixture.quota("google-ai-ultra", "monthly", "Monthly allowance", used: 100, window: ("Monthly", nil), resetsAt: hours(300))
        ])), .out(backAt: hours(300)))
    }

    func testAnAccountWithNoFigureIsNeverCountedAsReady() throws {
        let blank = Fixture.report("cursor", nil, [Fixture.quota("cursor", "models", "Cursor Models", used: nil)])
        let snapshot = UsageSnapshot(generatedAt: now, reportDrafts: [blank, Fixture.claude("a", week: 40)])
        let details = snapshot.providerDetails(now: now)

        XCTAssertEqual(availability(blank), .unknown)
        XCTAssertEqual(details.map(\.usage.readiness), [AccountReadiness(ready: 1, known: 1), .none])
        XCTAssertEqual(ReadyAnswer(details, now: now).readiness.phrase, "1 account ready")
        XCTAssertEqual(details.map { ProviderOutlook($0, now: now)?.text(now: now) }, [nil, "usage unknown"])
    }

    func testTheAnswerCountsReadyAccountsInWords() {
        XCTAssertEqual(
            [(0, 0), (1, 1), (0, 1), (12, 12), (10, 12), (0, 3)].map { AccountReadiness(ready: $0.0, known: $0.1).phrase },
            [nil, "1 account ready", "No account ready", "All 12 accounts ready", "10 of 12 accounts ready", "No account ready"]
        )
    }

    func testTheAnswerNamesTheNextReturnThenAShortageThenTheNextReset() {
        func line(_ reports: [UsageReportDraft]) -> ReadyAnswer.Line? {
            ReadyAnswer(UsageSnapshot(generatedAt: now, reportDrafts: reports).providerDetails(now: now), now: now).line(now: now)
        }
        let fine = Fixture.claude("fine", week: 20, weekResets: hours(100))
        let fast = Fixture.claude("fast", week: 67, weekResets: hours(107))
        let out = Fixture.claude("out", week: 100, weekResets: hours(28))
        let grok = RealisticFixture.sharedPoolGrok(pool: 100)

        XCTAssertEqual(line([fine, fast, out, grok]), ReadyAnswer.Line(lead: "Next back: Claude 3 in ", time: "1d 4h", tail: "", spoken: "Next back: Claude 3 in 1 day 4 hours"))
        XCTAssertEqual(line([fine, fast]), ReadyAnswer.Line(lead: "Claude 2 runs out in ", time: "1d 6h", tail: ", 3d early", spoken: "Claude 2 runs out in 1 day 6 hours at this pace, 3 days 4 hours before its reset"))
        // A provider with one account needs no number.
        XCTAssertEqual(line([fine]), ReadyAnswer.Line(lead: "Next reset: Claude in ", time: "4d 4h", tail: "", spoken: "Next reset: Claude in 4 days 4 hours"))
        XCTAssertNil(line([Fixture.claude("a", week: 20)]))
        // An account that is out by a limit without a reset time has nothing left to run out.
        XCTAssertNil(line([Fixture.claude("a", fiveHour: 100, week: 67, weekResets: hours(107))]).map(\.lead).flatMap { $0.contains("runs out") ? $0 : nil })
        XCTAssertEqual(line([Fixture.claude("a", fiveHour: 100, week: 67, weekResets: hours(107)), fine])?.lead, "Next reset: Claude 2 in ")
    }

    func testTheLineUnderAProviderSaysItsMostUrgentStatus() throws {
        func outlook(_ reports: [UsageReportDraft], problems: [AccountProblem] = []) throws -> String? {
            let snapshot = UsageSnapshot(generatedAt: now, reportDrafts: reports, accountProblems: problems)
            return ProviderOutlook(try XCTUnwrap(snapshot.providerDetails(now: now).first), now: now)?.text(now: now)
        }
        let fine = Fixture.claude("fine", week: 20, weekResets: hours(100))
        let fast = Fixture.claude("fast", week: 67, weekResets: hours(107))
        let out = Fixture.claude("out", week: 100, weekResets: hours(28))
        let partly = Fixture.claude("partly", week: 40, weekResets: hours(80), fable: 100)

        XCTAssertEqual(try outlook([fine, fast, out, partly]), "1 out · back 1d 4h")
        XCTAssertEqual(try outlook([out]), "back in 1d 4h")
        XCTAssertEqual(try outlook([out, Fixture.claude("b", week: 100, weekResets: hours(5))]), "all out · back 5h")
        XCTAssertEqual(try outlook([Fixture.claude("a", week: 100)]), "out")
        XCTAssertEqual(try outlook([fine, fast, partly]), "1 partly out")
        XCTAssertEqual(try outlook([fine, fast]), "1 runs out in 1d 6h")
        XCTAssertEqual(try outlook([fine, fast, fast]), "2 run out early")
        // The reset time has passed, and no report says yet that the account is back.
        XCTAssertEqual(try outlook([Fixture.claude("a", week: 100, weekResets: hours(-0.05))]), "due back")
        XCTAssertEqual(try outlook([fine, Fixture.claude("a", week: 100, weekResets: hours(-0.05))]), "1 out · due back")
        XCTAssertEqual(try outlook([fast]), "runs out in 1d 6h")
        XCTAssertEqual(try outlook([fine]), "resets in 4d 4h")
        XCTAssertEqual(try outlook([], problems: [RealisticFixture.problem()]), "needs sign-in")
        XCTAssertEqual(try outlook([], problems: [RealisticFixture.problem(.noUsageData)]), "no usage data")
    }

    func testAnEmblemSpeaksWhenItsAccountsComeBackAndWhenTheyRunOut() throws {
        func label(_ reports: [UsageReportDraft]) throws -> String {
            try XCTUnwrap(UsageSnapshot(generatedAt: now, reportDrafts: reports).providerDetails(now: now).first).emblemAccessibilityLabel(now: now)
        }
        let fast = Fixture.claude("fast", week: 67, weekResets: hours(107))
        let out = Fixture.claude("out", week: 100, weekResets: hours(28))

        XCTAssertEqual(try label([fast, out]), "Claude 84% used across 2 accounts, 1 out, 1 running out early, back in 1 day 4 hours")
        XCTAssertEqual(
            try label([fast]), "Claude 67% used, 1 account, runs out in 1 day 6 hours at this pace, 3 days 4 hours before the reset"
        )
        // One account needs no count, as in the menu bar.
        XCTAssertEqual(try label([out]), "Claude 100% used, 1 account, out, back in 1 day 4 hours")
        XCTAssertEqual(try label([out, out]), "Claude 100% used across 2 accounts, 2 out, first back in 1 day 4 hours")
    }

    func testAProviderWithOneAccountNamesTheLimitItWarnsAboutUnlessItsPercentStandsAboveTheLine() throws {
        func outlook(_ reports: [UsageReportDraft]) throws -> (text: String?, short: String?, spoken: String) {
            let detail = try XCTUnwrap(UsageSnapshot(generatedAt: now, reportDrafts: reports).providerDetails(now: now).first)
            let outlook = ProviderOutlook(detail, now: now)
            return (outlook?.text(now: now), outlook?.shortText(now: now), detail.emblemAccessibilityLabel(now: now))
        }
        func codex(fiveHour: Double, week: Double, near: String? = nil) -> UsageReportDraft {
            Fixture.report("openai-codex", "a", [
                Fixture.quota("openai-codex", "5h", "5 hours", used: fiveHour, window: ("5 hours", 5), status: near == "5h" ? .nearLimit : nil),
                Fixture.quota("openai-codex", "7d", "7 days", used: week, window: ("7 days", 168), status: near == "7d" ? .nearLimit : nil)
            ])
        }

        let shorter = try outlook([codex(fiveHour: 92, week: 14, near: "5h")])
        XCTAssertEqual(shorter.text, "5h near limit")
        XCTAssertEqual(shorter.short, "near limit")
        XCTAssertEqual(shorter.spoken, "Codex 14% used, 1 account, 5 hour near limit")
        // The percent above the line is this limit's own.
        let main = try outlook([codex(fiveHour: 10, week: 91, near: "7d")])
        XCTAssertEqual(main.text, "near limit")
        XCTAssertNil(main.short)
        XCTAssertEqual(main.spoken, "Codex 91% used, 1 account, near limit")
        // Each of several accounts can mean another limit.
        XCTAssertEqual(try outlook([codex(fiveHour: 92, week: 14, near: "5h"), codex(fiveHour: 1, week: 1)]).text, "1 near limit")
        // A part that ran out, and a shorter window that will not last.
        XCTAssertEqual(try outlook([Fixture.claude("a", week: 40, fable: 100)]).text, "7d Fable out")
        let early = try outlook([Fixture.claude("a", fiveHour: 82, fiveHourResets: hours(3), week: 5)])
        XCTAssertEqual(early.text, "5h runs out in 26m")
        XCTAssertEqual(early.short, "runs out in 26m")
        XCTAssertEqual(early.spoken, "Claude 5% used, 1 account, 5 hour runs out in 26 minutes at this pace, 2 hours 33 minutes before the reset")
    }

    func testTheHeadlineLeadsWithTheWaitOnlyWhileNoAccountIsReadyAndAnswersForThenWhenEveryReportIsOld() {
        func answer(_ reports: [UsageReportDraft], hoursLater: Double = 0) -> (headline: String?, spoken: String?, line: String?) {
            let later = hours(hoursLater)
            let answer = ReadyAnswer(UsageSnapshot(generatedAt: now, reportDrafts: reports).providerDetails(now: later), now: later)
            return (answer.headline(now: later)?.text, answer.headline(now: later)?.spoken, answer.line(now: later)?.spoken)
        }
        let ready = Fixture.claude("a", week: 20)
        let out = Fixture.claude("b", week: 100, weekResets: hours(0.8))
        let alsoOut = Fixture.claude("c", week: 100, weekResets: hours(20))

        XCTAssertEqual(answer([ready, out]).headline, "1 of 2 accounts ready")
        XCTAssertEqual(answer([out, alsoOut]).headline, "Back in 48m")
        XCTAssertEqual(answer([out, alsoOut]).spoken, "Back in 48 minutes")
        XCTAssertEqual(answer([out, alsoOut]).line, "No account ready. Claude 1 is first.")
        // Nothing comes second.
        XCTAssertEqual(answer([out]).headline, "Back in 48m")
        XCTAssertEqual(answer([out]).line, "Claude is out.")
        // Without a time to wait for, the count is all there is to say.
        XCTAssertEqual(answer([Fixture.claude("a", week: 100)]).headline, "No account ready")
        // Between a reset time and the report that confirms it, the accounts are named as due.
        let fresh = Fixture.claude("a", week: 20, fetchedAt: hours(0.75))
        let due = Fixture.claude("b", week: 100, weekResets: hours(0.8), fetchedAt: hours(0.75))
        let waiting = Fixture.claude("c", week: 100, weekResets: hours(20), fetchedAt: hours(0.75))
        XCTAssertEqual(answer([fresh, due, waiting, due], hoursLater: 0.85).line, "Due back now: Claude 2 and 4")
        XCTAssertEqual(answer([due, waiting], hoursLater: 0.85).headline, "No account ready")
        // Nine hours without a report, so the answer is about then.
        XCTAssertEqual(answer([ready, alsoOut], hoursLater: 9).headline, "1 of 2 were ready 9h ago")
        XCTAssertEqual(answer([ready, alsoOut], hoursLater: 9).spoken, "1 of 2 accounts were ready 9 hours ago")
        XCTAssertEqual(answer([alsoOut], hoursLater: 9).headline, "0 of 1 was ready 9h ago")
        XCTAssertNil(answer([]).headline)
    }

    func testAPageNamesTheAccountWithTheMostRoomAndTheNextOneToReturnOrReset() throws {
        func answers(_ reports: [UsageReportDraft]) throws -> [PageAnswer] {
            try XCTUnwrap(UsageSnapshot(generatedAt: now, reportDrafts: reports).providerDetail(of: "anthropic", now: now)).answers(now: now)
        }
        // The week alone would pick the second account, which has nearly nothing left for five hours.
        let steady = Fixture.claude("a", fiveHour: 30, week: 40, weekResets: hours(50))
        let tight = Fixture.claude("b", fiveHour: 95, week: 10, weekResets: hours(90))
        let out = Fixture.claude("c", week: 100, weekResets: hours(28))
        let old = Fixture.claude("d", week: 1, weekResets: hours(80), fetchedAt: hours(-1))

        let page = try answers([tight, steady, out, old])

        XCTAssertEqual(page.map(\.title), ["Most room", "Next back"])
        XCTAssertEqual(page.map(\.account.number), [2, 3])
        XCTAssertEqual(page.map(\.value), ["40% used", "in 1d 4h"])
        XCTAssertEqual(page.map(\.isReturn), [false, true])
        XCTAssertEqual(page.map(\.spoken), ["Most room: Claude 2, 40% used", "Next back: Claude 3 in 1 day 4 hours"])
        XCTAssertEqual(try answers([steady, tight]).map(\.spoken), ["Most room: Claude 1, 40% used", "Next reset: Claude 1 in 2 days 2 hours"])
        XCTAssertEqual(try answers([steady, Fixture.claude("c", week: 100, weekResets: hours(-0.05))]).last?.spoken, "Due back now: Claude 2")
        XCTAssertEqual(try answers([Fixture.claude("c", week: 100)]), [])
    }

    func testAnAccountOfSeparatePartsIsAsFullAsThePartsThatStillWork() throws {
        func cursor(_ other: Double) -> UsageReportDraft {
            Fixture.report("cursor", "\(other)", [
                Fixture.quota("cursor", "models", "Cursor Models", used: 100, window: ("Monthly", nil)),
                Fixture.quota("cursor", "other", "Other Models", used: other, window: ("Monthly", nil))
            ])
        }
        let detail = try XCTUnwrap(UsageSnapshot(generatedAt: now, reportDrafts: [40, 5, 90].map(cursor)).providerDetail(of: "cursor", now: now))

        XCTAssertEqual(detail.usage.readiness, AccountReadiness(ready: 3, known: 3))
        XCTAssertEqual(detail.answers(now: now).first?.spoken, "Most room: Cursor 2, 5% used")
    }

    func testThePageDropsTheProvidersNameFromALimitWithoutAWindow() throws {
        let extra = Fixture.report("anthropic", "a", [
            Fixture.quota("anthropic", "anthropic:7d", "Claude 7 Day", used: 20, window: ("7 Day", 168)),
            Fixture.quota("anthropic", "anthropic:extra", "Claude Extra Usage", used: 5)
        ])
        let account = try XCTUnwrap(UsageSnapshot(generatedAt: now, reportDrafts: [extra]).providerDetail(of: "anthropic", now: now)).accounts[0]

        XCTAssertEqual(account.windows.map(\.name), [WindowName(short: "7d", spoken: "7 day"), WindowName(short: "Extra Usage", spoken: "Claude Extra Usage")])
    }

    func testSignedOutAccountsStandBetweenTheOnesThatNeedAttentionAndTheHealthyOnes() throws {
        let detail = try XCTUnwrap(UsageSnapshot(
            generatedAt: now,
            reportDrafts: [
                Fixture.claude("a", week: 60), Fixture.claude("b", week: 5), Fixture.claude("c", week: 100, weekResets: hours(28)),
                Fixture.claude("d", week: 40, fable: 100)
            ],
            accountProblems: [RealisticFixture.problem(.noUsageData, label: "e@example.com"), RealisticFixture.problem(label: "f@example.com")]
        ).providerDetail(of: "anthropic", now: now))

        // Out, partly out, signed out, then the ones with the most room first. An account that only lacks data asks for nothing.
        XCTAssertEqual(detail.rows.map(\.id), [3, 4, 6, 2, 1, 5])
    }

    func testAProviderIsOutOnlyWhenNoAccountThatSaysCanWork() throws {
        func claude(_ reports: [UsageReportDraft]) throws -> ProviderUsage {
            try XCTUnwrap(UsageSnapshot(generatedAt: now, reportDrafts: reports).providerUsage(now: now).first)
        }
        let first = Fixture.claude("a", fiveHour: 100, fiveHourResets: hours(0.7), week: 30)
        let second = Fixture.claude("b", fiveHour: 100, fiveHourResets: hours(1.4), week: 26)
        let blank = Fixture.report("anthropic", "c", [Fixture.quota("anthropic", "anthropic:7d", "Claude 7 Day", used: nil, window: ("7 Day", 168))])

        XCTAssertEqual(try claude([first, second]).menuBarFigure(now: now), "42m")
        XCTAssertEqual(try claude([first, second]).menuBarSentence(now: now), "Claude 28% used across 2 accounts, all out, first back in 42 minutes")
        XCTAssertEqual(try claude([first]).menuBarSentence(now: now), "Claude 30% used, 1 account, out, back in 42 minutes")
        XCTAssertEqual(try claude([first, second, blank]).menuBarSentence(now: now), "Claude 28% used across 2 of 3 accounts, 2 out, first back in 42 minutes")
        XCTAssertEqual(try claude([first, Fixture.claude("b", week: 26)]).menuBarFigure(now: now), "28%")
        XCTAssertEqual(try claude([Fixture.claude("a", week: 100)]).menuBarFigure(now: now), "out")
        // Past the return time nothing says yet that the account is back.
        XCTAssertEqual(try claude([first, second]).menuBarFigure(now: hours(0.75)), "due")
        XCTAssertEqual(try claude([first, second]).menuBarSentence(now: hours(0.75)), "Claude 28% used across 2 accounts, all out, first due back")
    }

    func testTheScheduleHoldsTheComingWeekAndJoinsAccountsThatResetTogether() {
        let schedule = ResetSchedule(UsageSnapshot(generatedAt: now, reportDrafts: [
            Fixture.claude("1", week: 100, weekResets: hours(28)),
            Fixture.claude("2", week: 20, weekResets: hours(60)),
            Fixture.claude("3", week: 30, weekResets: hours(60.5)),
            Fixture.claude("4", week: 30, weekResets: hours(90)),
            // Out for another hour, and past the week.
            Fixture.claude("5", fiveHour: 100, fiveHourResets: hours(1), week: 30, weekResets: hours(100)),
            Fixture.report("google-ai-ultra", "g", [Fixture.quota("google-ai-ultra", "monthly", "Monthly allowance", used: 30, window: ("Monthly", nil), resetsAt: hours(300))])
        ]).providerDetails(now: now), now: now)

        // Two providers, so the logos tell whose a mark is.
        XCTAssertFalse(schedule.showsNumbers)
        XCTAssertEqual(schedule.marks.map(\.name), ["Claude 5", "Claude 1", "Claude 2 and 3", "Claude 4"])
        XCTAssertEqual(schedule.marks.map(\.isReturn), [true, true, false, false])
        XCTAssertEqual(schedule.marks.map(\.at), [hours(1), hours(28), hours(60), hours(90)])
        XCTAssertEqual(
            schedule.spokenSummary(now: now),
            "Claude 5 back in 1 hour; Claude 1 back in 1 day 4 hours; Claude 2 and 3 reset in 2 days 12 hours; Claude 4 resets in 3 days 18 hours"
        )
    }

    func testEveryReturnHasItsOwnTimeAndADayHoldsItsReturnsFirst() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "UTC"))
        // 08:00 in UTC, so 16 hours of today are left.
        let schedule = ResetSchedule(UsageSnapshot(generatedAt: now, reportDrafts: [
            Fixture.claude("1", week: 100, weekResets: hours(0.45)),
            Fixture.claude("2", week: 100, weekResets: hours(0.9)),
            Fixture.claude("3", week: 100, weekResets: hours(1.35)),
            Fixture.claude("4", week: 30, weekResets: hours(17)),
            Fixture.claude("5", week: 30, weekResets: hours(39)),
            RealisticFixture.sharedPoolGrok(pool: 40)
        ]).providerDetails(now: now), now: now)
        let days = schedule.days(from: now, calendar: calendar)

        XCTAssertEqual(
            schedule.spokenSummary(now: now).components(separatedBy: "; ").prefix(3),
            ["Claude 1 back in 27 minutes", "Claude 2 back in 54 minutes", "Claude 3 back in 1 hour 21 minutes"]
        )
        XCTAssertEqual(days.count, 8)
        XCTAssertEqual(days[0].entries.map(\.count), [3])
        XCTAssertEqual(days[0].entries.map(\.isReturn), [true])
        // Two resets of one provider on one day share a logo, however far apart they are.
        XCTAssertEqual(days[1].entries.map(\.count), [2])
        XCTAssertEqual(days[1].entries.first?.marks.map(\.at), [hours(17), hours(39)])
        XCTAssertEqual(days.flatMap(\.entries).map(\.provider), ["anthropic", "anthropic", "xai-oauth"])
        XCTAssertEqual(days.flatMap(\.entries).flatMap(\.marks).count, schedule.marks.count)
    }

    func testAWeekOfOneProviderTellsItsAccountsApartByNumber() {
        func showsNumbers(_ reports: [UsageReportDraft]) -> Bool {
            ResetSchedule(UsageSnapshot(generatedAt: now, reportDrafts: reports).providerDetails(now: now), now: now).showsNumbers
        }

        XCTAssertTrue(showsNumbers([Fixture.claude("a", week: 20, weekResets: hours(50)), Fixture.claude("b", week: 30, weekResets: hours(70))]))
        // A lone "1" would say nothing.
        XCTAssertFalse(showsNumbers([Fixture.claude("a", week: 20, weekResets: hours(50))]))
        XCTAssertFalse(showsNumbers([Fixture.claude("a", week: 20, weekResets: hours(50)), RealisticFixture.sharedPoolGrok(pool: 40)]))
    }

    func testALongWaitDropsItsMinutesInTheLineUnderAProvider() throws {
        func text(hours wait: Double) throws -> String? {
            let snapshot = UsageSnapshot(generatedAt: now, reportDrafts: [Fixture.claude("a", week: 100, weekResets: hours(wait))])
            return ProviderOutlook(try XCTUnwrap(snapshot.providerDetails(now: now).first), now: now)?.text(now: now)
        }

        XCTAssertEqual(try text(hours: 9.25), "back in 9h 15m")
        XCTAssertEqual(try text(hours: 19.98), "back in 19h")
        XCTAssertEqual(try text(hours: 23.9), "back in 23h")
        XCTAssertEqual(try text(hours: 46.5), "back in 1d 22h")
    }

    func testAnExhaustedAccountOffersAResetOnlyWhileOneCanBeUsed() throws {
        func offers(_ credits: ResetCredits?, week: Double) throws -> Bool {
            let snapshot = UsageSnapshot(generatedAt: now, reportDrafts: [Fixture.claude("a", week: week, weekResets: hours(28), resetCredits: credits)])
            return try XCTUnwrap(snapshot.providerDetail(of: "anthropic", now: now)).accounts[0].canUseReset
        }

        XCTAssertTrue(try offers(ResetCredits(available: 2), week: 100))
        XCTAssertTrue(try offers(ResetCredits(available: 2, redeemable: 1), week: 100))
        XCTAssertFalse(try offers(ResetCredits(available: 2, redeemable: 0), week: 100))
        XCTAssertFalse(try offers(ResetCredits(available: 0), week: 100))
        XCTAssertFalse(try offers(nil, week: 100))
        XCTAssertFalse(try offers(ResetCredits(available: 2), week: 60))
    }

    func testAnAccountKeepsItsNumberWhileItIsListedWithoutAReport() throws {
        func claude(_ number: Int) -> UsageReportDraft { Fixture.claude("\(number)", email: "person\(number)@example.invalid", week: 10) }
        func numbers(_ snapshot: UsageSnapshot) throws -> (accounts: [Int], problems: [Int]) {
            let detail = try XCTUnwrap(snapshot.providerDetail(of: "anthropic", now: now))
            return (detail.accounts.map(\.number), detail.problems.map(\.number))
        }
        let all = UsageSnapshot(generatedAt: now, reportDrafts: (1...5).map(claude))
        // The second account signs out, and OMP lists the others in another order.
        let signedOut = UsageSnapshot(
            generatedAt: now, reportDrafts: [5, 1, 3, 4].map(claude),
            accountProblems: [RealisticFixture.problem(provider: "anthropic", label: "person2@example.invalid")]
        ).numbered(after: all)
        let back = UsageSnapshot(generatedAt: now, reportDrafts: (1...5).map(claude)).numbered(after: signedOut)
        // The second account leaves for good, and a new one takes its place.
        let replaced = UsageSnapshot(generatedAt: now, reportDrafts: [6, 1, 3, 4, 5].map(claude)).numbered(after: signedOut)

        XCTAssertEqual(try numbers(all).accounts, [1, 2, 3, 4, 5])
        XCTAssertEqual(try numbers(signedOut).accounts, [1, 3, 4, 5])
        XCTAssertEqual(try numbers(signedOut).problems, [2])
        XCTAssertEqual(signedOut.providerDetail(of: "anthropic", now: now)?.accounts.map(\.report.sourceAccount?.accountID), ["1", "3", "4", "5"])
        XCTAssertEqual(try numbers(back).accounts, [1, 2, 3, 4, 5])
        XCTAssertEqual(replaced.providerDetail(of: "anthropic", now: now)?.accounts.map(\.report.sourceAccount?.accountID), ["1", "6", "3", "4", "5"])
        // The numbers outlive a restart.
        let saved = try JSONDecoder().decode(UsageSnapshot.self, from: JSONEncoder().encode(signedOut))
        XCTAssertEqual(try numbers(saved).problems, [2])
    }

    func testNumbersFollowAccountsThatHaveNoEmailOrShareOne() {
        func report(_ id: String?, email: String? = nil, organization: String? = nil, login: Int? = nil) -> UsageReportDraft {
            Fixture.report("openai-codex", id, email: email, organizationID: organization, loginIDs: login.map { [$0] }, [])
        }
        func problem(_ label: String?, id: String? = nil, organization: String? = nil, login: Int? = nil) -> AccountProblem {
            AccountProblem(
                provider: "openai-codex", kind: login == nil ? .noUsageData : .disconnected, privateDisplayLabel: label,
                sourceAccount: SourceAccountIdentity(accountID: id, organizationID: organization, projectID: nil, loginIDs: login.map { [$0] }),
                reason: nil, since: nil
            )
        }
        // The numbers in listing order, the reports first, after each of the lists in turn.
        func numbers(_ lists: [([UsageReportDraft], [AccountProblem])]) -> [[Int]] {
            var last: UsageSnapshot?
            return lists.map { reports, problems in
                let next = UsageSnapshot(generatedAt: now, reportDrafts: reports, accountProblems: problems).numbered(after: last)
                last = next
                return next.accountNumbers
            }
        }

        // The first account leaves while the second has no report, and then the second has one again.
        XCTAssertEqual(numbers([
            ([report("a"), report("b"), report("c")], []), ([report("c")], [problem("b", id: "b")]), ([report("b"), report("c")], [])
        ]), [[1, 2, 3], [3, 2], [2, 3]])
        // A snapshot from before the ids were kept has only the label.
        XCTAssertEqual(numbers([([report("a", email: "a"), report("b", email: "b")], []), ([], [problem("b")])]), [[1, 2], [2]])
        // One email in two organizations.
        let first = report("x", email: "a@example.invalid", organization: "1"), second = report("x", email: "a@example.invalid", organization: "2")
        XCTAssertEqual(numbers([
            ([report("z"), first, second], []), ([first], [problem("a@example.invalid", id: "x", organization: "2")]), ([second, first], [])
        ]), [[1, 2, 3], [2, 3], [3, 2]])
        // The same without the organization in the list of problems: the first one is settled, so only the second is left.
        XCTAssertEqual(numbers([([report("z"), first, second], []), ([first], [problem("a@example.invalid")]), ([second, first], [])]), [[1, 2, 3], [2, 3], [3, 2]])
        // Nothing at all is known about one of them.
        XCTAssertEqual(numbers([([report("a"), report(nil)], []), ([report(nil)], []), ([report("a"), report(nil)], [])]), [[1, 2], [2], [1, 2]])
        // Accounts that nothing tells apart keep their order.
        XCTAssertEqual(numbers([([report("a"), report(nil), report(nil)], []), ([report(nil), report(nil)], [])]), [[1, 2, 3], [2, 3]])
        // The first of two logins leaves. OMP never knew the organization of the other one, so its facts are the ones it had.
        let unknown = report("x", email: "a@example.invalid")
        XCTAssertEqual(numbers([([first, unknown], []), ([unknown], []), ([unknown], [])]), [[1, 2], [2], [2]])
        // Each of them has its organization in turn, and only the other one can be who it was.
        XCTAssertEqual(numbers([([first, unknown], []), ([unknown, second], []), ([first, unknown], [])]), [[1, 2], [1, 2], [1, 2]])
        // Another account of the same email is a new one.
        XCTAssertEqual(numbers([([report("a"), first], []), ([report("a"), second], []), ([report("b"), second], [])]), [[1, 2], [1, 2], [1, 2]])
        // One report leaves out the organization that told the two apart, so their order has to.
        XCTAssertEqual(numbers([([first, unknown], []), ([unknown, unknown], []), ([first, unknown], [])]), [[1, 2], [1, 2], [1, 2]])
        // The first one could also be who had the email, but the second one could be no one else.
        XCTAssertEqual(numbers([
            ([report("a"), report(nil, email: "a@example.invalid")], []), ([report("a", email: "a@example.invalid"), report("b", email: "a@example.invalid")], [])
        ]), [[1, 2], [1, 2]])
        // An email that is the label too says no more than an id does.
        XCTAssertEqual(numbers([([report("a"), report(nil, email: "a@example.invalid")], []), ([report("a", email: "a@example.invalid")], [])]), [[1, 2], [1]])
        // An account that says nothing about itself for once is still the one that was there.
        XCTAssertEqual(numbers([([report("a"), report("b")], []), ([report("b")], []), ([report(nil)], []), ([report("b")], [])]), [[1, 2], [2], [2], [2]])
        // But one that says who it is comes first.
        XCTAssertEqual(numbers([
            ([report("a"), report(nil, email: "b@example.invalid")], []), ([report("a"), report(nil, email: "c@example.invalid")], [])
        ]), [[1, 2], [1, 2]])
        // OMP's number for a login settles it, also between two logins of one person that OMP lists the other way round.
        let third = report("x", email: "a@example.invalid", login: 3), fourth = report("x", email: "a@example.invalid", login: 4)
        XCTAssertEqual(numbers([([third, fourth], []), ([fourth, third], []), ([fourth], [])]), [[1, 2], [2, 1], [2]])
        // It does so even where more accounts could be known again without it.
        XCTAssertEqual(numbers([
            ([], [problem("b@example.invalid", login: 2), problem(nil, id: "x", login: 3)]), ([report("x", login: 1)], [problem("b@example.invalid", login: 3)])
        ]), [[1, 2], [1, 2]])
        // OMP gives it for one that signed out too.
        XCTAssertEqual(numbers([
            ([third, fourth], []), ([], [problem("a@example.invalid", login: 4), problem("a@example.invalid", login: 3)])
        ]), [[1, 2], [2, 1]])
        // Each profile of OMP counts its logins from 1, so in another one they can be the other way round.
        XCTAssertEqual(numbers([([report("a", login: 1), report("b", login: 2)], []), ([report("b", login: 1), report("a", login: 2)], [])]), [[1, 2], [2, 1]])
        // An account that signs in again has a new login, and it keeps its number.
        XCTAssertEqual(numbers([([report("a", login: 1), third], []), ([third], []), ([report("x", email: "a@example.invalid", login: 9)], [])]), [[1, 2], [2], [2]])
    }

    func testAnAccountThatIsUsedUpCountsAsFullEverywhere() throws {
        let nearly = Fixture.report("anthropic", "a", [
            Fixture.quota("anthropic", "anthropic:7d", "Claude 7 Day", used: 99.4, window: ("7 Day", 168), resetsAt: hours(5), status: .exhausted)
        ])
        let detail = try XCTUnwrap(UsageSnapshot(generatedAt: now, reportDrafts: [nearly]).providerDetail(of: "anthropic", now: now))

        XCTAssertEqual(detail.accounts[0].capacityFraction, 1)
        XCTAssertEqual(UsageFormatting.usedPercent(detail.usage.usedFraction), "100%")
        XCTAssertEqual([0, 0.003, 0.5, 0.996, 1].map(UsageFormatting.usedPercent), ["0%", "<1%", "50%", "99%", "100%"])
    }

    private func hours(_ hours: Double) -> Date { now.addingTimeInterval(hours * 3_600) }

    private func availability(_ draft: UsageReportDraft) -> AccountAvailability {
        UsageSnapshot(generatedAt: now, reportDrafts: [draft]).reports[0].availability
    }
}

final class PairingTests: XCTestCase {
    func testRowsAndColumnsPairInTheWayThatIsWorthTheMost() {
        // Tries every way.
        func most(_ table: [[Int?]], from row: Int = 0, taken: Set<Int> = []) -> Int {
            guard row < table.count else { return 0 }
            var best = most(table, from: row + 1, taken: taken)
            for (column, worth) in table[row].enumerated() where !taken.contains(column) {
                if let worth { best = max(best, worth + most(table, from: row + 1, taken: taken.union([column]))) }
            }
            return best
        }
        // The same tables in every run.
        var seed: UInt64 = 1
        func random(below bound: Int) -> Int {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int(seed >> 33) % bound
        }

        for _ in 0..<2_000 {
            let rows = random(below: 6), columns = random(below: 6)
            let table = (0..<rows).map { _ in (0..<columns).map { _ in random(below: 3) == 0 ? nil : random(below: 9) - 2 } }
            let pairs = Pairing.best(table)
            let taken = pairs.compactMap { $0 }
            let worth = zip(table, pairs).compactMap { row, column in column.flatMap { row[$0] } }

            XCTAssertEqual(pairs.count, rows)
            XCTAssertEqual(Set(taken).count, taken.count, "\(table)")
            XCTAssertEqual(worth.count, taken.count, "\(table)")
            XCTAssertEqual(worth.reduce(0, +), most(table), "\(table)")
        }
    }
}
