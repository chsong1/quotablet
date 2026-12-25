import SwiftUI

// Names the pairs of views that grow or travel between the front page and a provider's page.
enum PanelHero {
    // The provider's logo, from the middle of its emblem to the page's header.
    static func logo(_ provider: String) -> String { "logo.\(provider)" }
    // The provider's emblem or row, which the page's tint grows out of.
    static func tint(_ provider: String) -> String { "tint.\(provider)" }
}

// How the front page and a provider's page change places. The flower, the page's color and the logo take the whole time to grow into each other,
// so the panel never goes empty. The text of one page leaves before the text of the other arrives, so no frame shows both.
enum PageChange {
    private static let out = 0.12
    private static let into = 0.23
    static let travel = Animation.easeInOut(duration: out + into)

    static func text(showing: Bool) -> Animation {
        showing ? .easeOut(duration: into).delay(out) : .easeOut(duration: out)
    }

    // The provider's page comes in with its color and logo, and holds its own text back. It goes as one, as fast as text does.
    static var page: AnyTransition {
        .asymmetric(insertion: .opacity, removal: .opacity.animation(text(showing: false)))
    }
}

// ⌘1 to ⌘9 open the providers in their fixed order.
enum ProviderKey {
    // Nil for the providers after the ninth.
    static func digit(at index: Int) -> Character? {
        index < 9 ? Character("\(index + 1)") : nil
    }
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

    // Fades as a page's text does while the pages change places.
    func pageText(_ shows: Bool) -> some View {
        animation(PageChange.text(showing: shows)) { $0.opacity(shows ? 1 : 0) }
    }

    // A part of the front page. It stays in place under a provider's page, where nothing sees, clicks or reads it and no key reaches it.
    func frontPageOnly(_ route: PanelRoute) -> some View {
        pageText(route == .flower)
            .disabled(route != .flower)
            .allowsHitTesting(route == .flower)
            .accessibilityHidden(route != .flower)
    }
}
