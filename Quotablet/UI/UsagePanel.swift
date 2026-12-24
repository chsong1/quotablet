import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct MenuBarLabel: View {
    @Bindable var store: UsageStore
    // The logo variant is picked when AppKit draws the image, so SwiftUI must build a new image when the menu bar changes appearance.
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let now = store.presentationDate
        let providers = store.menuBarProviders(now: now)
        let summary = store.menuBarAccessibilityLabel(now: now)
        glyph(for: providers)
            .accessibilityLabel(summary)
            .help(summary)
    }

    @ViewBuilder
    private func glyph(for providers: [ProviderUsage]) -> some View {
        if providers.isEmpty {
            Image(systemName: "gauge.with.dots.needle.33percent")
        } else {
            Image(nsImage: ProviderMenuBarRenderer.image(for: providers, style: store.menuBarStyle, logos: store.logos))
                .renderingMode(.original)
                .id(colorScheme)
        }
    }
}

struct UsagePanel: View {
    private enum CLITarget {
        case omp
        case antigravity
    }

    private static let size = CGSize(width: 420, height: 600)

    @Bindable var store: UsageStore
    @State private var choosingCLI: CLITarget?
    @State private var selectionError: String?
    @State private var route = PanelRoute.flower
    @Namespace private var heroNamespace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var isChoosingCLI: Binding<Bool> {
        Binding(
            get: { choosingCLI != nil },
            set: { presented in
                if !presented { choosingCLI = nil }
            }
        )
    }

    var body: some View {
        panel(now: store.presentationDate)
        .frame(width: Self.size.width, height: Self.size.height)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .background { quitShortcut }
        .onChange(of: store.snapshot?.revision) { _, _ in
            route = route.resolved(in: store.snapshot)
        }
        .fileImporter(
            isPresented: isChoosingCLI,
            allowedContentTypes: [.item],
            allowsMultipleSelection: false
        ) { result in
            let target = choosingCLI
            choosingCLI = nil
            switch result {
            case .success(let urls):
                guard let url = urls.first else { return }
                switch target {
                case .antigravity:
                    Task { await store.setAntigravityCLIPath(url.path) }
                case .omp, nil:
                    Task { await store.setCLIPath(url.path) }
                }
            case .failure:
                selectionError = target == .antigravity
                    ? "The Antigravity CLI executable was not changed."
                    : "The OMP executable was not changed."
            }
        }
    }

    private func panel(now: Date) -> some View {
        VStack(spacing: 0) {
            header(now: now)
            Divider().opacity(0.65)
            if let error = store.lastError {
                NoticeRow(text: error.localizedDescription, symbol: "exclamationmark.triangle.fill", color: .orange)
            }
            if let error = store.antigravityError {
                NoticeRow(text: error.localizedDescription, symbol: "exclamationmark.triangle.fill", color: .orange)
            }
            if store.persistenceWarning {
                NoticeRow(text: "Private data could not be saved.", symbol: "lock.fill", color: .secondary)
            }
            if let selectionError {
                NoticeRow(text: selectionError, symbol: "info.circle", color: .secondary)
            }
            if let signInError = store.signInError {
                NoticeRow(text: signInError, symbol: "exclamationmark.triangle.fill", color: .orange)
            }
            if store.alertsAreBlocked {
                NoticeRow(
                    text: "macOS is not letting Quotablet show notifications.",
                    symbol: "bell.slash.fill",
                    color: .secondary,
                    action: (label: "Open Settings", perform: openNotificationSettings)
                )
            }
            content(now: now)
        }
        .disabled(store.resetStage != nil)
        .accessibilityHidden(store.resetStage != nil)
        .overlay {
            if let stage = store.resetStage {
                ResetCard(
                    stage: stage,
                    now: now,
                    confirm: { Task { await store.spendOfferedReset() } },
                    dismiss: { store.dismissReset() }
                )
                .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.18), value: store.resetStage == nil)
        .background(.regularMaterial)
        .accessibilityIdentifier("quotablet.usage-panel")
    }

