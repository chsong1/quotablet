import AppKit
import CoreGraphics
import SwiftUI
import XCTest

final class ProviderFlowerTests: XCTestCase {
    func testAFlowerNeedsThreeToEightItemsAndOtherCountsFallBackToRows() {
        XCTAssertEqual((0...10).map(FlowerLayout.forItemCount), [
            .list, .list, .list,
            .flower, .flower, .flower, .flower, .flower, .flower,
            .list, .list
        ])
    }

    func testAProviderPageDrawsAFlowerOfItsAccountsOnlyFromThreeToEightAccounts() throws {
        func layout(accountCount: Int) throws -> FlowerLayout {
            let drafts = (0..<accountCount).map { index in
                UsageReportDraft(
                    provider: "anthropic",
                    sourceAccount: SourceAccountIdentity(accountID: "claude-\(index)", organizationID: nil, projectID: nil),
                    privateDisplayLabel: nil,
                    fetchedAt: RealisticFixture.fetchedAt,
                    resetCredits: nil,
                    quotas: []
                )
            }
            let snapshot = UsageSnapshot(generatedAt: RealisticFixture.fetchedAt, reportDrafts: drafts)
            let detail = try XCTUnwrap(snapshot.providerDetail(of: "anthropic", now: RealisticFixture.fetchedAt))
            return FlowerLayout.forItemCount(detail.accounts.count)
        }

        XCTAssertEqual(try [2, 3, 8, 9].map(layout(accountCount:)), [.list, .flower, .flower, .list])
    }

    func testEmblemsFollowTheMenuBarOrderWithOnePetalPerAccountAndLeaveUnmeasuredOnesEmpty() throws {
        let details = RealisticFixture.snapshot().providerDetails(now: RealisticFixture.fetchedAt)
        let unmeasured = try XCTUnwrap(RealisticFixture.snapshot(unmeasuredClaudeAccounts: 2).providerDetails(now: RealisticFixture.fetchedAt).first)

        XCTAssertEqual(details.map(\.usage.provider), providers().map(\.provider))
        XCTAssertEqual(details.map { Petal.emblem(of: $0).count }, [5, 3, 1, 1])
        XCTAssertEqual(percents(Petal.emblem(of: unmeasured)), [nil, nil, 80, 70, 55])
    }

    func testPetalsTurnStaleWhenTheirAccountReachesTheStaleBoundary() throws {
        func stale(afterSeconds: TimeInterval) throws -> [Bool] {
            let now = RealisticFixture.fetchedAt.addingTimeInterval(afterSeconds)
            return Petal.emblem(of: try XCTUnwrap(RealisticFixture.snapshot().providerDetail(of: "anthropic", now: now))).map(\.isStale)
        }

        XCTAssertEqual(try stale(afterSeconds: 899), [false, false, false, false, false])
        XCTAssertEqual(try stale(afterSeconds: 900), [true, true, true, true, true])
    }

    func testTheLinesOfAStaleFillEndAtItsFrame() {
        for frame in [CGRect(x: 0, y: 0, width: 172, height: 172), CGRect(x: 10, y: 20, width: 24, height: 90)] {
            let bounds = Hatching().path(in: frame).boundingRect

            XCTAssertTrue(frame.insetBy(dx: -0.01, dy: -0.01).contains(bounds), "\(bounds)")
            XCTAssertGreaterThan(bounds.width, frame.width - 4)
            XCTAssertGreaterThan(bounds.height, frame.height - 4)
        }
    }

    func testAnEmblemSpeaksItsSummaryThenTheLineUnderItsName() {
        let labels = RealisticFixture.snapshot().providerDetails(now: RealisticFixture.fetchedAt)
            .map { $0.emblemAccessibilityLabel(now: RealisticFixture.fetchedAt) }

        XCTAssertEqual(labels, [
            "Claude 79% used across 5 accounts, 5 out",
            "Codex 94% used across 3 accounts",
            "Grok 1% used, 1 account",
            "Cursor 100% used, 1 account, out"
        ])
    }

