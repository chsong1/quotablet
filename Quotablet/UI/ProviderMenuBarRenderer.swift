import AppKit
import CoreText

struct RoundedSquareGeometry: Equatable, Sendable {
    static let cornerRatio: CGFloat = 0.27

    let side: CGFloat

    var cornerRadius: CGFloat { side * Self.cornerRatio }

    var area: CGFloat {
        side * side - (4 - CGFloat.pi) * cornerRadius * cornerRadius
    }

    func area(below height: CGFloat) -> CGFloat {
        guard side > 0 else { return 0 }
        let clamped = min(max(height, 0), side)
        if clamped <= cornerRadius { return cornerStripArea(height: clamped) }
        if clamped >= side - cornerRadius { return area - cornerStripArea(height: side - clamped) }
        return cornerStripArea(height: cornerRadius) + side * (clamped - cornerRadius)
    }

    // The rounded corners make the bottom rows narrower than the middle ones, so the height
    // that covers a fraction of the area is not that fraction of the height.
    func fillHeight(forUsedFraction fraction: Double) -> CGFloat {
        if fraction.isNaN || fraction <= 0 { return 0 }
        if fraction >= 1 { return side }
        let target = CGFloat(fraction) * area
        var low: CGFloat = 0
        var high = side
        for _ in 0..<48 {
            let middle = (low + high) / 2
            if area(below: middle) < target {
                low = middle
            } else {
                high = middle
            }
        }
        return (low + high) / 2
    }

    private func cornerStripArea(height: CGFloat) -> CGFloat {
        let radius = cornerRadius
        let offset = height - radius
        let halfChord = max(radius * radius - offset * offset, 0).squareRoot()
        let angle = CGFloat(asin(Double(min(max(offset / radius, -1), 1))))
        let arc = (offset * halfChord + radius * radius * angle) / 2 + CGFloat.pi * radius * radius / 4
        return (side - 2 * radius) * height + 2 * arc
    }
}

// The menu bar image. Two styles draw each provider's logo beside the used share of its combined limit, as a percent or as a small bar.
// The third draws one flower for all providers and how many accounts are ready. A provider with no logo file gets a lettered badge that fills as
// the share grows. Once every account of a provider is out, a red time until the first is back, or a full red bar, takes the place of its share.
//
// A logo is drawn exactly as its file provides it, trimmed to its artwork and scaled to one height. It is never
// tinted, dimmed, masked or outlined, because the brands forbid altering their marks. Only the text beside it
// says that a provider's data is stale, and a red dot after the text says that one of its accounts must sign in again.
// An account that only lacks usage data asks for nothing, so it draws no dot, as it draws no red mark on the panel.
enum ProviderMenuBarRenderer {
    private static let height: CGFloat = 16
    private static let logoHeight: CGFloat = 15
    private static let logoTextGap: CGFloat = 4
    private static let providerGap: CGFloat = 10

    private static let badgeSide: CGFloat = 14
    private static let badgeMinY: CGFloat = (height - badgeSide) / 2
    private static let textSize: CGFloat = 12
    private static let letterCapRatio: CGFloat = 0.58
    private static let outlineWidth: CGFloat = 1
    private static let trackAlpha: CGFloat = 0.30
    private static let staleTrackAlpha: CGFloat = 0.16
    private static let staleFillAlpha: CGFloat = 0.55
    private static let stripeFactor: CGFloat = 0.45
    private static let unknownAlpha: CGFloat = 0.90
    private static let problemDotDiameter: CGFloat = 4
    private static let problemDotGap: CGFloat = 3

    private static let barSize = CGSize(width: 3.5, height: 14)
    private static let logoBarGap: CGFloat = 3
    // The petals of the summary's flower. As many are lit as the share of accounts that is ready.
    private static let summaryPetals = 6

    // What stands beside a provider's mark.
    private enum Figure: Sendable {
        case text(String)
        case bar(Double?)
    }

