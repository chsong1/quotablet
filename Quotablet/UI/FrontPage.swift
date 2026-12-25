import AppKit
import SwiftUI

// What the front page can do besides answering.
struct FrontPageActions {
    // Shows a provider's page.
    let open: (String) -> Void
    // Opens a provider's sign-in, or asks whether the one in the terminal is done.
    let signIn: (String) -> Void
    let showsInMenuBar: (String) -> Binding<Bool>
}

// The front page under its header: the answer, the providers, and the week. It stays under the open page, so the emblem that opened grows out of its
// place and shrinks back into it.
struct FrontPage: View {
    let details: [ProviderDetail]
    let logos: ProviderLogoCatalog
    let now: Date
    let route: PanelRoute
    // The providers whose sign-in is open in a terminal.
    let pendingSignIns: Set<String>
    // Pairs the logos and the tints with the provider page's. Nil under Reduce Motion, which cross-fades instead.
    let namespace: Namespace.ID?
    let actions: FrontPageActions

    // The provider with the keyboard focus. Only with Keyboard navigation on does a button take it.
    @FocusState private var focusedProvider: String?

    var body: some View {
        let columns = EmblemGrid.columns(forProviderCount: details.count)
        let schedule = ResetSchedule(details, now: now)
        VStack(spacing: 0) {
            AnswerBar(
                answer: ReadyAnswer(details, now: now),
                now: now,
                signedOut: details.filter { $0.usage.disconnectedCount > 0 }.map(\.usage.provider),
                pendingSignIns: pendingSignIns,
                signIn: actions.signIn
            )
            .padding(.top, 14)
            .frontPageOnly(route)
            if let columns {
                ProviderEmblems(
                    details: details, columns: columns, logos: logos, now: now, route: route, pendingSignIns: pendingSignIns, focus: $focusedProvider,
                    namespace: namespace, actions: actions
                )
                .padding(.top, 14)
                .padding(.bottom, 12)
            } else {
                ProviderList(
                    details: details, logos: logos, now: now, route: route, pendingSignIns: pendingSignIns, focus: $focusedProvider, namespace: namespace,
                    actions: actions
                )
            }
            // Three rows of flowers need the whole height, and so does the list.
            if let columns, details.count <= columns * 2, !schedule.marks.isEmpty {
                ResetScheduleStrip(schedule: schedule, logos: logos, now: now)
                    .padding(.horizontal, PanelMetrics.inset)
                    .padding(.bottom, 10)
                    .frontPageOnly(route)
            }
        }
        // The keyboard focus must not stay under a page. It returns to the provider that the page was about.
        .onChange(of: route) { left, entered in
            guard entered == .flower, case .provider(let id) = left else {
                focusedProvider = nil
                return
            }
            NSApplication.shared.refreshKeyViewLoop()
            focusedProvider = id
        }
    }
}

// The answer the panel opens on: how many accounts can work now, and what happens next. A sign-in that is waiting stands beside it.
private struct AnswerBar: View {
    let answer: ReadyAnswer
    let now: Date
    // Providers with an account that was signed out.
    let signedOut: [String]
    let pendingSignIns: Set<String>
    let signIn: (String) -> Void

    var body: some View {
        // The answer comes first, so the button leaves out the provider's name before the line under the answer would lose its end. The provider's own badge
        // says who is meant. An answer about old data is a long one itself.
        ViewThatFits(in: .horizontal) {
            bar(namesProvider: answer.staleSince == nil)
            bar(namesProvider: false)
        }
        .padding(.horizontal, PanelMetrics.inset)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("quotablet.answer")
    }

