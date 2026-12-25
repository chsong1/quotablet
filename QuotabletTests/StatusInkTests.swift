import AppKit
import SwiftUI
import XCTest

final class StatusInkTests: XCTestCase {
    // The rows of Claude's page as the screen shows them where they are hardest to read on: the dark panel over a white window, and the light one over a
    // black window. The last one is the plain panel.
    @MainActor
    func testEachInkReadsAtFourPointFiveToOneOnItsRowInBothAppearances() throws {
        let containers: [(status: AccountStatus, dark: ColorProbe.RGB, light: ColorProbe.RGB)] = [
            (.exhausted, ColorProbe.RGB(bytes: 83, 64, 73), ColorProbe.RGB(bytes: 213, 193, 201)),
            (.partlyExhausted, ColorProbe.RGB(bytes: 83, 72, 72), ColorProbe.RGB(bytes: 211, 203, 200)),
            (.nearLimit, ColorProbe.RGB(bytes: 83, 72, 72), ColorProbe.RGB(bytes: 211, 203, 200)),
            (.runsOutEarly, ColorProbe.RGB(bytes: 83, 72, 72), ColorProbe.RGB(bytes: 211, 203, 200)),
            (.ok, ColorProbe.RGB(bytes: 53, 53, 53), ColorProbe.RGB(bytes: 217, 217, 217))
        ]

        for container in containers {
            let ink = StatusInk.nsColor(for: container.status)
            let dark = ColorProbe.contrast(try ColorProbe.resolve(ink, in: .darkAqua), container.dark)
            let light = ColorProbe.contrast(try ColorProbe.resolve(ink, in: .aqua), container.light)
            XCTAssertGreaterThanOrEqual(dark, 4.5, "\(container.status) in the dark appearance")
            XCTAssertGreaterThanOrEqual(light, 4.5, "\(container.status) in the light appearance")
        }
    }

    // A provider's page lays its color over the panel, and a row lays its status over that. The panel lets a little of what lies behind it through, so each
    // appearance has two grays here, measured on the screen over a black window and over a white one.
    @MainActor
    func testInksAndBarsReadOnTheRowsOfEveryProvider() throws {
        let panels: [(appearance: NSAppearance.Name, gray: Double)] = [(.darkAqua, 36), (.darkAqua, 53), (.aqua, 217), (.aqua, 221)]
        for (appearance, gray) in panels {
            let panel = ColorProbe.RGB(bytes: gray, gray, gray)
            for tone in Array(ProviderTone.known.values) + ProviderTone.others {
                let page = try ColorProbe.lay(NSColor(tone.solid), opacity: 0.10, over: panel, in: appearance)
                for status in AccountStatus.allCases {
                    let row = status == .ok
                        ? try ColorProbe.lay(.labelColor, opacity: 0.05, over: page, in: appearance)
                        : try ColorProbe.lay(NSColor(StatusInk.tint(for: status)), opacity: 0.12, over: page, in: appearance)
                    // An account near a limit can hold a window that ran out, and the other way round.
                    for ink in AccountStatus.allCases {
                        let bar = ColorProbe.contrast(try ColorProbe.lay(NSColor(StatusInk.bar(for: ink)), over: row, in: appearance), row)
                        XCTAssertGreaterThanOrEqual(bar, 3, "bar of \(ink) on a row that is \(status), \(appearance.rawValue) \(gray)")
                        // A healthy figure has no color of its own.
                        guard ink != .ok else { continue }
                        let text = ColorProbe.contrast(try ColorProbe.resolve(StatusInk.nsColor(for: ink), in: appearance), row)
                        XCTAssertGreaterThanOrEqual(text, 4.5, "\(ink) on a row that is \(status), \(appearance.rawValue) \(gray)")
                    }
                }
            }
        }
    }