    private struct Item: Sendable {
        let provider: String
        let letter: String
        let usedFraction: Double?
        let isStale: Bool
        let figure: Figure
        let figureWidth: CGFloat
        let figureGap: CGFloat
        let needsSignIn: Bool
        // No account of the provider can work now.
        let isOut: Bool
    }

    private struct Placement: Sendable {
        let item: Item
        let logo: ProviderLogo?
        let originX: CGFloat
        let markWidth: CGFloat
        let figureX: CGFloat
        // Where the red dot starts. Nil when no account of the provider must sign in.
        let dotX: CGFloat?
    }

    private struct Arrangement: Sendable {
        let placements: [Placement]
        let width: CGFloat
    }

    static func image(for providers: [ProviderUsage], style: MenuBarStyle = .full, logos: ProviderLogoCatalog, now: Date) -> NSImage {
        if style == .summary { return summaryImage(for: providers) }
        let items = providers.map { item(for: $0, style: style, now: now) }
        let onDark = arrange(items, appearance: .dark, logos: logos)
        let onLight = arrange(items, appearance: .light, logos: logos)
        // The two differ only when a provider's dark and light files have different shapes. The image fits the wider one.
        return image(width: max(onDark.width, onLight.width)) { appearance, context in
            draw(LogoAppearance(appearance) == .dark ? onDark : onLight, appearance: appearance, in: context)
        }
    }

    // One flower, and how many of the shown providers' accounts are ready out of those that say.
    private static func summaryImage(for providers: [ProviderUsage]) -> NSImage {
        let readiness = providers.map(\.readiness).reduce(.none, +)
        let text = readiness.known == 0 ? UsageFormatting.usedPercent(nil) : "\(readiness.ready)/\(readiness.known)"
        let lit = litPetals(readiness)
        // A provider whose accounts say nothing adds nothing to the count, so it does not date it either.
        let counted = providers.filter { $0.readiness.known > 0 }
        let isStale = !counted.isEmpty && counted.allSatisfy(\.isStale)
        let needsSignIn = providers.contains { $0.disconnectedCount > 0 }
        let textX = height + logoTextGap
        let textEnd = (textX + advance(of: text, font: textFont())).rounded(.up)
        return image(width: needsSignIn ? textEnd + problemDotGap + problemDotDiameter : textEnd) { appearance, context in
            let inks = Inks(appearance)
            let ink = isStale ? inks.quiet : inks.text
            let isOut = readiness.known > 0 && readiness.ready == 0
            let flower = FlowerGeometry(petalCount: summaryPetals, diameter: height)
            context.setShouldAntialias(true)
            context.saveGState()
            // The petals are laid out with y down, and AppKit draws the menu bar with y up.
            context.translateBy(x: 0, y: height)
            context.scaleBy(x: 1, y: -1)
            for petal in flower.petals {
                context.setFillColor(petal.index < lit ? ink : ink.copy(alpha: ink.alpha * trackAlpha) ?? ink)
                context.addPath(petal.path(in: flower.center))
                context.fillPath()
            }
            context.restoreGState()
            drawText(text, at: textX, color: inks.figure(isStale: isStale, isOut: isOut), in: context)
            if needsSignIn { drawProblemDot(at: textEnd + problemDotGap, color: inks.problem, in: context) }
        }
    }

    // Rounds to whole petals, and keeps one dark while an account is out and one lit while an account is ready.
    static func litPetals(_ readiness: AccountReadiness) -> Int {
        guard readiness.known > 0, readiness.ready > 0 else { return 0 }
        guard readiness.ready < readiness.known else { return summaryPetals }
        let share = Double(readiness.ready) / Double(readiness.known)
        return min(max(Int((share * Double(summaryPetals)).rounded()), 1), summaryPetals - 1)
    }

