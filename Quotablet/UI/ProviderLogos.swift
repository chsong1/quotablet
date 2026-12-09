import AppKit

// Quotablet bundles provider logos in its app resources and also reads optional overrides or extra logos from the user's Logos directory.
// Company marks for account badges (`CompanyLogos`) are drawn through `ProviderLogo` too.

enum LogoAppearance: Sendable {
    case dark
    case light

    init(_ appearance: NSAppearance) {
        self = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? .dark : .light
    }
}

enum LogoFile {
    // The first file that exists wins: one made for the menu bar's appearance, then the one that suits both.
    static func name(provider: String, appearance: LogoAppearance, among present: Set<String>) -> String? {
        let id = provider.lowercased()
        let variant = appearance == .dark ? "-on-dark" : "-on-light"
        return ["\(id)\(variant).pdf", "\(id)\(variant).png", "\(id).pdf", "\(id).png"].first(where: present.contains)
    }
}

// The alpha byte of every pixel of a rendered logo, with row 0 at the top.
struct AlphaChannel: Equatable, Sendable {
    let width: Int
    let height: Int
    let values: [UInt8]

    init?(width: Int, height: Int, values: [UInt8]) {
        guard width > 0, height > 0, values.count == width * height else { return nil }
        self.width = width
        self.height = height
        self.values = values
    }

    // Draws the image into a bitmap whose longer side is `longerSide` pixels.
    init?(rendering image: NSImage, longerSide: Int) {
        let longest = max(image.size.width, image.size.height)
        guard image.size.width.isFinite, image.size.height.isFinite, longest > 0 else { return nil }
        let scale = CGFloat(longerSide) / longest
        let width = max(1, Int((image.size.width * scale).rounded()))
        let height = max(1, Int((image.size.height * scale).rounded()))
        guard
            let context = CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ),
            let data = context.data
        else { return nil }
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        context.clear(bounds)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        image.draw(in: bounds)
        NSGraphicsContext.restoreGraphicsState()
        let pixels = data.assumingMemoryBound(to: UInt8.self)
        self.init(width: width, height: height, values: (0..<width * height).map { pixels[$0 * 4 + 3] })
    }

    // The smallest rectangle, counted in pixels from the top left, that holds every pixel with any alpha. Nil when none has.
    var visibleBounds: CGRect? {
        var minColumn = width
        var maxColumn = -1
        var minRow = height
        var maxRow = -1
        for row in 0..<height {
            for column in 0..<width where values[row * width + column] > 0 {
                minColumn = min(minColumn, column)
                maxColumn = max(maxColumn, column)
                minRow = min(minRow, row)
                maxRow = row
            }
        }
        guard maxColumn >= 0 else { return nil }
        return CGRect(x: minColumn, y: minRow, width: maxColumn - minColumn + 1, height: maxRow - minRow + 1)
    }
}

// A logo file and the part of it that holds artwork. Official files can carry wide transparent margins,
// and drawing only the artwork keeps every logo the same height.
struct ProviderLogo: Sendable {
    private static let measuredLongerSide = 512

    // Loaded once and never mutated. The box exists because the macOS 15 SDK that CI builds with does not mark NSImage Sendable.
    private final class ImageBox: @unchecked Sendable {
        let image: NSImage

        init(_ image: NSImage) {
            self.image = image
        }
    }

    private let box: ImageBox
    var image: NSImage { box.image }
    // In the image's own points, origin at the bottom left, which is the space `NSImage.draw(in:from:)` reads.
    let visibleRect: CGRect

    var aspectRatio: CGFloat { visibleRect.width / visibleRect.height }

    init?(contentsOf url: URL) {
        guard let image = NSImage(contentsOf: url), image.size.width > 0, image.size.height > 0 else { return nil }
        image.isTemplate = false
        guard
            let channel = AlphaChannel(rendering: image, longerSide: Self.measuredLongerSide),
            let pixels = channel.visibleBounds
        else { return nil }
        let scaleX = image.size.width / CGFloat(channel.width)
        let scaleY = image.size.height / CGFloat(channel.height)
        box = ImageBox(image)
        visibleRect = CGRect(
            x: pixels.minX * scaleX,
            y: (CGFloat(channel.height) - pixels.maxY) * scaleY,
            width: pixels.width * scaleX,
            height: pixels.height * scaleY
        )
    }

