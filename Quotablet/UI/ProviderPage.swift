import AppKit
import SwiftUI

private enum PageMetrics {
    static let headWidth: CGFloat = 46
    static let rowPadding: CGFloat = 8
    static let rowRadius: CGFloat = 8
    static let cardPadding: CGFloat = 12
    static let cardRadius: CGFloat = 10
    // As wide as "99%", so the times of one column stand under each other. A full window reads "Out".
    static let figureWidth: CGFloat = 27
    static let chip: CGFloat = 24
    // The badge of an account whose email domain has a logo keeps the 24 pt footprint of the plain number. The mark is centered on a full-size
    // white plate with equal space on every side; the number's disc hangs off the lower right corner so it covers as little of the mark as it can.
    static let chipRing: CGFloat = 1.25
    static let chipMark: CGFloat = 14
    static let chipDisc: CGFloat = 13
    static let chipDiscOverhang: CGFloat = 3
    static let chipDiscDigits: CGFloat = 9
    // As wide as "resets in 23h 59m", so the percents of a card stand under each other.
    static let phraseWidth: CGFloat = 98
    static let productName: CGFloat = 96

    // Three accounts leave room for a larger flower. Five accounts with three windows each still need the height for their rows.
    static func flowerDiameter(accountCount: Int) -> CGFloat {
        accountCount <= FlowerLayout.petalRange.lowerBound ? 188 : 172
    }
}

private extension View {
    // An account that needs attention sits in a tinted container with a stroke. One that is fine stays neutral, so it does not compete.
    func statusCard(_ status: AccountStatus, radius: CGFloat) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        let tint = StatusInk.tint(for: status)
        let isNeutral = status == .ok
        return background(shape.fill(isNeutral ? Color.primary.opacity(0.05) : tint.opacity(0.12)))
            .overlay(shape.strokeBorder(isNeutral ? Color.clear : tint.opacity(0.35), lineWidth: 1))
    }

    // A row speaks as one element that stands behind it. What the row draws is hidden from speech, and its button stays an element of its own, so Voice
    // Control can name it and the keyboard focus has something to land on. SwiftUI would sort the smaller button ahead of its row, so `turn` says when
    // the row speaks, counted down to 1, and its button follows it.
    func spokenRow(_ label: String, identifier: String, turn: Int) -> some View {
        background {
            Color.clear
                .accessibilityElement()
                .accessibilityAddTraits(.isStaticText)
                .accessibilityLabel(label)
                .accessibilityIdentifier(identifier)
                .accessibilitySortPriority(Double(turn) + 0.5)
        }
    }
}

// How the rows stand their windows in columns, all of one width, so each window stands under its head. The whole page changes at once, so the bars of
// a row stay on one line.
struct WindowColumns: Equatable {
    let names: [String]
    // The times stand under the percents and not beside them.
    let isStacked: Bool
    // Too narrow for a time such as "23h 12m", also under its percent.
    var isNarrow: Bool { names.count > 5 }

    // `showsSymbols` puts the symbol of its status before a percent, which takes the room of a column.
    init(_ names: [String], showsSymbols: Bool) {
        self.names = names
        isStacked = names.count > (showsSymbols ? 2 : 3)
    }

    // A time stands closer to its own percent than to the next window's.
    var spacing: CGFloat { isStacked ? 8 : 14 }
}

// What a provider's page can do besides showing its accounts.
struct ProviderActions {
    let back: () -> Void
    // Closes the notice card, which lies over the page, before a button in the header changes what is under it.
    let uncover: () -> Void
    // Shows or hides the account names for the session. The page is the only place they show.
    let toggleAccountLabels: () -> Void
    // Opens the provider's sign-in, or asks whether the one in the terminal is done.
    let signIn: () -> Void
    let requestReset: (AccountDetail) -> Void
    // Nil for a provider that OMP keeps no record of.
    let loadHistory: (() -> Void)?
}