    private static func image(width: CGFloat, drawing: @escaping @Sendable (NSAppearance, CGContext) -> Void) -> NSImage {
        // AppKit runs the handler on whichever thread draws the image, so it must not inherit the main actor.
        let image = NSImage(size: NSSize(width: width, height: height), flipped: false) { @Sendable destination in
            guard width > 0, let context = NSGraphicsContext.current?.cgContext else { return false }
            context.saveGState()
            context.translateBy(x: destination.minX, y: destination.minY)
            context.scaleBy(x: destination.width / width, y: destination.height / height)
            // The handler runs again whenever the menu bar changes appearance, so the appearance is read here and not when the image is built.
            drawing(NSAppearance.currentDrawing(), context)
            context.restoreGState()
            return true
        }
        image.isTemplate = false
        return image
    }

    private static func item(for usage: ProviderUsage, style: MenuBarStyle, now: Date) -> Item {
        let text = usage.menuBarFigure(now: now)
        let isCompact = style == .compact
        return Item(
            provider: usage.provider,
            letter: ProviderRegistry.badgeLetter(for: usage.provider),
            usedFraction: usage.usedFraction,
            isStale: usage.isStale,
            // A provider with nothing left has a full bar, whatever its share is.
            figure: isCompact ? .bar(usage.isOut ? 1 : usage.usedFraction) : .text(text),
            figureWidth: isCompact ? barSize.width : advance(of: text, font: textFont()),
            figureGap: isCompact ? logoBarGap : logoTextGap,
            needsSignIn: usage.disconnectedCount > 0,
            isOut: usage.isOut
        )
    }

    private static func arrange(_ items: [Item], appearance: LogoAppearance, logos: ProviderLogoCatalog) -> Arrangement {
        var placements: [Placement] = []
        var originX: CGFloat = 0
        for item in items {
            let logo = logos.logo(for: item.provider, appearance: appearance)
            let markWidth = logo.map { logoHeight * $0.aspectRatio } ?? badgeSide
            // Whole points keep the figure on the pixel grid at 1x.
            let figureX = (originX + markWidth + item.figureGap).rounded(.up)
            let figureEnd = (figureX + item.figureWidth).rounded(.up)
            // The dot follows the figure, so a provider with a problem keeps its logo and its figure where they were.
            let dotX = item.needsSignIn ? figureEnd + problemDotGap : nil
            placements.append(Placement(item: item, logo: logo, originX: originX, markWidth: markWidth, figureX: figureX, dotX: dotX))
            originX = (dotX.map { $0 + problemDotDiameter } ?? figureEnd) + providerGap
        }
        return Arrangement(placements: placements, width: placements.isEmpty ? 0 : originX - providerGap)
    }

    // The colors an appearance gives the figures, the stale ones, those of a provider that is out, and the problem dot.
    private struct Inks {
        private(set) var text = CGColor(gray: 0, alpha: 1)
        private(set) var quiet = CGColor(gray: 0, alpha: 1)
        private(set) var problem = CGColor(gray: 0, alpha: 1)
        private(set) var out = CGColor(gray: 0, alpha: 1)

        init(_ appearance: NSAppearance) {
            appearance.performAsCurrentDrawingAppearance {
                text = NSColor.labelColor.cgColor
                quiet = NSColor.secondaryLabelColor.cgColor
                problem = NSColor.systemRed.cgColor
                out = StatusInk.nsColor(for: .exhausted).cgColor
            }
        }

        // An old figure says too little about now to alarm anyone.
        func figure(isStale: Bool, isOut: Bool) -> CGColor {
            isStale ? quiet : isOut ? out : text
        }
    }

