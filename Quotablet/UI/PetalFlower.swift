import AppKit
import CoreGraphics
import SwiftUI

// What one petal draws. The petals follow their accounts' order, so a petal's position is its account's number.
struct Petal: Equatable, Sendable {
    // Nil when nothing is measured. The petal then has a dotted outline and no fill.
    let usedFraction: Double?
    // The share of the quota's window that has passed. Nil when nothing says how long the window is.
    let elapsedShare: Double?
    let isStale: Bool
    // The account's number, which a petal carries where there is room for figures.
    let text: String
    let status: AccountStatus

    init(_ account: AccountDetail) {
        usedFraction = account.capacityFraction
        elapsedShare = account.capacity?.pace?.elapsedShare
        isStale = account.isStale
        text = String(account.number)
        status = account.status
    }

    private init() {
        usedFraction = nil
        elapsedShare = nil
        isStale = false
        text = ""
        status = .ok
    }

    // Where even use would have brought the tip of a petal of this length by now, as a share of the length. Nil when nothing says, and once the account is
    // out. Nil too when the badge on the petal's tip would cover a part of the drop that marks the place, because the rest would read as dust.
    func paceTip(length: CGFloat, dropDiameter: CGFloat) -> CGFloat? {
        guard let elapsedShare, status != .exhausted else { return nil }
        let tip = PetalGeometry.scale(forShare: elapsedShare)
        return status == .ok || length * (1 - tip) >= TipBadgeMetrics.reach + dropDiameter / 2 ? tip : nil
    }

    // The petals of a provider's emblem: one for each account. A provider that OMP names only through problem accounts has no report,
    // so its emblem is one unmeasured wreath.
    static func emblem(of detail: ProviderDetail) -> [Petal] {
        detail.accounts.isEmpty ? [Petal()] : detail.accounts.map(Petal.init)
    }
}

// One petal in a y-down plane such as a SwiftUI canvas. It grows from a single point at the edge of the middle, is widest past its own middle, and
// ends in a soft tip. The used share is a smaller petal of the same shape that grows from the same point. Its sides are the square root of the share,
// so its area is exactly the share.
struct PetalGeometry: Equatable, Sendable {
    struct Proportions: Equatable, Sendable {
        // Where a petal starts, as a share of the outer radius.
        let innerRadius: CGFloat
        // Where a petal is widest, as a share of its length.
        let widest: CGFloat
        // The most a petal grows on each side of its axis, as a share of its length. Without a limit, two or three petals would swell into disks.
        let maximumHalfWidth: CGFloat
        // How much of the room between its neighbors a petal takes at its widest. Low enough that no two petals ever touch.
        let fullness: CGFloat
        // How round the petal leaves its base. Over a half, it reads as a bud and not as a leaf.
        let baseRoundness: CGFloat
        // How far the first petal is turned from 12 o'clock, in steps from one petal to the next.
        let turn: CGFloat

        // One petal for each account around a provider's logo. A flower of fewer petals has wider ones.
        static func flower(petalCount: Int) -> Proportions {
            let width: CGFloat = switch petalCount {
            case ...2: 0.62
            case 3: 0.60
            case 4: 0.56
            default: 0.54
            }
            // Two petals lean like a pair of leaves. Upright, they would read as an hourglass.
            return Proportions(innerRadius: 0.28, widest: 0.62, maximumHalfWidth: width, fullness: 0.86, baseRoundness: 0.34, turn: petalCount == 2 ? 0.14 : 0)
        }

        // The slim petals of a wreath. A half turn puts the edge of the first petal, and not its middle, at 12 o'clock, so the wreath fills like a dial.
        static let wreath = Proportions(innerRadius: 0.54, widest: 0.60, maximumHalfWidth: 0.60, fullness: 0.62, baseRoundness: 0.62, turn: 0.5)
    }

    let petalCount: Int
    let index: Int
    let outerRadius: CGFloat
    let proportions: Proportions