    // macOS hands out no appearance with Increase Contrast by name, so this looks at the shades themselves.
    @MainActor
    func testIncreaseContrastTakesShadesThatStandOutMore() throws {
        for status in AccountStatus.allCases {
            let shades = StatusInk.text(for: status)
            let dark = ColorProbe.RGB(bytes: 62, 52, 42), light = ColorProbe.RGB(bytes: 224, 206, 204)
            func contrast(_ shade: NSColor, _ appearance: NSAppearance.Name, _ row: ColorProbe.RGB) throws -> Double {
                ColorProbe.contrast(try ColorProbe.resolve(shade, in: appearance), row)
            }

            XCTAssertGreaterThanOrEqual(try contrast(shades.strongDark, .darkAqua, dark), try contrast(shades.dark, .darkAqua, dark), "\(status)")
            XCTAssertGreaterThanOrEqual(try contrast(shades.strongDark, .darkAqua, dark), 6, "\(status)")
            XCTAssertGreaterThan(try contrast(shades.strongLight, .aqua, light), try contrast(shades.light, .aqua, light), "\(status)")
            XCTAssertGreaterThanOrEqual(try contrast(shades.strongLight, .aqua, light), 7, "\(status)")
        }
    }

    // The system's own orange has a shade for each appearance, and Increase Contrast turns it brown. This one is the same in all of them.
    @MainActor
    func testTheOrangeOfARowIsTheOneOfItsBadgeAndNeverChanges() throws {
        for status in [AccountStatus.partlyExhausted, .nearLimit, .runsOutEarly] {
            for color in [StatusInk.tint(for: status), status.badgeFill] {
                for appearance in [NSAppearance.Name.darkAqua, .aqua] {
                    let shown = try ColorProbe.resolve(NSColor(color), in: appearance)
                    XCTAssertEqual(shown.red, 1, accuracy: 0.01, "\(status) \(appearance.rawValue)")
                    XCTAssertEqual(shown.green, 0.56, accuracy: 0.01, "\(status) \(appearance.rawValue)")
                    XCTAssertEqual(shown.blue, 0.17, accuracy: 0.01, "\(status) \(appearance.rawValue)")
                }
            }
        }
    }
}

// Reads a color the way the panel draws it, which is resolved in one appearance and as sRGB.
enum ColorProbe {
    struct RGB {
        let red: Double
        let green: Double
        let blue: Double

        init(red: Double, green: Double, blue: Double) {
            self.red = red
            self.green = green
            self.blue = blue
        }

        init(bytes red: Double, _ green: Double, _ blue: Double) {
            self.init(red: red / 255, green: green / 255, blue: blue / 255)
        }

        var luminance: Double {
            func linear(_ value: Double) -> Double {
                value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
        }

        var saturation: Double {
            let high = max(red, green, blue)
            return high == 0 ? 0 : (high - min(red, green, blue)) / high
        }

        // In degrees from 0 up to 360. Nil for a gray, which has no hue.
        var hue: Double? {
            let high = max(red, green, blue)
            let spread = high - min(red, green, blue)
            guard spread > 0 else { return nil }
            let sector: Double
            switch high {
            case red: sector = ((green - blue) / spread).truncatingRemainder(dividingBy: 6)
            case green: sector = (blue - red) / spread + 2
            default: sector = (red - green) / spread + 4
            }
            let degrees = sector * 60
            return degrees < 0 ? degrees + 360 : degrees
        }
    }

    static func resolve(_ color: NSColor, in name: NSAppearance.Name) throws -> RGB {
        let srgb = try srgb(color, in: name)
        return RGB(red: Double(srgb.redComponent), green: Double(srgb.greenComponent), blue: Double(srgb.blueComponent))
    }

    // A color that may let some of an opaque one through, as the panel shows it.
    static func lay(_ color: NSColor, opacity: Double = 1, over base: RGB, in name: NSAppearance.Name) throws -> RGB {
        let top = try resolve(color, in: name)
        let alpha = Double(try srgb(color, in: name).alphaComponent) * opacity
        return RGB(
            red: top.red * alpha + base.red * (1 - alpha), green: top.green * alpha + base.green * (1 - alpha), blue: top.blue * alpha + base.blue * (1 - alpha)
        )
    }

    private static func srgb(_ color: NSColor, in name: NSAppearance.Name) throws -> NSColor {
        let appearance = try XCTUnwrap(NSAppearance(named: name))
        var resolved: NSColor?
        appearance.performAsCurrentDrawingAppearance { resolved = color.usingColorSpace(.sRGB) }
        return try XCTUnwrap(resolved)
    }

    static func contrast(_ first: RGB, _ second: RGB) -> Double {
        (max(first.luminance, second.luminance) + 0.05) / (min(first.luminance, second.luminance) + 0.05)
    }
}
