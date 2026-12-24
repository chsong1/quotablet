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
        XCTAssertEqual(line([fine, fast]), ReadyAnswer.Line(lead: "Claude 2 runs out ", time: "3d 4h", tail: " early", spoken: "Claude 2 runs out 3 days 4 hours before its reset at this pace"))
        // A provider with one account needs no number.
        XCTAssertEqual(line([fine]), ReadyAnswer.Line(lead: "Next reset: Claude in ", time: "4d 4h", tail: "", spoken: "Next reset: Claude in 4 days 4 hours"))
        XCTAssertNil(line([Fixture.claude("a", week: 20)]))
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
        XCTAssertEqual(try outlook([out, Fixture.claude("b", week: 100, weekResets: hours(5))]), "all out · back 5h 0m")
        XCTAssertEqual(try outlook([Fixture.claude("a", week: 100)]), "used up")
        XCTAssertEqual(try outlook([fine, fast, partly]), "1 partly used up")
        XCTAssertEqual(try outlook([fine, fast]), "1 runs out early")
        XCTAssertEqual(try outlook([fast]), "runs out 3d early")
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

        XCTAssertEqual(try label([fast, out]), "Claude 84% used across 2 accounts, 1 exhausted, 1 running out early, back in 1 day 4 hours")
        XCTAssertEqual(try label([fast]), "Claude 67% used, 1 account, 1 running out early, runs out 3 days 4 hours before the reset at this pace")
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

        XCTAssertEqual(schedule.marks.map(\.name), ["Claude 5", "Claude 1", "Claude 2 and 3", "Claude 4"])
        XCTAssertEqual(schedule.marks.map(\.isReturn), [true, true, false, false])
        XCTAssertEqual(schedule.marks.map(\.at), [hours(1), hours(28), hours(60), hours(90)])
        XCTAssertEqual(
            schedule.spokenSummary(now: now),
            "Claude 5 back in 1 hour; Claude 1 back in 1 day 4 hours; Claude 2 and 3 reset in 2 days 12 hours; Claude 4 resets in 3 days 18 hours"
        )
    }

    func testMarksThatWouldTouchMoveUpALaneAndThenAlongSoNoneCoversAnother() {
        func places(_ positions: [Double], width: Double = 14) -> [ResetSchedule.Place] {
            ResetSchedule.places(positions: positions, widths: positions.map { _ in width }, gap: 4, lanes: 2)
        }

        XCTAssertEqual(places([0, 10, 40]).map(\.lane), [0, 1, 0])
        XCTAssertEqual(places([0, 10, 40]).map(\.position), [0, 10, 40])
        // Both lanes are taken at 12, and the lower one is free first, at 18.
        XCTAssertEqual(places([0, 10, 12]), [.init(lane: 0, position: 0), .init(lane: 1, position: 10), .init(lane: 0, position: 18)])
        XCTAssertEqual(places([]), [])
        let crowd = places((0..<20).map { Double($0) * 3 })
        for lane in 0..<2 {
            let taken = crowd.filter { $0.lane == lane }.map(\.position)
            for (left, right) in zip(taken, taken.dropFirst()) { XCTAssertGreaterThanOrEqual(right - left, 18) }
        }
    }

    func testALongWaitDropsItsMinutesInTheLineUnderAProvider() throws {
        func text(hours wait: Double) throws -> String? {
            let snapshot = UsageSnapshot(generatedAt: now, reportDrafts: [Fixture.claude("a", week: 100, weekResets: hours(wait))])
            return ProviderOutlook(try XCTUnwrap(snapshot.providerDetails(now: now).first), now: now)?.text(now: now)
        }

        XCTAssertEqual(try text(hours: 9.25), "back in 9h 15m")
        XCTAssertEqual(try text(hours: 19.98), "back in 20h")
        XCTAssertEqual(try text(hours: 23.9), "back in 23h 54m")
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

    private func hours(_ hours: Double) -> Date { now.addingTimeInterval(hours * 3_600) }

    private func availability(_ draft: UsageReportDraft) -> AccountAvailability {
        UsageSnapshot(generatedAt: now, reportDrafts: [draft]).reports[0].availability
    }
}