    init(petalCount: Int, index: Int, outerRadius: CGFloat, proportions: Proportions? = nil) {
        precondition(petalCount >= 1, "A flower has at least one petal.")
        precondition((0..<petalCount).contains(index), "A petal index must name one of the flower's petals.")
        self.petalCount = petalCount
        self.index = index
        self.outerRadius = outerRadius
        self.proportions = proportions ?? .flower(petalCount: petalCount)
    }

    var innerRadius: CGFloat { outerRadius * proportions.innerRadius }
    var length: CGFloat { outerRadius - innerRadius }

    // Clockwise from 12 o'clock.
    var angle: CGFloat { 2 * .pi * (CGFloat(index) + proportions.turn) / CGFloat(petalCount) }

    var halfWidth: CGFloat {
        let most = proportions.maximumHalfWidth * length
        guard petalCount > 2 else { return most }
        return min(most, (innerRadius + proportions.widest * length) * tan(.pi / CGFloat(petalCount)) * proportions.fullness)
    }

    // The size of the petal that covers this share of the whole one's area.
    static func scale(forShare share: Double) -> CGFloat {
        CGFloat(min(max(share, 0), 1).squareRoot())
    }

    func path(in center: CGPoint, scale: CGFloat = 1) -> CGPath {
        let width = halfWidth
        let widest = proportions.widest * length
        let tip = length - widest
        // `across` is measured from the axis and `along` from the base, both on the whole petal.
        func point(_ across: CGFloat, _ along: CGFloat) -> CGPoint {
            self.point(across: across * scale, along: along * scale, in: center)
        }
        let path = CGMutablePath()
        path.move(to: point(0, 0))
        for side in [1, -1] as [CGFloat] {
            let out = [
                point(side * width * proportions.baseRoundness, length * 0.04),
                point(side * width, widest * 0.48),
                point(side * width, widest),
                point(side * width, widest + tip * 0.64),
                point(side * width * 0.53, length - tip * 0.01),
            ]
            if side > 0 {
                path.addCurve(to: out[2], control1: out[0], control2: out[1])
                path.addCurve(to: point(0, length), control1: out[3], control2: out[4])
            } else {
                path.addCurve(to: out[2], control1: out[4], control2: out[3])
                path.addCurve(to: point(0, 0), control1: out[1], control2: out[0])
            }
        }
        path.closeSubpath()
        return path
    }

    // A point on the petal's axis, at a share of its length from its base.
    func axisPoint(at share: CGFloat, in center: CGPoint) -> CGPoint {
        point(across: 0, along: length * share, in: center)
    }

    private func point(across: CGFloat, along: CGFloat, in center: CGPoint) -> CGPoint {
        let radius = innerRadius + along
        return CGPoint(
            x: center.x + across * cos(angle) + radius * sin(angle),
            y: center.y + across * sin(angle) - radius * cos(angle)
        )
    }
}

// All the petals of one flower or wreath, built once so a view outlines each petal a single time.
struct FlowerGeometry {
    // A wreath stands for one account, and each of its petals for a tenth of that account's quota.
    static let wreathPetals = 10

    let diameter: CGFloat
    let petals: [PetalGeometry]

    init(petalCount: Int, diameter: CGFloat) {
        self.diameter = diameter
        petals = (0..<petalCount).map { PetalGeometry(petalCount: petalCount, index: $0, outerRadius: diameter / 2) }
    }

    private init(wreathOf diameter: CGFloat) {
        self.diameter = diameter
        petals = (0..<Self.wreathPetals).map {
            PetalGeometry(petalCount: Self.wreathPetals, index: $0, outerRadius: diameter / 2, proportions: .wreath)
        }
    }

    static func wreath(diameter: CGFloat) -> FlowerGeometry { FlowerGeometry(wreathOf: diameter) }

    var center: CGPoint { CGPoint(x: diameter / 2, y: diameter / 2) }
    var innerRadius: CGFloat { petals.first?.innerRadius ?? 0 }

