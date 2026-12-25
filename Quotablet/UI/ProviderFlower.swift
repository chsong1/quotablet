import AppKit
import CoreGraphics
import SwiftUI

enum FlowerLayout: Equatable {
    // Rows in place of a flower, when the count is outside the petal range.
    case list
    case flower

    static let petalRange = 3...8

    // The rule for a provider page's flower of accounts. The front page lays its providers out with `EmblemGrid`.
    static func forItemCount(_ count: Int) -> FlowerLayout {
        petalRange.contains(count) ? .flower : .list
    }
}

extension LogoAppearance {
    init(_ scheme: ColorScheme) {
        self = scheme == .dark ? .dark : .light
    }
}

// The size of a logo's artwork at a given height. One wider than `maxWidth` shrinks with its shape unchanged, so a wide wordmark cannot crowd its neighbors.
enum LogoFit {
    static func size(aspectRatio: CGFloat, height: CGFloat, maxWidth: CGFloat) -> CGSize {
        let width = min(height * aspectRatio, maxWidth)
        return CGSize(width: width, height: width / aspectRatio)
    }
}

private extension View {
    // What the flower and the row of a provider have in common as buttons: the keyboard focus, what they say, a tooltip and a menu. The button itself is
    // the element that speaks, so it keeps its press action. An element around it would have none, and VoiceOver could not open the page.
    func opens(
        _ detail: ProviderDetail, at index: Int, now: Date, isSigningIn: Bool, focus: FocusState<String?>.Binding, actions: FrontPageActions
    ) -> some View {
        let usage = detail.usage
        let name = ProviderRegistry.displayName(for: usage.provider)
        return focused(focus, equals: usage.provider)
            .accessibilityLabel(detail.emblemAccessibilityLabel(now: now))
            .accessibilityInputLabels([name])
            // The tooltip spells out a name that the caption had to cut, and names the key.
            .help(ProviderKey.digit(at: index).map { "\(name) (⌘\($0))" } ?? name)
            // A tooltip replaces the hint, so the hint comes after it.
            .accessibilityHint("Shows accounts")
            // Hiding a provider from the menu bar takes no trip through the More menu.
            .contextMenu {
                Toggle("Show in Menu Bar", isOn: actions.showsInMenuBar(usage.provider))
                if usage.disconnectedCount > 0 {
                    Button(SignInButton.title(isPending: isSigningIn)) { actions.signIn(usage.provider) }
                }
            }
    }
}

private enum EmblemMetrics {
    // Only a provider with the page to itself has the room for it.
    static let maxDiameter: CGFloat = 250
    // From this size on a flower has room for each account's share and number, as on the provider's page.
    static let figureDiameter: CGFloat = 160
    static let spacing: CGFloat = 12
    static let captionGap: CGFloat = 3
    static let captionHeight: CGFloat = 34
    // A tip badge is centered on its petal's tip, so half of it stands past the emblem.
    static let tipRoom: CGFloat = 8
    // The height and the greatest width of a logo, as shares of its emblem. A wreath has more room for it than the disc in a flower.
    static let flowerLogo = CGSize(width: 0.19, height: 0.155)
    static let wreathLogo = CGSize(width: 0.28, height: 0.20)
    // The emblem that opens grows past the panel while it fades, and the others shrink away.
    static let openedScale: CGFloat = 2.6
    static let othersScale: CGFloat = 0.9
}

// How the front page lays out its emblems.
enum EmblemGrid {
    // How many a row holds. Nil when there are too many providers for emblems to stay legible, so the front page lists them.
    static func columns(forProviderCount count: Int) -> Int? {
        switch count {
        case 1: 1
        case 2...4: 2
        case 5...9: 3
        default: nil
        }
    }

    static func cellWidth(in size: CGSize, columns: Int) -> CGFloat {
        (size.width - 2 * PanelMetrics.inset - CGFloat(columns - 1) * EmblemMetrics.spacing) / CGFloat(columns)
    }

