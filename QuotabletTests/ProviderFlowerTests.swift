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

    func testAnEmblemSpeaksItsSummaryThenTheLineUnderItsName() {
        let labels = RealisticFixture.snapshot().providerDetails(now: RealisticFixture.fetchedAt)
            .map { $0.emblemAccessibilityLabel(now: RealisticFixture.fetchedAt) }

        XCTAssertEqual(labels, [
            "Claude 79% used across 5 accounts, 5 exhausted",
            "Codex 94% used across 3 accounts",
            "Grok 1% used, 1 account",
            "Cursor 100% used, 1 account, 1 exhausted"
        ])
    }

    func testAnAccountPetalCarriesItsNumberItsCapacityFillAndItsOwnStatus() throws {
        let detail = try XCTUnwrap(RealisticFixture.snapshot().providerDetail(of: "anthropic", now: RealisticFixture.fetchedAt))

        let petals = detail.accounts.map(Petal.init)

        XCTAssertEqual(petals.map(\.text), ["1", "2", "3", "4", "5"])
        XCTAssertEqual(percents(petals), [100, 90, 80, 70, 55])
        XCTAssertEqual(petals.map(\.status), [AccountStatus](repeating: .exhausted, count: 5))
    }

    func testAListRowAndAPetalSayHowManyAccountsEachFigureCovers() {
        XCTAssertEqual(providers().map(\.accountsPhrase), ["5 accounts", "3 accounts", "1 account", "1 account"])
        XCTAssertEqual(providers(unmeasuredClaudeAccounts: 1).map(\.accountsPhrase), ["4 of 5 accounts", "3 accounts", "1 account", "1 account"])
        XCTAssertEqual(providers(unmeasuredClaudeAccounts: 5).first?.accountsPhrase, "5 accounts")
    }

    func testThePillReadsTheUsedShareOrUnknown() {
        XCTAssertEqual(providers().map(\.usedText), ["79% used", "94% used", "1% used", "100% used"])
        XCTAssertEqual(providers(unmeasuredClaudeAccounts: 1).first?.usedText, "74% used")
        XCTAssertEqual(providers(unmeasuredClaudeAccounts: 5).first?.usedText, "Unknown")
    }

    func testEachPetalSpeaksItsProvidersSummaryThenWhatNeedsAttentionThenStale() {
        XCTAssertEqual(providers().map(\.petalAccessibilityLabel), [
            "Claude 79% used across 5 accounts, 5 exhausted",
            "Codex 94% used across 3 accounts",
            "Grok 1% used, 1 account",
            "Cursor 100% used, 1 account, 1 exhausted"
        ])
        XCTAssertEqual(providers(afterSeconds: 900).map(\.petalAccessibilityLabel), [
            "Claude 79% used across 5 accounts, 5 exhausted, stale",
            "Codex 94% used across 3 accounts, stale",
            "Grok 1% used, 1 account, stale",
            "Cursor 100% used, 1 account, 1 exhausted, stale"
        ])
        XCTAssertEqual(providers(unmeasuredClaudeAccounts: 1).first?.petalAccessibilityLabel, "Claude 74% used across 4 of 5 accounts, 4 exhausted")
        XCTAssertEqual(providers(unmeasuredClaudeAccounts: 5).first?.petalAccessibilityLabel, "Claude usage unknown across 5 accounts")
    }

    func testAPetalSpeaksEveryAttentionCount() {
        func label(exhausted: Int, nearLimit: Int, partly: Int = 0, early: Int = 0) -> String {
            ProviderUsage(
                provider: "anthropic",
                accountCount: 5,
                measured: [],
                usedFraction: 0.68,
                isStale: false,
                attention: ProviderAttention(exhaustedAccounts: exhausted, nearLimitAccounts: nearLimit, partlyExhaustedAccounts: partly, earlyAccounts: early),
                disconnectedCount: 0,
                noUsageDataCount: 0
            ).petalAccessibilityLabel
        }

        XCTAssertEqual(label(exhausted: 0, nearLimit: 1), "Claude 68% used across 5 accounts, 1 near limit")
        XCTAssertEqual(label(exhausted: 1, nearLimit: 2), "Claude 68% used across 5 accounts, 1 exhausted, 2 near limit")
        XCTAssertEqual(
            label(exhausted: 1, nearLimit: 1, partly: 1, early: 2),
            "Claude 68% used across 5 accounts, 1 exhausted, 1 partly exhausted, 1 near limit, 2 running out early"
        )
        XCTAssertEqual(label(exhausted: 0, nearLimit: 0), "Claude 68% used across 5 accounts")
    }

    func testTheMenuBarItemSpeaksEveryProvidersSummaryInOneSentence() {
        XCTAssertEqual(
            providers().spokenSummary,
            "Claude 79% used across 5 accounts; Codex 94% used across 3 accounts; Grok 1% used, 1 account; Cursor 100% used, 1 account"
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
        XCTAssertEqual(detail.usage.usedText, "—")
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

    func testThePetalTheMenuBarItemAndTheProviderPageShareOneProblemWording() throws {
        let problems = Array(repeating: RealisticFixture.problem(), count: 5)
        let usage = providers(accountProblems: problems)
        let detail = try XCTUnwrap(RealisticFixture.snapshot(accountProblems: problems).providerDetail(of: "anthropic", now: RealisticFixture.fetchedAt))

        XCTAssertEqual(usage.first?.petalAccessibilityLabel, "Claude 79% used across 5 accounts, 5 accounts need sign-in, 5 exhausted")
        XCTAssertEqual(
            usage.spokenSummary,
            "Claude 79% used across 5 accounts, 5 accounts need sign-in; Codex 94% used across 3 accounts; Grok 1% used, 1 account; Cursor 100% used, 1 account"
        )
        XCTAssertEqual(detail.usage.spokenSummary, "Claude 79% used across 5 accounts, 5 accounts need sign-in")
    }

    func testAListRowSaysItsAccountsThenItsProblemsOrOnlyTheProblemsWhenNoAccountHasAReport() throws {
        let withReports = providers(unmeasuredClaudeAccounts: 1, accountProblems: [RealisticFixture.problem()])
        let onlyProblems = try XCTUnwrap(
            UsageSnapshot(
                generatedAt: RealisticFixture.fetchedAt,
                reportDrafts: [],
                accountProblems: [RealisticFixture.problem(), RealisticFixture.problem(), RealisticFixture.problem(.noUsageData)]
            ).providerUsage(now: RealisticFixture.fetchedAt).first
        )

        XCTAssertEqual(withReports.map(\.accountsLine), ["4 of 5 accounts, 1 account needs sign-in", "3 accounts", "1 account", "1 account"])
        XCTAssertEqual(onlyProblems.accountsLine, "2 accounts need sign-in, 1 account without usage data")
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

    // Three to one is the limit WCAG sets for large text, which a chip's digits and a petal's figure are.
    @MainActor
    func testInksReadAtThreeToOneOnEveryToneInBothAppearances() throws {
        func over(_ ink: Color, _ fill: ColorProbe.RGB) throws -> ColorProbe.RGB {
            let ink = try XCTUnwrap(NSColor(ink).usingColorSpace(.sRGB))
            let alpha = Double(ink.alphaComponent)
            return ColorProbe.RGB(
                red: Double(ink.redComponent) * alpha + fill.red * (1 - alpha),
                green: Double(ink.greenComponent) * alpha + fill.green * (1 - alpha),
                blue: Double(ink.blueComponent) * alpha + fill.blue * (1 - alpha)
            )
        }

        for (scheme, appearance) in [(ColorScheme.light, NSAppearance.Name.aqua), (.dark, .darkAqua)] {
            for (name, tone) in tones {
                let solid = try ColorProbe.resolve(NSColor(tone.solid), in: appearance)
                XCTAssertGreaterThanOrEqual(ColorProbe.contrast(try over(PetalLook.inkOnColor, solid), solid), 3, "chip of \(name) in \(appearance.rawValue)")
                // The figure sits past the petal's middle, so it lies over the last two shades and never over the deep base alone.
                for shade in PetalLook.shades(of: tone, scheme: scheme, carriesFigure: true).suffix(scheme == .dark ? 1 : 2) {
                    let fill = try ColorProbe.resolve(NSColor(shade), in: appearance)
                    let figure = try over(PetalLook.figureInk(scheme), fill)
                    XCTAssertGreaterThanOrEqual(ColorProbe.contrast(figure, fill), 3, "petal of \(name) in \(appearance.rawValue)")
                }
            }
        }
    }
}

final class EmblemGridTests: XCTestCase {
    func testEmblemsFillRowsOfOneTwoOrThreeAndTooManyProvidersFallBackToRows() {
        XCTAssertEqual((0...10).map(EmblemGrid.columns(forProviderCount:)), [nil, 1, 2, 2, 2, 3, 3, 3, 3, 3, nil])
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