    // How much of each petal of a wreath a used share fills. The petals fill one after another, clockwise.
    static func wreathFill(forUsedFraction fraction: Double) -> [Double] {
        (0..<wreathPetals).map { min(max(fraction * Double(wreathPetals) - Double($0), 0), 1) }
    }
}

// The shades of one provider: the three its petals run through from base to tip, and the flat one its badges and tints take.
// Every shade has a version for each appearance.
struct ProviderTone: Equatable, Sendable {
    private struct Shades: Equatable {
        let deep: UInt32
        let mid: UInt32
        let light: UInt32
        let solid: UInt32
        // Where a petal that carries white digits stops on a dark panel: the middle shade, taken down until white reads on it at 4.5:1.
        var figure: UInt32?
    }

    let deep: Color
    let mid: Color
    let light: Color
    let solid: Color
    let figure: Color
    // A thin line or bar, such as a trend's or a row's. On a light panel only the deepest shade is dark enough for one.
    let line: Color
    // What draws around a petal under Increase Contrast, and around a filled one on a light panel, where a lit edge would vanish.
    let outline: Color

    // A provider keeps its shades whichever other providers are on screen. None is a brand color, and none is a vivid red, orange, yellow or green,
    // because those mean a status.
    static func tone(for provider: String) -> ProviderTone {
        let id = provider.lowercased()
        if let tone = known[id] { return tone }
        // The same id always lands on the same shades. Swift's own hash changes with every launch.
        let hash = id.utf8.reduce(UInt32(2_166_136_261)) { ($0 ^ UInt32($1)) &* 16_777_619 }
        return others[Int(hash % UInt32(others.count))]
    }

    static let known: [String: ProviderTone] = [
        // Azure.
        "anthropic": tone(
            dark: Shades(deep: 0x1F4BD6, mid: 0x3A73F5, light: 0x6FA2FF, solid: 0x5B92FF, figure: 0x386EEB),
            pale: Shades(deep: 0x4A7DF0, mid: 0x7AA5FF, light: 0xABC9FF, solid: 0x5B8DF5)
        ),
        // Sand.
        "openai-codex": tone(
            dark: Shades(deep: 0x7D6347, mid: 0xAB8E6B, light: 0xDCC5A3, solid: 0xC9AE8A, figure: 0x897256),
            pale: Shades(deep: 0xB0977B, mid: 0xCDB79C, light: 0xE6D8C4, solid: 0xB79C7D)
        ),
        // Iris.
        "xai-oauth": tone(
            dark: Shades(deep: 0x4B3FD1, mid: 0x6C63F2, light: 0x9A95FF, solid: 0x8079FA, figure: 0x6B62EF),
            pale: Shades(deep: 0x7A72F0, mid: 0x9D97FA, light: 0xC4C1FF, solid: 0x8680F5)
        ),
        // Lagoon.
        "cursor": tone(
            dark: Shades(deep: 0x0F7480, mid: 0x1F96A3, light: 0x55C7CF, solid: 0x3DB4BD, figure: 0x1B828D),
            pale: Shades(deep: 0x35A6B0, mid: 0x67C5CC, light: 0xA2E0E3, solid: 0x3FAFB8)
        ),
        // Orchid.
        "google-ai-ultra": tone(
            dark: Shades(deep: 0x7D34BD, mid: 0xA356DE, light: 0xCB8CFA, solid: 0xB671EE, figure: 0x9D53D5),
            pale: Shades(deep: 0xAE6BDF, mid: 0xC68FEF, light: 0xE0BDFB, solid: 0xB878E6)
        ),
        // Sky.
        "antigravity": tone(
            dark: Shades(deep: 0x1272AE, mid: 0x2793D3, light: 0x67C2F5, solid: 0x4BB0EA, figure: 0x217CB3),
            pale: Shades(deep: 0x3E9FDB, mid: 0x72BFEE, light: 0xAADCFA, solid: 0x4BA9E0)
        ),
    ]