    private func header(now: Date) -> some View {
        let status = store.collectionStatus.text(now: now)
        return HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Quotablet")
                    .font(.system(size: 16, weight: .semibold, design: .rounded))
                Text(status)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                    .accessibilityLabel(status)
            }
            Spacer(minLength: 8)
            Button {
                Task { await store.refresh() }
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 13, weight: .semibold))
                    .frame(width: 30, height: 30)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(store.isRefreshing)
            .accessibilityLabel("Refresh usage now")
            .help("Fetch the latest usage reports from OMP and Antigravity CLI.")
            .keyboardShortcut("r", modifiers: .command)
            moreMenu
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
    }

    @ViewBuilder
    private func content(now: Date) -> some View {
        if let snapshot = store.snapshot {
            if snapshot.isEmpty {
                EmptyState(
                    symbol: "chart.bar.xaxis",
                    title: store.snapshotOrigin == .cached ? "No saved usage reports" : "No usage reports",
                    detail: "OMP returned a valid empty snapshot. A later refresh can add reports."
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                pages(of: snapshot, now: now)
            }
        } else if store.isRefreshing {
            EmptyState(
                symbol: "arrow.triangle.2.circlepath",
                title: "Connecting to OMP",
                detail: "Usage appears here when OMP returns its current reports."
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if store.lastError != nil || store.antigravityError != nil {
            EmptyState(
                symbol: "terminal",
                title: "Usage is unavailable",
                detail: "Choose the OMP or Antigravity CLI executable, or retry after one is available.",
                action: (label: "Choose OMP…", perform: chooseOMPCLI)
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            EmptyState(
                symbol: "chart.bar.xaxis",
                title: "Waiting for usage",
                detail: "Quotablet reads usage from your local OMP and Antigravity CLI installations."
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // The front page with its answer over the flowers and the week under them, and one provider's page over it while the route names that provider.
    // The front page stays under the open page, so the emblem that opened grows out of its place and shrinks back into it.
    private func pages(of snapshot: UsageSnapshot, now: Date) -> some View {
        let details = snapshot.providerDetails(now: now)
        let current = route.resolved(in: snapshot)
        let namespace: Namespace.ID? = reduceMotion ? nil : heroNamespace
        let columns = EmblemGrid.columns(forProviderCount: details.count)
        let schedule = ResetSchedule(details, now: now)
        return ZStack {
            VStack(spacing: 0) {
                AnswerBar(
                    answer: ReadyAnswer(details, now: now),
                    now: now,
                    signedOut: details.filter { $0.usage.disconnectedCount > 0 }.map(\.usage.provider),
                    signIn: store.signIn(to:)
                )
                .padding(.top, 14)
                .frontPageOnly(current)
                if let columns {
                    ProviderEmblems(details: details, columns: columns, logos: store.logos, now: now, route: current, namespace: namespace, open: open)
                        .padding(.top, 14)
                        .padding(.bottom, 12)
                } else {
                    ProviderList(providers: details.map(\.usage), logos: store.logos, route: current, namespace: namespace, open: open)
                }
                // Three rows of flowers need the whole height, and so does the list.
                if let columns, details.count <= columns * 2, !schedule.marks.isEmpty {
                    ResetScheduleStrip(schedule: schedule, logos: store.logos, now: now, width: Self.size.width - 36)
                        .padding(.bottom, 10)
                        .frontPageOnly(current)
                }
            }
            if case .provider(let id) = current, let detail = details.first(where: { $0.usage.provider == id }) {
                ProviderPage(
                    detail: detail,
                    tone: ProviderTone.tone(for: id),
                    logos: store.logos,
                    now: now,
                    accountLabel: { accountLabel(for: $0.report, number: $0.number) },
                    showsAccountLabels: store.revealsIdentifiers,
                    history: store.histories[id],
                    actions: ProviderActions(
                        back: close,
                        toggleAccountLabels: { store.setRevealsIdentifiers(!store.revealsIdentifiers) },
                        signIn: { store.signIn(to: id) },
                        requestReset: { account in Task { await store.requestReset(for: account, of: detail) } },
                        loadHistory: id.lowercased() == ProviderRegistry.antigravityID ? nil : { Task { await store.loadHistory(of: id) } }
                    ),
                    namespace: namespace
                )
                .transition(.opacity)
                .zIndex(1)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
    }

    // One short ease in both directions. Under Reduce Motion nothing is paired or scaled, so the same ease only cross-fades.
    private var routeAnimation: Animation {
        .easeInOut(duration: 0.35)
    }

    private func open(_ provider: String) {
        withAnimation(routeAnimation) { route = .provider(provider) }
    }

    private func close() {
        withAnimation(routeAnimation) { route = .flower }
    }

    // What the panel does besides showing usage: where OMP and Antigravity CLI come from, which providers the menu bar shows, and quitting. A menu bar app
    // has no Dock icon and no app menu, so this menu is the one place to quit with the pointer.
    private var moreMenu: some View {
        Menu {
            Text(store.executablePath == nil ? "OMP: automatic discovery" : "OMP: custom path")
            Button("Choose OMP…", action: chooseOMPCLI)
                .help("Select the executable used for omp usage --json.")
            if store.executablePath != nil {
                Button("Use Automatic Discovery") {
                    Task { await store.setCLIPath(nil) }
                }
            }
            Divider()
            Text(store.antigravityExecutablePath == nil ? "Antigravity: automatic discovery" : "Antigravity: custom path")
            Button("Choose Antigravity CLI…", action: chooseAntigravityCLI)
                .help("Select the executable used for agy usage --json.")
            if store.antigravityExecutablePath != nil {
                Button("Use Automatic Antigravity Discovery") {
                    Task { await store.setAntigravityCLIPath(nil) }
                }
            }
            let providers = store.snapshot?.providerUsage(now: store.presentationDate) ?? []
            if !providers.isEmpty {
                Divider()
                Menu("Show in Menu Bar") {
                    ForEach(providers, id: \.provider) { usage in
                        Toggle(ProviderRegistry.displayName(for: usage.provider), isOn: showsInMenuBar(usage.provider))
                    }
                }
                Picker("Menu Bar Style", selection: menuBarStyle) {
                    ForEach(MenuBarStyle.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .pickerStyle(.menu)
            }
            Divider()
            Menu("Notify Me When") {
                ForEach(UsageAlertKind.allCases, id: \.self) { kind in
                    Toggle(kind.title, isOn: notifies(of: kind))
                }
            }
            Toggle("Start each new week with a hello", isOn: startsIdleWindows)
                .help("Send one short request through OMP when an account's weekly window has just reset and nothing has used it, so the new week's clock starts.")
            Button("Quit Quotablet", action: quit)
                .keyboardShortcut("q", modifiers: .command)
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.system(size: 14, weight: .semibold))
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .frame(width: 30, height: 30)
        .accessibilityLabel("More")
        .help("Choose OMP or Antigravity CLI, set up the menu bar and notifications, start new weeks, or quit Quotablet.")
    }

    private func showsInMenuBar(_ provider: String) -> Binding<Bool> {
        Binding(
            get: { !store.hiddenMenuBarProviders.contains(provider) },
            set: { shows in Task { await store.setShowsInMenuBar(shows, provider: provider) } }
        )
    }

    private var menuBarStyle: Binding<MenuBarStyle> {
        Binding(
            get: { store.menuBarStyle },
            set: { style in Task { await store.setMenuBarStyle(style) } }
        )
    }

    private func notifies(of kind: UsageAlertKind) -> Binding<Bool> {
        Binding(
            get: { store.alertKinds.contains(kind) },
            set: { isOn in Task { await store.setAlert(kind, isOn: isOn) } }
        )
    }

    private var startsIdleWindows: Binding<Bool> {
        Binding(
            get: { store.startsIdleWindows },
            set: { starts in Task { await store.setStartsIdleWindows(starts) } }
        )
    }

    // A popup menu answers its key equivalents only while it is open, so Command-Q also lives on a button that takes no room and no focus.
    private var quitShortcut: some View {
        Button("Quit Quotablet", action: quit)
            .keyboardShortcut("q", modifiers: .command)
            .opacity(0)
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
    }

    private func chooseOMPCLI() {
        choosingCLI = .omp
        selectionError = nil
    }

    private func chooseAntigravityCLI() {
        choosingCLI = .antigravity
        selectionError = nil
    }

    private func openNotificationSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") else { return }
        NSWorkspace.shared.open(url)
    }

    private func quit() {
        NSApplication.shared.terminate(nil)
    }

    private func accountLabel(for report: UsageReport, number: Int) -> String {
        guard store.revealsIdentifiers else { return UsageFormatting.accountAlias(number) }
        return report.revealedAccountLabel ?? "Account"
    }
}

private extension View {
    // The parts of the front page around the flowers fade while a provider's page is over them.
    func frontPageOnly(_ route: PanelRoute) -> some View {
        opacity(route == .flower ? 1 : 0)
            .allowsHitTesting(route == .flower)
            .accessibilityHidden(route != .flower)
    }
}

private struct NoticeRow: View {
    let text: String
    let symbol: String
    let color: Color
    var action: (label: String, perform: () -> Void)?

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(color)
                .padding(.top, 1)
            Text(text)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(color)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if let action {
                Button(action.label, action: action.perform)
                    .buttonStyle(QuietCapsuleStyle(height: 20, fontSize: 10.5))
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 8)
        .accessibilityElement(children: action == nil ? .combine : .contain)
    }
}

private struct EmptyState: View {
    let symbol: String
    let title: String
    let detail: String
    var action: (label: String, perform: () -> Void)?

    var body: some View {
        VStack(spacing: 9) {
            VStack(spacing: 9) {
                Image(systemName: symbol)
                    .font(.system(size: 20, weight: .regular))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text(title)
                    .font(.system(size: 14, weight: .semibold, design: .rounded))
                Text(detail)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 270)
            }
            .accessibilityElement(children: .combine)
            if let action {
                Button(action.label, action: action.perform)
                    .controlSize(.small)
                    .padding(.top, 4)
            }
        }
    }
}