    // As large as a cell allows, up to a limit. A cell also holds the tip badges' overhang and the caption.
    static func diameter(in size: CGSize, columns: Int, rows: Int) -> CGFloat {
        let down = (size.height - CGFloat(rows - 1) * EmblemMetrics.spacing) / CGFloat(rows)
            - EmblemMetrics.captionGap - EmblemMetrics.captionHeight
        return max(0, min(EmblemMetrics.maxDiameter, cellWidth(in: size, columns: columns) - 2 * EmblemMetrics.tipRoom, down - 2 * EmblemMetrics.tipRoom))
    }

    // A wreath has no petal for an account, and more petals than a provider's page draws are too narrow for figures.
    static func showsFigures(petalCount: Int, diameter: CGFloat) -> Bool {
        (2...FlowerLayout.petalRange.upperBound).contains(petalCount) && diameter >= EmblemMetrics.figureDiameter
    }
}

// The provider's logo, drawn as its file provides it and never tinted, or the provider's letter when no file exists.
struct ProviderMark: View {
    let provider: String
    let logos: ProviderLogoCatalog
    let height: CGFloat
    var maxWidth: CGFloat = 36
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Group {
            if let logo = logos.logo(for: provider, appearance: LogoAppearance(colorScheme)) {
                let size = LogoFit.size(aspectRatio: logo.aspectRatio, height: height, maxWidth: maxWidth)
                Image(nsImage: logo.artwork(height: size.height))
                    .renderingMode(.original)
                    .resizable()
                    .frame(width: size.width, height: size.height)
            } else {
                Text(ProviderRegistry.badgeLetter(for: provider))
                    .font(.system(size: height * 0.8, weight: .heavy, design: .rounded))
                    .frame(width: height, height: height)
            }
        }
        .accessibilityHidden(true)
    }
}

// Marks the accounts OMP lists without a report. A person and not a status shape, so it never reads as a quota status. Red asks the user to sign in
// again. An account that is signed in and only has no usage data asks for nothing, so its mark is gray.
struct ProblemBadge: View {
    let usage: ProviderUsage

    var body: some View {
        if usage.disconnectedCount > 0 {
            mark("person.crop.circle.badge.exclamationmark", count: usage.disconnectedCount, ink: StatusInk.color(for: .exhausted))
        } else if usage.noUsageDataCount > 0 {
            mark("person.crop.circle.badge.questionmark", count: usage.noUsageDataCount, ink: .secondary)
        }
    }

    private func mark(_ symbol: String, count: Int, ink: Color) -> some View {
        HStack(spacing: 2) {
            Image(systemName: symbol)
                .font(.system(size: 11.5, weight: .semibold))
            if count > 1 {
                Text("\(count)")
                    .font(.system(size: 11, weight: .bold, design: .rounded))
                    .monospacedDigit()
            }
        }
        .foregroundStyle(ink)
        .fixedSize()
        .accessibilityIdentifier("quotablet.sign-in-badge")
    }
}

// The stale stripes of a bar, which is too thin for the petals' diagonal lines.
private struct StripeBands: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        var left = rect.minX
        while left < rect.maxX {
            path.addRect(CGRect(x: left, y: rect.minY, width: PetalLook.stripeThickness, height: rect.height))
            left += 2 * PetalLook.stripeThickness
        }
        return path
    }
}

// A thin bar filled to a used share. Stripes mark the fill of a stale account, as they mark its petal. A tick stands where even use would be by now,
// so a fill that passes it is ahead of the clock. An unknown share is a hollow bar, as in the menu bar, so it never reads as an unused one.
struct ThinBar: View {
    let used: Double?
    let color: Color
    var height: CGFloat = 4
    var isStale = false
    var elapsedShare: Double?

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                if used == nil {
                    Capsule().strokeBorder(Color.primary.opacity(0.3), lineWidth: 1)
                } else {
                    Capsule().fill(Color.primary.opacity(0.14))
                }
                if let used, used > 0 {
                    let width = max(height, proxy.size.width * min(max(used, 0), 1))
                    if isStale {
                        Capsule().fill(color)
                            .opacity(0.78)
                            .mask { StripeBands() }
                            .frame(width: width)
                    } else {
                        Capsule().fill(color)
                            .frame(width: width)
                    }
                }
            }
            .overlay(alignment: .leading) {
                if let elapsedShare {
                    Capsule()
                        .fill(Color.primary)
                        .frame(width: 1.75, height: height + 5)
                        .offset(x: min(max(proxy.size.width * elapsedShare - 0.875, 0), proxy.size.width - 1.75))
                }
            }
        }
        .frame(height: height)
        .accessibilityHidden(true)
    }
}