    // Slate, plum and stone, for the providers Quotablet does not know.
    static let others: [ProviderTone] = [
        tone(
            dark: Shades(deep: 0x47597A, mid: 0x64799F, light: 0x98ABCB, solid: 0x8497BC, figure: 0x62779C),
            pale: Shades(deep: 0x7387AB, mid: 0x98AACA, light: 0xC4D0E4, solid: 0x8092B4)
        ),
        tone(
            dark: Shades(deep: 0x8A3F7E, mid: 0xB061A3, light: 0xDD9BD2, solid: 0xC67FBA, figure: 0xA65C9A),
            pale: Shades(deep: 0xB46BA8, mid: 0xCF93C5, light: 0xE9C3E3, solid: 0xBF7BB4)
        ),
        tone(
            dark: Shades(deep: 0x5B5F68, mid: 0x7C818C, light: 0xB0B5BF, solid: 0x9A9FAA, figure: 0x717680),
            pale: Shades(deep: 0x8A8F99, mid: 0xABB0B9, light: 0xD3D6DC, solid: 0x969BA6)
        ),
    ]

    private static func tone(dark: Shades, pale: Shades) -> ProviderTone {
        func color(_ dark: UInt32, _ light: UInt32) -> Color {
            let inDark = nsColor(dark)
            let inLight = nsColor(light)
            return Color(nsColor: NSColor(name: nil) { appearance in
                appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? inDark : inLight
            })
        }
        return ProviderTone(
            deep: color(dark.deep, pale.deep), mid: color(dark.mid, pale.mid), light: color(dark.light, pale.light), solid: color(dark.solid, pale.solid),
            figure: color(dark.figure ?? dark.mid, pale.mid), line: color(dark.solid, dark.deep), outline: color(dark.light, dark.deep)
        )
    }

    private static func nsColor(_ rgb: UInt32) -> NSColor {
        NSColor(
            srgbRed: CGFloat((rgb >> 16) & 0xFF) / 255,
            green: CGFloat((rgb >> 8) & 0xFF) / 255,
            blue: CGFloat(rgb & 0xFF) / 255,
            alpha: 1
        )
    }
}

enum PetalLook {
    // Over a provider's flat color the ink is near black, which stays legible on every one of them in both appearances.
    static let inkOnColor = Color.black.opacity(0.88)
    static let staleOpacity = 0.6
    static let staleSaturation = 0.35
    static let trackOpacity = 0.18
    static let stripeThickness: CGFloat = 1.5
    static let liftScale: CGFloat = 1.035
    static let liftBrightness = 0.06

    // The figure on a petal. One ink reads over the filled and the empty part of a petal, so the edge of the fill never cuts a figure in two.
    static func figureInk(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? .white : .black.opacity(0.85)
    }

    // A petal grows lighter from its base to its tip. On a dark panel one that carries a figure stops at a shade of its own, where the light one would
    // wash out white digits. On a light panel every petal stops at the middle shade, because the light one cannot be told from the empty part.
    static func shades(of tone: ProviderTone, scheme: ColorScheme, carriesFigure: Bool) -> [Color] {
        guard scheme == .dark else { return [tone.deep, tone.mid] }
        return carriesFigure ? [tone.deep, tone.figure] : [tone.deep, tone.mid, tone.light]
    }

    // The empty part of a petal and its hairline edge. A light panel swallows a pale petal, so there both are a little stronger.
    static func track(of tone: ProviderTone, scheme: ColorScheme) -> Color {
        tone.mid.opacity(scheme == .dark ? trackOpacity : 0.22)
    }

    static func trackEdge(of tone: ProviderTone, scheme: ColorScheme) -> Color {
        scheme == .dark ? tone.light.opacity(0.24) : tone.deep.opacity(0.6)
    }

    // What draws around the end of a fill. It is lit on a dark panel and drawn on a light one, so how much is used shows on both.
    static func rim(of tone: ProviderTone, scheme: ColorScheme) -> Color {
        scheme == .dark ? .white.opacity(0.5) : tone.outline
    }