    func testAnEmblemWhoseFiguresAreAllOldSaysSoAndOneWithoutAnyKeepsTheRest() throws {
        func label(unmeasured: Int = 0, afterSeconds: TimeInterval = 0) throws -> String {
            let now = RealisticFixture.fetchedAt.addingTimeInterval(afterSeconds)
            return try XCTUnwrap(RealisticFixture.snapshot(unmeasuredClaudeAccounts: unmeasured).providerDetails(now: now).first).emblemAccessibilityLabel(now: now)
        }

        XCTAssertEqual(try label(afterSeconds: 900), "Claude 79% used across 5 accounts, 5 out, stale")
        XCTAssertEqual(try label(unmeasured: 1), "Claude 74% used across 4 of 5 accounts, 4 out")
        XCTAssertEqual(try label(unmeasured: 5), "Claude usage unknown across 5 accounts")
    }

    func testAnAccountPetalCarriesItsNumberItsCapacityFillAndItsOwnStatus() throws {
        let detail = try XCTUnwrap(RealisticFixture.snapshot().providerDetail(of: "anthropic", now: RealisticFixture.fetchedAt))

        let petals = detail.accounts.map(Petal.init)

        XCTAssertEqual(petals.map(\.text), ["1", "2", "3", "4", "5"])
        XCTAssertEqual(percents(petals), [100, 90, 80, 70, 55])
        XCTAssertEqual(petals.map(\.status), [AccountStatus](repeating: .exhausted, count: 5))
    }

    func testAPetalMarksItsPaceUnlessItsBadgeWouldCoverAPartOfTheMark() throws {
        let now = RealisticFixture.fetchedAt
        // A week that is this far along, on a petal 37 pt long as in a flower 104 pt across.
        func tip(elapsed: Double, status: UsageLimitStatus = .available, used: Double = 5) throws -> CGFloat? {
            let week = Fixture.quota(
                "anthropic", "anthropic:7d", "Claude 7 Day", used: used, window: ("7 Day", 168), resetsAt: now.addingTimeInterval((1 - elapsed) * 604_800),
                status: status
            )
            let snapshot = UsageSnapshot(generatedAt: now, reportDrafts: [Fixture.report("anthropic", "a", fetchedAt: now, [week])])
            let petal = Petal(try XCTUnwrap(snapshot.providerDetail(of: "anthropic", now: now)?.accounts.first))
            return petal.paceTip(length: 37, dropDiameter: 3)
        }

        XCTAssertEqual(try XCTUnwrap(tip(elapsed: 0.25)), 0.5, accuracy: 1e-6)
        XCTAssertEqual(try XCTUnwrap(tip(elapsed: 0.81)), 0.9, accuracy: 1e-6)
        XCTAssertEqual(try XCTUnwrap(tip(elapsed: 0.25, status: .nearLimit)), 0.5, accuracy: 1e-6)
        XCTAssertNil(try tip(elapsed: 0.81, status: .nearLimit))
        XCTAssertNil(try tip(elapsed: 0.25, status: .exhausted, used: 100))
    }

    @MainActor
    func testOnlyAnAccountThatMustSignInDrawsARedMark() throws {
        func redPixels(disconnected: Int, noUsageData: Int) throws -> Int {
            let problems = Array(repeating: RealisticFixture.problem(.disconnected), count: disconnected)
                + Array(repeating: RealisticFixture.problem(.noUsageData), count: noUsageData)
            let usage = try XCTUnwrap(providers(accountProblems: problems).first)
            let bitmap = NSBitmapImageRep(cgImage: try XCTUnwrap(ImageRenderer(content: ProblemBadge(usage: usage).padding(4)).cgImage))
            var count = 0
            for x in 0..<bitmap.pixelsWide {
                for y in 0..<bitmap.pixelsHigh {
                    guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), color.alphaComponent > 0.5 else { continue }
                    if color.redComponent > color.greenComponent + 0.2, color.redComponent > color.blueComponent + 0.2 { count += 1 }
                }
            }
            return count
        }