    private func bar(namesProvider: Bool) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                let headline = answer.headline(now: now)
                let nothing = signedOut.isEmpty ? "No usage data" : "Sign in to see usage"
                Text(headline?.text ?? nothing)
                    .font(.system(size: 20, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    // Beside a sign-in button a long answer shrinks a little before it would lose its end.
                    .lineLimit(1)
                    .allowsTightening(true)
                    .minimumScaleFactor(0.8)
                    // It can shrink, so only the line below decides what fits.
                    .frame(minWidth: 0, idealWidth: 0, maxWidth: .infinity, alignment: .leading)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityLabel(headline?.spoken ?? nothing)
                if let line = answer.line(now: now) {
                    // The end of the line is the part to lose.
                    ViewThatFits(in: .horizontal) {
                        text(of: line, tail: line.tail)
                        text(of: line, tail: "")
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityAddTraits(.isStaticText)
                    .accessibilityLabel(line.spoken)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            signInButton(namesProvider: namesProvider)
        }
    }

    private func text(of line: ReadyAnswer.Line, tail: String) -> some View {
        (Text(line.lead).foregroundStyle(.secondary)
            + Text(line.time).fontWeight(.semibold)
            + Text(tail).foregroundStyle(.secondary))
            .font(.system(size: 12))
            .monospacedDigit()
            .lineLimit(1)
    }

    @ViewBuilder
    private func signInButton(namesProvider: Bool) -> some View {
        if signedOut.count == 1 {
            let isPending = pendingSignIns.contains(signedOut[0])
            let title = SignInButton.title(for: signedOut[0], isPending: isPending)
            // Some names are too long beside any answer.
            ViewThatFits(in: .horizontal) {
                if namesProvider {
                    Button { signIn(signedOut[0]) } label: { label(title) }
                }
                Button { signIn(signedOut[0]) } label: { label(SignInButton.title(isPending: isPending)) }
            }
            .buttonStyle(QuietCapsuleStyle())
            .accessibilityLabel(title)
            .help(SignInButton.help(isPending: isPending))
            .accessibilityHint("")
            .accessibilityIdentifier("quotablet.sign-in")
        } else if !signedOut.isEmpty {
            Menu {
                ForEach(signedOut, id: \.self) { provider in
                    let name = ProviderRegistry.displayName(for: provider)
                    Button(pendingSignIns.contains(provider) ? "Check \(name)" : "\(name)…") { signIn(provider) }
                }
            } label: {
                label("Sign In")
            }
            .menuStyle(.button)
            .buttonStyle(QuietCapsuleStyle())
            .fixedSize()
            .help("Opens a sign-in in a terminal window.")
            .accessibilityHint("")
            .accessibilityIdentifier("quotablet.sign-in")
        }
    }

    private func label(_ text: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: "person.crop.circle.badge.exclamationmark")
                .foregroundStyle(StatusInk.color(for: .exhausted))
                .accessibilityHidden(true)
            Text(text)
        }
    }
}

// The coming week with a column for each day. A logo stands on the day an account's main limit resets. Today's logos also say how long that takes, and
// so do accounts that are out, on any day.
private struct ResetScheduleStrip: View {
    // What the days after today say about the accounts that come back then. The day itself already tells roughly when.
    private enum ReturnTimes: CaseIterable {
        // Such as "1d 2h".
        case whole
        // Such as "1d".
        case rough
        case none
    }

    private static let rowHeight: CGFloat = 18
    private static let markSize: CGFloat = 14
    private static let logoMaxWidth: CGFloat = 19
    // Keeps what one day says apart from the next day.
    private static let gap: CGFloat = 5
    // The most number discs that fit a day beside a count.
    private static let maximumDiscs = 2

    let schedule: ResetSchedule
    let logos: ProviderLogoCatalog
    let now: Date
    @Environment(\.accessibilityDifferentiateWithoutColor) private var withoutColor

    var body: some View {
        let days = schedule.days(from: now)
        VStack(alignment: .leading, spacing: 5) {
            Text("Resets this week")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
            // A week in which many accounts come back says less about each.
            ViewThatFits(in: .horizontal) {
                ForEach(ReturnTimes.allCases, id: \.self) { week(days, times: $0) }
            }
            // However full the week is, it never pushes the page past the panel.
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isStaticText)
        .accessibilityLabel("Resets this week: \(schedule.spokenSummary(now: now))")
        .accessibilityIdentifier("quotablet.reset-schedule")
    }

    // Two rows for several providers, so the strip keeps its height from one refresh to the next, and a third in a crowded week. The marks of a single
    // provider rarely need more than one.
    private func rowCount(of days: [ResetSchedule.Day]) -> Int {
        let least = Set(schedule.marks.map(\.provider)).count > 1 ? 2 : 1
        return min(max(days.map(\.entries.count).max() ?? 0, least), 3)
    }

