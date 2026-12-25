import Foundation

// What a button of a message does. The panel performs it.
enum PanelAction: Hashable, Sendable {
    case tryAgain
    case lookAgain
    case refresh
    case choose(UsageTool)
    // Goes back to looking for the tool in the usual folders.
    case find(UsageTool)
    case copy(String)
    case openNotificationSettings
    case turnOffNotifications

    var title: String {
        switch self {
        case .tryAgain: "Try Again"
        case .lookAgain: "Look Again"
        case .refresh: "Refresh"
        case .choose(let tool): "Choose \(tool.name)…"
        case .find: "Use Automatic Discovery"
        case .copy: "Copy Command"
        case .openNotificationSettings: "Open Settings"
        case .turnOffNotifications: "Turn Off"
        }
    }

    // The title for a voice, which does not see the message that the button stands under.
    var spokenTitle: String {
        if case .find(let tool) = self { "\(title) for \(tool.name)" } else { title }
    }

    // Asks the tools again and does nothing else.
    var isRefresh: Bool { [.tryAgain, .lookAgain, .refresh].contains(self) }
}

// One thing the panel has to say about itself, with what the user can do about it: a row of the notice card, or the whole page while there are no
// accounts.
struct PanelMessage: Equatable, Identifiable, Sendable {
    enum Topic: Hashable, Sendable {
        case tool(UsageTool)
        case signIn
        case notifications
        case saving
        case noAccounts
        case loading
        case waiting
    }

    let id: Topic
    // Nil while something runs, which a spinner says better.
    let symbol: String?
    let title: String
    let detail: String
    var actions: [PanelAction] = []

    // The whole message for a voice.
    var spoken: String { "\(title). \(detail)" }
}

// What is wrong with a command-line tool. OMP and the Antigravity CLI fail in the same ways and share the words.
private enum ToolTrouble {
    case notFound
    case movedAway
    case noAnswer(reason: String)
}

private extension OMPClientError {
    var trouble: ToolTrouble {
        switch self {
        case .executableNotFound: .notFound
        case .configuredExecutableUnavailable: .movedAway
        default: .noAnswer(reason: localizedDescription)
        }
    }
}

private extension AntigravityClientError {
    var trouble: ToolTrouble {
        switch self {
        case .executableNotFound: .notFound
        case .configuredExecutableUnavailable: .movedAway
        default: .noAnswer(reason: localizedDescription)
        }
    }
}

extension UsageStore {
    var hasAccounts: Bool { snapshot?.isEmpty == false }

    // What went wrong and still is, each cause once. The result of a click comes first, because the user waits for it. While there are no accounts the
    // page itself says why.
    var notices: [PanelMessage] {
        var notices: [PanelMessage] = []
        if let signInFailure, signInFailure.isToolMissing {
            let tool = ProviderRegistry.tool(for: signInFailure.provider)
            notices.append(notice(tool, path(of: tool) == nil ? .notFound : .movedAway, result: "so the sign-in did not open"))
        } else if let signInFailure {
            notices.append(PanelMessage(
                id: .signIn, symbol: "person.crop.circle.badge.exclamationmark", title: "The sign-in did not open",
                detail: signInFailure.command.map { "Run \($0.name) in a terminal instead." } ?? signInFailure.reason,
                actions: signInFailure.command.map { [.copy($0.line)] } ?? []
            ))
        }
        if hasAccounts {
            // The tool that a sign-in missed has its row already.
            if let lastError, notices.first?.id != .tool(.omp) { notices.append(notice(.omp, lastError.trouble)) }
            if let antigravityError, notices.first?.id != .tool(.antigravity) { notices.append(notice(.antigravity, antigravityError.trouble)) }
        }
        if alertsAreBlocked {
            notices.append(PanelMessage(
                id: .notifications, symbol: "bell.slash.fill", title: "macOS blocks Quotablet's notifications",
                detail: "Allow them in System Settings, or turn them off here.", actions: [.openNotificationSettings, .turnOffNotifications]
            ))
        }
        if persistenceWarning {
            let (title, lost) = unsaved == [.settings] ? ("Settings are not being saved", "The last change to them")
                : unsaved == [.snapshot] ? ("Usage is not being saved", "The last usage")
                : ("Nothing is being saved", "Settings and the last usage")
            notices.append(PanelMessage(
                id: .saving, symbol: "externaldrive.badge.exclamationmark", title: title, detail: "\(lost) could not be saved on this Mac."
            ))
        }
        return notices
    }