        XCTAssertGreaterThan(try redPixels(disconnected: 1, noUsageData: 0), 10)
        XCTAssertGreaterThan(try redPixels(disconnected: 1, noUsageData: 2), 10)
        XCTAssertEqual(try redPixels(disconnected: 0, noUsageData: 2), 0)
    }

    func testEachFigureSaysHowManyAccountsItCovers() {
        XCTAssertEqual(providers().map(\.accountsPhrase), ["5 accounts", "3 accounts", "1 account", "1 account"])
        XCTAssertEqual(providers(unmeasuredClaudeAccounts: 1).map(\.accountsPhrase), ["4 of 5 accounts", "3 accounts", "1 account", "1 account"])
        XCTAssertEqual(providers(unmeasuredClaudeAccounts: 5).first?.accountsPhrase, "5 accounts")
    }

    func testAPageHasAUsedShareOnlyWhenAnAccountReportsOne() {
        XCTAssertEqual(providers().map(\.usedText), ["79% used", "94% used", "1% used", "100% used"])
        XCTAssertEqual(providers(unmeasuredClaudeAccounts: 1).first?.usedText, "74% used")
        XCTAssertNil(providers(unmeasuredClaudeAccounts: 5).first?.usedText)
    }

    func testSpeechKeepsEveryAttentionCount() {
        func parts(exhausted: Int, nearLimit: Int, partly: Int = 0, early: Int = 0) -> [String] {
            ProviderAttention(exhaustedAccounts: exhausted, nearLimitAccounts: nearLimit, partlyExhaustedAccounts: partly, earlyAccounts: early).spokenParts
        }

        XCTAssertEqual(parts(exhausted: 0, nearLimit: 1), ["1 near limit"])
        XCTAssertEqual(parts(exhausted: 1, nearLimit: 2), ["1 out", "2 near limit"])
        XCTAssertEqual(parts(exhausted: 1, nearLimit: 1, partly: 1, early: 2), ["1 out", "1 partly out", "1 near limit", "2 running out early"])
        XCTAssertEqual(parts(exhausted: 0, nearLimit: 0), [])
    }

    func testTheMenuBarItemSpeaksEveryProvidersSentenceInOne() {
        XCTAssertEqual(
            providers().menuBarSentence(now: RealisticFixture.fetchedAt),
            "Claude 79% used across 5 accounts, all out; Codex 94% used across 3 accounts; Grok 1% used, 1 account; Cursor 100% used, 1 account, out"
        )
    }

    func testAProviderWithOnlyProblemAccountsGetsOneUnmeasuredWreathAndASignInCount() throws {
        let snapshot = UsageSnapshot(
            generatedAt: RealisticFixture.fetchedAt,
            reportDrafts: [],
            accountProblems: Array(repeating: RealisticFixture.problem(), count: 5)
        )

        let detail = try XCTUnwrap(snapshot.providerDetails(now: RealisticFixture.fetchedAt).first)
        let petals = Petal.emblem(of: detail)

        XCTAssertEqual(petals.count, 1)
        XCTAssertNil(petals[0].usedFraction)
        XCTAssertEqual(petals[0].status, .ok)
        XCTAssertEqual(detail.usage.problemCount, 5)
        XCTAssertNil(detail.usage.usedText)
        XCTAssertEqual(detail.emblemAccessibilityLabel(now: RealisticFixture.fetchedAt), "Claude, 5 accounts need sign-in")
    }

    func testAProviderCountsEachOfItsAccountsThatNeedSignIn() {
        let problems = [
            RealisticFixture.problem(.disconnected),
            RealisticFixture.problem(.disconnected),
            RealisticFixture.problem(.noUsageData),
            RealisticFixture.problem(.noUsageData, provider: "cursor")
        ]

        XCTAssertEqual(providers(accountProblems: problems).map(\.problemCount), [3, 0, 0, 1])
    }

    func testTheSpokenSummaryAppendsEachProblemCountAfterTheFigureAndTheAccounts() {
        func summary(accounts: Int, used: Double?, disconnected: Int = 0, noUsageData: Int = 0) -> String {
            ProviderUsage(
                provider: "anthropic",
                accountCount: accounts,
                measured: [],
                usedFraction: used,
                isStale: false,
                attention: ProviderAttention(exhaustedAccounts: 0, nearLimitAccounts: 0),
                disconnectedCount: disconnected,
                noUsageDataCount: noUsageData
            ).spokenSummary
        }

        XCTAssertEqual(summary(accounts: 4, used: 0.77), "Claude 77% used across 4 accounts")
        XCTAssertEqual(summary(accounts: 4, used: 0.77, disconnected: 1), "Claude 77% used across 4 accounts, 1 account needs sign-in")
        XCTAssertEqual(summary(accounts: 4, used: 0.77, disconnected: 5), "Claude 77% used across 4 accounts, 5 accounts need sign-in")
        XCTAssertEqual(summary(accounts: 2, used: nil), "Claude usage unknown across 2 accounts")
        XCTAssertEqual(summary(accounts: 2, used: nil, disconnected: 1), "Claude usage unknown across 2 accounts, 1 account needs sign-in")
        XCTAssertEqual(summary(accounts: 2, used: nil, disconnected: 5), "Claude usage unknown across 2 accounts, 5 accounts need sign-in")
        XCTAssertEqual(summary(accounts: 0, used: nil, disconnected: 1), "Claude, 1 account needs sign-in")
        XCTAssertEqual(summary(accounts: 0, used: nil, disconnected: 5), "Claude, 5 accounts need sign-in")
        XCTAssertEqual(
            summary(accounts: 1, used: 0.01, disconnected: 1, noUsageData: 2),
            "Claude 1% used, 1 account, 1 account needs sign-in, 2 accounts without usage data"
        )
    }

    func testTheEmblemTheMenuBarItemAndTheProviderPageShareOneProblemWording() throws {
        let now = RealisticFixture.fetchedAt
        let problems = Array(repeating: RealisticFixture.problem(), count: 5)
        let detail = try XCTUnwrap(RealisticFixture.snapshot(accountProblems: problems).providerDetail(of: "anthropic", now: now))
        let status = CollectionStatus.snapshot(.live, dataDate: now, refresh: .idle)
        let summary = "Claude 79% used across 5 accounts, 5 accounts need sign-in"

        XCTAssertEqual(detail.usage.spokenSummary, summary)
        XCTAssertEqual(detail.emblemAccessibilityLabel(now: now), "\(summary), 5 out")
        XCTAssertEqual(detail.usage.menuBarSentence(now: now), "\(summary), all out")
        XCTAssertEqual(detail.usage.pageLine(status, now: now).spoken, "\(summary), no account ready, updated just now")
    }

    func testALogoKeepsItsHeightAndShrinksOnlyWhenItIsWiderThanTheLimit() {
        XCTAssertEqual(LogoFit.size(aspectRatio: 1, height: 18, maxWidth: 36), CGSize(width: 18, height: 18))
        XCTAssertEqual(LogoFit.size(aspectRatio: 0.5, height: 18, maxWidth: 36), CGSize(width: 9, height: 18))
        XCTAssertEqual(LogoFit.size(aspectRatio: 2, height: 18, maxWidth: 36), CGSize(width: 36, height: 18))
        XCTAssertEqual(LogoFit.size(aspectRatio: 4, height: 18, maxWidth: 36), CGSize(width: 36, height: 9))
    }

    private func providers(
        unmeasuredClaudeAccounts: Int = 0,
        afterSeconds: TimeInterval = 0,
        accountProblems: [AccountProblem] = []
    ) -> [ProviderUsage] {
        RealisticFixture.snapshot(unmeasuredClaudeAccounts: unmeasuredClaudeAccounts, accountProblems: accountProblems)
            .providerUsage(now: RealisticFixture.fetchedAt.addingTimeInterval(afterSeconds))
    }

    private func percents(_ petals: [Petal]) -> [Double?] {
        petals.map { petal in petal.usedFraction.map { ($0 * 100).rounded() } }
    }
}

