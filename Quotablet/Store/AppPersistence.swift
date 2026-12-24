import Darwin
import Foundation

struct PersistedSettings: Codable, Equatable, Sendable {
    var executablePath: String?
    var antigravityExecutablePath: String?
    // Providers the user took out of the menu bar, by provider id. The panel still shows them.
    var hiddenMenuBarProviders: Set<String>
    // Whether Quotablet sends a hello when a provider has a window OMP has not started yet.
    var startsIdleWindows: Bool
    var menuBarStyle: MenuBarStyle
    var alertKinds: Set<UsageAlertKind>

    init(
        executablePath: String?,
        antigravityExecutablePath: String? = nil,
        hiddenMenuBarProviders: Set<String> = [],
        startsIdleWindows: Bool = false,
        menuBarStyle: MenuBarStyle = .full,
        alertKinds: Set<UsageAlertKind> = []
    ) {
        self.executablePath = executablePath
        self.antigravityExecutablePath = antigravityExecutablePath
        self.hiddenMenuBarProviders = hiddenMenuBarProviders
        self.startsIdleWindows = startsIdleWindows
        self.menuBarStyle = menuBarStyle
        self.alertKinds = alertKinds
    }

    private enum CodingKeys: String, CodingKey {
        case executablePath, antigravityExecutablePath, hiddenMenuBarProviders, startsIdleWindows, menuBarStyle, alertKinds
    }

    // Settings saved before a choice existed take its default, and so does a value this build cannot read.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        executablePath = try container.decodeIfPresent(String.self, forKey: .executablePath)
        antigravityExecutablePath = try container.decodeIfPresent(String.self, forKey: .antigravityExecutablePath)
        hiddenMenuBarProviders = Set((try? container.decodeIfPresent([String].self, forKey: .hiddenMenuBarProviders)) ?? [])
        startsIdleWindows = (try? container.decodeIfPresent(Bool.self, forKey: .startsIdleWindows)) ?? false
        menuBarStyle = (try? container.decodeIfPresent(String.self, forKey: .menuBarStyle)).flatMap { $0 }.flatMap(MenuBarStyle.init) ?? .full
        alertKinds = Set(((try? container.decodeIfPresent([String].self, forKey: .alertKinds)).flatMap { $0 } ?? []).compactMap(UsageAlertKind.init))
    }

    // A choice still at its default leaves its key out, so the file stays as it was.
    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(executablePath, forKey: .executablePath)
        try container.encodeIfPresent(antigravityExecutablePath, forKey: .antigravityExecutablePath)
        if !hiddenMenuBarProviders.isEmpty {
            try container.encode(hiddenMenuBarProviders.sorted(), forKey: .hiddenMenuBarProviders)
        }
        if startsIdleWindows {
            try container.encode(true, forKey: .startsIdleWindows)
        }
        if menuBarStyle != .full {
            try container.encode(menuBarStyle.rawValue, forKey: .menuBarStyle)
        }
        if !alertKinds.isEmpty {
            try container.encode(alertKinds.map(\.rawValue).sorted(), forKey: .alertKinds)
        }
    }
}

struct StoredApplicationState: Sendable {
    let settings: PersistedSettings
    let snapshot: UsageSnapshot?
}

final class AppPersistence: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.quotablet.persistence", qos: .utility)
    private let fileManager = FileManager.default
    private let directoryURL: URL
    private let settingsURL: URL
    private let snapshotURL: URL
    // Optional user overrides and extra provider logos live here. The app only reads them.
    let logosDirectoryURL: URL

    init(directoryURL: URL? = nil) {
        let supportDirectory = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        self.directoryURL = directoryURL ?? supportDirectory.appendingPathComponent("Quotablet", isDirectory: true)
        settingsURL = self.directoryURL.appendingPathComponent("settings.json")
        snapshotURL = self.directoryURL.appendingPathComponent("usage-snapshot.json")
        logosDirectoryURL = self.directoryURL.appendingPathComponent("Logos", isDirectory: true)
    }

    func load() async -> StoredApplicationState {
        await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(returning: self.loadSynchronously())
            }
        }
    }

    func save(settings: PersistedSettings) async -> Bool {
        await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(returning: self.write(settings, to: self.settingsURL))
            }
        }
    }

    func save(snapshot: UsageSnapshot) async -> Bool {
        await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(returning: self.write(snapshot, to: self.snapshotURL))
            }
        }
    }
    func flush() async {
        await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume()
            }
        }
    }

    private func loadSynchronously() -> StoredApplicationState {
        var settings = PersistedSettings(executablePath: nil)
        if let data = try? Data(contentsOf: settingsURL),
           let decoded = try? JSONDecoder().decode(PersistedSettings.self, from: data) {
            settings = decoded
        }
        let snapshot: UsageSnapshot?
        if let data = try? Data(contentsOf: snapshotURL) {
            snapshot = try? JSONDecoder().decode(UsageSnapshot.self, from: data)
        } else {
            snapshot = nil
        }
        return StoredApplicationState(settings: settings, snapshot: snapshot)
    }

    private func write<Value: Encodable>(_ value: Value, to destination: URL) -> Bool {
        do {
            try ensurePrivateDirectory()
            let data = try JSONEncoder().encode(value)
            try writeAtomically(data, to: destination)
            return true
        } catch {
            return false
        }
    }

    private func ensurePrivateDirectory() throws {
        try fileManager.createDirectory(
            at: directoryURL,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: NSNumber(value: Int16(0o700))]
        )
        guard Darwin.chmod(directoryURL.path, mode_t(S_IRWXU)) == 0 else {
            throw PersistenceFailure.fileSystem
        }
    }

    private func writeAtomically(_ data: Data, to destination: URL) throws {
        let temporary = directoryURL.appendingPathComponent(".\(destination.lastPathComponent).\(UUID().uuidString).tmp")
        let descriptor = Darwin.open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, mode_t(S_IRUSR | S_IWUSR))
        guard descriptor >= 0 else { throw PersistenceFailure.fileSystem }
        var openDescriptor = descriptor
        defer {
            if openDescriptor >= 0 { _ = Darwin.close(openDescriptor) }
            try? fileManager.removeItem(at: temporary)
        }

        let wroteAllBytes = data.withUnsafeBytes { buffer -> Bool in
            guard let baseAddress = buffer.baseAddress else { return data.isEmpty }
            var offset = 0
            while offset < buffer.count {
                let written = Darwin.write(descriptor, baseAddress.advanced(by: offset), buffer.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                if written == 0 { return false }
                offset += written
            }
            return true
        }
        guard wroteAllBytes, Darwin.fsync(descriptor) == 0, Darwin.close(descriptor) == 0 else {
            throw PersistenceFailure.fileSystem
        }
        openDescriptor = -1
        guard Darwin.rename(temporary.path, destination.path) == 0 else {
            throw PersistenceFailure.fileSystem
        }
    }
}

private enum PersistenceFailure: Error {
    case fileSystem
}