    private func week(_ days: [ResetSchedule.Day], times: ReturnTimes) -> some View {
        let rows = rowCount(of: days)
        return HStack(alignment: .bottom, spacing: 3) {
            ForEach(days, id: \.start) { day in
                // A day takes the width that its times need, and the others share the rest.
                column(day, isToday: day.start <= now, rows: rows, times: times).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func column(_ day: ResetSchedule.Day, isToday: Bool, rows: Int, times: ReturnTimes) -> some View {
        // When a day has more providers than rows, its last row holds all that are left as bare logos.
        let lined = day.entries.count > rows ? rows - 1 : rows
        return VStack(alignment: .leading, spacing: 3) {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(day.entries.prefix(lined).enumerated()), id: \.offset) { _, entry in
                    content(entry, time: time(of: entry, isToday: isToday, times: times)).frame(height: Self.rowHeight)
                }
                if day.entries.count > rows {
                    HStack(spacing: 3) {
                        ForEach(Array(day.entries.dropFirst(lined).enumerated()), id: \.offset) { _, entry in logo(of: entry) }
                    }
                    .frame(height: Self.rowHeight)
                }
            }
            .fixedSize()
            .padding(.trailing, Self.gap)
            .frame(height: CGFloat(rows) * Self.rowHeight, alignment: .bottomLeading)
            Capsule()
                .fill(Color.primary.opacity(isToday ? 0.55 : 0.2))
                .frame(height: 2)
            Text(isToday ? "Today" : day.start.formatted(.dateTime.weekday(.abbreviated).locale(UsageFormatting.locale)))
                .font(.system(size: 10, weight: isToday ? .semibold : .medium))
                .foregroundStyle(isToday ? Color.primary : Color.secondary)
                .fixedSize()
                .padding(.trailing, Self.gap)
        }
        .contentShape(Rectangle())
        .help(help(for: day))
    }

    // How long until the first of an entry's marks. Nil for a plain reset on a later day, which the day says well enough.
    private func time(of entry: ResetSchedule.Entry, isToday: Bool, times: ReturnTimes) -> String? {
        guard isToday || (entry.isReturn && times != .none), let date = entry.marks.first?.at else { return nil }
        return isToday || times == .whole ? ProviderOutlook.compact(to: date, now: now) : UsageFormatting.roughSpan(date.timeIntervalSince(now))
    }

    // Whose mark it is, the first time when it says something, and how many accounts there are, such as "27m +2" today and "×2" on another day.
    private func content(_ entry: ResetSchedule.Entry, time: String?) -> some View {
        let numbers = schedule.showsNumbers ? discs(of: entry, hasTime: time != nil) : []
        let rest = entry.count - max(numbers.count, 1)
        // For people who cannot tell the inks apart, the symbol of an account that is out says what red says.
        let needsSymbol = withoutColor && entry.isReturn && (time != nil || (numbers.isEmpty && rest > 0))
        return HStack(spacing: 3) {
            if numbers.isEmpty {
                logo(of: entry)
            } else {
                HStack(spacing: 1) {
                    ForEach(numbers, id: \.self) { NumberDisc(number: $0, provider: entry.provider, size: Self.markSize) }
                }
            }
            if needsSymbol {
                Image(systemName: AccountStatus.exhausted.symbol)
                    .font(.system(size: 8.5, weight: .bold))
                    .foregroundStyle(StatusInk.color(for: .exhausted))
            }
            if let time {
                Text(time)
                    .font(.system(size: 11, weight: entry.isReturn ? .bold : .medium).monospacedDigit())
                    .foregroundStyle(entry.isReturn ? StatusInk.color(for: .exhausted) : Color.secondary)
            }
            if rest > 0 {
                // Without a time beside it, the count takes over the ink of a return.
                Text(time == nil && numbers.isEmpty ? "\(needsSymbol ? "" : "×")\(entry.count)" : "+\(rest)")
                    .font(.system(size: 10, weight: .semibold).monospacedDigit())
                    .foregroundStyle(entry.isReturn && time == nil ? StatusInk.color(for: .exhausted) : Color.secondary)
            }
        }
    }

    // A time belongs to the accounts it stands beside, so only the first ones share it.
    private func discs(of entry: ResetSchedule.Entry, hasTime: Bool) -> [Int] {
        let numbers = hasTime ? entry.marks[0].numbers : entry.marks.flatMap(\.numbers)
        return Array(numbers.prefix(Self.maximumDiscs))
    }

    private func logo(of entry: ResetSchedule.Entry) -> some View {
        ProviderMark(provider: entry.provider, logos: logos, height: Self.markSize, maxWidth: Self.logoMaxWidth)
    }

    // A line for each mark, such as "Claude 1: Sat 9:30 AM".
    private func help(for day: ResetSchedule.Day) -> String {
        day.entries.flatMap(\.marks)
            .map { "\($0.name): \($0.at.formatted(.dateTime.weekday(.abbreviated).hour().minute().locale(UsageFormatting.locale)))" }
            .joined(separator: "\n")
    }
}

// An account's number in its provider's color, where a logo would say nothing new.
private struct NumberDisc: View {
    let number: Int
    let provider: String
    let size: CGFloat

    var body: some View {
        Text("\(number)")
            .font(.system(size: size * 0.64, weight: .heavy, design: .rounded))
            .monospacedDigit()
            .lineLimit(1)
            .minimumScaleFactor(0.7)
            .foregroundStyle(PetalLook.inkOnColor)
            .frame(width: size, height: size)
            .background(Circle().fill(ProviderTone.tone(for: provider).solid))
    }
}
