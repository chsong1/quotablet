import Foundation
import XCTest

final class UsagePaceTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testTheTickStandsWhereEvenUseWouldBe() throws {
        XCTAssertEqual(try XCTUnwrap(week(used: 0.41, resetsInHours: 42)).elapsedShare, 0.75, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(week(used: 0, resetsInHours: 168)).elapsedShare, 0, accuracy: 1e-9)
        // OMP and the provider read different clocks, so a window can seem to start a moment from now.
        XCTAssertEqual(try XCTUnwrap(week(used: 0, resetsInHours: 168.05)).elapsedShare, 0, accuracy: 1e-9)
    }

    func testAQuotaThatWillNotLastSaysWhenItRunsOutAndHowLongTheWaitIs() throws {
        // 67% in 61 of 168 hours runs out after 91 hours, which is 30 hours from now and 77 hours before the reset.
        let pace = try XCTUnwrap(week(used: 0.67, resetsInHours: 107))

        XCTAssertEqual(try XCTUnwrap(pace.runsOutAt).timeIntervalSince(now) / 3_600, 61 / 0.67 - 61, accuracy: 1e-6)
        XCTAssertEqual(try XCTUnwrap(pace.shortfall) / 3_600, 168 - 61 / 0.67, accuracy: 1e-6)
    }

    func testNoForecastIsMadeWithoutEnoughToGoOn() throws {
        // On pace, and ahead of it by less than a tenth of the window.
        XCTAssertNil(try XCTUnwrap(week(used: 0.41, resetsInHours: 74)).runsOutAt)
        XCTAssertNil(try XCTUnwrap(week(used: 0.71, resetsInHours: 54)).runsOutAt)
        // Too early in the window to say, unused, and used up already.
        XCTAssertNil(try XCTUnwrap(week(used: 0.5, resetsInHours: 144)).runsOutAt)
        XCTAssertNil(try XCTUnwrap(week(used: 0, resetsInHours: 40)).runsOutAt)
        XCTAssertNil(try XCTUnwrap(week(used: 1, resetsInHours: 40)).runsOutAt)
        XCTAssertNil(UsagePace(window: weekWindow, usedShare: nil, resetsAt: now.addingTimeInterval(3_600), measuredAt: now)?.runsOutAt)
    }

    func testAWindowWithoutALengthOrAResetOrOutsideItsOwnTimeHasNoPace() {
        let named = QuotaWindow(identity: QuotaWindowIdentity(id: "allowance"), label: "Allowance", durationMilliseconds: nil)

        XCTAssertNil(UsagePace(window: named, usedShare: 0.5, resetsAt: now.addingTimeInterval(3_600), measuredAt: now))
        XCTAssertNil(UsagePace(window: nil, usedShare: 0.5, resetsAt: now.addingTimeInterval(3_600), measuredAt: now))
        XCTAssertNil(UsagePace(window: weekWindow, usedShare: 0.5, resetsAt: nil, measuredAt: now))
        XCTAssertNil(week(used: 0.5, resetsInHours: -1))
        XCTAssertNil(week(used: 0.5, resetsInHours: 200))
    }

    func testAMonthlyLabelIsACalendarMonthAndAWeeklyOneSevenDays() throws {
        func start(_ label: String, _ reset: String) throws -> String {
            let window = QuotaWindow(identity: QuotaWindowIdentity(id: label), label: label, durationMilliseconds: nil)
            return try XCTUnwrap(window.start(endingAt: try Date(reset, strategy: .iso8601))).formatted(.iso8601)
        }

        XCTAssertEqual(try start("Monthly", "2027-03-15T08:00:00Z"), "2027-02-15T08:00:00Z")
        XCTAssertEqual(try start("Monthly", "2027-01-31T08:00:00Z"), "2026-12-31T08:00:00Z")
        XCTAssertEqual(try start("Weekly", "2027-03-15T08:00:00Z"), "2027-03-08T08:00:00Z")
    }

    func testAnAccountsWindowsCarryTheirPaceAndAStaleReportLosesTheForecast() throws {
        func account(fetchedMinutesAgo: Double) throws -> AccountDetail {
            let snapshot = UsageSnapshot(generatedAt: now, reportDrafts: [
                Fixture.claude("a", week: 67, weekResets: now.addingTimeInterval(107 * 3_600), fetchedAt: now.addingTimeInterval(-60 * fetchedMinutesAgo))
            ])
            return try XCTUnwrap(snapshot.providerDetail(of: "anthropic", now: now)).accounts[0]
        }
        let fresh = try account(fetchedMinutesAgo: 0)
        let stale = try account(fetchedMinutesAgo: 20)

        XCTAssertEqual(fresh.status, .runsOutEarly)
        XCTAssertEqual(fresh.shortage?.name.short, "7d")
        XCTAssertEqual(fresh.shortageText(now: now), "7d runs out in 1d 6h")
        XCTAssertEqual(
            fresh.accessibilityLabel(accountLabel: "Account 1", now: now),
            "Account 1, runs out early, 7 day 67% used, resets in 4 days 11 hours, runs out in 1 day 6 hours at this pace, 3 days 4 hours before the reset"
        )
        XCTAssertEqual(stale.status, .ok)
        XCTAssertNil(stale.shortage)
        XCTAssertNotNil(stale.windows[0].pace)
    }

    private var weekWindow: QuotaWindow {
        QuotaWindow(identity: QuotaWindowIdentity(id: "7d"), label: "7 Day", durationMilliseconds: 604_800_000)
    }

    private func week(used: Double, resetsInHours hours: Double) -> UsagePace? {
        UsagePace(window: weekWindow, usedShare: used, resetsAt: now.addingTimeInterval(hours * 3_600), measuredAt: now)
    }
}