// One provider's accounts, over the whole front page.
struct ProviderPage<Subtitle: View, Controls: View>: View {
    let detail: ProviderDetail
    // The shades of the provider's emblem on the front page. The flat one tints this page and every account's chip.
    let tone: ProviderTone
    let logos: ProviderLogoCatalog
    let now: Date
    // False while the account names are hidden and each account goes by its number.
    let showsAccountLabels: Bool
    // A sign-in to this provider is open in a terminal.
    let isSigningIn: Bool
    let history: HistoryState?
    let actions: ProviderActions
    // Pairs the logo and the tint with the front page's. Nil under Reduce Motion, which cross-fades instead.
    let namespace: Namespace.ID?
    // The page took the place of another one, so its text has nothing to wait for.
    let startsWithText: Bool
    // The line under the provider's name, and the buttons that end the header of every page. Both are the panel's.
    @ViewBuilder let subtitle: Subtitle
    @ViewBuilder let controls: Controls

    @Environment(\.accessibilityDifferentiateWithoutColor) private var withoutColor
    @State private var showsTrend = false
    // A week holds one reset of a weekly limit, and a month shows the habit.
    @State private var trendRange = TrendRange.month
    // False until the front page's text has made room.
    @State private var hasRoomForText = false

    private var provider: String { detail.usage.provider }
    // One or two accounts have the page to themselves, so each window gets lines of its own and the trend fits under them.
    private var usesCards: Bool { detail.accounts.count < FlowerLayout.petalRange.lowerBound }
    private var hasTrend: Bool { actions.loadHistory != nil && !detail.accounts.isEmpty }
    private var columns: WindowColumns { WindowColumns(detail.windowColumns, showsSymbols: withoutColor) }
    private var showsPageText: Bool { hasRoomForText || startsWithText }

