import SwiftUI

// The second line of a page's header. While something is wrong it is a button that opens the card with what that is.
struct HeaderStatusLine: View {
    // The line, and shorter ones for a page with less room beside its buttons.
    let lines: [String]
    let spoken: String
    let refresh: UsageRefreshStatus
    let notices: [PanelMessage]
    @Binding var showsNotices: Bool

    var body: some View {
        if notices.isEmpty {
            line.foregroundStyle(.secondary).accessibilityLabel(spoken)
        } else {
            Button { showsNotices.toggle() } label: {
                HStack(spacing: 4) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 10, weight: .semibold))
                    line
                    Image(systemName: showsNotices ? "chevron.up" : "chevron.down")
                        .font(.system(size: 8, weight: .bold))
                }
                .foregroundStyle(StatusInk.color(for: .nearLimit))
            }
            .buttonStyle(StatusLineStyle())
            .help(showsNotices ? "Hide Notices (esc)" : "Show Notices")
            .accessibilityLabel("\(spoken), \(Self.count(of: notices.count))")
            .accessibilityValue(showsNotices ? "expanded" : "collapsed")
            .accessibilityHint(showsNotices ? "Hides what is wrong" : "Shows what is wrong")
            .accessibilityIdentifier("quotablet.notices")
        }
    }

    private var line: some View {
        ViewThatFits(in: .horizontal) {
            ForEach(Self.wordings(lines, refresh: refresh, notices: notices), id: \.self) { Text($0) }
        }
        .font(.system(size: 11, weight: .medium))
        .monospacedDigit()
        .lineLimit(1)
    }

    // What the line can say, the most first. The first one that fits shows. The count says that there is something to open, so the rest of the line gets
    // shorter before the count goes. Only a tool that did not answer needs none, because the line itself says that its refresh failed.
    static func wordings(_ lines: [String], refresh: UsageRefreshStatus, notices: [PanelMessage]) -> [String] {
        let isNamed = refresh == .failed && notices.count == 1 && [.tool(.omp), .tool(.antigravity)].contains(notices[0].id)
        return (notices.isEmpty || isNamed ? [] : lines.map { "\($0) · \(count(of: notices.count))" }) + lines
    }

    private static func count(of notices: Int) -> String { "\(notices) \(notices == 1 ? "notice" : "notices")" }
}

// Its plate reaches past the text on every side, so the text keeps its place under the title.
private struct StatusLineStyle: ButtonStyle {
    private static let side: CGFloat = 5
    private static let above: CGFloat = 2
    private static let below: CGFloat = 3

    func makeBody(configuration: Configuration) -> some View {
        AnsweringPlate(configuration: configuration, shape: RoundedRectangle(cornerRadius: 6, style: .continuous)) { label in
            label.padding(EdgeInsets(top: Self.above, leading: Self.side, bottom: Self.below, trailing: Self.side))
        }
        .padding(EdgeInsets(top: -Self.above, leading: -Self.side, bottom: -Self.below, trailing: -Self.side))
    }
}

private struct IsUnderNotices: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    // The notice card lies over the page.
    var isUnderNotices: Bool {
        get { self[IsUnderNotices.self] }
        set { self[IsUnderNotices.self] = newValue }
    }
}

extension View {
    // What a page shows below its header. Under the notice card it stays in sight, and no click, key or voice reaches it. The header stays in reach,
    // because its line closes the card, and so does every button there that changes the page. `isHidden` keeps it from speech for another reason, such as a page that lies over it.
    func belowHeader(isHidden: Bool = false) -> some View {
        modifier(BelowHeader(isHidden: isHidden))
    }
}

private struct BelowHeader: ViewModifier {
    let isHidden: Bool
    @Environment(\.isUnderNotices) private var isUnderNotices

    func body(content: Content) -> some View {
        content
            .disabled(isUnderNotices)
            // A container of its own, so the flag stops here and does not undo the views inside that hide themselves.
            .accessibilityElement(children: .contain)
            .accessibilityHidden(isHidden || isUnderNotices)
    }
}

// What needs the user, over the page and never above it, so nothing under it moves. A click beside it closes it.
struct NoticeCard: View {
    private static let padding: CGFloat = 12
    private static let symbolWidth: CGFloat = 16
    private static let symbolGap: CGFloat = 8