final class ProviderToneTests: XCTestCase {
    private var tones: [(name: String, tone: ProviderTone)] {
        ProviderTone.known.sorted { $0.key < $1.key }.map { ($0.key, $0.value) } + ProviderTone.others.enumerated().map { ("other \($0.offset)", $0.element) }
    }

    func testAProviderKeepsItsToneWhateverElseIsOnScreen() {
        let known = ["anthropic", "openai-codex", "xai-oauth", "cursor", "google-ai-ultra", "antigravity"]

        XCTAssertEqual(Set(ProviderTone.known.keys), Set(known))
        for (index, id) in known.enumerated() {
            XCTAssertEqual(ProviderTone.tone(for: id), ProviderTone.known[id])
            XCTAssertEqual(ProviderTone.tone(for: id.uppercased()), ProviderTone.known[id])
            for other in known.dropFirst(index + 1) {
                XCTAssertNotEqual(ProviderTone.tone(for: id), ProviderTone.tone(for: other), "\(id) and \(other)")
            }
        }
    }

    func testAnUnknownProviderAlwaysLandsOnTheSameSpareTone() {
        // Fixed by the id alone, so a launch or another provider cannot move it.
        XCTAssertEqual(["mistral", "copilot", "kimi-code"].map { id in ProviderTone.others.firstIndex(of: ProviderTone.tone(for: id)) }, [2, 0, 2])
    }

