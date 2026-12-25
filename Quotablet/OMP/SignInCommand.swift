import AppKit
import Foundation

// Signs an account in again through its own CLI. The sign-in asks questions and opens a browser, so it runs in a terminal window that the user sees,
// and Quotablet never handles a credential.
struct SignInCommand: Equatable, Sendable {
    let provider: String
    let executable: URL
    let arguments: [String]
    let searchPath: String

    // A provider id comes from OMP's output. Only a plain name is passed on, so nothing in one can act as an option or as shell syntax.
    init?(provider: String, omp: CLIConfiguration, antigravity: CLIConfiguration) throws {
        guard provider.wholeMatch(of: #/[A-Za-z0-9][A-Za-z0-9._-]*/#) != nil else { return nil }
        self.provider = provider
        let configuration: CLIConfiguration
        switch ProviderRegistry.tool(for: provider) {
        case .antigravity:
            configuration = antigravity
            executable = try AntigravityClient().executableURL(configuration: antigravity)
            arguments = ["login"]
        case .omp:
            configuration = omp
            executable = try OMPClient().executableURL(configuration: omp)
            arguments = ["login", provider]
        }
        searchPath = configuration.processEnvironment(for: executable)["PATH"] ?? "/usr/bin:/bin"
    }

    // As a sentence names it, such as "omp login openai-codex".
    var name: String { ([executable.lastPathComponent] + arguments).joined(separator: " ") }

    // For a terminal that the user opens. It holds the whole path, because the user's shell may not know where the tool is.
    var line: String {
        ([executable.path] + arguments).map { $0.wholeMatch(of: #/[A-Za-z0-9._\/-]+/#) == nil ? Self.quoted($0) : $0 }.joined(separator: " ")
    }

    // What the script posts to the system once the sign-in is over.
    var endedNotification: String { "com.quotablet.sign-in-ended.\(provider)" }

    // A script for the terminal that removes itself first, so nothing is left behind. However the sign-in ends, also with its window closed,
    // Quotablet hears of it.
    var script: String {
        let command = ([executable.path] + arguments).map(Self.quoted).joined(separator: " ")
        return """
        #!/bin/zsh
        rm -f -- "$0" && rmdir -- "${0:h}"
        trap '/usr/bin/notifyutil -p \(endedNotification) >/dev/null 2>&1' EXIT
        trap 'exit 1' HUP INT TERM
        export PATH=\(Self.quoted(searchPath)):"$PATH"
        cd ~
        \(command)
        print
        print 'You can close this window. Quotablet is checking the account.'

        """
    }

    // Opens the script in the app the user has chosen for .command files, which is Terminal unless they changed it.
    @MainActor
    func open() -> Bool {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("Quotablet-\(UUID().uuidString)", isDirectory: true)
        let file = directory.appendingPathComponent("Sign In.command")
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try Data(script.utf8).write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        } catch {
            return false
        }
        return NSWorkspace.shared.open(file)
    }

    private static func quoted(_ text: String) -> String {
        "'\(text.replacingOccurrences(of: "'", with: "'\\''"))'"
    }
}
