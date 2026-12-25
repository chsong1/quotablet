import SwiftUI

// Stands over the panel while the user decides about a saved reset. It is part of the panel and no window of its own, because the panel closes when
// another window takes the focus. Return never confirms it, because a used reset cannot be taken back.
struct ResetCard: View {
    // The stages with little to say share this height, so the card changes its size only for the offer.
    private static let minimumHeight: CGFloat = 125
    private static let padding: CGFloat = 18
    private static let spacing: CGFloat = 12
    private static let buttonHeight: CGFloat = 28

    let stage: ResetStage
    let now: Date
    // The look at the account that the card can ask for first is under way.
    let isRefreshing: Bool
    let confirm: () -> Void
    let refresh: () -> Void
    let dismiss: () -> Void

    // A reset under way can no longer be called off.
    private var hasButtons: Bool {
        if case .spending = stage { false } else { true }
    }

    var body: some View {
        ZStack {
            Rectangle()
                .fill(.black.opacity(0.42))
                .contentShape(Rectangle())
                .onTapGesture(perform: dismiss)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Self.spacing) {
                VStack(alignment: .leading, spacing: Self.spacing) { content }
                    .frame(
                        minHeight: Self.minimumHeight - 2 * Self.padding - (hasButtons ? Self.spacing + Self.buttonHeight : 0), alignment: .top
                    )
                if hasButtons { buttons }
            }
            .padding(Self.padding)
            .frame(width: 344, alignment: .leading)
            .panelCard()
        }
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
        .accessibilityIdentifier("quotablet.reset-card")
    }

    @ViewBuilder
    private var content: some View {
        switch stage {
        case .looking(let request):
            progress("Looking for a saved reset on \(request.accountName)…")
        case .offered(let request, let offer):
            Text(request.question)
                .font(.system(size: 15, weight: .semibold, design: .rounded))
                .accessibilityAddTraits(.isHeader)
            VStack(alignment: .leading, spacing: 5) {
                ForEach(offer.explanation(clearsAt: request.clearsAt, now: now), id: \.self) { Text($0) }
            }
            .font(.system(size: 12))
            .foregroundStyle(Color.primary.opacity(0.8))
            .fixedSize(horizontal: false, vertical: true)
            Text(SavedResetOffer.warning)
                .font(.system(size: 12, weight: .medium))
        case .spending(let request):
            progress("Resetting \(request.accountName)…")
            Text("This can take up to 2 minutes and cannot be stopped. You can close the panel; the answer waits here.")
                .font(.system(size: 12))
                .foregroundStyle(Color.primary.opacity(0.8))
                .fixedSize(horizontal: false, vertical: true)
        case .finished(_, let message, let isBack):
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: isBack ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(StatusInk.color(for: isBack ? .ok : .nearLimit))
                    .accessibilityHidden(true)
                Text(message)
                    .font(.system(size: 13, weight: .medium))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func progress(_ text: String) -> some View {
        HStack(spacing: 9) {
            ProgressView().controlSize(.small).accessibilityHidden(true)
            Text(text).font(.system(size: 13, weight: .medium))
        }
    }

    private var buttons: some View {
        HStack(spacing: 8) {
            Spacer(minLength: 0)
            button(isFinished ? "Done" : "Cancel", action: dismiss)
                .keyboardShortcut(.cancelAction)
            if case .offered(let request, _) = stage {
                // Past the reset time the account is likely back, so a look comes before a spend.
                let isDue = request.clearsAt.map { $0 <= now } ?? false
                let tint = ProviderTone.tone(for: request.provider).solid
                if isDue { button(isRefreshing ? "Refreshing…" : "Refresh", tint: tint, action: refresh).disabled(isRefreshing) }
                button("Use Reset", tint: isDue ? nil : tint, action: confirm)
                    .accessibilityIdentifier("quotablet.reset-confirm")
            }
        }
    }

    private var isFinished: Bool {
        if case .finished = stage { true } else { false }
    }

    private func button(_ title: String, tint: Color? = nil, action: @escaping () -> Void) -> some View {
        Button(title, action: action).buttonStyle(QuietCapsuleStyle(height: Self.buttonHeight, fontSize: 12.5, tint: tint))
    }
}