// Synthetic accounts with the windows the new rules read.
enum Fixture {
    static func quota(
        _ provider: String,
        _ id: String,
        _ label: String,
        used: Double?,
        window: (label: String, hours: Double?)? = nil,
        resetsAt: Date? = nil,
        tier: String? = nil,
        status: UsageLimitStatus? = nil
    ) -> UsageQuotaDraft {
        UsageQuotaDraft(
            id: id,
            label: label,
            scope: QuotaScope(provider: provider, accountID: nil, organizationID: nil, projectID: nil, tier: tier),
            window: window.map { QuotaWindow(identity: QuotaWindowIdentity(id: $0.label), label: $0.label, durationMilliseconds: $0.hours.map { $0 * 3_600_000 }) },
            amount: used.map {
                UsageAmount(used: $0, limit: 100, remaining: 100 - $0, usedFraction: $0 / 100, remainingFraction: 1 - $0 / 100, unit: .percent)
            },
            status: status ?? used.map { $0 >= 100 ? .exhausted : .available } ?? .missing,
            resetsAt: resetsAt
        )
    }

    static func report(
        _ provider: String,
        _ accountID: String?,
        email: String? = nil,
        organizationID: String? = nil,
        loginIDs: [Int]? = nil,
        fetchedAt: Date = Date(timeIntervalSince1970: 1_800_000_000),
        resetCredits: ResetCredits? = nil,
        _ quotas: [UsageQuotaDraft]
    ) -> UsageReportDraft {
        UsageReportDraft(
            provider: provider,
            sourceAccount: accountID == nil && loginIDs == nil
                ? nil : SourceAccountIdentity(accountID: accountID, organizationID: organizationID, projectID: nil, loginIDs: loginIDs),
            privateDisplayLabel: email,
            fetchedAt: fetchedAt,
            resetCredits: resetCredits,
            quotas: quotas
        )
    }

    // A Claude account with its two whole windows, and the Fable one when it is given.
    static func claude(
        _ accountID: String,
        email: String? = nil,
        fiveHour: Double? = nil,
        fiveHourResets: Date? = nil,
        week: Double,
        weekResets: Date? = nil,
        fable: Double? = nil,
        fetchedAt: Date = Date(timeIntervalSince1970: 1_800_000_000),
        resetCredits: ResetCredits? = nil
    ) -> UsageReportDraft {
        var quotas = [quota("anthropic", "anthropic:7d", "Claude 7 Day", used: week, window: ("7 Day", 168), resetsAt: weekResets)]
        if let fiveHour {
            quotas.insert(quota("anthropic", "anthropic:5h", "Claude 5 Hour", used: fiveHour, window: ("5 Hour", 5), resetsAt: fiveHourResets), at: 0)
        }
        if let fable {
            quotas.append(quota("anthropic", "anthropic:7d:fable", "Claude 7 Day (Fable)", used: fable, window: ("7 Day", 168), resetsAt: weekResets, tier: "fable"))
        }
        return report("anthropic", accountID, email: email, fetchedAt: fetchedAt, resetCredits: resetCredits, quotas)
    }
}