    // The dots of a petal with nothing measured. They have no fill to help them, so on a light panel they take the darkest shade.
    static func dots(of tone: ProviderTone, scheme: ColorScheme) -> Color {
        scheme == .dark ? tone.solid.opacity(0.8) : tone.outline.opacity(0.8)
    }

    // An account that is out keeps its shape and gives up most of its color, so the ones that still work stand out.
    static func spentOpacity(_ scheme: ColorScheme) -> Double {
        scheme == .dark ? 0.42 : 0.5
    }
}

private struct PetalShape: Shape {
    let geometry: PetalGeometry
    // Animating the size makes a petal unfold from its base and its fill grow inside it.
    var scale: CGFloat = 1

    var animatableData: CGFloat {
        get { scale }
        set { scale = newValue }
    }

    func path(in rect: CGRect) -> Path {
        Path(geometry.path(in: CGPoint(x: rect.midX, y: rect.midY), scale: scale))
    }
}

// Fine diagonal lines, which mark what a stale account's figures fill.
struct Hatching: Shape {
    private static let step: CGFloat = 4

    func path(in rect: CGRect) -> Path {
        var path = Path()
        var x = rect.minX - rect.height
        while x < rect.maxX {
            // Cut at both sides, because a shape that is drawn past its frame also claims the place there for accessibility.
            let start = max(x, rect.minX), end = min(x + rect.height, rect.maxX)
            path.move(to: CGPoint(x: start, y: rect.maxY - (start - x)))
            path.addLine(to: CGPoint(x: end, y: rect.maxY - (end - x)))
            x += Self.step
        }
        return path
    }
}

// The empty petal: a pale body with a hairline edge, or a dotted outline when nothing is measured.
private struct PetalTrack: View {
    let geometry: PetalGeometry
    let tone: ProviderTone
    let isMeasured: Bool
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let shape = PetalShape(geometry: geometry)
        let isStrong = contrast == .increased
        if isMeasured {
            shape.fill(PetalLook.track(of: tone, scheme: scheme))
            shape.stroke(isStrong ? tone.outline : PetalLook.trackEdge(of: tone, scheme: scheme), lineWidth: isStrong ? 1 : 0.75)
        } else {
            shape.stroke(
                isStrong ? tone.outline : PetalLook.dots(of: tone, scheme: scheme), style: StrokeStyle(lineWidth: 1.25, lineCap: .round, dash: [0.5, 3.5])
            )
        }
    }
}

// The used share: a smaller petal that shades from deep at the base to light at its rim, over a soft glow of its own color.
private struct PetalFill: View {
    let geometry: PetalGeometry
    let tone: ProviderTone
    let share: Double
    let isStale: Bool
    // The account is out.
    let isSpent: Bool
    let hasBloomed: Bool
    var carriesFigure = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        if share > 0 {
            let scale = PetalGeometry.scale(forShare: share)
            let shape = PetalShape(geometry: geometry, scale: hasBloomed ? scale : 0)
            let base = geometry.innerRadius
            let reach = base + geometry.length * scale
            let isDark = scheme == .dark
            shape
                .fill(RadialGradient(
                    colors: PetalLook.shades(of: tone, scheme: scheme, carriesFigure: carriesFigure),
                    center: .center,
                    startRadius: base * 0.8,
                    endRadius: reach
                ))
                .overlay {
                    // Faint near the base, where the fill needs no edge.
                    let rim = PetalLook.rim(of: tone, scheme: scheme)
                    shape.stroke(
                        RadialGradient(
                            colors: [rim.opacity(isDark ? 0 : 0.35), rim],
                            center: .center,
                            startRadius: base + geometry.length * scale * 0.35,
                            endRadius: reach
                        ),
                        lineWidth: 1
                    )
                }
                .overlay {
                    if contrast == .increased { shape.stroke(tone.outline, lineWidth: 1.5) }
                }
                .overlay {
                    if isStale {
                        // Lines in the panel's own color cut the fill on a dark panel and would erase it on a light one.
                        Hatching()
                            .stroke(
                                isDark ? AnyShapeStyle(.background.opacity(0.8)) : AnyShapeStyle(PetalLook.rim(of: tone, scheme: scheme).opacity(0.75)),
                                lineWidth: isDark ? PetalLook.stripeThickness : 1
                            )
                            .clipShape(shape)
                    }
                }
                .saturation(isStale ? PetalLook.staleSaturation : 1)
                .opacity(isStale ? PetalLook.staleOpacity : isSpent ? PetalLook.spentOpacity(scheme) : 1)
                .shadow(
                    color: tone.deep.opacity(isStale || isSpent ? 0 : isDark ? 0.55 : 0.3), radius: geometry.outerRadius * 0.04, y: geometry.outerRadius * 0.012
                )
        }
    }
}

