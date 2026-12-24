import AppKit
import SwiftUI

// The answer the panel opens on: how many accounts can work now, and what happens next. A sign-in that is waiting stands beside it.
struct AnswerBar: View {
    let answer: ReadyAnswer
    let now: Date
    // Providers with an account that was signed out.
    let signedOut: [String]
    let signIn: (String) -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(answer.readiness.phrase ?? (signedOut.isEmpty ? "No usage data" : "Sign in to see usage"))
                    .font(.system(size: 18, weight: .semibold, design: .rounded))
                    .accessibilityAddTraits(.isHeader)
                if let line = answer.line(now: now) {
                    (Text(line.lead).foregroundStyle(.secondary)
                        + Text(line.time).fontWeight(.semibold)
                        + Text(line.tail).foregroundStyle(.secondary))
                        .font(.system(size: 12))
                        .monospacedDigit()
                        .lineLimit(1)
                        .accessibilityLabel(line.spoken)
                }
            }
            Spacer(minLength: 0)
            signInButton
        }
        .padding(.horizontal, 18)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("quotablet.answer")
    }

    @ViewBuilder
    private var signInButton: some View {
        if signedOut.count == 1 {
            Button { signIn(signedOut[0]) } label: {
                label("Sign in to \(ProviderRegistry.displayName(for: signedOut[0]))…")
            }
            .buttonStyle(QuietCapsuleStyle())
            .help("Opens the sign-in in a terminal window.")
        } else if !signedOut.isEmpty {
            Menu {
                ForEach(signedOut, id: \.self) { provider in
                    Button("\(ProviderRegistry.displayName(for: provider))…") { signIn(provider) }
                }
            } label: {
                label("Sign in")
            }
            .menuStyle(.button)
            .buttonStyle(QuietCapsuleStyle())
            .fixedSize()
            .help("Opens a sign-in in a terminal window.")
        }
    }

    private func label(_ text: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: "person.crop.circle.badge.exclamationmark")
                .foregroundStyle(StatusInk.color(for: .exhausted))
            Text(text)
        }
    }
}

// A small capsule button for an action inside the panel's content. A tint makes it the action to take, and without one it stays quiet.
struct QuietCapsuleStyle: ButtonStyle {
    var height: CGFloat = 26
    var fontSize: CGFloat = 11.5
    var tint: Color?

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: fontSize, weight: .semibold))
            .foregroundStyle(tint == nil ? Color.primary : PetalLook.inkOnColor)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, height * 0.42)
            .frame(height: height)
            .background(Capsule().fill(tint ?? Color.primary.opacity(0.11)))
            .overlay(Capsule().fill(Color.primary.opacity(configuration.isPressed ? 0.14 : 0)))
            .contentShape(Capsule())
    }
}