    let notices: [PanelMessage]
    let isRefreshing: Bool
    let perform: (PanelAction) -> Void
    let dismiss: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack(alignment: .top) {
            Rectangle()
                .fill(.black.opacity(0.25))
                .contentShape(Rectangle())
                .onTapGesture(perform: dismiss)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 11) {
                ForEach(notices) { notice in
                    if notice.id != notices.first?.id {
                        Divider().opacity(0.65).padding(.leading, Self.symbolWidth + Self.symbolGap)
                    }
                    row(notice)
                }
            }
            .padding(Self.padding)
            .panelCard()
            // One of several can go away while the card is open.
            .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: notices.map(\.id))
            .padding(.horizontal, 12)
            // High enough to cover the badge of a page's first petal, which stands out of its flower.
            .padding(.top, 4)
            .accessibilityElement(children: .contain)
            .accessibilityAction(.escape, dismiss)
            .accessibilityIdentifier("quotablet.notice-card")
        }
    }

    private func row(_ notice: PanelMessage) -> some View {
        HStack(alignment: .top, spacing: Self.symbolGap) {
            if let symbol = notice.symbol {
                Image(systemName: symbol)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(StatusInk.color(for: .nearLimit))
                    .frame(width: Self.symbolWidth)
                    .padding(.top, 1)
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 7) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(notice.title)
                        .font(.system(size: 12, weight: .semibold))
                    Text(notice.detail)
                        .font(.system(size: 11))
                        .foregroundStyle(Color.primary.opacity(0.8))
                }
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityElement(children: .combine)
                if !notice.actions.isEmpty {
                    HStack(spacing: 6) {
                        ForEach(notice.actions, id: \.self) { action in
                            MessageButton(action: action, isRefreshing: isRefreshing, style: QuietCapsuleStyle(height: 22, fontSize: 11), perform: perform)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

// What stands in place of the accounts while there are none: what is missing, and what to do about it.
struct EmptyPage: View {
    // Hung from the header and not centered, so the title keeps its place when one message follows another. It stands a little above the middle, because the
    // longest message reaches far below its title.
    private static let top: CGFloat = 190

    let message: PanelMessage
    let isRefreshing: Bool
    let perform: (PanelAction) -> Void

    var body: some View {
        VStack(spacing: 18) {
            VStack(spacing: 6) {
                Group {
                    if let symbol = message.symbol {
                        Image(systemName: symbol)
                            .font(.system(size: 26))
                            .foregroundStyle(.secondary)
                    } else {
                        ProgressView()
                    }
                }
                // As high as the spinner, whatever the symbol.
                .frame(height: 32)
                .padding(.bottom, 4)
                .accessibilityHidden(true)
                Text(message.title)
                    .font(.system(size: 15, weight: .semibold, design: .rounded))
                Text(message.detail)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    // Narrow, so that two sentences break between them and no line is left with a word or two.
                    .frame(maxWidth: 250)
            }
            .accessibilityElement(children: .combine)
            if !message.actions.isEmpty {
                // Two to a row. Three would reach from one edge to the other.
                VStack(spacing: 8) {
                    buttons(message.actions.prefix(2))
                    buttons(message.actions.dropFirst(2))
                }
            }
        }
        .padding(.top, Self.top)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("quotablet.empty-page")
    }

    @ViewBuilder
    private func buttons(_ actions: ArraySlice<PanelAction>) -> some View {
        if !actions.isEmpty {
            HStack(spacing: 8) {
                ForEach(actions, id: \.self) { MessageButton(action: $0, isRefreshing: isRefreshing, perform: perform) }
            }
        }
    }
}

// What the user can do about a message. Copying a command shows nowhere else, so its button says for a moment that it is done.
private struct MessageButton: View {
    let action: PanelAction
    let isRefreshing: Bool
    var style = QuietCapsuleStyle()
    let perform: (PanelAction) -> Void
    @State private var hasCopied = false

    var body: some View {
        Button {
            perform(action)
            if case .copy = action { hasCopied = true }
        } label: {
            Text(action.title)
                .opacity(hasCopied ? 0 : 1)
                .overlay { if hasCopied { Label("Copied", systemImage: "checkmark") } }
        }
        .buttonStyle(style)
        // The refresh under way asks already.
        .disabled(isRefreshing && action.isRefresh)
        .accessibilityLabel(hasCopied ? "Copied" : action.spokenTitle)
        .task(id: hasCopied) {
            guard hasCopied else { return }
            try? await Task.sleep(for: .seconds(2))
            hasCopied = false
        }
    }
}