    // What stands in place of the accounts while there are none. Nil once there are some.
    var emptyPage: PanelMessage? {
        guard !hasAccounts else { return nil }
        if isRefreshing {
            return PanelMessage(id: .loading, symbol: nil, title: "Loading usage", detail: "OMP asks each provider, which can take up to 30 seconds.")
        }
        if let lastError { return page(.omp, lastError.trouble) }
        if let antigravityError { return page(.antigravity, antigravityError.trouble) }
        guard snapshot != nil else {
            return PanelMessage(
                id: .waiting, symbol: "chart.bar.xaxis", title: "Waiting for usage",
                detail: "Quotablet reads usage from your local OMP and Antigravity CLI installations."
            )
        }
        return PanelMessage(
            id: .noAccounts, symbol: "person.crop.circle.badge.plus", title: "No accounts yet",
            detail: "Sign in to an account with OMP or the Antigravity CLI, then refresh.", actions: [.refresh]
        )
    }

    // The file the user chose for a tool. Nil while Quotablet looks for it itself.
    func path(of tool: UsageTool) -> String? {
        switch tool {
        case .omp: executablePath
        case .antigravity: antigravityExecutablePath
        }
    }

    // Where a tool comes from, for the menu that sets it up. The tool is looked up now, because the panel stays silent about an Antigravity CLI that was
    // never installed, and because the menu should be right as soon as the user has installed one.
    func source(of tool: UsageTool) -> String {
        let path = path(of: tool)
        let configuration = CLIConfiguration(executablePath: path)
        let found = switch tool {
        case .omp: try? OMPClient().executableURL(configuration: configuration)
        case .antigravity: try? AntigravityClient().executableURL(configuration: configuration)
        }
        return "\(tool.name): \(found == nil ? "not found" : path == nil ? "found automatically" : "chosen by you")"
    }

    // Beside the accounts that are on the panel. A tool can fail before it gave any of its own.
    private func notice(_ tool: UsageTool, _ trouble: ToolTrouble, result: String? = nil) -> PanelMessage {
        let id = PanelMessage.Topic.tool(tool)
        let hasFigures = snapshot?.filteringProviders { ProviderRegistry.tool(for: $0) == tool }.isEmpty == false
        let result = result ?? (hasFigures ? "so these are its last figures" : "so its accounts are missing")
        let symbol = "exclamationmark.triangle.fill"
        switch trouble {
        case .notFound:
            return PanelMessage(
                id: id, symbol: symbol, title: "\(tool.name) not found",
                detail: "It is no longer in the folders Quotablet searches, \(result).", actions: [.choose(tool), .lookAgain]
            )
        case .movedAway:
            return PanelMessage(
                id: id, symbol: symbol, title: "\(tool.name) is not where you chose it",
                detail: "Nothing can run at that path, \(result).", actions: [.choose(tool), .find(tool)]
            )
        case .noAnswer(let reason):
            let cause = String(UsageFormatting.sentence(reason).dropLast())
            return PanelMessage(id: id, symbol: symbol, title: "\(tool.name) did not answer", detail: "\(cause), \(result).", actions: [.tryAgain])
        }
    }

    // With nothing else to show.
    private func page(_ tool: UsageTool, _ trouble: ToolTrouble) -> PanelMessage {
        let id = PanelMessage.Topic.tool(tool)
        switch trouble {
        case .notFound:
            return PanelMessage(
                id: id, symbol: "terminal", title: "\(tool.name) not found",
                detail: "Quotablet reads your accounts through the omp command. It looked in ~/.local/bin, Homebrew's folders and the system folders.",
                actions: [.choose(.omp), .lookAgain, .choose(.antigravity)]
            )
        case .movedAway:
            return PanelMessage(
                id: id, symbol: "terminal", title: "\(tool.name) is not where you chose it", detail: path(of: tool) ?? "",
                actions: [.find(tool), .choose(tool)]
            )
        case .noAnswer(let reason):
            return PanelMessage(
                id: id, symbol: "exclamationmark.triangle", title: "\(tool.name) did not answer",
                detail: "\(UsageFormatting.sentence(reason)) Quotablet tries again every 5 minutes.", actions: [.tryAgain, .choose(tool)]
            )
        }
    }
}