// The next seven days on one line. A logo stands where an account's main limit resets, and one with a time beside it is an account that is out until then.
struct ResetScheduleStrip: View {
    private static let laneHeight: CGFloat = 19
    // Two lanes always, so the strip keeps its height from one refresh to the next, and a third in a crowded week.
    private static let lanes = 2...3
    private static let gap: CGFloat = 5
    private static let logoSize: CGFloat = 14
    private static let logoMaxWidth: CGFloat = 19
    private static let labelHeight: CGFloat = 16
    private static let labelFont = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .bold)

    let schedule: ResetSchedule
    let logos: ProviderLogoCatalog
    let now: Date
    let width: CGFloat
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("Resets this week")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
            let lanes = places.map { $0.lane + 1 }.max() ?? 0
            strip(places, laneCount: max(lanes, Self.lanes.lowerBound))
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Resets this week: \(schedule.spokenSummary(now: now))")
        .accessibilityIdentifier("quotablet.reset-schedule")
    }

    // Where each mark goes. One near the end of the week moves left so that all of it shows.
    private var places: [ResetSchedule.Place] {
        let widths = schedule.marks.map(width(of:))
        return ResetSchedule.places(
            positions: zip(schedule.marks, widths).map { mark, size in Double(min(x(of: mark.at), max(width - size, 0))) },
            widths: widths.map(Double.init),
            gap: Self.gap,
            lanes: Self.lanes.upperBound
        )
    }

    private func strip(_ places: [ResetSchedule.Place], laneCount: Int) -> some View {
        let axis = CGFloat(laneCount) * Self.laneHeight
        return ZStack(alignment: .topLeading) {
            Capsule()
                .fill(Color.primary.opacity(0.16))
                .frame(width: width, height: 2)
                .offset(y: axis - 1)
            ForEach(days, id: \.self) { day in
                let x = x(of: day)
                Rectangle()
                    .fill(Color.primary.opacity(0.22))
                    .frame(width: 1, height: 5)
                    .offset(x: x, y: axis - 2.5)
                Text(day.formatted(.dateTime.weekday(.abbreviated).locale(UsageFormatting.locale)))
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .fixedSize()
                    .offset(x: x + 3, y: axis + 4)
            }
            ForEach(schedule.marks.indices, id: \.self) { index in
                let mark = schedule.marks[index]
                let place = places[index]
                let top = axis - CGFloat(place.lane + 1) * Self.laneHeight
                // A line runs from the mark down to its time, and leaves out the lanes where another mark stands in the way.
                ForEach(0...place.lane, id: \.self) { lane in
                    if lane == place.lane || !isTaken(lane, at: x(of: mark.at), by: places) {
                        let start = lane == place.lane ? Self.logoSize + 1 : 0
                        Rectangle()
                            .fill(Color.primary.opacity(0.16))
                            .frame(width: 1, height: Self.laneHeight - start)
                            .offset(x: x(of: mark.at), y: axis - CGFloat(lane + 1) * Self.laneHeight + start)
                    }
                }
                content(of: mark)
                    .offset(x: place.position, y: top)
            }
        }
        .frame(width: width, height: axis + Self.labelHeight, alignment: .topLeading)
    }

    private func isTaken(_ lane: Int, at x: CGFloat, by places: [ResetSchedule.Place]) -> Bool {
        zip(schedule.marks, places).contains { mark, place in
            place.lane == lane && (place.position - 2...place.position + Double(width(of: mark)) + 2).contains(Double(x))
        }
    }

    private func content(of mark: ResetSchedule.Mark) -> some View {
        HStack(spacing: 3) {
            ProviderMark(provider: mark.provider, logos: logos, height: Self.logoSize, maxWidth: Self.logoMaxWidth)
            if let text = text(of: mark) {
                Text(text)
                    .font(Font(Self.labelFont))
                    .foregroundStyle(mark.isReturn ? StatusInk.color(for: .exhausted) : Color.secondary)
            }
        }
        .fixedSize()
        .help("\(mark.name): \(mark.at.formatted(.dateTime.weekday(.abbreviated).hour().minute().locale(UsageFormatting.locale)))")
    }

    // How long an account is out, or how many accounts reset together.
    private func text(of mark: ResetSchedule.Mark) -> String? {
        if mark.isReturn, case .remaining(let compact, _) = UsageFormatting.countdown(to: mark.at, now: now) { return compact }
        return mark.numbers.count > 1 ? "×\(mark.numbers.count)" : nil
    }

    private func width(of mark: ResetSchedule.Mark) -> CGFloat {
        let logo = ProviderMark.size(provider: mark.provider, logos: logos, appearance: LogoAppearance(scheme), height: Self.logoSize, maxWidth: Self.logoMaxWidth).width
        guard let text = text(of: mark) else { return logo }
        return logo + 3 + ceil((text as NSString).size(withAttributes: [.font: Self.labelFont]).width)
    }

    private func x(of date: Date) -> CGFloat {
        width * CGFloat(date.timeIntervalSince(now) / ResetSchedule.span)
    }

    // The midnights of the coming week. The last one has no room for its name when it falls near the end.
    private var days: [Date] {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: now)
        return (1...7).compactMap { calendar.date(byAdding: .day, value: $0, to: today) }
            .filter { $0.timeIntervalSince(now) < ResetSchedule.span * 0.94 }
    }
}
