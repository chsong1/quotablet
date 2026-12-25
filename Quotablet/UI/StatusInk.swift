import AppKit
import SwiftUI

// The colors that mean a status, wherever one shows.
enum StatusInk {
    struct Shades {
        let dark: NSColor
        let light: NSColor
        // Under Increase Contrast.
        let strongDark: NSColor
        let strongLight: NSColor

        var color: NSColor {
            NSColor(name: nil) { appearance in
                // Increase Contrast has appearances of its own. A match that leaves them out falls back to the plain ones.
                switch appearance.bestMatch(from: [.aqua, .darkAqua, .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua]) {
                case .darkAqua?: dark
                case .accessibilityHighContrastDarkAqua?: strongDark
                case .accessibilityHighContrastAqua?: strongLight
                default: light
                }
            }
        }
    }

    // Plain system colors measured about 1.7:1 (orange, green) and 2.7:1 (red) as text on the light panel, so text, symbols and figures take their own
    // shade in each appearance. The panel lets a little of what lies behind it through, so the shades hold over a black window and over a white one.
    static func text(for status: AccountStatus) -> Shades {
        switch status {
        case .exhausted:
            Shades(dark: ink(1.0, 0.66, 0.62), light: ink(0.62, 0.07, 0.06), strongDark: ink(1.0, 0.70, 0.66), strongLight: ink(0.44, 0.0, 0.02))
        case .partlyExhausted, .nearLimit, .runsOutEarly:
            Shades(dark: ink(1.0, 0.68, 0.35), light: ink(0.52, 0.24, 0.0), strongDark: ink(1.0, 0.75, 0.42), strongLight: ink(0.36, 0.15, 0.0))
        case .ok:
            Shades(dark: .systemGreen, light: ink(0.04, 0.37, 0.13), strongDark: .systemGreen, strongLight: ink(0.01, 0.25, 0.08))
        }
    }

    static func nsColor(for status: AccountStatus) -> NSColor {
        text(for: status).color
    }

    static func color(for status: AccountStatus) -> Color {
        Color(nsColor: nsColor(for: status))
    }

    // A bar needs 3:1 against its row and not the 4.5:1 of text, so its shades can stay apart. A healthy one has no color, so only trouble has.
    static func bar(for status: AccountStatus) -> Color {
        let text = text(for: status)
        let shades: Shades
        switch status {
        case .ok: return Color.primary.opacity(0.55)
        case .exhausted: shades = Shades(dark: ink(1.0, 0.44, 0.40), light: ink(0.77, 0.16, 0.11), strongDark: text.strongDark, strongLight: text.light)
        case .partlyExhausted, .nearLimit, .runsOutEarly:
            shades = Shades(dark: .systemOrange, light: ink(0.68, 0.31, 0.0), strongDark: text.strongDark, strongLight: text.light)
        }
        return Color(nsColor: shades.color)
    }

    // The system's orange, held fixed. Under Increase Contrast the system's own turns brown: near black cannot be read on it, and a row tinted with it
    // looks like a red one.
    static let orange = Color(red: 1.0, green: 0.56, blue: 0.17)

    // Container fills and strokes tint with the plain color.
    static func tint(for status: AccountStatus) -> Color {
        switch status {
        case .exhausted: Color(nsColor: .systemRed)
        case .partlyExhausted, .nearLimit, .runsOutEarly: orange
        case .ok: Color(nsColor: .systemGreen)
        }
    }

    private static func ink(_ red: CGFloat, _ green: CGFloat, _ blue: CGFloat) -> NSColor {
        NSColor(srgbRed: red, green: green, blue: blue, alpha: 1)
    }
}

extension AccountStatus {
    // One shape for what ran out and another for what still works, so a badge or a glyph never rests on its color alone.
    var symbol: String {
        self == .exhausted ? "xmark.octagon.fill" : "exclamationmark.triangle.fill"
    }

    // A tip badge is too small for the outlined symbols, so it takes a bare glyph.
    var tipSymbol: String {
        self == .exhausted ? "xmark" : "exclamationmark"
    }

    // Fixed, like the ink on it.
    var badgeFill: Color {
        self == .exhausted ? Color(red: 0.80, green: 0.13, blue: 0.12) : StatusInk.orange
    }

    var badgeInk: Color {
        self == .exhausted ? .white : PetalLook.inkOnColor
    }
}
