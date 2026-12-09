import Darwin
import Foundation

enum ClaudeBridge {
    static let commandArgument = "--capture-claude-status"
    static let wrapArgument = "--wrap-claude-status"
    static var directory: URL { Storage.directory.appendingPathComponent("Claude", isDirectory: true) }
    static var snapshotURL: URL { directory.appendingPathComponent("snapshot.json") }

    static func capture(original: String? = nil) -> Int32 {
        let observed = Date()
        return relay(original: original, input: .standardInput, output: .standardOutput) { data in
            guard let snapshot = try? QuotaParser.claude(data, at: observed) else { return }
            try? publish(snapshot)
        }
    }

    static func relay(original: String?, input: FileHandle, output: FileHandle,
                      observe: (Data) -> Void) -> Int32 {
        let child = original.map { command -> Process in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/bash")
            process.arguments = ["-c", command]
            return process
        }
        var forwarding: FileHandle?
        if let child {
            let pipe = Pipe()
            child.standardInput = pipe
            child.standardOutput = output
            child.standardError = FileHandle.standardError
            do { try child.run() } catch { return 126 }
            try? pipe.fileHandleForReading.close()
            forwarding = pipe.fileHandleForWriting
            if let forwarding { _ = fcntl(forwarding.fileDescriptor, F_SETNOSIGPIPE, 1) }
        }

        let limit = 1_048_576
        var data = Data()
        var withinLimit = true
        while let part = try? input.read(upToCount: 65_536), !part.isEmpty {
            if let destination = forwarding {
                do { try destination.write(contentsOf: part) }
                catch { try? destination.close(); forwarding = nil }
            }
            if withinLimit, data.count + part.count <= limit {
                data.append(part)
            } else {
                withinLimit = false
                data.removeAll(keepingCapacity: false)
            }
        }

        try? forwarding?.close()
        if withinLimit { observe(data) }
        guard let child else { return 0 }
        child.waitUntilExit()
        return child.terminationReason == .uncaughtSignal ? 128 + child.terminationStatus : child.terminationStatus
    }

    static func publish(_ snapshot: Snapshot, in folder: URL = directory) throws {
        try Storage.prepare(folder)
        let lockPath = folder.appendingPathComponent("publish.lock").path
        let lock = open(lockPath, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
        guard lock >= 0 else { throw QuotaError.message("Could not open the Claude snapshot lock.") }
        defer { close(lock) }
        guard flock(lock, LOCK_EX) == 0 else { throw QuotaError.message("Could not lock the Claude snapshot.") }
        defer { flock(lock, LOCK_UN) }
        let destination = folder.appendingPathComponent("snapshot.json")
        if let previous = Storage.read(Snapshot.self, at: destination), previous.observed >= snapshot.observed { return }
        try Storage.write(snapshot, at: destination)
    }
}

struct ClaudeSetup {
    let settingsURL: URL
    let stateURL: URL
    let executable: String

    static var current: ClaudeSetup {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let config = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"].flatMap {
            $0.hasPrefix("/") ? URL(fileURLWithPath: $0, isDirectory: true) : nil
        } ?? home.appendingPathComponent(".claude", isDirectory: true)
        return ClaudeSetup(settingsURL: config.appendingPathComponent("settings.json"),
                           stateURL: ClaudeBridge.directory.appendingPathComponent("installation.json"),
                           executable: Bundle.main.executablePath ?? "")
    }

    struct Installation: Codable {
        var settingsPath: String
        var originalCommand: String?
        var installedCommand: String
    }

    private func quote(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\"'\"'") + "'"
    }

    var manualCommand: String { quote(executable) + " " + ClaudeBridge.commandArgument }

    func wrapping(_ original: String?) -> String {
        guard let original else { return manualCommand }
        return quote(executable) + " " + ClaudeBridge.wrapArgument + " " + quote(original)
    }

    private func settingsData() throws -> Data? {
        guard FileManager.default.fileExists(atPath: settingsURL.path) else { return nil }
        let values = try settingsURL.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey])
        guard values.isSymbolicLink != true, values.isRegularFile == true, (values.fileSize ?? 0) <= 1_048_576 else {
            throw QuotaError.message("Claude settings require manual setup. The settings file is linked, non-regular, or too large.")
        }
        return try Data(contentsOf: settingsURL)
    }

    private func read() throws -> (Data?, JSONObject) {
        let data = try settingsData()
        guard let data else { return (nil, [:]) }
        guard let settings = try? JSONSerialization.jsonObject(with: data) as? JSONObject else {
            throw QuotaError.message("Claude settings require manual setup. The file is not a plain JSON object.")
        }
        return (data, settings)
    }

    var installed: Bool {
        guard let installation = Storage.read(Installation.self, at: stateURL),
              installation.settingsPath == settingsURL.path, let (_, settings) = try? read(),
              let line = settings["statusLine"] as? JSONObject else { return false }
        return line["command"] as? String == installation.installedCommand
    }

    func preview() throws -> String {
        let (_, settings) = try read()
        if let raw = settings["statusLine"] {
            guard let line = raw as? JSONObject, line["type"] as? String == "command",
                  let command = line["command"] as? String, !command.isEmpty,
                  !command.contains(ClaudeBridge.commandArgument),
                  !command.contains(ClaudeBridge.wrapArgument) else {
                throw QuotaError.message("Claude settings require manual setup for this status-line configuration.")
            }
            return wrapping(command)
        }
        return manualCommand
    }

    func install(expectedCommand: String) throws {
        let (before, settings) = try read()
        guard try preview() == expectedCommand else {
            throw QuotaError.message("The status line changed. Review the new command before installing.")
        }
        var updated = settings
        var line = settings["statusLine"] as? JSONObject ?? ["type": "command"]
        let original = line["command"] as? String
        guard wrapping(original) == expectedCommand else {
            throw QuotaError.message("The status line changed. Review the new command before installing.")
        }
        line["command"] = expectedCommand
        updated["statusLine"] = line
        try Storage.prepare(stateURL.deletingLastPathComponent())
        try Storage.prepare(settingsURL.deletingLastPathComponent())
        try Storage.write(Installation(settingsPath: settingsURL.path, originalCommand: original,
                                       installedCommand: expectedCommand), at: stateURL)
        try write(updated, expected: before)
    }

    func uninstall() throws {
        guard let installation = Storage.read(Installation.self, at: stateURL),
              installation.settingsPath == settingsURL.path else {
            throw QuotaError.message("No installation record is available for these Claude settings.")
        }
        let (before, settings) = try read()
        guard var line = settings["statusLine"] as? JSONObject,
              line["command"] as? String == installation.installedCommand else {
            throw QuotaError.message("Claude’s command changed after setup. Review its settings before removing the helper.")
        }
        var updated = settings
        if let original = installation.originalCommand {
            line["command"] = original
            updated["statusLine"] = line
        } else {
            guard Set(line.keys).isSubset(of: ["type", "command"]), line["type"] as? String == "command" else {
                throw QuotaError.message("Claude’s status-line options changed. Remove the helper manually to keep those options.")
            }
            updated.removeValue(forKey: "statusLine")
        }
        try write(updated, expected: before)
        try FileManager.default.removeItem(at: stateURL)
    }

    private func write(_ settings: JSONObject, expected: Data?) throws {
        guard try settingsData() == expected else {
            throw QuotaError.message("Claude settings changed during setup. Review the current file and retry.")
        }
        var data = try JSONSerialization.data(withJSONObject: settings, options: [.prettyPrinted, .sortedKeys])
        data.append(10)
        try data.write(to: settingsURL, options: .atomic)
    }
}
