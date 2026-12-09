import CryptoKit
import Darwin
import Foundation

@MainActor
final class CodexClient {
    var onSnapshot: ((Snapshot) -> Void)?
    var onAccountChange: (() -> Void)?
    private var process: Process?
    private var input: FileHandle?
    private var output: FileHandle?
    private var errors: FileHandle?
    private var buffer = Data()
    private var stderr = Data()
    private var nextID = 0
    private var awaiting: [Int: (CheckedContinuation<JSONObject, Error>, DispatchWorkItem)] = [:]
    private var initialized = false
    private var snapshot: Snapshot?
    private var account: String?
    private var accountEpoch = 0
    private var reportedVersion: String?
    private var executable: URL?

    func fetch(_ url: URL) async throws -> Snapshot {
        if executable != url || process?.isRunning != true {
            disconnect()
            try start(url)
        }
        if !initialized {
            let response = try await request("initialize", params: [
                "clientInfo": ["name": "remainder", "title": "RemAInder", "version": "1.0.0"]
            ])
            reportedVersion = (response["userAgent"] as? String)?.split(separator: " ").first.map(String.init)
            try send(["method": "initialized"])
            initialized = true
        }
        let epoch = accountEpoch
        let identity = try await request("account/read", params: ["refreshToken": false])
        let currentAccount = (identity["account"] as? JSONObject).map(Self.fingerprint)
        if currentAccount != account {
            if let account, currentAccount != account { onAccountChange?() }
            snapshot = nil
            account = currentAccount
        }
        guard currentAccount != nil else {
            onAccountChange?()
            throw QuotaError.message("Sign in to Codex CLI with ChatGPT in Terminal, then retry.")
        }
        if (identity["account"] as? JSONObject)?["type"] as? String == "apiKey" {
            onAccountChange?()
            throw QuotaError.message("Codex subscription quotas require a ChatGPT sign-in. Check the CLI’s authentication mode.")
        }
        let result = try await request("account/rateLimits/read")
        guard epoch == accountEpoch else { throw CancellationError() }
        var parsed = try QuotaParser.codex(result, at: .now)
        parsed.version = reportedVersion
        parsed.account = currentAccount
        snapshot = parsed
        return parsed
    }

    private static func fingerprint(_ object: JSONObject) -> String {
        let data = try? JSONSerialization.data(withJSONObject: object, options: .sortedKeys)
        return SHA256.hash(data: data ?? Data()).description
    }

    private func start(_ url: URL) throws {
        let child = CLI.configuredProcess(url, ["app-server"])
        let stdin = Pipe(), stdout = Pipe(), errorPipe = Pipe()
        child.standardInput = stdin
        child.standardOutput = stdout
        child.standardError = errorPipe
        process = child
        executable = url
        input = stdin.fileHandleForWriting
        output = stdout.fileHandleForReading
        errors = errorPipe.fileHandleForReading
        if let input { _ = fcntl(input.fileDescriptor, F_SETNOSIGPIPE, 1) }
        output?.readabilityHandler = { [weak self, weak child] handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil }
            DispatchQueue.main.async {
                guard let self, let child, self.process === child else { return }
                if !data.isEmpty { self.consume(data) }
            }
        }
        errors?.readabilityHandler = { [weak self, weak child] handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil }
            DispatchQueue.main.async {
                guard let self, let child, self.process === child, self.stderr.count < 16_384 else { return }
                self.stderr.append(data.prefix(16_384 - self.stderr.count))
            }
        }
        child.terminationHandler = { [weak self] child in
            DispatchQueue.main.async {
                guard let self, self.process === child else { return }
                self.disconnect(error: CLI.diagnostic(self.stderr, provider: .codex))
            }
        }
        do {
            try child.run()
            try stdin.fileHandleForReading.close()
            try stdout.fileHandleForWriting.close()
            try errorPipe.fileHandleForWriting.close()
        } catch {
            disconnect()
            throw QuotaError.message("macOS could not start Codex App Server.")
        }
    }

    private func request(_ method: String, params: JSONObject? = nil) async throws -> JSONObject {
        try Task.checkCancellation()
        nextID += 1
        let id = nextID
        return try await withCheckedThrowingContinuation { continuation in
            let timer = DispatchWorkItem { [weak self] in
                self?.disconnect(error: QuotaError.message("Codex App Server timed out. Try again."))
            }
            awaiting[id] = (continuation, timer)
            DispatchQueue.main.asyncAfter(deadline: .now() + 15, execute: timer)
            var message: JSONObject = ["id": id, "method": method]
            message["params"] = params
            do { try send(message) } catch { disconnect(error: error) }
        }
    }

    private func send(_ value: JSONObject) throws {
        guard let input else { throw QuotaError.message("Codex App Server disconnected.") }
        var data = try JSONSerialization.data(withJSONObject: value)
        data.append(10)
        try input.write(contentsOf: data)
    }

    private func consume(_ data: Data) {
        if buffer.count + data.count > 1_048_576 {
            disconnect(error: QuotaError.message("Codex App Server exceeded the response limit."))
            return
        }
        buffer.append(data)
        while let newline = buffer.firstIndex(of: 10) {
            let line = Data(buffer[..<newline])
            buffer.removeSubrange(...newline)
            if let message = try? QuotaParser.object(line) { receive(message) }
        }
    }

    private func receive(_ message: JSONObject) {
        if let id = message["id"] as? Int, let (continuation, timer) = awaiting.removeValue(forKey: id) {
            timer.cancel()
            if let result = message["result"] as? JSONObject {
                continuation.resume(returning: result)
            } else {
                let data = ((message["error"] as? JSONObject)?["message"] as? String ?? "").data(using: .utf8) ?? Data()
                continuation.resume(throwing: CLI.diagnostic(data, provider: .codex))
            }
            return
        }
        switch message["method"] as? String {
        case "account/updated":
            accountEpoch += 1
            snapshot = nil
            account = nil
            onAccountChange?()
        case "account/rateLimits/updated":
            guard let snapshot, let params = message["params"] as? JSONObject,
                  let update = try? QuotaParser.codex(params, at: .now, previous: snapshot, sparse: true) else { return }
            self.snapshot = update
            onSnapshot?(update)
        default:
            break
        }
    }

    func disconnect(error: Error = CancellationError()) {
        initialized = false
        buffer.removeAll()
        stderr.removeAll()
        output?.readabilityHandler = nil
        errors?.readabilityHandler = nil
        try? input?.close()
        input = nil
        output = nil
        errors = nil
        process?.terminationHandler = nil
        if let process { CLI.stop(process) }
        process = nil
        for (continuation, timer) in awaiting.values {
            timer.cancel()
            continuation.resume(throwing: error)
        }
        awaiting.removeAll()
    }

    func resetSource() {
        disconnect()
        snapshot = nil
        account = nil
        accountEpoch += 1
    }
}