    var body: some View {
        ZStack {
            Rectangle()
                .fill(tone.solid.opacity(0.10))
                .paired(PanelHero.tint(provider), in: namespace)
            VStack(spacing: 0) {
                header
                // Where the front page's is. What scrolls ends at it.
                Divider().opacity(0.65).pageText(showsPageText)
                content.pageText(showsPageText).belowHeader()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .onAppear { hasRoomForText = true }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("quotablet.provider-page")
    }

    private var header: some View {
        HStack(spacing: 8) {
            HeaderButton(symbol: "chevron.left", label: "Back to providers", help: "Back to Providers (esc)", action: actions.back)
                .accessibilityIdentifier("quotablet.provider-back")
                .pageText(showsPageText)
            ProviderMark(provider: provider, logos: logos, height: 22, maxWidth: 44)
                .paired(PanelHero.logo(provider), in: namespace)
            VStack(alignment: .leading, spacing: 0) {
                Text(ProviderRegistry.displayName(for: provider))
                    .font(.system(size: 16, weight: .semibold, design: .rounded))
                    .lineLimit(1)
                    // A provider that Quotablet does not know goes by its id, which can be long.
                    .minimumScaleFactor(0.8)
                    .accessibilityAddTraits(.isHeader)
                subtitle
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .pageText(showsPageText)
            HStack(spacing: PanelMetrics.headerButtonSpacing) {
                if hasTrend, !usesCards {
                    HeaderButton(
                        symbol: showsTrend ? "list.bullet" : "chart.xyaxis.line",
                        label: showsTrend ? "Show current usage" : "Show usage over time",
                        help: showsTrend ? "Show Current Usage (⌘T)" : "Show Usage over Time (⌘T)"
                    ) {
                        actions.uncover()
                        showsTrend.toggle()
                    }
                    .keyboardShortcut("t", modifiers: .command)
                    .accessibilityIdentifier("quotablet.trend-toggle")
                }
                HeaderButton(
                    symbol: showsAccountLabels ? "eye.slash" : "eye",
                    label: showsAccountLabels ? "Hide account names" : "Show account names",
                    help: showsAccountLabels ? "Hide Account Names (⇧⌘P)" : "Show Account Names (⇧⌘P)"
                ) {
                    actions.uncover()
                    actions.toggleAccountLabels()
                }
                .keyboardShortcut("p", modifiers: [.command, .shift])
                .accessibilityIdentifier("quotablet.identifier-toggle")
                controls
            }
            .pageText(showsPageText)
        }
        .panelHeader(startsWithBack: true)
    }

    @ViewBuilder
    private var content: some View {
        if usesCards {
            PanelScroll {
                VStack(spacing: 10) {
                    rows
                    if hasTrend { trend.padding(.top, 8) }
                }
                .padding(.top, 12)
                .padding(.bottom, 8)
            }
        } else if showsTrend, hasTrend {
            PanelScroll { trend.padding(.top, 12).padding(.bottom, 8) }
        } else {
            VStack(spacing: 6) {
                overview
                table
            }
            // The badge of the flower's first petal is centered on its tip, so half of it stands past the flower. The header stays clear of it.
            .padding(.top, 12)
            .padding(.bottom, 8)
        }
    }

    // The flower with the page's two answers beside it. Too many accounts for a flower leave the answers a line of their own.
    @ViewBuilder
    private var overview: some View {
        let answers = detail.answers(now: now)
        let hasFlower = FlowerLayout.forItemCount(detail.accounts.count) == .flower
        let stack = hasFlower ? AnyLayout(VStackLayout(alignment: .leading, spacing: 14)) : AnyLayout(HStackLayout(alignment: .top, spacing: 12))
        if hasFlower || !answers.isEmpty {
            HStack(spacing: 16) {
                if hasFlower { flower }
                if !answers.isEmpty {
                    stack {
                        ForEach(answers, id: \.title) { AnswerItem(answer: $0, color: tone.solid, showsName: showsAccountLabels) }
                    }
                }
            }
            .frame(width: PanelMetrics.contentWidth)
            // Under the flower only the badge of a petal that points straight down needs room, and that takes an even number of petals.
            .padding(.bottom, hasFlower && !detail.accounts.count.isMultiple(of: 2) ? 0 : 4)
        }
    }

    // A petal for each account, with its used share and number on it, around how many of them are ready.
    private var flower: some View {
        let diameter = PageMetrics.flowerDiameter(accountCount: detail.accounts.count)
        return PetalFlower(petals: detail.accounts.map(Petal.init), tone: tone, diameter: diameter, showsFigures: true) {
            let readiness = detail.usage.readiness
            if readiness.known > 0 {
                VStack(spacing: -1) {
                    Text("\(readiness.ready)/\(readiness.known)")
                        .font(.system(size: 17, weight: .bold, design: .rounded))
                        .monospacedDigit()
                    Text("ready")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .accessibilityHidden(true)
    }

    // The accounts under one heading for each window.
    private var table: some View {
        VStack(spacing: 3) {
            HStack(spacing: columns.spacing) {
                Text("Account")
                    .frame(width: PageMetrics.headWidth, alignment: .leading)
                ForEach(columns.names, id: \.self) { name in
                    Text(name)
                        .lineLimit(1)
                        .help(name)
                        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                }
            }
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, PageMetrics.rowPadding)
            .frame(width: PanelMetrics.contentWidth)
            .accessibilityHidden(true)
            PanelScroll {
                VStack(spacing: 4) { rows }
            }
        }
    }

    private var rows: some View {
        let rows = detail.rows
        return ForEach(Array(rows.enumerated()), id: \.element.id) { place, row in
            let turn = rows.count - place
            switch row {
            case .account(let account) where usesCards:
                AccountCard(
                    account: account, color: tone.solid, label: account.label(revealing: showsAccountLabels), company: badgeCompany(of: account), now: now,
                    turn: turn, requestReset: { actions.requestReset(account) }
                )
            case .account(let account):
                AccountRow(
                    account: account, color: tone.solid, columns: columns, label: account.label(revealing: showsAccountLabels),
                    showsLabel: showsAccountLabels, company: badgeCompany(of: account), now: now, turn: turn,
                    requestReset: { actions.requestReset(account) }
                )
            case .problem(let problem):
                ProblemRow(
                    detail: problem, label: problem.label(revealing: showsAccountLabels), isCard: usesCards, isSigningIn: isSigningIn, now: now, turn: turn,
                    signIn: actions.signIn
                )
            }
        }
    }

    // The company whose logo the account's badge wears. Nil while names are hidden, and nil when the app has no logo file for the company,
    // so the badge falls back to its number and the label never names a logo that the badge does not show.
    private func badgeCompany(of account: AccountDetail) -> AccountCompany? {
        guard
            let company = account.badgeCompany(revealingIdentifiers: showsAccountLabels),
            CompanyLogos.logo(for: company) != nil
        else { return nil }
        return company
    }

    private var trend: some View {
        let lines = TrendLine.lines(for: detail, in: history?.history, range: trendRange, now: now) { $0.label(revealing: showsAccountLabels) }
        return TrendSection(
            lines: lines,
            state: history,
            range: $trendRange,
            tone: tone,
            now: now,
            fillsPage: !usesCards,
            missing: TrendLine.missing(from: lines, for: detail),
            hasLimits: detail.accounts.contains { !$0.windows.isEmpty },
            load: actions.loadHistory ?? {}
        )
    }
}

// The account with the most room now, or the next one to come back or to reset.
private struct AnswerItem: View {
    let answer: PageAnswer
    let color: Color
    let showsName: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(answer.title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
            HStack(spacing: 8) {
                AccountChip(number: answer.account.number, company: nil, color: color, isStale: answer.account.isStale)
                VStack(alignment: .leading, spacing: 1) {
                    Text(answer.value)
                        .font(.system(size: 15, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(answer.isReturn ? StatusInk.color(for: .exhausted) : Color.primary)
                    AccountName(text: answer.account.label(revealing: showsName), size: 10)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isStaticText)
        .accessibilityLabel(answer.spoken)
    }
}

// An account's name on one line. The start of an email and its end tell accounts apart, so a long one loses its middle, and the tooltip has all of it.
private struct AccountName: View {
    let text: String
    let size: CGFloat
    var weight = Font.Weight.regular

    var body: some View {
        Text(text)
            .font(.system(size: size, weight: weight))
            .lineLimit(1)
            .truncationMode(.middle)
            .help(text)
    }
}

// The account's number in the provider's color, so a row finds its petal by number. An account whose email domain has a logo wears the
// logo instead: the mark on a white plate ringed in the petal's color, and the number in a small disc of that color on the plate's corner.
// The badge keeps the footprint of the plain one. The mark is drawn as its file provides it, so the petal's color and staleness touch only
// the ring and the disc.
struct AccountChip: View {
    let number: Int
    // Nil for the plain number. The page passes a company only while names are shown, because a logo names where the account's email lives or who
    // employs its user.
    let company: AccountCompany?
    let color: Color
    let isStale: Bool

    var body: some View {
        if let company, let logo = CompanyLogos.logo(for: company) {
            companyBadge(logo)
        } else {
            plainBadge
        }
    }

    private var plainBadge: some View {
        Text("\(number)")
            .font(.system(size: 12, weight: .heavy, design: .rounded))
            .monospacedDigit()
            .foregroundStyle(isStale ? Color.primary : PetalLook.inkOnColor)
            .frame(width: PageMetrics.chip, height: PageMetrics.chip)
            .background { ChipFill(color: color, isStale: isStale) }
    }

    private func companyBadge(_ logo: ProviderLogo) -> some View {
        let mark = LogoFit.size(aspectRatio: logo.aspectRatio, height: PageMetrics.chipMark, maxWidth: PageMetrics.chipMark)
        return ChipFill(color: color, isStale: isStale)
            .frame(width: PageMetrics.chip, height: PageMetrics.chip)
            .overlay {
                Circle()
                    .fill(Color.white)
                    .padding(PageMetrics.chipRing)
                    .overlay {
                        Image(nsImage: logo.artwork(height: mark.height))
                            .renderingMode(.original)
                            .resizable()
                            .frame(width: mark.width, height: mark.height)
                    }
            }
            .overlay(alignment: .bottomTrailing) {
                Text("\(number)")
                    .font(.system(size: PageMetrics.chipDiscDigits, weight: .heavy, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(PetalLook.inkOnColor)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                    .frame(width: PageMetrics.chipDisc, height: PageMetrics.chipDisc)
                    .background {
                        // The disc rests on the plate and on the bare panel, so a stale fill needs a white base to show its stripes over.
                        if isStale { Circle().fill(Color.white) }
                        ChipFill(color: color, isStale: isStale)
                    }
                    .offset(x: PageMetrics.chipDiscOverhang, y: PageMetrics.chipDiscOverhang)
            }
    }
}

// How a chip is filled with its petal's color. A stale account's chip is a pale track under dimmed stripes, as its petal and its bars are.
private struct ChipFill: View {
    let color: Color
    let isStale: Bool

    var body: some View {
        if isStale {
            ZStack {
                Circle().fill(color.opacity(PetalLook.trackOpacity))
                Circle().fill(color)
                    .saturation(PetalLook.staleSaturation)
                    .opacity(PetalLook.staleOpacity)
                    .mask { Hatching().stroke(lineWidth: PetalLook.stripeThickness) }
            }
        } else {
            Circle().fill(color)
        }
    }
}

private struct StatusGlyph: View {
    let status: AccountStatus

    var body: some View {
        if status != .ok {
            Image(systemName: status.symbol)
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(StatusInk.color(for: status))
                .help(status.label ?? "")
        }
    }
}

// How old a stale account's figures are, such as "2h 5m old". The stripes on its bars say that they are.
private struct DataAge: View {
    let account: AccountDetail
    let now: Date

    var body: some View {
        if let age = account.dataAge(now: now) {
            HStack(spacing: 3) {
                Image(systemName: "clock")
                    .font(.system(size: 8.5, weight: .semibold))
                Text(age.compact)
                    .font(.system(size: 10, weight: .medium))
                    .monospacedDigit()
            }
            .foregroundStyle(.secondary)
            .fixedSize()
        }
    }
}

// The window that will leave the account waiting longest, such as "7d runs out in 1d 6h".
private struct ShortageText: View {
    let account: AccountDetail
    let now: Date
    var size: CGFloat = 10

    var body: some View {
        if let text = account.shortageText(now: now), let shortfall = account.shortage?.pace?.shortfall {
            Text(text)
                .font(.system(size: size, weight: .semibold))
                .foregroundStyle(StatusInk.color(for: .runsOutEarly))
                .monospacedDigit()
                .lineLimit(1)
                .fixedSize()
                .help("\(UsageFormatting.span(shortfall).compact) before its reset. An estimate from the average rate since the window began.")
        }
    }
}

// An account's saved resets in words, or a way to use one while the account is out. The arrow stays with the times, so it has one meaning.
private struct ResetControls: View {
    let account: AccountDetail
    let now: Date
    let turn: Int
    let requestReset: () -> Void
    @Environment(\.isEnabled) private var isEnabled
    @FocusState private var isFocused: Bool
    // Whether the button had the keyboard focus when it opened the card.
    @State private var hadFocus = false

    var body: some View {
        if let count = account.resetCredits?.available {
            Group {
                if account.canUseReset {
                    Button(count == 1 ? "Use Saved Reset…" : "Use 1 of \(count) Resets…") {
                        hadFocus = isFocused
                        requestReset()
                    }
                    .buttonStyle(QuietCapsuleStyle(height: 22, fontSize: 10.5))
                    .focused($isFocused)
                    // The page is disabled for as long as the card is over it. Then the focus returns, as it does after a page closes.
                    .onChange(of: isEnabled) { _, isEnabled in
                        guard isEnabled, hadFocus else { return }
                        hadFocus = false
                        NSApplication.shared.refreshKeyViewLoop()
                        isFocused = true
                    }
                    .accessibilitySortPriority(Double(turn))
                    .accessibilityIdentifier("quotablet.use-reset.\(account.number)")
                } else {
                    Text(UsageFormatting.savedResets(count))
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary)
                        .fixedSize()
                        .accessibilityHidden(true)
                }
            }
            .help(account.resetCreditsPhrase(now: now) ?? "")
        }
    }
}

// The account's number in gray and not in the provider's color, because the account has no petal and no figure. The gray is fixed, like the ink on it.
private struct ProblemChip: View {
    let number: Int

    var body: some View {
        Text("\(number)")
            .font(.system(size: 12, weight: .heavy, design: .rounded))
            .monospacedDigit()
            .foregroundStyle(PetalLook.inkOnColor)
            .frame(width: PageMetrics.chip, height: PageMetrics.chip)
            .background(Circle().fill(Color(white: 0.6)))
    }
}

// An account OMP lists without a report. It has no windows and no bar, only what is wrong and what to do about it.
private struct ProblemRow: View {
    let detail: ProblemDetail
    let label: String
    // The page's other accounts have cards, so this one takes their margins.
    let isCard: Bool
    let isSigningIn: Bool
    let now: Date
    let turn: Int
    let signIn: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            Group {
                ProblemChip(number: detail.number)
                VStack(alignment: .leading, spacing: 2) {
                    AccountName(text: label, size: 12, weight: .semibold)
                    ForEach(detail.lines(now: now), id: \.self) { line in
                        Text(line)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .help(line)
                    }
                }
            }
            .accessibilityHidden(true)
            Spacer(minLength: 4)
            if detail.problem.kind == .disconnected {
                Button(SignInButton.title(isPending: isSigningIn), action: signIn)
                    .buttonStyle(QuietCapsuleStyle(height: 24, fontSize: 11.5))
                    .help(SignInButton.help(isPending: isSigningIn))
                    .accessibilitySortPriority(Double(turn))
                    .accessibilityIdentifier("quotablet.sign-in.\(detail.number)")
            }
        }
        .padding(.horizontal, isCard ? PageMetrics.cardPadding : PageMetrics.rowPadding)
        .padding(.vertical, isCard ? 9 : 5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .statusCard(.ok, radius: isCard ? PageMetrics.cardRadius : PageMetrics.rowRadius)
        .spokenRow(detail.accessibilityLabel(label: label, now: now), identifier: "quotablet.problem-row.\(detail.number)", turn: turn)
    }
}

// A window's percent, or "Out", in the ink of its status. For people who cannot tell the inks apart the symbol of the status stands before it.
private struct WindowFigure: View {
    let text: String
    let status: AccountStatus
    let size: CGFloat
    @Environment(\.accessibilityDifferentiateWithoutColor) private var withoutColor

    var body: some View {
        HStack(spacing: 3) {
            if withoutColor, status != .ok {
                Image(systemName: status.symbol)
                    .font(.system(size: size - 2.5, weight: .bold))
            }
            Text(text)
                .font(.system(size: size, weight: .bold, design: .rounded))
                .monospacedDigit()
        }
        .foregroundStyle(status == .ok ? Color.primary : StatusInk.color(for: status))
        .fixedSize()
    }
}

// The time until a window resets. The arrow says that it is one, where there is no room for words.
private struct CountdownTag: View {
    let text: String
    let ink: Color

    var body: some View {
        HStack(spacing: 2) {
            Image(systemName: "arrow.counterclockwise")
                .font(.system(size: 8, weight: .bold))
            Text(text)
                .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                .monospacedDigit()
        }
        .foregroundStyle(ink)
        .lineLimit(1)
        .fixedSize()
    }
}

// Stands in place of the windows of an account whose report holds none.
private struct EmptyHint: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct AccountRow: View {
    let account: AccountDetail
    let color: Color
    let columns: WindowColumns
    let label: String
    let showsLabel: Bool
    // Nil for the plain number. The page passes a company only while names are shown.
    let company: AccountCompany?
    let now: Date
    let turn: Int
    let requestReset: () -> Void

    private var hasNameLine: Bool { showsLabel || account.isStale || account.shortageText(now: now) != nil || account.resetCredits != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if hasNameLine {
                HStack(spacing: 6) {
                    Group {
                        AccountName(text: label, size: 10)
                            .foregroundStyle(.secondary)
                        DataAge(account: account, now: now)
                        Spacer(minLength: 0)
                        ShortageText(account: account, now: now)
                    }
                    .accessibilityHidden(true)
                    ResetControls(account: account, now: now, turn: turn, requestReset: requestReset)
                }
            }
            HStack(spacing: columns.spacing) {
                HStack(spacing: 4) {
                    AccountChip(number: account.number, company: company, color: color, isStale: account.isStale)
                    StatusGlyph(status: account.status)
                }
                .frame(width: PageMetrics.headWidth, alignment: .leading)
                if let hint = account.emptyHint {
                    EmptyHint(text: hint)
                } else {
                    ForEach(columns.names, id: \.self) { name in
                        if let window = account.windows.first(where: { $0.name.short == name }) {
                            WindowCell(window: window, isStale: account.isStale, columns: columns, now: now)
                        } else {
                            Color.clear.frame(maxWidth: .infinity, maxHeight: 1)
                        }
                    }
                }
            }
            .accessibilityHidden(true)
            if let summary = account.productUsageSummary {
                Text("\(AccountDetail.productUsageTitle) · \(AccountDetail.productUsageSource) · \(summary)")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, PageMetrics.rowPadding)
        .padding(.vertical, 5)
        .statusCard(account.status, radius: PageMetrics.rowRadius)
        .spokenRow(
            account.accessibilityLabel(accountLabel: label, now: now, company: company), identifier: "quotablet.account-row.\(account.number)", turn: turn
        )
    }
}

private struct WindowCell: View {
    let window: WindowEntry
    let isStale: Bool
    let columns: WindowColumns
    let now: Date

    var body: some View {
        let reading = window.reading(now: now)
        let time = columns.isNarrow ? reading.briefTime : reading.time
        VStack(alignment: .leading, spacing: 4) {
            let line = columns.isStacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 0)) : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 6))
            line {
                WindowFigure(text: reading.figure, status: window.status, size: 11.5)
                    .frame(minWidth: PageMetrics.figureWidth, alignment: .leading)
                // A window without a time keeps the place of one, so the percents of a row stand on one line and so do its bars.
                CountdownTag(text: time ?? " ", ink: window.timeInk)
                    .opacity(time == nil ? 0 : 1)
            }
            WindowBar(window: window, height: 4, isStale: isStale)
        }
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .help(window.tooltip(now: now))
    }
}

private struct WindowBar: View {
    let window: WindowEntry
    let height: CGFloat
    let isStale: Bool

    var body: some View {
        ThinBar(
            used: window.usedFraction, color: StatusInk.bar(for: window.status), height: height, isStale: isStale, elapsedShare: window.shownElapsedShare
        )
    }
}

private struct AccountCard: View {
    let account: AccountDetail
    let color: Color
    let label: String
    // Nil for the plain number. The page passes a company only while names are shown.
    let company: AccountCompany?
    let now: Date
    let turn: Int
    let requestReset: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Group {
                    AccountChip(number: account.number, company: company, color: color, isStale: account.isStale)
                    AccountName(text: label, size: 13, weight: .semibold)
                        // Beside a button the name shrinks a little before it is cut.
                        .minimumScaleFactor(0.85)
                    StatusGlyph(status: account.status)
                }
                .accessibilityHidden(true)
                Spacer(minLength: 0)
                ResetControls(account: account, now: now, turn: turn, requestReset: requestReset)
            }
            Group {
                // Beside the name these would cut it short.
                DataAge(account: account, now: now)
                ShortageText(account: account, now: now, size: 11)
                if let hint = account.emptyHint {
                    EmptyHint(text: hint)
                } else {
                    VStack(spacing: 13) {
                        ForEach(Array(account.windows.enumerated()), id: \.offset) { _, window in
                            WindowLine(window: window, isStale: account.isStale, now: now)
                        }
                        if !account.productUsage.isEmpty {
                            ProductUsageBlock(entries: account.productUsage, isStale: account.isStale)
                        }
                    }
                }
            }
            .accessibilityHidden(true)
        }
        .padding(PageMetrics.cardPadding)
        .statusCard(account.status, radius: PageMetrics.cardRadius)
        .spokenRow(
            account.accessibilityLabel(accountLabel: label, now: now, company: company), identifier: "quotablet.account-row.\(account.number)", turn: turn
        )
    }
}

// A window's name, figure and time in words over a bar as wide as its card.
private struct WindowLine: View {
    let window: WindowEntry
    let isStale: Bool
    let now: Date

