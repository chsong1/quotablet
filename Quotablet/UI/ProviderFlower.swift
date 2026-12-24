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

extension ProviderUsage {
    // The pill's text: the used share, a dash for a provider with no report, or "Unknown" for one whose reports hold no figure.
    var usedText: String {
        if usedFraction != nil { return "\(UsageFormatting.usedPercent(usedFraction)) used" }
        return accountCount == 0 ? "—" : "Unknown"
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

// Names the pairs of views that grow or travel between the front page and a provider's page.
enum PanelHero {
    // The provider's logo, from the middle of its emblem to the page's header.
    static func logo(_ provider: String) -> String { "logo.\(provider)" }
    // The provider's emblem or row, which the page's tint grows out of.
    static func tint(_ provider: String) -> String { "tint.\(provider)" }
}

extension View {
    // Pairs this view with the view of the same `id` on the other page, so one grows or travels into the other.
    // A nil namespace pairs nothing, which is how Reduce Motion falls back to a cross-fade.
    @ViewBuilder
    func paired(_ id: String, in namespace: Namespace.ID?) -> some View {
        if let namespace {
            matchedGeometryEffect(id: id, in: namespace)
        } else {
            self
        }
    }
}

private enum EmblemMetrics {
    static let maxDiameter: CGFloat = 180
    static let inset: CGFloat = 18
    static let spacing: CGFloat = 12
    static let captionGap: CGFloat = 3
    static let captionHeight: CGFloat = 34
    // A tip badge is centered on its petal's tip, so half of it stands past the emblem.
    static let tipRoom: CGFloat = 8
    // The emblem that opens grows past the panel while it fades, and the others shrink away.
    static let openedScale: CGFloat = 2.6
    static let othersScale: CGFloat = 0.9
}

// How many emblems a row of the front page holds. Nil when there are too many providers for emblems to stay legible, so the front page lists them.
enum EmblemGrid {
    static func columns(forProviderCount count: Int) -> Int? {
        switch count {
        case 1: 1
        case 2...4: 2
        case 5...9: 3
        default: nil
        }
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

    // What the mark measures, for a caller that positions it before it draws.
    static func size(provider: String, logos: ProviderLogoCatalog, appearance: LogoAppearance, height: CGFloat, maxWidth: CGFloat) -> CGSize {
        guard let logo = logos.logo(for: provider, appearance: appearance) else { return CGSize(width: height, height: height) }
        return LogoFit.size(aspectRatio: logo.aspectRatio, height: height, maxWidth: maxWidth)
    }
}

struct StatusBadge: View {
    let badge: AttentionBadge

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: badge.status.symbol)
                .font(.system(size: 10, weight: .bold))
            Text("\(badge.count)")
                .font(.system(size: 12, weight: .heavy, design: .rounded))
                .monospacedDigit()
        }
        .foregroundStyle(badge.status.badgeInk)
        .padding(.horizontal, 7)
        .frame(minWidth: 20, minHeight: 20)
        .background(Capsule().fill(badge.status.badgeFill))
    }
}

// Marks accounts that need the user to sign in again, with their count when there are several. A person and not a status shape, so it never reads as
// a quota status.
struct SignInBadge: View {
    let count: Int