    @MainActor
    func testNoToneIsAVividRedOrangeYellowOrGreen() throws {
        // Status badges and inks use these hues. A muted color such as sand has a hue on paper and means no status.
        func readsAsStatus(_ color: ColorProbe.RGB) -> Bool {
            guard let hue = color.hue else { return false }
            return color.saturation >= 0.5 && (hue >= 345 || hue < 170)
        }

        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            for (name, tone) in tones {
                for shade in [tone.deep, tone.mid, tone.light, tone.solid] {
                    let color = try ColorProbe.resolve(NSColor(shade), in: appearance)
                    XCTAssertFalse(readsAsStatus(color), "\(name) in \(appearance.rawValue), hue \(color.hue ?? -1), saturation \(color.saturation)")
                }
            }
            // The check flags the colors the palette used to hold, so it cannot pass for want of a working hue test.
            for old in [Color.orange, .green, .pink, .yellow] {
                XCTAssertTrue(readsAsStatus(try ColorProbe.resolve(NSColor(old), in: appearance)), "\(old) in \(appearance.rawValue)")
            }
        }
    }

    // A figure is small enough for WCAG's limit of text. A chip's digits are heavy and few, and take the limit of large text.
    @MainActor
    func testInksReadOnEveryToneInBothAppearances() throws {
        for (scheme, appearance) in [(ColorScheme.light, NSAppearance.Name.aqua), (.dark, .darkAqua)] {
            for (name, tone) in tones {
                let solid = try ColorProbe.resolve(NSColor(tone.solid), in: appearance)
                let digits = try ColorProbe.lay(NSColor(PetalLook.inkOnColor), over: solid, in: appearance)
                XCTAssertGreaterThanOrEqual(ColorProbe.contrast(digits, solid), 3, "chip of \(name) in \(appearance.rawValue)")
                // The figure sits past the petal's middle, so it lies over the last two shades and never over the deep base alone.
                for shade in PetalLook.shades(of: tone, scheme: scheme, carriesFigure: true).suffix(scheme == .dark ? 1 : 2) {
                    let fill = try ColorProbe.resolve(NSColor(shade), in: appearance)
                    let figure = try ColorProbe.lay(NSColor(PetalLook.figureInk(scheme)), over: fill, in: appearance)
                    XCTAssertGreaterThanOrEqual(ColorProbe.contrast(figure, fill), 4.5, "petal of \(name) in \(appearance.rawValue)")
                }
            }
        }
    }
}

// How a petal shows its level. WCAG asks for 3:1 where a shape carries the meaning. The colors are the panel's own in each appearance.
final class PetalLookTests: XCTestCase {
    private var tones: [ProviderTone] { Array(ProviderTone.known.values) + ProviderTone.others }
    private let panels = [
        (ColorScheme.light, NSAppearance.Name.aqua, ColorProbe.RGB(bytes: 229, 229, 229)), (.dark, .darkAqua, ColorProbe.RGB(bytes: 34, 34, 34)),
    ]

    @MainActor
    func testTheEndOfAFillStandsOutFromTheEmptyPartOfItsPetal() throws {
        for (scheme, appearance, panel) in panels {
            for tone in tones {
                let track = try ColorProbe.lay(NSColor(PetalLook.track(of: tone, scheme: scheme)), over: panel, in: appearance)
                for carriesFigure in [false, true] {
                    let shade = try XCTUnwrap(PetalLook.shades(of: tone, scheme: scheme, carriesFigure: carriesFigure).last)
                    let fill = try ColorProbe.resolve(NSColor(shade), in: appearance)
                    let rim = try ColorProbe.lay(NSColor(PetalLook.rim(of: tone, scheme: scheme)), over: fill, in: appearance)
                    XCTAssertGreaterThanOrEqual(ColorProbe.contrast(rim, track), 3, "\(tone) in \(appearance.rawValue)")
                    // The fill itself has to be told from the empty part too, but on a light panel only its edge can reach 3:1.
                    XCTAssertGreaterThanOrEqual(ColorProbe.contrast(fill, track), scheme == .dark ? 2.5 : 1.35, "\(tone) in \(appearance.rawValue)")
                }
            }
        }
    }