// Where even use would have brought a petal's tip by now, as a drop on its axis. A fill that covers the drop is ahead of the clock.
private struct PaceDrop: View {
    let diameter: CGFloat
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Circle()
            .fill(scheme == .dark ? Color.white : Color(white: 0.12))
            .frame(width: diameter, height: diameter)
            .overlay(Circle().strokeBorder((scheme == .dark ? Color.black : .white).opacity(0.4), lineWidth: 0.5))
    }
}

private enum TipBadgeMetrics {
    static let diameter: CGFloat = 14
    static let ring: CGFloat = 1.75
    // From the badge's middle to the outside of its ring.
    static let reach = diameter / 2 + ring
}

// Marks a petal whose account needs attention: a small disc in the status color with its own glyph, so it never rests on color alone. A ring of the
// panel's own color lifts it off the petal.
struct TipBadge: View {
    let status: AccountStatus

    var body: some View {
        Image(systemName: status.tipSymbol)
            .font(.system(size: 7.5, weight: .black))
            .foregroundStyle(status.badgeInk)
            .frame(width: TipBadgeMetrics.diameter, height: TipBadgeMetrics.diameter)
            .background(Circle().fill(status.badgeFill))
            .background(Circle().fill(.background).padding(-TipBadgeMetrics.ring))
            .accessibilityHidden(true)
    }
}

// A provider's accounts as one flower, with a petal for each. A lone account has a wreath of ten slim petals instead, a tenth of its quota each, which
// fill clockwise. What stands in the middle is the caller's.
struct PetalFlower<Middle: View>: View {
    // How the fills unfold when the flower appears, one after another. The empty petals, the figures and the badges are there from the first frame.
    private static var stagger: Double { 0.045 }

    let petals: [Petal]
    let tone: ProviderTone
    let diameter: CGFloat
    var hasBloomed = true
    // Under the pointer the petals brighten. What stands in the middle does not, because it can be a provider's logo.
    var isLit = false
    // A large flower's petals carry their accounts' used shares and numbers. One too small for figures shows the pace instead.
    var showsFigures = false
    // The figures leave with the front page's text when the flower grows into a page, or they would lie over the text of that page.
    var hidesFigures = false
    @ViewBuilder let middle: Middle
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var isWreath: Bool { petals.count == 1 }
    private var dropDiameter: CGFloat { max(3, diameter * 0.032) }

