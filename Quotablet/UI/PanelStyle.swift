import AppKit
import SwiftUI

// What every page of the panel measures the same.
enum PanelMetrics {
    static let size = CGSize(width: 420, height: 600)
    // What stays clear at the panel's sides.
    static let inset: CGFloat = 18
    static let contentWidth = size.width - 2 * inset
    // The header is one line on every page, with Refresh and More at the same place on each.
    static let headerHeight: CGFloat = 48
    static let headerButton: CGFloat = 30
    static let headerButtonSpacing: CGFloat = 2
    // How far Back and More reach into the margin, so that their symbols and not their plates stand on it.
    static let backOverhang: CGFloat = 11
    static let moreOverhang: CGFloat = 7.5
}

extension View {
    // Lays out a page's header line, which ends with More on every page and starts with Back on a provider's.
    func panelHeader(startsWithBack: Bool = false) -> some View {
        padding(.leading, PanelMetrics.inset - (startsWithBack ? PanelMetrics.backOverhang : 0))
            .padding(.trailing, PanelMetrics.inset - PanelMetrics.moreOverhang)
            .frame(height: PanelMetrics.headerHeight)
    }

    // A card that stands over the page, such as the one that asks about a saved reset.
    func panelCard() -> some View {
        modifier(PanelCard())
    }
}

// What scrolls in the panel. It reaches to the panel's edge, where the scroll bar has the margin to itself, so what it holds keeps its width when the bar
// always shows.
struct PanelScroll<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        ScrollView {
            content
                .frame(width: PanelMetrics.contentWidth)
                .padding(.leading, PanelMetrics.inset)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background { FocusFollower() }
        }
        .scrollBounceBehavior(.basedOnSize)
    }
}

// Scrolls what gets the keyboard focus into sight, which SwiftUI does in a form and not in a scroll view.
private struct FocusFollower: NSViewRepresentable {
    func makeNSView(context: Context) -> Follower { Follower() }
    func updateNSView(_ view: Follower, context: Context) {}

    final class Follower: NSView {
        // How far a focus ring and the end of the list reach past what has the focus.
        private static let margin: CGFloat = 10
        private var observation: NSKeyValueObservation?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observation = window?.observe(\.firstResponder) { [weak self] _, _ in
                // A window changes it on the main thread alone.
                MainActor.assumeIsolated { self?.follow() }
            }
        }

        private func follow() {
            guard let focused = window?.firstResponder as? NSView, let scroll = enclosingScrollView, focused.enclosingScrollView === scroll else { return }
            focused.scrollToVisible(focused.bounds.insetBy(dx: 0, dy: -Self.margin))
        }
    }
}

extension NSApplication {
    // Makes the next Tab go on from what has the keyboard focus. A window still knows the buttons of a page or a card that has just closed, and it would start
    // over at the header.
    func refreshKeyViewLoop() {
        for window in windows where window.isKeyWindow { window.recalculateKeyViewLoop() }
    }
}

private struct PanelCard: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        content.background {
            shape.fill(.background)
                // A shadow hardly shows in the dark, so there a card is lighter than what it covers.
                .overlay(shape.fill(Color.white.opacity(colorScheme == .dark ? 0.08 : 0)))
                .overlay(shape.strokeBorder(Color.primary.opacity(0.12), lineWidth: 1))
                // On the plate alone. On the whole card the text would throw one too, onto the plate.
                .shadow(color: .black.opacity(0.3), radius: 18, y: 8)
        }
    }
}

// What a button of the panel does under the pointer: a quiet plate for the pointer, a darker one for the press, and a faint label while disabled.
struct AnsweringPlate<Plate: Shape, Label: View>: View {
    let configuration: ButtonStyleConfiguration
    let shape: Plate
    @ViewBuilder let label: (ButtonStyleConfiguration.Label) -> Label
    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovered = false

    var body: some View {
        label(configuration.label)
            .overlay(shape.fill(Color.primary.opacity(!isEnabled ? 0 : configuration.isPressed ? 0.16 : isHovered ? 0.08 : 0)))
            .opacity(isEnabled ? 1 : 0.4)
            .contentShape([.interaction, .focusEffect], shape)
            .answersHover($isHovered)
    }
}

extension View {
    // Follows the pointer. A panel that closes under it never hears that it left.
    func answersHover(_ isHovered: Binding<Bool>) -> some View {
        onHover { isHovered.wrappedValue = $0 }
            .onDisappear { isHovered.wrappedValue = false }
            .animation(.easeOut(duration: 0.12), value: isHovered.wrappedValue)
    }
}

// A flower, which is a picture that can be pressed. It gives way a little and does not fade, because the provider's logo in its middle is never altered. The
// system's plain style would fade it too, even while a page or a card lies over it.
struct PictureButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.scaleEffect(configuration.isPressed ? 0.96 : 1)
    }
}

// A bare symbol in a page's header.
struct PanelIconStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        AnsweringPlate(configuration: configuration, shape: RoundedRectangle(cornerRadius: 8, style: .continuous)) { label in
            label
                .font(.system(size: 13, weight: .semibold))
                .frame(width: PanelMetrics.headerButton, height: PanelMetrics.headerButton)
        }
    }
}

// A small capsule button for an action inside the panel's content. A tint makes it the action to take, and without one it stays quiet.
struct QuietCapsuleStyle: ButtonStyle {
    var height: CGFloat = 26
    var fontSize: CGFloat = 11.5
    var tint: Color?

    func makeBody(configuration: Configuration) -> some View {
        AnsweringPlate(configuration: configuration, shape: Capsule()) { label in
            label
                .font(.system(size: fontSize, weight: .semibold))
                .foregroundStyle(tint == nil ? Color.primary : PetalLook.inkOnColor)
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, height * 0.42)
                .frame(height: height)
                .background(Capsule().fill(tint ?? Color.primary.opacity(0.11)))
        }
    }
}

// A symbol in a page's header, with a name for speech and a tooltip that also names its key.
struct HeaderButton: View {
    let symbol: String
    let label: String
    let help: String
    let action: () -> Void

    var body: some View {
        Button(action: action) { Image(systemName: symbol) }
            .buttonStyle(PanelIconStyle())
            .accessibilityLabel(label)
            .help(help)
            // The tooltip would be read as a hint, and it only repeats the label.
            .accessibilityHint("")
    }
}