    // Draws the artwork exactly as the file provides it, scaled to fill `box`. A mark is never tinted, dimmed, masked or outlined,
    // because its owner forbids altering it.
    func draw(in box: CGRect) {
        image.draw(
            in: box,
            from: visibleRect,
            operation: .sourceOver,
            fraction: 1,
            respectFlipped: true,
            hints: [.interpolation: NSImageInterpolation.high.rawValue]
        )
    }

    // The artwork alone, `height` points tall, as an image a SwiftUI `Image` can show.
    func artwork(height: CGFloat) -> NSImage {
        let image = NSImage(size: NSSize(width: height * aspectRatio, height: height), flipped: false) { @Sendable box in
            draw(in: box)
            return true
        }
        image.isTemplate = false
        return image
    }
}

// Every readable logo file of one directory, loaded once, with optional fallback layers (such as bundled logos under user overrides).
struct ProviderLogoCatalog: Sendable {
    private struct Layer: Sendable {
        let logos: [String: ProviderLogo]
        let names: Set<String>

        init(logos: [String: ProviderLogo]) {
            self.logos = logos
            names = Set(logos.keys)
        }

        func logo(for provider: String, appearance: LogoAppearance) -> ProviderLogo? {
            LogoFile.name(provider: provider, appearance: appearance, among: names).flatMap { logos[$0] }
        }
    }

    // Any class of this module finds the bundle that holds its resources: the app, or the test bundle that compiles the same sources.
    private final class BundleLocator {}

    static let empty = ProviderLogoCatalog(layers: [])

    // Provider logos bundled inside the app, loaded once on first use. Account identity logos (`company-*`) stay separate in `CompanyLogos`.
    static let bundled: ProviderLogoCatalog = {
        guard let directory = Bundle(for: BundleLocator.self).resourceURL else { return .empty }
        return ProviderLogoCatalog(loadingFrom: directory, excludingPrefix: "company-")
    }()

    private let layers: [Layer]

    private init(layers: [Layer]) {
        self.layers = layers
    }

    init(loadingFrom directory: URL, excludingPrefix: String? = nil) {
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        var logos: [String: ProviderLogo] = [:]
        for name in entries where name.hasSuffix(".pdf") || name.hasSuffix(".png") {
            if let excludingPrefix, name.hasPrefix(excludingPrefix) { continue }
            logos[name] = ProviderLogo(contentsOf: directory.appendingPathComponent(name))
        }
        self.init(layers: logos.isEmpty ? [] : [Layer(logos: logos)])
    }

    func fallingBack(to fallback: ProviderLogoCatalog) -> ProviderLogoCatalog {
        ProviderLogoCatalog(layers: layers + fallback.layers)
    }

    func logo(for provider: String, appearance: LogoAppearance) -> ProviderLogo? {
        for layer in layers {
            if let logo = layer.logo(for: provider, appearance: appearance) {
                return logo
            }
        }
        return nil
    }
}

// Reads the user's override directory again only when its modification date has changed since the last read,
// falling back to bundled provider logos for anything the directory does not override.
struct ProviderLogoLibrary {
    private struct Stamp: Equatable {
        let modified: Date?
    }

    let directoryURL: URL
    private let bundled: ProviderLogoCatalog
    private(set) var catalog: ProviderLogoCatalog
    private var lastRead: Stamp?

    init(directoryURL: URL, bundled: ProviderLogoCatalog = .empty) {
        self.directoryURL = directoryURL
        self.bundled = bundled
        catalog = bundled
    }

    // Says whether the catalog was replaced.
    mutating func reloadIfChanged() -> Bool {
        let stamp = Stamp(modified: modificationDate)
        guard stamp != lastRead else { return false }
        lastRead = stamp
        catalog = ProviderLogoCatalog(loadingFrom: directoryURL).fallingBack(to: bundled)
        return true
    }

    private var modificationDate: Date? {
        (try? FileManager.default.attributesOfItem(atPath: directoryURL.path))?[.modificationDate] as? Date
    }
}