    @MainActor
    func testAPetalWithNothingMeasuredAndARowsBarStandOutFromWhatLiesUnderThem() throws {
        for (scheme, appearance, panel) in panels {
            for tone in tones {
                let dots = try ColorProbe.lay(NSColor(PetalLook.dots(of: tone, scheme: scheme)), over: panel, in: appearance)
                XCTAssertGreaterThanOrEqual(ColorProbe.contrast(dots, panel), 3, "\(tone) in \(appearance.rawValue)")
                let row = try ColorProbe.lay(NSColor(tone.solid), opacity: 0.1, over: panel, in: appearance)
                XCTAssertGreaterThanOrEqual(ColorProbe.contrast(try ColorProbe.resolve(NSColor(tone.line), in: appearance), row), 3, "\(tone) in \(appearance.rawValue)")
            }
        }
    }
}

final class ProviderKeyTests: XCTestCase {
    func testTheFirstNineProvidersOpenWithADigit() {
        XCTAssertEqual((0...9).map(ProviderKey.digit(at:)), ["1", "2", "3", "4", "5", "6", "7", "8", "9", nil])
    }
}

final class EmblemGridTests: XCTestCase {
    func testEmblemsFillRowsOfOneTwoOrThreeAndTooManyProvidersFallBackToRows() {
        XCTAssertEqual((0...10).map(EmblemGrid.columns(forProviderCount:)), [nil, 1, 2, 2, 2, 3, 3, 3, 3, 3, nil])
    }

    func testAnEmblemFillsItsCellAndAProviderAloneGetsALargerOne() {
        let body = CGSize(width: PanelMetrics.size.width, height: 420)
        func diameter(columns: Int, rows: Int) -> CGFloat { EmblemGrid.diameter(in: body, columns: columns, rows: rows) }

        XCTAssertEqual(diameter(columns: 1, rows: 1), 250)
        XCTAssertEqual(diameter(columns: 2, rows: 1), 170)
        XCTAssertEqual(diameter(columns: 2, rows: 2), 151)
        XCTAssertEqual(diameter(columns: 3, rows: 2), 104)
        XCTAssertEqual(EmblemGrid.diameter(in: .zero, columns: 3, rows: 3), 0)
    }

    func testLargeFlowersOfTwoToEightAccountsCarryFigures() {
        XCTAssertEqual([1, 2, 8, 9].map { EmblemGrid.showsFigures(petalCount: $0, diameter: 160) }, [false, true, true, false])
        XCTAssertFalse(EmblemGrid.showsFigures(petalCount: 5, diameter: 159))
    }
}

// The front page as the panel hosts it.
final class FrontPageLayoutTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    @MainActor
    func testAWeekFullOfReturnsNeverMakesThePageWiderThanThePanel() {
        // On every day of the week two accounts of each provider come back.
        func out(_ id: String, day: Int) -> UsageReportDraft {
            Fixture.claude(id, week: 100, weekResets: now.addingTimeInterval(Double(day) * 86_400 + 7_500))
        }
        let claude = (0..<7).flatMap { day in (0..<4).map { out("\(day)-\($0)", day: day) } }
        let codex = (0..<7).map { day in
            Fixture.report("openai-codex", "\(day)", [
                Fixture.quota("openai-codex", "openai-codex:7d", "7 days", used: 100, window: ("7 days", 168), resetsAt: now.addingTimeInterval(Double(day) * 86_400 + 9_000)),
            ])
        }

        XCTAssertEqual(width(of: page(claude)), PanelMetrics.size.width)
        XCTAssertEqual(width(of: page(claude + codex)), PanelMetrics.size.width)
    }

    @MainActor
    func testALongNameNeverMakesThePageWiderThanThePanel() {
        let name = "a-provider-with-a-name-that-is-far-too-long-for-a-button"

        XCTAssertEqual(width(of: page([Fixture.claude("a", week: 20)], problems: [RealisticFixture.problem(.disconnected, provider: name)])), PanelMetrics.size.width)
    }

    @MainActor
    private func page(_ reports: [UsageReportDraft], problems: [AccountProblem] = []) -> FrontPage {
        FrontPage(
            details: UsageSnapshot(generatedAt: now, reportDrafts: reports, accountProblems: problems).providerDetails(now: now),
            logos: .empty, now: now, route: .flower, pendingSignIns: [], namespace: nil,
            actions: FrontPageActions(open: { _ in }, signIn: { _ in }, showsInMenuBar: { _ in .constant(true) })
        )
    }

    @MainActor
    private func width(of page: FrontPage) -> CGFloat {
        NSHostingController(rootView: page).sizeThatFits(in: PanelMetrics.size).width
    }
}