    private static func draw(_ arrangement: Arrangement, appearance: NSAppearance, in context: CGContext) {
        let inks = Inks(appearance)
        context.setShouldAntialias(true)
        for placement in arrangement.placements {
            if let logo = placement.logo {
                let box = CGRect(x: placement.originX, y: (height - logoHeight) / 2, width: placement.markWidth, height: logoHeight)
                logo.draw(in: box)
            } else {
                drawBadge(placement.item, at: placement.originX, ink: inks.text, in: context)
            }
            let ink = inks.figure(isStale: placement.item.isStale, isOut: placement.item.isOut)
            switch placement.item.figure {
            case .text(let text): drawText(text, at: placement.figureX, color: ink, in: context)
            case .bar(let fraction): drawBar(fraction, at: placement.figureX, ink: ink, in: context)
            }
            if let dotX = placement.dotX { drawProblemDot(at: dotX, color: inks.problem, in: context) }
        }
    }

    private static func drawProblemDot(at originX: CGFloat, color: CGColor, in context: CGContext) {
        context.setFillColor(color)
        context.fillEllipse(in: CGRect(x: originX, y: (height - problemDotDiameter) / 2, width: problemDotDiameter, height: problemDotDiameter))
    }

    // Fills from the bottom over a pale track. An unknown share is an outline, so it never reads as an empty or a full bar.
    private static func drawBar(_ fraction: Double?, at originX: CGFloat, ink: CGColor, in context: CGContext) {
        let track = CGRect(x: originX, y: (height - barSize.height) / 2, width: barSize.width, height: barSize.height)
        let radius = barSize.width / 2
        func capsule(_ rect: CGRect, inset: CGFloat = 0) -> CGPath {
            CGPath(roundedRect: rect.insetBy(dx: inset, dy: inset), cornerWidth: radius - inset, cornerHeight: radius - inset, transform: nil)
        }
        guard let fraction else {
            context.setStrokeColor(ink)
            context.setLineWidth(outlineWidth)
            context.addPath(capsule(track, inset: outlineWidth / 2))
            context.strokePath()
            return
        }
        context.setFillColor(ink.copy(alpha: ink.alpha * trackAlpha) ?? ink)
        context.addPath(capsule(track))
        context.fillPath()
        guard fraction > 0 else { return }
        // The track's own shape cuts the fill, so a small share stays small. One point is the least that still shows.
        let filled = max(barSize.height * CGFloat(min(fraction, 1)), 1)
        context.saveGState()
        context.addPath(capsule(track))
        context.clip()
        context.setFillColor(ink)
        context.fill(CGRect(x: track.minX, y: track.minY, width: track.width, height: filled))
        context.restoreGState()
    }

    private static func drawBadge(_ item: Item, at originX: CGFloat, ink: CGColor, in context: CGContext) {
        let rect = CGRect(x: originX, y: badgeMinY, width: badgeSide, height: badgeSide)
        let geometry = RoundedSquareGeometry(side: badgeSide)
        // The layer keeps the letter's clear blend from reaching whatever AppKit is drawing into.
        context.beginTransparencyLayer(auxiliaryInfo: nil)
        if let fraction = item.usedFraction {
            drawGauge(fraction, isStale: item.isStale, letter: item.letter, rect: rect, geometry: geometry, ink: ink, in: context)
        } else {
            // Staleness is the report's age, not its amount, so an unknown share goes stale too.
            let alpha = unknownAlpha * (item.isStale ? staleFillAlpha : 1)
            drawOutline(letter: item.letter, rect: rect, geometry: geometry, alpha: alpha, ink: ink, in: context)
        }
        context.endTransparencyLayer()
    }

