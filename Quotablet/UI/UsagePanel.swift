import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct MenuBarLabel: View {
    @Bindable var store: UsageStore
    // The logo variant is picked when AppKit draws the image, so SwiftUI must build a new image when the menu bar changes appearance.
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let now = store.presentationDate
        glyph(for: store.menuBarProviders(now: now), now: now)
            .accessibilityLabel(store.menuBarAccessibilityLabel(now: now))
    }

    @ViewBuilder
    private func glyph(for providers: [ProviderUsage], now: Date) -> some View {
        if providers.isEmpty {
            Image(systemName: "gauge.with.dots.needle.33percent")
        } else {
            Image(nsImage: ProviderMenuBarRenderer.image(for: providers, style: store.menuBarStyle, logos: store.logos, now: now))
                .renderingMode(.original)
                .id(colorScheme)
        }
    }
}

struct UsagePanel: View {
    // A quick look elsewhere keeps the page. After this long the panel starts on the front page again.
    private static let visitInterval: TimeInterval = 60
    // Where the file dialog starts.
    private static let toolFolder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin")

    @Bindable var store: UsageStore
    @State private var showsFileDialog = false
    // The tool that the dialog is for. It keeps its value while the dialog closes, because the answer can come after that.
    @State private var dialogTool = UsageTool.omp
    @State private var route = PanelRoute.flower
    // The open page took the place of another one, and not of the front page.
    @State private var didSwapPages = false
    @State private var showsNotices = false
    @State private var showsProgress = false
    @State private var isAsking = false
    // When the panel last closed.
    @State private var closedAt: Date?
    @Namespace private var heroNamespace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dismiss) private var dismiss

    // For the buttons that ask again. A refresh that the user asked for counts for at least half a second, or nobody would see that a quick one ran.
    private var isRefreshing: Bool { store.isRefreshing || isAsking }

    private var isSpending: Bool {
        if case .spending? = store.resetStage { true } else { false }
    }

    var body: some View {
        panel(now: store.presentationDate)
            .frame(width: PanelMetrics.size.width, height: PanelMetrics.size.height)
            .background { shortcuts }
            .onChange(of: store.snapshot?.revision) { _, _ in
                route = route.resolved(in: store.snapshot)
            }
            .onChange(of: route) { _, _ in showsNotices = false }
            .onChange(of: store.notices.isEmpty) { _, isEmpty in
                if isEmpty { showsNotices = false }
            }
            .onChange(of: store.resetStage?.spoken) { _, text in
                if let text { announce(text) }
            }
            .onAppear {
                // At once, or the first frames would still show the old page on its way out.
                if let closedAt, Date().timeIntervalSince(closedAt) > Self.visitInterval { withoutAnimation { route = .flower } }
            }
            .onDisappear {
                closedAt = Date()
                withoutAnimation {
                    showsNotices = false
                    // An offer to spend something for good does not wait for the next visit. A reset under way goes on.
                    store.dismissReset()
                }
            }
            .task { await store.panelOpened() }
            .fileImporter(isPresented: $showsFileDialog, allowedContentTypes: [.item], allowsMultipleSelection: false) { result in
                guard let path = try? result.get().first?.path else { return }
                setPath(path, of: dialogTool)
            }
            // Outside the importer, because only there do they reach its dialog. The folder starts with a dot, so the dialog would hide it.
            .fileDialogMessage(dialogTool == .antigravity ? "Choose the agy command." : "Choose the omp command.")
            .fileDialogConfirmationLabel("Use This File")
            .fileDialogDefaultDirectory(Self.toolFolder)
            .fileDialogBrowserOptions([.includeHiddenFiles])
    }

    private func panel(now: Date) -> some View {
        let details = store.hasAccounts ? store.snapshot?.providerDetails(now: now) ?? [] : []
        let route = route.resolved(in: store.snapshot)
        let namespace: Namespace.ID? = reduceMotion ? nil : heroNamespace
        let notices = store.notices
        let isUnderNotices = showsNotices && !notices.isEmpty
        // The card takes the clicks beside it, but only below the header. The empty part of a header closes it too.
        let clickOnHeader = TapGesture().onEnded { showsNotices = false }
        let clicks: GestureMask = isUnderNotices ? .all : .subviews
        return ZStack {
            VStack(spacing: 0) {
                frontHeader(now: now)
                    .gesture(clickOnHeader, including: clicks)
                    .frontPageOnly(route)
                front(details, route: route, namespace: namespace, now: now)
                    .belowHeader(isHidden: route != .flower)
            }
            if case .provider(let id) = route, let detail = details.first(where: { $0.usage.provider == id }) {
                page(of: detail, namespace: namespace, now: now)
                    .gesture(clickOnHeader, including: clicks)
                    // A shortcut can go from one provider's page straight to another's, which starts afresh and loads a trend of its own.
                    .id(id)
                    .transition(PageChange.page)
                    .zIndex(1)
            }
            if isUnderNotices {
                NoticeCard(notices: notices, isRefreshing: isRefreshing, perform: perform, dismiss: { showsNotices = false })
                    .padding(.top, PanelMetrics.headerHeight)
                    .transition(.opacity)
                    .zIndex(2)
            }
        }
        .environment(\.isUnderNotices, isUnderNotices)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
        .animation(.easeOut(duration: 0.18), value: isUnderNotices)
        .disabled(store.resetStage != nil)
        // A container of its own, so neither the flag nor the name reaches past it and replaces those of the views inside.
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("quotablet.usage-panel")
        .accessibilityHidden(store.resetStage != nil)
        .overlay {
            if let stage = store.resetStage {
                ResetCard(
                    stage: stage,
                    now: now,
                    isRefreshing: isRefreshing,
                    confirm: { Task { await store.spendOfferedReset() } },
                    refresh: refresh,
                    dismiss: { store.dismissReset() }
                )
                .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.18), value: store.resetStage == nil)
        // The thickest one. Through a thinner one a bright window behind the dark panel, or a dark one behind the light panel, takes the contrast from the
        // colors that mean a status.
        .background(.ultraThickMaterial)
    }

    private func frontHeader(now: Date) -> some View {
        let status = store.collectionStatus(now: now)
        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("Quotablet")
                        .font(.system(size: 13, weight: .semibold, design: .rounded))
                    HeaderStatusLine(
                        lines: status.lines(now: now), spoken: status.spoken(now: now), refresh: status.refresh, notices: store.notices, showsNotices: $showsNotices
                    )
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                controls
            }
            .panelHeader()
            Divider().opacity(0.65)
        }
        .contentShape(Rectangle())
        // A container of its own, so showing the front page does not also show what the header hides from speech.
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("quotablet.front-header")
    }

    // Refresh and More, which end the header of every page.
    private var controls: some View {
        HStack(spacing: PanelMetrics.headerButtonSpacing) {
            Button(action: refresh) {
                Image(systemName: "arrow.clockwise").opacity(showsProgress ? 0 : 1)
            }
            .buttonStyle(PanelIconStyle())
            .disabled(isRefreshing)
            // Over the button and not in it, so the disabled look does not dim it.
            .overlay { if showsProgress { ProgressView().controlSize(.small).accessibilityHidden(true) } }
            .task(id: store.isRefreshing) {
                // Most refreshes from OMP's own cache end at once, and a spinner that flashes would only distract.
                if store.isRefreshing { try? await Task.sleep(for: .milliseconds(300)) }
                if !Task.isCancelled { showsProgress = store.isRefreshing }
            }
            .keyboardShortcut("r", modifiers: .command)
            .accessibilityLabel("Refresh usage now")
            .help("Refresh (⌘R)")
            .accessibilityHint("")
            .accessibilityIdentifier("quotablet.refresh")
            moreMenu
        }
    }

    @ViewBuilder
    private func front(_ details: [ProviderDetail], route: PanelRoute, namespace: Namespace.ID?, now: Date) -> some View {
        if let message = store.emptyPage {
            EmptyPage(message: message, isRefreshing: isRefreshing, perform: perform)
        } else {
            FrontPage(
                details: details,
                logos: store.logos,
                now: now,
                route: route,
                pendingSignIns: Set(store.pendingSignIns.keys),
                namespace: namespace,
                actions: FrontPageActions(open: open, signIn: signIn, showsInMenuBar: showsInMenuBar)
            )
        }
    }

    // One provider's page, over the whole front page.
    private func page(of detail: ProviderDetail, namespace: Namespace.ID?, now: Date) -> some View {
        let id = detail.usage.provider
        let status = store.collectionStatus(of: id, now: now)
        let line = detail.usage.pageLine(status, now: now)
        return ProviderPage(
            detail: detail,
            tone: ProviderTone.tone(for: id),
            logos: store.logos,
            now: now,
            showsAccountLabels: store.revealsIdentifiers,
            isSigningIn: store.pendingSignIns[id] != nil,
            history: store.histories[id],
            actions: ProviderActions(
                back: close,
                uncover: { showsNotices = false },
                toggleAccountLabels: { store.setRevealsIdentifiers(!store.revealsIdentifiers) },
                signIn: { signIn(to: id) },
                requestReset: { account in Task { await store.requestReset(for: account, of: detail) } },
                loadHistory: ProviderRegistry.tool(for: id) == .antigravity ? nil : { Task { await store.loadHistory(of: id) } }
            ),
            namespace: namespace,
            startsWithText: didSwapPages,
            subtitle: {
                HeaderStatusLine(lines: line.lines, spoken: line.spoken, refresh: status.refresh, notices: store.notices, showsNotices: $showsNotices)
            },
            controls: { controls }
        )
    }

    // Speaks a result that shows away from where VoiceOver stands. It does nothing while VoiceOver is off.
    private func announce(_ text: String) {
        AccessibilityNotification.Announcement(text).post()
    }

    // Runs a refresh that the user asked for and says how the data stands after it. The ones that the clock starts stay silent.
    private func ask(_ work: @escaping @MainActor () async -> Void) {
        isAsking = true
        Task {
            let start = ContinuousClock.now
            await work()
            announceStatus()
            // A tool that is missing fails at once.
            try? await Task.sleep(until: start + .milliseconds(500))
            isAsking = false
        }
    }

    private func announceStatus() {
        // The reset card says itself that its account is back.
        if case .finished? = store.resetStage { return }
        let now = store.presentationDate
        announce(store.emptyPage?.spoken ?? store.collectionStatus(now: now).spoken(now: now))
    }

    private func refresh() {
        ask { await store.refresh() }
    }

    private func signIn(to provider: String) {
        // Its terminal is open already, so the click asks whether that is done.
        guard store.pendingSignIns[provider] == nil else { return ask { await store.settleSignIn(to: provider) } }
        store.signIn(to: provider)
        // The user waits for a terminal, so the notice that none opened does not wait for a click.
        guard store.signInFailure != nil, let notice = store.notices.first else { return }
        showsNotices = true
        announce(notice.spoken)
    }

    private func perform(_ action: PanelAction) {
        switch action {
        case .tryAgain, .lookAgain, .refresh: refresh()
        case .choose(let tool):
            dialogTool = tool
            showsFileDialog = true
        case .find(let tool): setPath(nil, of: tool)
        case .copy(let text):
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            announce("Copied")
        case .openNotificationSettings:
            if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") { NSWorkspace.shared.open(url) }
        case .turnOffNotifications: Task { await store.turnOffAlerts() }
        }
    }

    // Nil has Quotablet look for the tool itself.
    private func setPath(_ path: String?, of tool: UsageTool) {
        ask {
            switch tool {
            case .omp: await store.setCLIPath(path)
            case .antigravity: await store.setAntigravityCLIPath(path)
            }
        }
    }

    private func open(_ provider: String) {
        // The page can be open already, under the notices.
        showsNotices = false
        let page = PanelRoute.provider(provider)
        guard route != page else { return }
        // Only out of the front page's flower can a page grow. In the place of another page it is there at once, as a tab is.
        let isSwap = route.resolved(in: store.snapshot) != .flower
        func show() {
            didSwapPages = isSwap
            route = page
        }
        if isSwap { withoutAnimation(show) } else { withAnimation(PageChange.travel, show) }
    }

    private func withoutAnimation(_ change: () -> Void) {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction, change)
    }

    private func close() {
        withAnimation(PageChange.travel) { route = .flower }
    }

    // What the panel does besides showing usage: what the menu bar shows, the notifications, where OMP and Antigravity CLI come from, and quitting. A menu
    // bar app has no Dock icon and no app menu, so this menu is the one place to quit with the pointer.
    private var moreMenu: some View {
        Menu {
            let providers = store.snapshot?.providerUsage(now: store.presentationDate) ?? []
            if !providers.isEmpty {
                Menu("Show in Menu Bar") {
                    ForEach(providers, id: \.provider) { usage in
                        Toggle(ProviderRegistry.displayName(for: usage.provider), isOn: showsInMenuBar(usage.provider))
                    }
                }
                Picker("Menu Bar Style", selection: menuBarStyle) {
                    ForEach(MenuBarStyle.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .pickerStyle(.menu)
                Divider()
            }
            Menu("Notify Me When") {
                ForEach(UsageAlertKind.allCases, id: \.self) { kind in
                    Toggle(kind.title, isOn: notifies(of: kind))
                }
            }
            Toggle(isOn: startsIdleWindows) {
                Text("Start New Weeks Automatically")
                Text(
                    store.lastHello?.text(now: store.presentationDate) ?? "Sends one short request when a weekly limit resets, and spends a little of it."
                )
            }
            Divider()
            // Most people set these once or never, so they do not head the menu.
            Menu("Command-Line Tools") { ToolMenu(store: store, perform: perform) }
            Divider()
            Button("Quit Quotablet", action: quit)
                .keyboardShortcut("q", modifiers: .command)
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .menuStyle(.button)
        .buttonStyle(PanelIconStyle())
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("More")
        .help("Settings and Quit")
        .accessibilityIdentifier("quotablet.more")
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

    // Keys that no visible button answers. They take no room and no focus.
    private var shortcuts: some View {
        Group {
            // A popup menu answers its key equivalents only while it is open.
            Button("Quit Quotablet", action: quit)
                .keyboardShortcut("q", modifiers: .command)
            // The reset card has a button of its own for Escape, until the reset runs.
            if store.resetStage == nil || isSpending {
                Button("Close", action: closeTopmost)
                    .keyboardShortcut(.cancelAction)
            }
            if store.resetStage == nil {
                // They work on a provider's page too, where the flowers are out of reach. macOS moves the keyboard focus to buttons only when the user
                // turns that on, so without these no key would open a provider.
                let providers = store.snapshot?.providerUsage(now: store.presentationDate).map(\.provider) ?? []
                ForEach(Array(providers.enumerated()), id: \.element) { index, provider in
                    if let digit = ProviderKey.digit(at: index) {
                        Button(ProviderRegistry.displayName(for: provider)) { open(provider) }
                            .keyboardShortcut(KeyEquivalent(digit), modifiers: .command)
                    }
                }
            }
        }
        // Tab would stop on each of them, where Space quits the app and nothing shows it.
        .focusable(false)
        .opacity(0)
        .frame(width: 0, height: 0)
        .accessibilityHidden(true)
    }

    // Escape closes what lies on top: the notices, then the page, then the panel. A reset under way keeps its card, so only the panel is left to close.
    private func closeTopmost() {
        if showsNotices {
            showsNotices = false
        } else if !isSpending, route.resolved(in: store.snapshot) != .flower {
            close()
        } else {
            dismiss()
        }
    }

    private func quit() {
        NSApplication.shared.terminate(nil)
    }
}

// Where OMP and the Antigravity CLI come from, and how to change that.
private struct ToolMenu: View {
    let store: UsageStore
    let perform: (PanelAction) -> Void

    var body: some View {
        entries(for: .omp)
        Divider()
        entries(for: .antigravity)
    }

    @ViewBuilder
    private func entries(for tool: UsageTool) -> some View {
        Text(store.source(of: tool))
        Button(PanelAction.choose(tool).title) { perform(.choose(tool)) }
        if store.path(of: tool) != nil {
            Button("Find \(tool.name) Automatically") { perform(.find(tool)) }
        }
    }
}