final class ThinBarTests: XCTestCase {
    @MainActor
    func testAnUnknownShareIsAHollowBarAndNeverReadsAsAnUnusedOne() throws {
        // How much of the bar's middle line is inked, away from its ends.
        func ink(_ used: Double?) throws -> CGFloat {
            let renderer = ImageRenderer(content: ThinBar(used: used, color: .blue).frame(width: 60))
            renderer.scale = 2
            let bitmap = NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
            return try XCTUnwrap(bitmap.colorAt(x: bitmap.pixelsWide / 4, y: bitmap.pixelsHigh / 2)).alphaComponent
        }

        XCTAssertEqual(try ink(nil), 0, accuracy: 0.02)
        XCTAssertGreaterThan(try ink(0), 0.05)
        XCTAssertEqual(try ink(1), 1, accuracy: 0.02)
    }
}

final class FlowerGeometryTests: XCTestCase {
    func testEveryPetalHoldsItsOwnAxisAndNoOtherPetalDoes() {
        let flowers = (2...12).map { FlowerGeometry(petalCount: $0, diameter: 300) } + [.wreath(diameter: 300)]
        for flower in flowers {
            let paths = flower.petals.map { $0.path(in: flower.center) }

            for petal in flower.petals {
                let onAxis = petal.axisPoint(at: 0.5, in: flower.center)
                XCTAssertEqual(paths.indices.filter { paths[$0].contains(onAxis) }, [petal.index], "\(flower.petals.count) petals")
            }
        }
    }

    func testAWreathFillsATenthOfTheQuotaPerPetalClockwise() {
        func fill(_ fraction: Double) -> [Double] {
            FlowerGeometry.wreathFill(forUsedFraction: fraction).map { ($0 * 100).rounded() / 100 }
        }

        XCTAssertEqual(fill(0), [0, 0, 0, 0, 0, 0, 0, 0, 0, 0])
        XCTAssertEqual(fill(0.02), [0.2, 0, 0, 0, 0, 0, 0, 0, 0, 0])
        XCTAssertEqual(fill(0.26), [1, 1, 0.6, 0, 0, 0, 0, 0, 0, 0])
        XCTAssertEqual(fill(1), [1, 1, 1, 1, 1, 1, 1, 1, 1, 1])
        XCTAssertEqual(fill(1.4), fill(1))
    }

    func testAWreathStartsAtTwelveOClockLikeADial() throws {
        let wreath = FlowerGeometry.wreath(diameter: 200)

        XCTAssertEqual(wreath.petals.count, 10)
        XCTAssertEqual(try XCTUnwrap(wreath.petals.first).angle, .pi / 10, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(wreath.petals.last).angle, 2 * .pi - .pi / 10, accuracy: 1e-9)
    }
}

final class PetalGeometryTests: XCTestCase {
    func testAPetalRunsFromTheMiddlesEdgeToTheRimAndIsTheSameOnBothSidesOfItsAxis() {
        for count in [2, 3, 5, 8, 12] {
            let petal = PetalGeometry(petalCount: count, index: 0, outerRadius: 75)
            let path = petal.path(in: center)
            let steps = stride(from: 0.02, through: 0.98, by: 0.04)

            XCTAssertEqual(petal.innerRadius, 21, accuracy: 1e-9)
            XCTAssertEqual(distance(petal.axisPoint(at: 0, in: center)), 21, accuracy: 1e-9)
            XCTAssertEqual(distance(petal.axisPoint(at: 1, in: center)), 75, accuracy: 1e-9)
            XCTAssertTrue(steps.allSatisfy { path.contains(petal.axisPoint(at: $0, in: center)) }, "\(count) petals")
            XCTAssertFalse(path.contains(petal.axisPoint(at: -0.03, in: center)))
            XCTAssertFalse(path.contains(petal.axisPoint(at: 1.03, in: center)))
            for along in steps {
                for across in stride(from: CGFloat(1), through: 45, by: 4) {
                    let left = point(on: petal, along: along, across: -across)
                    let right = point(on: petal, along: along, across: across)
                    XCTAssertEqual(path.contains(left), path.contains(right), "\(count) petals at \(along), \(across)")
                }
            }
        }
    }