    private static func drawGauge(
        _ fraction: Double,
        isStale: Bool,
        letter: String,
        rect: CGRect,
        geometry: RoundedSquareGeometry,
        ink: CGColor,
        in context: CGContext
    ) {
        let shape = CGPath(roundedRect: rect, cornerWidth: geometry.cornerRadius, cornerHeight: geometry.cornerRadius, transform: nil)
        let track = ink.alpha * (isStale ? staleTrackAlpha : trackAlpha)
        let fill = ink.alpha * (isStale ? staleFillAlpha : 1)

        context.setFillColor(ink.copy(alpha: track) ?? ink)
        context.addPath(shape)
        context.fillPath()

        let fillHeight = geometry.fillHeight(forUsedFraction: fraction)
        if fillHeight > 0 {
            context.saveGState()
            context.addPath(shape)
            context.clip()
            context.clip(to: CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: fillHeight))
            if isStale {
                var bandMinY = rect.minY
                var isOn = true
                while bandMinY < rect.minY + fillHeight {
                    let reached = isOn ? fill : fill * stripeFactor
                    context.setFillColor(ink.copy(alpha: overlayAlpha(reaching: reached, over: track)) ?? ink)
                    context.fill(CGRect(x: rect.minX, y: bandMinY, width: rect.width, height: 1))
                    bandMinY += 1
                    isOn.toggle()
                }
            } else {
                context.setFillColor(ink.copy(alpha: overlayAlpha(reaching: fill, over: track)) ?? ink)
                context.fill(rect)
            }
            context.restoreGState()
        }

        context.saveGState()
        context.setBlendMode(.clear)
        drawLetter(letter, in: rect, context: context)
        context.restoreGState()
    }

    private static func drawOutline(
        letter: String,
        rect: CGRect,
        geometry: RoundedSquareGeometry,
        alpha: CGFloat,
        ink: CGColor,
        in context: CGContext
    ) {
        let inset = outlineWidth / 2
        let frame = rect.insetBy(dx: inset, dy: inset)
        let radius = geometry.cornerRadius - inset
        context.saveGState()
        context.setAlpha(alpha)
        context.setStrokeColor(ink)
        context.setFillColor(ink)
        context.setLineWidth(outlineWidth)
        context.addPath(CGPath(roundedRect: frame, cornerWidth: radius, cornerHeight: radius, transform: nil))
        context.strokePath()
        drawLetter(letter, in: rect, context: context)
        context.restoreGState()
    }

    private static func drawLetter(_ letter: String, in rect: CGRect, context: CGContext) {
        let line = typeset(letter, font: letterFont(side: rect.width))
        context.textMatrix = .identity
        context.textPosition = .zero
        let ink = CTLineGetImageBounds(line, context)
        context.textPosition = CGPoint(x: rect.midX - ink.midX, y: rect.midY - ink.midY)
        CTLineDraw(line, context)
    }

    private static func drawText(_ text: String, at originX: CGFloat, color: CGColor, in context: CGContext) {
        let font = textFont()
        context.saveGState()
        context.setShouldSmoothFonts(false)
        context.setFillColor(color)
        context.textMatrix = .identity
        // A whole-point baseline keeps the flat strokes of digits crisp at 1x.
        context.textPosition = CGPoint(x: originX, y: ((height - font.capHeight) / 2).rounded())
        CTLineDraw(typeset(text, font: font), context)
        context.restoreGState()
    }

    // The track is already painted under the fill, so this is the alpha that composites to `reached`.
    private static func overlayAlpha(reaching reached: CGFloat, over base: CGFloat) -> CGFloat {
        guard base < 1 else { return 0 }
        return max(0, (reached - base) / (1 - base))
    }

    private static func advance(of text: String, font: NSFont) -> CGFloat {
        CGFloat(CTLineGetTypographicBounds(typeset(text, font: font), nil, nil, nil))
    }

    // CoreText draws black unless told to read the context's fill color.
    private static func typeset(_ text: String, font: NSFont) -> CTLine {
        let fromContext = NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String)
        let attributed = NSAttributedString(string: text, attributes: [.font: font, fromContext: true])
        return CTLineCreateWithAttributedString(attributed as CFAttributedString)
    }

    private static func letterFont(side: CGFloat) -> NSFont {
        let probe = NSFont.systemFont(ofSize: 100, weight: .heavy)
        return NSFont.systemFont(ofSize: side * letterCapRatio * 100 / probe.capHeight, weight: .heavy)
    }

    private static func textFont() -> NSFont {
        NSFont.monospacedDigitSystemFont(ofSize: textSize, weight: .medium)
    }
}
