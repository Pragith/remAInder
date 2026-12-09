import Foundation
import XCTest
@testable import RemAInder

final class RemAInderTests: XCTestCase {
    private let reference = Date(timeIntervalSince1970: 1_796_822_400)

    private func fixture(_ name: String) throws -> Data {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: name, withExtension: "json"))
        return try Data(contentsOf: url)
    }

    func testAntigravityGroupsAndCountOnlyQuota() throws {
        let snapshot = try QuotaParser.antigravity(fixture("antigravity"), at: reference)
        XCTAssertEqual(snapshot.windows.count, 4)
        XCTAssertEqual(snapshot.window(selection: nil)?.key, "gemini-5h")
        XCTAssertEqual(try XCTUnwrap(snapshot.window(selection: nil)?.percentage(.remaining)), 95.359617, accuracy: 0.000001)
        let count = try XCTUnwrap(snapshot.windows.first { $0.key == "3p-credits" })
        XCTAssertEqual(count.remainingCount, 15)
        XCTAssertNil(count.percentage(.remaining))
        XCTAssertNil(snapshot.windows.first { $0.key == "3p-weekly" }?.reset)
        XCTAssertNil(snapshot.window(selection: "removed"))
    }

    func testCodexMultiBucketAndSparseUpdate() throws {
        let result = try QuotaParser.object(fixture("codex"))
        let original = try QuotaParser.codex(result, at: reference)
        XCTAssertEqual(original.windows.count, 4)
        XCTAssertEqual(original.window(selection: nil)?.used, 38.25)
        let update = try QuotaParser.codex(["rateLimits": ["limitId": "codex", "primary": ["usedPercent": 40]]],
                                         at: reference.addingTimeInterval(10), previous: original, sparse: true)
        XCTAssertEqual(update.window(selection: nil)?.used, 40)
        XCTAssertEqual(update.window(selection: nil)?.reset, original.window(selection: nil)?.reset)
        XCTAssertEqual(update.window(selection: nil)?.minutes, 300)
        XCTAssertEqual(update.windows.filter { $0.key != "primary" }, original.windows.filter { $0.key != "primary" })
        XCTAssertEqual(update.windows.first { $0.bucket == "codex_other" }, original.windows.first { $0.bucket == "codex_other" })
        let legacy = try QuotaParser.codex(["rateLimits": try XCTUnwrap(result["rateLimits"])], at: reference)
        XCTAssertEqual(legacy.windows.first?.used, 99)
        XCTAssertNil(legacy.windows.first?.reset)
    }

    func testClaudeMissingWindowsAndNewestSnapshotWins() throws {
        let captured = try fixture("claude")
        let snapshot = try XCTUnwrap(QuotaParser.claude(captured, at: reference))
        XCTAssertEqual(snapshot.windows.map(\.key), ["five_hour", "spend_limit"])
        XCTAssertEqual(snapshot.windows.last?.remainingCount, 19)
        XCTAssertNil(snapshot.windows.last?.used)
        XCTAssertNil(try QuotaParser.claude(Data("{}".utf8), at: reference))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let newer = try XCTUnwrap(QuotaParser.claude(Data(#"{"rate_limits":{"seven_day":{"used_percentage":2}}}"#.utf8),
                                                    at: reference.addingTimeInterval(2)))
        try ClaudeBridge.publish(newer, in: folder)
        try ClaudeBridge.publish(snapshot, in: folder)
        let stored = Storage.read(Snapshot.self, at: folder.appendingPathComponent("snapshot.json"))
        XCTAssertEqual(stored, newer)
        let persistedJSON = try String(contentsOf: folder.appendingPathComponent("snapshot.json"), encoding: .utf8)
        XCTAssertFalse(persistedJSON.contains("REDACTED"))
    }

    func testClaudeSetupPreservesOriginalCommandAndLaterEdits() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Storage.prepare(folder)
        defer { try? FileManager.default.removeItem(at: folder) }
        let settings = folder.appendingPathComponent("settings.json")
        let helper = folder.appendingPathComponent("helper with 'single' quote")
        let setup = ClaudeSetup(settingsURL: settings, stateURL: folder.appendingPathComponent("state.json"),
                                executable: helper.path)
        let previous = "printf 'original:'; /bin/cat; exit 37"
        let original: JSONObject = ["statusLine": ["type": "command", "command": previous, "padding": 2], "model": "original"]
        try JSONSerialization.data(withJSONObject: original).write(to: settings)
        let command = try setup.preview()
        try setup.install(expectedCommand: command)
        XCTAssertTrue(setup.installed)

        XCTAssertTrue(command.contains(ClaudeBridge.wrapArgument))
        let input = Pipe(), output = Pipe()
        let payload = Data("{\"example\":true}\n".utf8)
        try input.fileHandleForWriting.write(contentsOf: payload)
        try input.fileHandleForWriting.close()
        var observed: Data?
        let exitStatus = ClaudeBridge.relay(original: previous, input: input.fileHandleForReading,
                                            output: output.fileHandleForWriting) { observed = $0 }
        try output.fileHandleForWriting.close()
        let previousOutput = try output.fileHandleForReading.readToEnd()
        XCTAssertEqual(exitStatus, 37)
        XCTAssertEqual(previousOutput, Data("original:".utf8) + payload)
        XCTAssertEqual(observed, payload)

        var modified = try QuotaParser.object(Data(contentsOf: settings))
        modified["model"] = "updated"
        try JSONSerialization.data(withJSONObject: modified).write(to: settings)
        try setup.uninstall()
        let restored = try QuotaParser.object(Data(contentsOf: settings))
        XCTAssertEqual(restored["model"] as? String, "updated")
        XCTAssertEqual((restored["statusLine"] as? JSONObject)?["command"] as? String, previous)
        XCTAssertEqual((restored["statusLine"] as? JSONObject)?["padding"] as? Int, 2)
    }

    func testClaudeSetupDetectsInterveningChange() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Storage.prepare(folder)
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appendingPathComponent("settings.json")
        let setup = ClaudeSetup(settingsURL: path, stateURL: folder.appendingPathComponent("state.json"),
                                executable: "/Applications/RemAInder.app/Contents/MacOS/RemAInder")
        let proposed = try setup.preview()
        let data = Data(#"{"statusLine":{"type":"command","command":"echo later"}}"#.utf8)
        try data.write(to: path)
        XCTAssertThrowsError(try setup.install(expectedCommand: proposed))
        XCTAssertEqual(try Data(contentsOf: path), data)
    }

    @MainActor
    func testIntervalPercentAndResetDisplay() {
        XCTAssertEqual(IntervalUnit.seconds.value(for: 180), 180)
        XCTAssertEqual(IntervalUnit.hours.value(for: 180), 1)
        XCTAssertEqual(IntervalUnit.minutes.duration(for: 120), 7200)
        XCTAssertNil(IntervalUnit.seconds.duration(for: 4))
        XCTAssertNil(IntervalUnit.hours.duration(for: 25))
        let value = QuotaWindow(bucket: "codex", bucketName: "Codex", key: "primary", label: "5 hours",
                                used: 23.5, reset: reference.addingTimeInterval(500), observed: reference)
        XCTAssertEqual(value.percentage(.remaining), 76.5)
        XCTAssertEqual(value.percentage(.consumed), 23.5)
        XCTAssertFalse(value.isStale(at: reference.addingTimeInterval(300), interval: 60))
        XCTAssertTrue(value.isStale(at: reference.addingTimeInterval(301), interval: 60))
        XCTAssertNil(formattedPercent(value, mode: .remaining, at: reference.addingTimeInterval(500)))
        XCTAssertEqual(developerURL.absoluteString, "https://vriksh.ca/?utm_source=remainder&utm_medium=desktop_app&utm_campaign=remainder_macos&utm_content=about_developer_link")
    }

    func testResetCountdownUsesDaysHoursAndMinutes() {
        XCTAssertEqual(resetCountdown(until: reference.addingTimeInterval(94_530), from: reference),
                       "1 day, 2 hrs, 15 mins")
        XCTAssertEqual(resetCountdown(until: reference.addingTimeInterval(86_400), from: reference), "1 day")
        XCTAssertEqual(resetCountdown(until: reference.addingTimeInterval(3_660), from: reference), "1 hr, 1 min")
        XCTAssertEqual(resetCountdown(until: reference.addingTimeInterval(59), from: reference), "less than 1 min")
    }

    @MainActor
    func testSettingsProviderOrderPersistsAndFiltersDisabledProviders() throws {
        let suite = "ca.vriksh.remainder.tests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let monitor = Monitor(mock: true, defaults: defaults)
        defer { monitor.stop() }
        monitor.update { $0[.codex].enabled = false; $0.automatic = false }
        monitor.move(.claude, by: -1)
        XCTAssertEqual(monitor.enabled, [.antigravity, .claude])
        monitor.move(.claude, by: -1)
        XCTAssertEqual(monitor.enabled, [.claude, .antigravity])
        XCTAssertEqual(monitor.preferences.order, [.claude, .antigravity, .codex])
        XCTAssertFalse(monitor.canMove(.claude, by: -1))
        let reopened = Monitor(mock: true, defaults: defaults)
        XCTAssertEqual(reopened.enabled, [.claude, .antigravity])
        reopened.stop()
    }

    @MainActor
    func testRefreshCoalescesAndDisabledProviderRejectsLateResult() async throws {
        let suite = "ca.vriksh.remainder.tests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        var calls = 0
        var pending: CheckedContinuation<Void, Never>?
        let monitor = Monitor(defaults: defaults, directory: folder) { provider in
            calls += 1
            await withCheckedContinuation { pending = $0 }
            return Snapshot(provider: provider, source: "Fixture", observed: .now, windows: [])
        }
        defer { monitor.stop() }
        monitor.update { $0.automatic = false }
        monitor.refresh(.codex)
        monitor.refresh(.codex)
        for _ in 0..<20 where pending == nil { await Task.yield() }
        XCTAssertEqual(calls, 1)
        monitor.update { $0[.codex].enabled = false }
        pending?.resume()
        await Task.yield()
        XCTAssertNil(monitor.live[.codex])
        XCTAssertFalse(monitor.refreshing.contains(.codex))
    }

    @MainActor
    func testAutomaticPollingUsesCommittedIntervalAndStopsWhenDisabled() async throws {
        let suite = "ca.vriksh.remainder.tests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        var calls = 0
        let monitor = Monitor(defaults: defaults, directory: folder) { provider in
            calls += 1
            return Snapshot(provider: provider, source: "Fixture", observed: .now, windows: [])
        }
        defer { monitor.stop() }
        monitor.update { $0[.antigravity].enabled = false; $0[.claude].enabled = false }
        for _ in 0..<40 where calls < 1 { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(calls, 1)
        monitor.update { $0.interval = 5; $0.unit = .seconds }
        for _ in 0..<110 where calls < 2 { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(calls, 2)
        monitor.update { $0.automatic = false }
        monitor.popoverOpened()
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(calls, 2)
        monitor.refresh(.codex)
        for _ in 0..<40 where calls < 3 { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(calls, 3)
    }
}