    var body: some View {
        let reading = window.reading(now: now)
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(window.name.short)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                Spacer(minLength: 8)
                WindowFigure(text: reading.figure, status: window.status, size: 13)
                Text(reading.phrase ?? "")
                    .font(.system(size: 11, weight: .medium, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(window.timeInk)
                    .fixedSize()
                    .frame(width: PageMetrics.phraseWidth, alignment: .trailing)
            }
            WindowBar(window: window, height: 6, isStale: isStale)
            if let money = window.money {
                // The percent above is the same quota's share, and the two are never added.
                Text(money.text())
                    .font(.system(size: 11))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .contentShape(Rectangle())
        .help(window.tooltip(now: now))
    }
}

private extension WindowEntry {
    var status: AccountStatus { AccountStatus(topUrgency: urgency) }
    var timeInk: Color { isOut ? StatusInk.color(for: .exhausted) : .secondary }

    // A window that ran out has nothing left to pace, so its bar has no tick.
    var shownElapsedShare: Double? { isOut ? nil : pace?.elapsedShare }

    // What the figures and the bar mean, such as "91% used, resets in 1d 18h. The tick marks even use so far." A row has no room for the money of a
    // quota in dollars, so it stands here.
    func tooltip(now: Date) -> String {
        let reading = reading(now: now)
        let used = isOut ? reading.figure : usedFraction == nil ? "Usage unknown" : "\(reading.figure) used"
        return [used, money?.text(), reading.phrase].compactMap { $0 }.joined(separator: ", ") + (shownElapsedShare == nil ? "" : ". The tick marks even use so far.")
    }
}

// What each product has used of the shared pool, as OMP reports it. It sits under the account's windows in smaller, quieter type with a rule down
// its side, so it reads as a breakdown and not as limits of its own. A product has a used percent and nothing more: no remaining amount, no reset time.
private struct ProductUsageBlock: View {
    let entries: [ProductUsageEntry]
    let isStale: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text(AccountDetail.productUsageTitle)
                    .font(.system(size: 11, weight: .semibold))
                Text(AccountDetail.productUsageSource)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }
            ForEach(Array(entries.enumerated()), id: \.offset) { _, entry in
                HStack(spacing: 10) {
                    Text(entry.name)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(width: PageMetrics.productName, alignment: .leading)
                    ThinBar(used: entry.usedFraction, color: StatusInk.bar(for: .ok), height: 3, isStale: isStale)
                    Text(UsageFormatting.usedPercent(entry.usedFraction))
                        .font(.system(size: 11, weight: .medium, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .frame(width: 36, alignment: .trailing)
                }
            }
        }
        .padding(.leading, 12)
        .overlay(alignment: .leading) {
            Capsule()
                .fill(Color.primary.opacity(0.18))
                .frame(width: 2)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