// The front page's flowers: one emblem for each provider, in rows of `columns` with the last row centered. Click an emblem to open its provider's page.
struct ProviderEmblems: View {
    let details: [ProviderDetail]
    let columns: Int
    let logos: ProviderLogoCatalog
    let now: Date
    let route: PanelRoute
    let pendingSignIns: Set<String>
    let focus: FocusState<String?>.Binding
    let namespace: Namespace.ID?
    let actions: FrontPageActions

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered: String?
    // The flower that the last page grew out of, which it shrinks back into.
    @State private var lastOpened: String?
    // False while the panel is closed, so the petals unfold each time it opens.
    @State private var hasBloomed = false

    private var openProvider: String? {
        if case .provider(let id) = route { id } else { nil }
    }

    private var rows: [Range<Int>] {
        stride(from: 0, to: details.count, by: columns).map { $0..<min($0 + columns, details.count) }
    }

    var body: some View {
        GeometryReader { proxy in
            let diameter = EmblemGrid.diameter(in: proxy.size, columns: columns, rows: rows.count)
            let width = EmblemGrid.cellWidth(in: proxy.size, columns: columns)
            VStack(spacing: EmblemMetrics.spacing) {
                ForEach(rows, id: \.lowerBound) { row in
                    HStack(spacing: EmblemMetrics.spacing) {
                        ForEach(row, id: \.self) { index in
                            let detail = details[index]
                            cell(of: detail, diameter: diameter)
                                .opens(
                                    detail, at: index, now: now, isSigningIn: pendingSignIns.contains(detail.usage.provider), focus: focus, actions: actions
                                )
                                .frame(width: width)
                        }
                    }
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
        .disabled(openProvider != nil)
        .allowsHitTesting(openProvider == nil)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("quotablet.provider-emblems")
        .accessibilityHidden(openProvider != nil)
        .onAppear { hasBloomed = true }
        .onDisappear {
            hasBloomed = false
            hovered = nil
        }
        .onChange(of: openProvider) { _, openProvider in
            hovered = nil
            if let openProvider { lastOpened = openProvider }
        }
    }

    private func scale(of provider: String) -> CGFloat {
        guard let openProvider, !reduceMotion else { return 1 }
        return provider == openProvider ? EmblemMetrics.openedScale : EmblemMetrics.othersScale
    }

    private func cell(of detail: ProviderDetail, diameter: CGFloat) -> some View {
        let provider = detail.usage.provider
        let isLifted = hovered == provider && openProvider == nil
        let travels = provider == openProvider ?? lastOpened
        return Button {
            actions.open(provider)
        } label: {
            VStack(spacing: EmblemMetrics.captionGap) {
                ProviderEmblem(
                    detail: detail,
                    logos: logos,
                    diameter: diameter,
                    hasBloomed: hasBloomed || reduceMotion,
                    isLit: isLifted,
                    pairsWithPage: openProvider == nil,
                    namespace: namespace
                )
                .padding(EmblemMetrics.tipRoom)
                // Only the flower grows into the page. A caption that swelled with it would cross the page's rows.
                .scaleEffect(scale(of: provider) * (isLifted && !reduceMotion ? PetalLook.liftScale : 1))
                .animation(travels ? PageChange.travel : PageChange.text(showing: openProvider == nil)) { $0.opacity(openProvider == nil ? 1 : 0) }
                EmblemCaption(detail: detail, now: now)
                    .frame(height: EmblemMetrics.captionHeight, alignment: .top)
                    .pageText(openProvider == nil)
            }
            .contentShape(Rectangle())
            // Around the label a focus ring would be a hard rectangle that cuts the caption.
            .contentShape(.focusEffect, RoundedRectangle(cornerRadius: 14, style: .continuous).inset(by: -3))
        }
        .buttonStyle(PictureButtonStyle())
        .animation(.easeOut(duration: 0.12), value: isLifted)
        .onHover { inside in
            if inside {
                hovered = provider
            } else if hovered == provider {
                hovered = nil
            }
        }
        .accessibilityIdentifier("quotablet.emblem.\(provider)")
    }
}

// One provider: its accounts as a flower, or as a wreath when there is one, around the provider's logo.
private struct ProviderEmblem: View {
    let detail: ProviderDetail
    let logos: ProviderLogoCatalog
    let diameter: CGFloat
    let hasBloomed: Bool
    let isLit: Bool
    // While the front page shows, stand-ins here pair with the page's logo and tint, so the page grows out of this emblem and shrinks back into it.
    let pairsWithPage: Bool
    let namespace: Namespace.ID?

    var body: some View {
        let provider = detail.usage.provider
        let tone = ProviderTone.tone(for: provider)
        let petals = Petal.emblem(of: detail)
        let showsFigures = EmblemGrid.showsFigures(petalCount: petals.count, diameter: diameter)
        PetalFlower(
            petals: petals, tone: tone, diameter: diameter, hasBloomed: hasBloomed, isLit: isLit, showsFigures: showsFigures, hidesFigures: !pairsWithPage
        ) {
            ZStack {
                // A flower's logo needs a disc to stand on. A wreath leaves it the room.
                if petals.count > 1 {
                    let disc = FlowerGeometry(petalCount: petals.count, diameter: diameter).innerRadius * 2 - 4
                    Circle()
                        .fill(.background)
                        .overlay(Circle().strokeBorder(tone.mid.opacity(0.5), lineWidth: 1))
                        .shadow(color: .black.opacity(0.18), radius: 2.5, y: 1)
                        .frame(width: disc, height: disc)
                }
                let logo = petals.count == 1 ? EmblemMetrics.wreathLogo : EmblemMetrics.flowerLogo
                ProviderMark(provider: provider, logos: logos, height: diameter * logo.height, maxWidth: diameter * logo.width)
                    .overlay {
                        if pairsWithPage {
                            Color.clear.paired(PanelHero.logo(provider), in: namespace)
                        }
                    }
            }
        }
        .overlay {
            if pairsWithPage {
                Color.clear.paired(PanelHero.tint(provider), in: namespace)
            }
        }
    }
}

// The provider's name and combined figure, which is the figure the menu bar shows, over the most urgent thing to know about its accounts.
private struct EmblemCaption: View {
    let detail: ProviderDetail
    let now: Date

    var body: some View {
        VStack(spacing: 2) {
            HStack(spacing: 5) {
                Text(ProviderRegistry.displayName(for: detail.usage.provider))
                    .font(.system(size: 13, weight: .semibold, design: .rounded))
                    .lineLimit(1)
                Text(UsageFormatting.usedPercent(detail.usage.usedFraction))
                    .font(.system(size: 13, weight: .bold, design: .rounded).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .fixedSize()
                ProblemBadge(usage: detail.usage)
            }
            OutlookLine(outlook: ProviderOutlook(detail, now: now), now: now)
        }
    }
}

// The most urgent thing to know about a provider's accounts, with its symbol. A line too long for its place leaves out the name of the limit, and then
// shrinks a little, so it never runs into the next provider's.
private struct OutlookLine: View {
    // Fixed, so a line that shrank stays level with the one beside it.
    private static let height: CGFloat = 14

    let outlook: ProviderOutlook?
    let now: Date

    var body: some View {
        if let outlook {
            let text = outlook.text(now: now)
            let short = outlook.shortText(now: now) ?? text
            ViewThatFits(in: .horizontal) {
                line(text, status: outlook.status)
                line(short, status: outlook.status)
                line(short, status: outlook.status).minimumScaleFactor(0.8)
            }
            .frame(height: Self.height)
        }
    }

    private func line(_ text: String, status: AccountStatus) -> some View {
        HStack(spacing: 3) {
            if status != .ok {
                Image(systemName: status.symbol)
                    .font(.system(size: 9, weight: .bold))
            }
            Text(text)
                .font(.system(size: 11, weight: .medium))
                .monospacedDigit()
        }
        .lineLimit(1)
        .foregroundStyle(status == .ok ? Color.secondary : StatusInk.color(for: status))
    }
}

// The front page's rows, for more providers than flowers have room for. Each says what a flower's caption says.
struct ProviderList: View {
    let details: [ProviderDetail]
    let logos: ProviderLogoCatalog
    let now: Date
    let route: PanelRoute
    let pendingSignIns: Set<String>
    let focus: FocusState<String?>.Binding
    let namespace: Namespace.ID?
    let actions: FrontPageActions

    var body: some View {
        PanelScroll {
            VStack(spacing: RowMetrics.spacing) {
                ForEach(Array(details.enumerated()), id: \.element.usage.provider) { index, detail in
                    let provider = detail.usage.provider
                    let tone = ProviderTone.tone(for: provider)
                    Button { actions.open(provider) } label: {
                        ProviderRow(detail: detail, tone: tone, logos: logos, now: now, pairsWithPage: route == .flower, namespace: namespace)
                    }
                    .buttonStyle(ProviderRowStyle(color: tone.solid))
                    .opens(detail, at: index, now: now, isSigningIn: pendingSignIns.contains(provider), focus: focus, actions: actions)
                    .accessibilityIdentifier("quotablet.provider-row.\(provider)")
                }
            }
            .padding(.vertical, 10)
        }
        .frontPageOnly(route)
        .accessibilityIdentifier("quotablet.provider-list")
    }
}

private enum RowMetrics {
    // Ten rows fit the panel without scrolling.
    static let height: CGFloat = 42
    static let spacing: CGFloat = 4
    static let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
    static let logo: CGFloat = 22
    static let bar: CGFloat = 96
}

// A row answers the pointer and the press with more of its provider's color behind it. The plate of the panel's other buttons lies over their labels, and
// here it would tint the provider's logo.
private struct ProviderRowStyle: ButtonStyle {
    let color: Color

    func makeBody(configuration: Configuration) -> some View {
        ProviderRowPlate(configuration: configuration, color: color)
    }
}

private struct ProviderRowPlate: View {
    let configuration: ButtonStyleConfiguration
    let color: Color
    @State private var isHovered = false

    var body: some View {
        configuration.label
            .background(RowMetrics.shape.fill(color.opacity(configuration.isPressed ? 0.3 : isHovered ? 0.2 : 0.1)))
            .contentShape([.interaction, .focusEffect], RowMetrics.shape)
            .answersHover($isHovered)
    }
}

private struct ProviderRow: View {
    let detail: ProviderDetail
    let tone: ProviderTone
    let logos: ProviderLogoCatalog
    let now: Date
    // The page grows out of the row, as it does out of an emblem.
    let pairsWithPage: Bool
    let namespace: Namespace.ID?

    var body: some View {
        let usage = detail.usage
        HStack(spacing: 10) {
            ProviderMark(provider: usage.provider, logos: logos, height: 18, maxWidth: RowMetrics.logo)
                .frame(width: RowMetrics.logo)
                .overlay { counterpart(PanelHero.logo(usage.provider)) }
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 5) {
                    Text(ProviderRegistry.displayName(for: usage.provider))
                        .font(.system(size: 13, weight: .semibold, design: .rounded))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    ProblemBadge(usage: usage)
                }
                OutlookLine(outlook: ProviderOutlook(detail, now: now), now: now)
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 5) {
                Text(UsageFormatting.usedPercent(usage.usedFraction))
                    .font(.system(size: 13, weight: .bold, design: .rounded).monospacedDigit())
                ThinBar(used: usage.usedFraction, color: tone.line, isStale: usage.isStale)
                    .frame(width: RowMetrics.bar)
            }
            Image(systemName: "chevron.right")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .frame(height: RowMetrics.height)
        .overlay { counterpart(PanelHero.tint(usage.provider)) }
    }

    @ViewBuilder
    private func counterpart(_ id: String) -> some View {
        if pairsWithPage {
            Color.clear.paired(id, in: namespace)
        }
    }
}