    func testTheUsedShareIsExactlyThatShareOfThePetalsArea() {
        let petals = [3, 5, 8].map { PetalGeometry(petalCount: $0, index: 1, outerRadius: 75) }
            + [PetalGeometry(petalCount: 10, index: 4, outerRadius: 75, proportions: .wreath)]
        for petal in petals {
            let whole = sampledArea(of: petal.path(in: center))
            for share in [0.1, 0.25, 0.5, 0.75] {
                let used = sampledArea(of: petal.path(in: center, scale: PetalGeometry.scale(forShare: share)))
                XCTAssertEqual(used / whole, share, accuracy: 0.01, "\(petal.petalCount) petals at \(share)")
            }
        }
        XCTAssertEqual([-0.5, 0, 0.25, 1, 2].map(PetalGeometry.scale(forShare:)), [0, 0, 0.5, 1, 1])
    }

    func testTheUsedPartNeverLeavesItsPetal() {
        for count in [2, 3, 5, 8] {
            let petal = PetalGeometry(petalCount: count, index: 1, outerRadius: 75)
            let whole = petal.path(in: center)
            for share in [0.05, 0.3, 0.6, 0.9] {
                let used = petal.path(in: center, scale: PetalGeometry.scale(forShare: share))
                for sample in grid(over: used.boundingBoxOfPath, step: 1) where used.contains(sample) {
                    XCTAssertTrue(whole.contains(sample), "\(count) petals at \(share)")
                }
            }
        }
    }

    func testPetalsOfOneFlowerNeverShareAPoint() {
        let flowers = (2...12).map { count in (0..<count).map { PetalGeometry(petalCount: count, index: $0, outerRadius: 75) } }
            + [FlowerGeometry.wreath(diameter: 150).petals]
        for petals in flowers {
            let paths = petals.map { $0.path(in: center) }
            let shared = grid(over: CGRect(x: center.x - 75, y: center.y - 75, width: 150, height: 150), step: 0.5)
                .filter { sample in paths.filter { $0.contains(sample) }.count > 1 }
            XCTAssertEqual(shared.count, 0, "\(petals.count) petals")
        }
    }

    func testPetalsRunClockwiseFromTwelveOClockAndTwoLeanLikeLeaves() {
        let paths = (0..<4).map { PetalGeometry(petalCount: 4, index: $0, outerRadius: 75).path(in: center) }
        // Twelve, three, six and nine o'clock on a y-down plane, 46 pt from the center.
        let compass = [
            CGPoint(x: center.x, y: center.y - 46),
            CGPoint(x: center.x + 46, y: center.y),
            CGPoint(x: center.x, y: center.y + 46),
            CGPoint(x: center.x - 46, y: center.y),
        ]
        let pair = (0..<2).map { PetalGeometry(petalCount: 2, index: $0, outerRadius: 75).axisPoint(at: 1, in: center) }

        for (index, path) in paths.enumerated() {
            XCTAssertEqual(compass.map { path.contains($0) }, (0..<4).map { $0 == index }, "petal \(index)")
        }
        XCTAssertGreaterThan(pair[0].x, center.x)
        XCTAssertLessThan(pair[0].y, center.y)
        XCTAssertEqual(pair[0].x + pair[1].x, 2 * center.x, accuracy: 1e-9)
        XCTAssertEqual(pair[0].y + pair[1].y, 2 * center.y, accuracy: 1e-9)
    }

    private var center: CGPoint { CGPoint(x: 100, y: 100) }

    private func distance(_ point: CGPoint) -> CGFloat {
        hypot(point.x - center.x, point.y - center.y)
    }

    // A point beside the petal's axis, at a share of its length from its base.
    private func point(on petal: PetalGeometry, along: CGFloat, across: CGFloat) -> CGPoint {
        let onAxis = petal.axisPoint(at: along, in: center)
        return CGPoint(x: onAxis.x + across * cos(petal.angle), y: onAxis.y + across * sin(petal.angle))
    }

    private func grid(over box: CGRect, step: CGFloat) -> [CGPoint] {
        stride(from: box.minY + step / 2, to: box.maxY, by: step).flatMap { y in
            stride(from: box.minX + step / 2, to: box.maxX, by: step).map { CGPoint(x: $0, y: y) }
        }
    }

    private func sampledArea(of path: CGPath) -> Double {
        Double(grid(over: path.boundingBoxOfPath, step: 0.2).filter { path.contains($0) }.count) * 0.04
    }
}
