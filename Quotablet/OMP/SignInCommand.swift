import AppKit
import Foundation

// Signs an account in again through its own CLI. The sign-in asks questions and opens a browser, so it runs in a terminal window that the user sees,
// and Quotablet never handles a credential.
struct SignInCommand: Equatable, Sendable {
    let executable: URL
    let arguments: [String]
    let searchPath: String

    // A provider id comes from OMP's output. Only a plain name is passed on, so nothing in one can act as an option or as shell syntax.
    init?(provider: String, omp: CLIConfiguration, antigravity: CLIConfiguration) throws {
        guard provider.wholeMatch(of: #/[A-Za-z0-9][A-Za-z0-9._-]*/#) != nil else { return nil }
        let configuration: CLIConfiguration
        if provider.lowercased() == ProviderRegistry.antigravityID {
            configuration = antigravity
            executable = try AntigravityClient().executableURL(configuration: antigravity)
            arguments = ["login"]
        } else {
            configuration = omp
            executable = try OMPClient().executableURL(configuration: omp)
            arguments = ["login", provider]
        }
        searchPath = configuration.processEnvironment(for: executable)["PATH"] ?? "/usr/bin:/bin"
    }

    // A script for the terminal that removes itself first, so nothing is left behind.
    var script: String {
        let command = ([executable.path] + arguments).map(Self.quoted).joined(separator: " ")
        return """
        #!/bin/zsh
        rm -f -- "$0" && rmdir -- "${0:h}"
        export PATH=\(Self.quoted(searchPath)):"$PATH"
        cd ~
        \(command)
        print
        print 'You can close this window. Quotablet shows the account after its next refresh.'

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