    var body: some View {
        let flower = isWreath ? FlowerGeometry.wreath(diameter: diameter) : FlowerGeometry(petalCount: petals.count, diameter: diameter)
        let center = flower.center
        ZStack {
            ZStack {
                Circle()
                    .fill(RadialGradient(
                        colors: [tone.mid.opacity(scheme == .dark ? 0.26 : 0.2), tone.mid.opacity(0)],
                        center: .center,
                        startRadius: diameter * 0.05,
                        endRadius: diameter * 0.52
                    ))
                if isWreath {
                    wreath(flower, center: center)
                } else {
                    // Every track lies under every fill, so a full petal is never dulled by its neighbor's.
                    ForEach(petals.indices, id: \.self) { index in
                        PetalTrack(geometry: flower.petals[index], tone: tone, isMeasured: petals[index].usedFraction != nil)
                    }
                    ForEach(petals.indices, id: \.self) { index in
                        fill(petals[index], in: flower.petals[index], center: center)
                            .animation(unfolding(index), value: hasBloomed)
                    }
                }
            }
            .brightness(isLit ? PetalLook.liftBrightness : 0)
            middle
        }
        .frame(width: diameter, height: diameter)
        .overlay { badges(flower, center: center) }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.35), value: petals)
    }

    @ViewBuilder
    private func fill(_ petal: Petal, in geometry: PetalGeometry, center: CGPoint) -> some View {
        PetalFill(
            geometry: geometry,
            tone: tone,
            share: petal.usedFraction ?? 0,
            isStale: petal.isStale,
            isSpent: petal.status == .exhausted,
            hasBloomed: hasBloomed,
            carriesFigure: showsFigures
        )
        if showsFigures {
            // A badge on the tip pushes the figure in a little, or it would touch a percent that lies beside it.
            figure(petal).pageText(!hidesFigures).position(geometry.axisPoint(at: petal.status == .ok ? 0.57 : 0.52, in: center))
        } else if let pace = petal.paceTip(length: geometry.length, dropDiameter: dropDiameter) {
            PaceDrop(diameter: dropDiameter)
                .position(geometry.axisPoint(at: pace, in: center))
                .opacity(hasBloomed ? 1 : 0)
        }
    }

    private func figure(_ petal: Petal) -> some View {
        // The largest flowers have the room for larger figures.
        let scale = max(1, diameter / 210)
        return VStack(spacing: -1.5) {
            // The share of an account that is out by a shorter limit would read as room.
            Text(petal.status == .exhausted ? "Out" : UsageFormatting.usedPercent(petal.usedFraction))
                .font(.system(size: (petals.count > 6 ? 12 : 14.5) * scale, weight: .bold, design: .rounded))
                .monospacedDigit()
            Text(petal.text)
                .font(.system(size: 10 * scale, weight: .semibold, design: .rounded))
        }
        .foregroundStyle(PetalLook.figureInk(scheme))
    }

    @ViewBuilder
    private func wreath(_ flower: FlowerGeometry, center: CGPoint) -> some View {
        let petal = petals[0]
        let shares = FlowerGeometry.wreathFill(forUsedFraction: petal.usedFraction ?? 0)
        ForEach(flower.petals, id: \.index) { geometry in
            PetalTrack(geometry: geometry, tone: tone, isMeasured: petal.usedFraction != nil)
        }
        ForEach(flower.petals, id: \.index) { geometry in
            PetalFill(
                geometry: geometry, tone: tone, share: shares[geometry.index], isStale: petal.isStale, isSpent: petal.status == .exhausted, hasBloomed: hasBloomed
            )
            .animation(unfolding(geometry.index), value: hasBloomed)
        }
        if let elapsed = petal.elapsedShare, petal.status != .exhausted {
            let angle = 2 * CGFloat.pi * elapsed
            let radius = flower.innerRadius - diameter * 0.035
            PaceDrop(diameter: dropDiameter)
                .position(x: center.x + radius * sin(angle), y: center.y - radius * cos(angle))
                .opacity(hasBloomed ? 1 : 0)
                .animation(unfolding(flower.petals.count), value: hasBloomed)
        }
    }

    // A badge stands on its petal's tip, or at the top of a wreath.
    private func badges(_ flower: FlowerGeometry, center: CGPoint) -> some View {
        ForEach(petals.indices.filter { petals[$0].status != .ok }, id: \.self) { index in
            TipBadge(status: petals[index].status)
                .position(isWreath ? CGPoint(x: center.x, y: center.y - diameter * 0.47) : flower.petals[index].axisPoint(at: 1, in: center))
        }
    }

    private func unfolding(_ index: Int) -> Animation {
        .spring(duration: 0.55, bounce: 0.25).delay(Double(index) * Self.stagger)
    }
}
