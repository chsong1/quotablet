import SwiftUI

// Stands over the panel while the user decides about a saved reset. It is part of the panel and no window of its own, because the panel closes when
// another window takes the focus. Return never confirms it, because a used reset cannot be taken back.
struct ResetCard: View {
    let stage: ResetStage
    let now: Date
    let confirm: () -> Void
    let dismiss: () -> Void

    private var isSpending: Bool {
        if case .spending = stage { true } else { false }
    }

    var body: some View {
        ZStack {
            Rectangle()
                .fill(.black.opacity(0.42))
                .contentShape(Rectangle())
                .onTapGesture(perform: dismiss)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 12) {
                content
                buttons
            }
            .padding(18)
            .frame(width: 320, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(.background))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color.primary.opacity(0.12), lineWidth: 1))
            .shadow(color: .black.opacity(0.3), radius: 18, y: 8)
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
            Text("Use a saved reset on \(request.accountName)?")
                .font(.system(size: 15, weight: .semibold, design: .rounded))
                .accessibilityAddTraits(.isHeader)
            VStack(alignment: .leading, spacing: 5) {
                ForEach(offer.explanation(clearsAt: request.clearsAt, now: now), id: \.self) { Text($0) }
            }
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        case .spending(let request):
            progress("Resetting \(request.accountName)…")
        case .finished(_, let message, let didReset):
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: didReset ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(StatusInk.color(for: didReset ? .ok : .nearLimit))
                Text(message)
                    .font(.system(size: 13, weight: .medium))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func progress(_ text: String) -> some View {
        HStack(spacing: 9) {
            ProgressView().controlSize(.small)
            Text(text).font(.system(size: 13, weight: .medium))
        }
    }

    @ViewBuilder
    private var buttons: some View {
        if !isSpending {
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                Button(isFinished ? "Done" : "Cancel", action: dismiss)
                    .buttonStyle(QuietCapsuleStyle(height: 28, fontSize: 12.5))
                    .keyboardShortcut(.cancelAction)
                if case .offered(let request, _) = stage {
                    Button("Use Reset", action: confirm)
                        .buttonStyle(QuietCapsuleStyle(height: 28, fontSize: 12.5, tint: ProviderTone.tone(for: request.provider).solid))
                        .accessibilityIdentifier("quotablet.reset-confirm")
                }
            }
        }
    }

    private var isFinished: Bool {
        if case .finished = stage { true } else { false }
    }
}