    var body: some View {
        HStack(spacing: 2) {
            Image(systemName: "person.crop.circle.badge.exclamationmark")
                .font(.system(size: 11.5, weight: .semibold))
            if count > 1 {
                Text("\(count)")
                    .font(.system(size: 11, weight: .bold, design: .rounded))
                    .monospacedDigit()
            }
        }
        .foregroundStyle(StatusInk.color(for: .exhausted))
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
// so a fill that passes it is ahead of the clock.
struct ThinBar: View {
    let used: Double?
    let color: Color
    var height: CGFloat = 4
    var isStale = false
    var elapsedShare: Double?

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.14))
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
    // Pairs the logos and the tint with the provider page's. Nil under Reduce Motion, which cross-fades instead.
    let namespace: Namespace.ID?
    let open: (String) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered: String?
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
            let diameter = Self.diameter(in: proxy.size, columns: columns, rows: rows.count)
            let width = (proxy.size.width - 2 * EmblemMetrics.inset - CGFloat(columns - 1) * EmblemMetrics.spacing) / CGFloat(columns)
            VStack(spacing: EmblemMetrics.spacing) {
                ForEach(rows, id: \.lowerBound) { row in
                    HStack(spacing: EmblemMetrics.spacing) {
                        ForEach(row, id: \.self) { index in
                            cell(of: details[index], diameter: diameter)
                                .frame(width: width)
                        }
                    }
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("quotablet.provider-emblems")
        .accessibilityHidden(openProvider != nil)
        .onAppear { hasBloomed = true }
        .onDisappear {
            hasBloomed = false
            setHovered(nil)
        }
        .onChange(of: openProvider) { _, _ in setHovered(nil) }
    }

    // As large as a cell allows, up to `maxDiameter`. A cell also holds the tip badges' overhang and the caption.
    private static func diameter(in size: CGSize, columns: Int, rows: Int) -> CGFloat {
        let across = (size.width - 2 * EmblemMetrics.inset - CGFloat(columns - 1) * EmblemMetrics.spacing) / CGFloat(columns)
        let down = (size.height - CGFloat(rows - 1) * EmblemMetrics.spacing) / CGFloat(rows)
            - EmblemMetrics.captionGap - EmblemMetrics.captionHeight
        return max(0, min(EmblemMetrics.maxDiameter, across - 2 * EmblemMetrics.tipRoom, down - 2 * EmblemMetrics.tipRoom))
    }

    // The only place `hovered` changes, so every push of the pointing hand has its pop.
    private func setHovered(_ provider: String?) {
        guard provider != hovered else { return }
        if hovered == nil {
            NSCursor.pointingHand.push()
        } else if provider == nil {
            NSCursor.pop()
        }
        hovered = provider
    }

    private func scale(of provider: String) -> CGFloat {
        guard let openProvider, !reduceMotion else { return 1 }
        return provider == openProvider ? EmblemMetrics.openedScale : EmblemMetrics.othersScale
    }

    private func cell(of detail: ProviderDetail, diameter: CGFloat) -> some View {
        let provider = detail.usage.provider
        let isLifted = hovered == provider && openProvider == nil
        return Button {
            open(provider)
        } label: {
            VStack(spacing: EmblemMetrics.captionGap) {
                ProviderEmblem(
                    detail: detail,
                    logos: logos,
                    diameter: diameter,
                    hasBloomed: hasBloomed || reduceMotion,
                    pairsWithPage: openProvider == nil,
                    namespace: namespace
                )
                .brightness(isLifted ? PetalLook.liftBrightness : 0)
                .padding(EmblemMetrics.tipRoom)
                EmblemCaption(detail: detail, now: now)
                    .frame(height: EmblemMetrics.captionHeight, alignment: .top)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .scaleEffect(scale(of: provider) * (isLifted ? PetalLook.liftScale : 1))
        .animation(.easeOut(duration: 0.12), value: isLifted)
        .opacity(openProvider == nil ? 1 : 0)
        .allowsHitTesting(openProvider == nil)
        .onHover { inside in
            if inside {
                setHovered(provider)
            } else if hovered == provider {
                setHovered(nil)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(detail.emblemAccessibilityLabel(now: now))
        .accessibilityHint("Shows accounts")
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier("quotablet.emblem.\(provider)")
    }
}

// One provider: its accounts as a flower, or as a wreath when there is one, around the provider's logo.
private struct ProviderEmblem: View {
    let detail: ProviderDetail
    let logos: ProviderLogoCatalog
    let diameter: CGFloat
    let hasBloomed: Bool
    // While the front page shows, stand-ins here pair with the page's logo and tint, so the page grows out of this emblem and shrinks back into it.
    let pairsWithPage: Bool
    let namespace: Namespace.ID?

    var body: some View {
        let provider = detail.usage.provider
        let tone = ProviderTone.tone(for: provider)
        let petals = Petal.emblem(of: detail)
        PetalFlower(petals: petals, tone: tone, diameter: diameter, hasBloomed: hasBloomed) {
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
                ProviderMark(provider: provider, logos: logos, height: diameter * (petals.count > 1 ? 0.13 : 0.22), maxWidth: diameter * (petals.count > 1 ? 0.19 : 0.30))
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
                if detail.usage.problemCount > 0 {
                    SignInBadge(count: detail.usage.problemCount)
                }
            }
            if let outlook = ProviderOutlook(detail, now: now) {
                HStack(spacing: 3) {
                    if outlook.status != .ok {
                        Image(systemName: outlook.status.symbol)
                            .font(.system(size: 9, weight: .bold))
                    }
                    Text(outlook.text(now: now))
                        .font(.system(size: 11, weight: .medium))
                        .monospacedDigit()
                        .lineLimit(1)
                }
                .foregroundStyle(outlook.status == .ok ? Color.secondary : StatusInk.color(for: outlook.status))
                .fixedSize()
            }
        }
    }
}

struct ProviderList: View {
    let providers: [ProviderUsage]
    let logos: ProviderLogoCatalog
    let route: PanelRoute
    let namespace: Namespace.ID?
    let open: (String) -> Void

    private var isOpen: Bool { route != .flower }

    var body: some View {
        ScrollView {
            VStack(spacing: 8) {
                ForEach(providers, id: \.provider) { usage in
                    ProviderRow(
                        usage: usage,
                        color: ProviderTone.tone(for: usage.provider).solid,
                        logos: logos,
                        isOpen: isOpen,
                        namespace: namespace,
                        open: { open(usage.provider) }
                    )
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 14)
        }
        .opacity(isOpen ? 0 : 1)
        .allowsHitTesting(!isOpen)
        .accessibilityHidden(isOpen)
        .accessibilityIdentifier("quotablet.provider-list")
    }
}

private struct ProviderRow: View {
    let usage: ProviderUsage
    let color: Color
    let logos: ProviderLogoCatalog
    let isOpen: Bool
    let namespace: Namespace.ID?
    let open: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: open) {
            VStack(spacing: 9) {
                HStack(spacing: 10) {
                    ProviderMark(provider: usage.provider, logos: logos, height: 18)
                        .overlay {
                            if !isOpen {
                                Color.clear.paired(PanelHero.logo(usage.provider), in: namespace)
                            }
                        }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(ProviderRegistry.displayName(for: usage.provider))
                            .font(.system(size: 14, weight: .semibold, design: .rounded))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text(usage.accountsLine)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    Spacer(minLength: 8)
                    if let badge = usage.attention.badge {
                        StatusBadge(badge: badge)
                    }
                    if usage.problemCount > 0 {
                        SignInBadge(count: usage.problemCount)
                    }
                    Text(usage.usedText)
                        .font(.system(size: 15, weight: .bold, design: .rounded).monospacedDigit())
                        .lineLimit(1)
                        .fixedSize()
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                ThinBar(used: usage.usedFraction, color: color, height: 5, isStale: usage.isStale)
            }
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(color.opacity(isHovered ? 0.2 : 0.1)))
            .overlay {
                if !isOpen {
                    Color.clear.paired(PanelHero.tint(usage.provider), in: namespace)
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(usage.petalAccessibilityLabel)
        .accessibilityHint("Shows accounts")
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier("quotablet.provider-row.\(usage.provider)")
    }
}
