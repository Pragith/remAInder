import Foundation
import Darwin

enum CLI {
    static var searchPaths: [String] {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let inherited = ProcessInfo.processInfo.environment["PATH", default: ""].split(separator: ":")
            .map(String.init).filter { $0.hasPrefix("/") }
        return ["\(home)/.local/bin", "\(home)/bin", "\(home)/.npm-global/bin",
                "/opt/homebrew/bin", "/usr/local/bin"] + inherited + ["/usr/bin", "/bin"]
    }

    static func resolve(_ provider: Provider, override: String?) -> URL? {
        let candidates = override.map { [$0] } ?? searchPaths.map { "\($0)/\(provider.executable)" }
        return candidates.first {
            guard $0.hasPrefix("/"), FileManager.default.isExecutableFile(atPath: $0) else { return false }
            var isDirectory: ObjCBool = false
            return FileManager.default.fileExists(atPath: $0, isDirectory: &isDirectory) && !isDirectory.boolValue
        }.map(URL.init(fileURLWithPath:))
    }

    static func configuredProcess(_ executable: URL, _ arguments: [String]) -> Process {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.currentDirectoryURL = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = searchPaths.joined(separator: ":")
        environment["NO_COLOR"] = "1"
        process.environment = environment
        return process
    }

    static func stop(_ process: Process) {
        guard process.isRunning else { return }
        process.terminate()
        DispatchQueue.global().asyncAfter(deadline: .now() + 1) {
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
    }

    static func diagnostic(_ data: Data, provider: Provider) -> QuotaError {
        let text = String(decoding: data, as: UTF8.self).lowercased()
        if text.contains("operation not permitted") || text.contains("permission denied") {
            return .message("The CLI hit a local permission restriction. Try its quota command in Terminal.")
        }
        if text.contains("api key") || text.contains("api-key") || text.contains("apikey") {
            return .message("Subscription quotas require an eligible account sign-in. Check the CLI’s authentication mode.")
        }
        if text.contains("unauthorized") || text.contains("401") || text.contains("sign in") || text.contains("login") || text.contains("not logged") || text.contains("authentication") {
            return .message("Sign in to \(provider.name) in Terminal and try again.")
        }
        if text.contains("unknown command") || text.contains("unknown flag") {
            return .message("Update \(provider.name) to a version that supports the quota command.")
        }
        return .message("\(provider.name) could not return quota data. Check connectivity and run the CLI in Terminal.")
    }

    struct Output {
        var stdout: Data
        var stderr: Data
        var status: Int32
    }

    @MainActor
    static func run(_ url: URL, _ arguments: [String], seconds: Double = 15) async throws -> Output {
        let command = OneShotCommand(process: configuredProcess(url, arguments))
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await command.run(seconds: seconds)
        } onCancel: {
            Task { @MainActor in command.finish(.failure(CancellationError())) }
        }
    }

    @MainActor
    private final class OneShotCommand {
        let process: Process
        let stdout = Pipe()
        let stderr = Pipe()
        var result = Output(stdout: Data(), stderr: Data(), status: 0)
        var continuation: CheckedContinuation<Output, Error>?
        var deadline: DispatchWorkItem?
        var ended = false
        var closed: Set<Int> = []

        init(process: Process) { self.process = process }

        func run(seconds: Double) async throws -> Output {
            try await withCheckedThrowingContinuation { continuation in
                self.continuation = continuation
                process.standardInput = FileHandle.nullDevice
                process.standardOutput = stdout
                process.standardError = stderr
                watch(stdout, index: 0)
                watch(stderr, index: 1)
                process.terminationHandler = { [weak self] process in
                    DispatchQueue.main.async {
                        guard let self else { return }
                        self.result.status = process.terminationStatus
                        self.ended = true
                        self.completeIfReady()
                    }
                }
                do {
                    try process.run()
                    try stdout.fileHandleForWriting.close()
                    try stderr.fileHandleForWriting.close()
                    let timer = DispatchWorkItem { [weak self] in
                        self?.finish(.failure(QuotaError.message("The CLI timed out. Try again when it is responsive.")))
                    }
                    deadline = timer
                    DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: timer)
                } catch {
                    finish(.failure(QuotaError.message("macOS could not start the selected CLI executable.")))
                }
            }
        }

        func watch(_ pipe: Pipe, index: Int) {
            pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
                let data = handle.availableData
                if data.isEmpty { handle.readabilityHandler = nil }
                DispatchQueue.main.async {
                    guard let self, self.continuation != nil else { return }
                    if data.isEmpty { self.closed.insert(index) }
                    if self.result.stdout.count + self.result.stderr.count + data.count > 1_048_576 {
                        self.finish(.failure(QuotaError.message("The CLI response exceeded the output limit.")))
                    } else {
                        if index == 0 { self.result.stdout.append(data) } else { self.result.stderr.append(data) }
                        self.completeIfReady()
                    }
                }
            }
        }

        func completeIfReady() {
            if ended && closed.count == 2 { finish(.success(result)) }
        }

        func finish(_ result: Result<Output, Error>) {
            guard let continuation else { return }
            self.continuation = nil
            deadline?.cancel()
            process.terminationHandler = nil
            stdout.fileHandleForReading.readabilityHandler = nil
            stderr.fileHandleForReading.readabilityHandler = nil
            CLI.stop(process)
            continuation.resume(with: result)
        }
    }
}
