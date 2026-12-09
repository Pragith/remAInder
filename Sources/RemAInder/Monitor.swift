import AppKit
import Foundation
import Combine
import ServiceManagement
import UserNotifications

@MainActor
final class Monitor: ObservableObject {
    @Published var preferences: Preferences
    @Published private(set) var live: [Provider: Snapshot]
    @Published private(set) var status: [Provider: String] = [:]
    @Published private(set) var paths: [Provider: URL] = [:]
    @Published private(set) var refreshing: Set<Provider> = []
    @Published private(set) var now = Date()
    @Published private(set) var loginStatus = SMAppService.mainApp.status
    @Published var loginError: String?
    @Published private(set) var notificationPermissionMessage: String?
    @Published var storageError: String?
    let mock: Bool

    private let defaults: UserDefaults
    private let cacheURL: URL
    private let fetchOverride: ((Provider) async throws -> Snapshot)?
    private var cache: Cache
    private var tasks: [Provider: Task<Void, Never>] = [:]
    private var attempts: [Provider: Date] = [:]
    private var retries: [Provider: Int] = [:]
    private var deadlines: [Provider: Date] = [:]
    private var schedule: Task<Void, Never>?
    private var clock: Task<Void, Never>?
    private var watcher: DispatchSourceFileSystemObject?
    private var workspaceObservers: [NSObjectProtocol] = []
    private var sleeping = false
    private var quitting = false
    private let codex = CodexClient()
    private var claudeObservation: Date?
    private var checkingNotificationPermission = false

    init(mock: Bool = false, defaults: UserDefaults = .standard, directory: URL = Storage.directory,
         fetchOverride: ((Provider) async throws -> Snapshot)? = nil) {
        self.mock = mock
        self.defaults = defaults
        self.fetchOverride = fetchOverride
        cacheURL = directory.appendingPathComponent("quota-v1.json")
        let file = mock ? nil : Storage.read(Cache.self, at: cacheURL)
        cache = file?.schema == 1 ? file ?? Cache() : Cache()
        live = cache.snapshots
        let key = mock ? "mockPreferences" : "preferences"
        preferences = defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(Preferences.self, from: $0) } ?? Preferences()
        let storedOrder = preferences.order
        var seen: Set<Provider> = []
        preferences.order = (storedOrder + Provider.allCases).filter { seen.insert($0).inserted }
        if preferences.unit.duration(for: preferences.unit.value(for: preferences.interval)) != preferences.interval {
            preferences.interval = 180
            preferences.unit = .minutes
        }
        for provider in Provider.allCases { inspect(provider) }
        codex.onSnapshot = { [weak self] snapshot in
            guard let self, preferences[.codex].enabled, preferences.automatic else { return }
            accept(snapshot)
            plan()
        }
        codex.onAccountChange = { [weak self] in
            guard let self else { return }
            invalidate(.codex)
            deadlines[.codex] = nil
            plan()
        }
        if mock {
            live = Dictionary(uniqueKeysWithValues: Provider.allCases.map { ($0, mockSnapshot($0)) })
        }
    }

    var enabled: [Provider] { preferences.order.filter { preferences[$0].enabled } }

    func start() {
        guard clock == nil else { return }
        if !mock { watchClaude() }
        clock = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, !Task.isCancelled else { return }
                now = Date()
            }
        }
        let center = NSWorkspace.shared.notificationCenter
        workspaceObservers.append(center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.sleep() }
        })
        workspaceObservers.append(center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.wake() }
        })
        plan()
    }

    func stop() {
        quitting = true
        schedule?.cancel()
        clock?.cancel()
        watcher?.cancel()
        for token in workspaceObservers { NSWorkspace.shared.notificationCenter.removeObserver(token) }
        workspaceObservers.removeAll()
        for provider in Provider.allCases { cancel(provider) }
        codex.disconnect()
    }

    private func sleep() {
        sleeping = true
        schedule?.cancel()
        for provider in enabled where provider != .claude { cancel(provider) }
        codex.disconnect()
    }

    private func wake() {
        sleeping = false
        now = .now
        plan()
    }

    func popoverOpened() {
        now = .now
        if !mock { readClaude() }
        guard preferences.automatic, preferences.refreshOnOpen else { return }
        for provider in enabled where provider != .claude {
            let age = live[provider].map { now.timeIntervalSince($0.observed) } ?? .infinity
            if age >= 60, now.timeIntervalSince(attempts[provider] ?? .distantPast) >= 30,
               retries[provider] == nil || (deadlines[provider] ?? .distantPast) <= now {
                refresh(provider)
            }
        }
    }

    func update(_ change: (inout Preferences) -> Void) {
        let old = preferences
        change(&preferences)
        if let data = try? JSONEncoder().encode(preferences) {
            defaults.set(data, forKey: mock ? "mockPreferences" : "preferences")
        }
        for provider in Provider.allCases {
            let before = old[provider]
            let after = preferences[provider]
            if before.path != after.path || before.enabled != after.enabled {
                cancel(provider)
                if provider == .codex { codex.resetSource() }
                if before.path != after.path {
                    invalidate(provider)
                    if provider == .claude { claudeObservation = .now }
                }
                deadlines[provider] = nil
                retries[provider] = nil
                inspect(provider)
                if provider == .claude, after.enabled, !mock { readClaude() }
            }
            if !before.notify, after.notify { requestNotificationPermission() }
        }
        if old.interval != preferences.interval {
            for provider in enabled where retries[provider] == nil {
                deadlines[provider] = attempts[provider]?.addingTimeInterval(Double(preferences.interval))
            }
        }
        if old.automatic && !preferences.automatic {
            for provider in Provider.allCases { cancel(provider) }
            codex.disconnect()
        }
        plan()
    }

    func canMove(_ provider: Provider, by offset: Int, visibleOnly: Bool) -> Bool {
        let order = visibleOnly ? enabled : preferences.order
        guard let index = order.firstIndex(of: provider) else { return false }
        return order.indices.contains(index + offset)
    }

    func move(_ provider: Provider, by offset: Int, visibleOnly: Bool) {
        let order = visibleOnly ? enabled : preferences.order
        guard let index = order.firstIndex(of: provider), order.indices.contains(index + offset),
              let source = preferences.order.firstIndex(of: provider),
              let target = preferences.order.firstIndex(of: order[index + offset]) else { return }
        update { $0.order.swapAt(source, target) }
    }

    func setLogin(_ enabled: Bool) {
        guard !mock else { return }
        do {
            if enabled { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
            loginError = nil
        } catch {
            loginError = "macOS could not change the login item. Check System Settings → General → Login Items."
        }
        loginStatus = SMAppService.mainApp.status
        if enabled, loginStatus == .requiresApproval || loginError != nil {
            SMAppService.openSystemSettingsLoginItems()
        }
    }

    func syncSystemPermissions() {
        loginStatus = SMAppService.mainApp.status
        guard !mock, preferences.order.contains(where: { preferences[$0].notify }) else { return }
        Task {
            let settings = await UNUserNotificationCenter.current().notificationSettings()
            updateNotificationPermission(settings)
        }
    }

    func openNotificationSettings() {
        var components = URLComponents()
        components.scheme = "x-apple.systempreferences"
        components.path = "com.apple.Notifications-Settings.extension"
        if let bundleID = Bundle.main.bundleIdentifier {
            components.queryItems = [URLQueryItem(name: "id", value: bundleID)]
        }
        if let url = components.url { NSWorkspace.shared.open(url) }
    }

    private func requestNotificationPermission() {
        guard !mock, !checkingNotificationPermission else { return }
        checkingNotificationPermission = true
        Task {
            defer { checkingNotificationPermission = false }
            let center = UNUserNotificationCenter.current()
            var settings = await center.notificationSettings()
            if settings.authorizationStatus == .notDetermined {
                do {
                    _ = try await center.requestAuthorization(options: [.alert, .sound])
                    settings = await center.notificationSettings()
                } catch {
                    notificationPermissionMessage = "macOS could not request notification access."
                    openNotificationSettings()
                    return
                }
            } else if settings.authorizationStatus == .denied || settings.alertSetting == .disabled {
                openNotificationSettings()
            }
            updateNotificationPermission(settings)
        }
    }

    private func updateNotificationPermission(_ settings: UNNotificationSettings) {
        switch settings.authorizationStatus {
        case .denied:
            notificationPermissionMessage = "Allow RemAInder notifications in System Settings."
        case .authorized, .provisional, .ephemeral:
            notificationPermissionMessage = settings.alertSetting == .disabled
                ? "Enable RemAInder alerts in System Settings." : nil
        default:
            notificationPermissionMessage = nil
        }
    }

    func refreshAll() {
        for provider in enabled { refresh(provider) }
    }

    func refresh(_ provider: Provider) {
        guard !quitting, !sleeping, preferences[provider].enabled, tasks[provider] == nil else { return }
        inspect(provider)
        if !mock, provider == .claude, fetchOverride == nil {
            readClaude()
            status[provider] = live[provider] == nil
                ? "Waiting for an eligible Claude session to publish a status line."
                : "Read the latest status-line snapshot. Start or use a Claude session for a new reading."
            return
        }
        attempts[provider] = .now
        refreshing.insert(provider)
        tasks[provider] = Task { [weak self] in
            guard let self else { return }
            var outcome: Result<Snapshot, Error>
            do { outcome = .success(try await fetch(provider)) }
            catch { outcome = .failure(error) }
            guard !Task.isCancelled else { return }
            refreshing.remove(provider)
            tasks[provider] = nil
            switch outcome {
            case let .success(snapshot):
                accept(snapshot)
                status[provider] = snapshot.windows.isEmpty ? "No quota windows were reported." : "Connected"
                retries[provider] = nil
                deadlines[provider] = Date().addingTimeInterval(Double(preferences.interval))
            case .failure(is CancellationError):
                deadlines[provider] = Date().addingTimeInterval(2)
            case let .failure(error):
                status[provider] = error.localizedDescription
                let attempt = min(8, (retries[provider] ?? 0) + 1)
                retries[provider] = attempt
                let delay = min(900, max(Double(preferences.interval), pow(2, Double(attempt)) * 5))
                deadlines[provider] = Date().addingTimeInterval(delay * Double.random(in: 1...1.15))
            }
            plan()
        }
    }

    func checkConnection(_ provider: Provider) {
        if mock || provider != .claude { refresh(provider); return }
        inspect(provider)
        guard preferences[provider].enabled, let url = paths[provider], tasks[provider] == nil else { return }
        refreshing.insert(provider)
        tasks[provider] = Task { [weak self] in
            guard let self else { return }
            do {
                let version = try await CLI.run(url, ["--version"], seconds: 5)
                let auth = try await CLI.run(url, ["auth", "status"], seconds: 8)
                guard !Task.isCancelled else { return }
                let authResult = try? QuotaParser.object(auth.stdout)
                let label = Self.version(version.stdout) ?? "Claude Code"
                if authResult?["loggedIn"] as? Bool == false {
                    status[provider] = "\(label) · Sign in with claude auth login in Terminal."
                } else if authResult?["loggedIn"] as? Bool == true {
                    readClaude()
                    status[provider] = "\(label) · Signed in. Status-line data is available after an eligible session reports it."
                } else {
                    status[provider] = "\(label) · Could not verify sign-in. Run claude auth status in Terminal."
                }
            } catch {
                guard !Task.isCancelled else { return }
                status[provider] = error.localizedDescription
            }
            tasks[provider] = nil
            refreshing.remove(provider)
        }
    }

    private func inspect(_ provider: Provider) {
        guard !mock else { status[provider] = "Simulated provider"; return }
        paths[provider] = CLI.resolve(provider, override: preferences[provider].path)
        if paths[provider] == nil {
            status[provider] = preferences[provider].path == nil
                ? "Install \(provider.executable), or select its executable in Settings."
                : "The selected path is unavailable or cannot be executed."
        } else if provider == .claude {
            status[provider] = live[provider] == nil ? "Waiting for a Claude status-line snapshot." : "Claude status line"
        } else {
            status[provider] = live[provider] == nil ? "Ready to connect" : "Last saved reading available"
        }
    }

    private func fetch(_ provider: Provider) async throws -> Snapshot {
        if let fetchOverride { return try await fetchOverride(provider) }
        if mock { return mockSnapshot(provider) }
        guard let url = paths[provider] else {
            throw QuotaError.message(status[provider] ?? "Select a working CLI executable in Settings.")
        }
        if provider == .codex { return try await codex.fetch(url) }
        let versionOutput = try await CLI.run(url, ["--version"], seconds: 5)
        let version = Self.version(versionOutput.stdout)
        if let version, version.compare("1.5.22", options: .numeric) == .orderedAscending {
            throw QuotaError.message("Update Antigravity CLI to 1.5.22 or later.")
        }
        let output = try await CLI.run(url, ["usage", "--json"], seconds: 20)
        guard output.status == 0 else { throw CLI.diagnostic(output.stderr + output.stdout, provider: .antigravity) }
        var snapshot = try QuotaParser.antigravity(output.stdout, at: .now)
        snapshot.version = version
        return snapshot
    }

    private static func version(_ data: Data) -> String? {
        let value = String(decoding: data.prefix(256), as: UTF8.self)
        return value.range(of: #"[0-9]+\.[0-9]+\.[0-9]+"#, options: .regularExpression).map { String(value[$0]) }
    }

    private func cancel(_ provider: Provider) {
        tasks.removeValue(forKey: provider)?.cancel()
        refreshing.remove(provider)
    }

    private func plan() {
        schedule?.cancel()
        guard !quitting, !sleeping, preferences.automatic else { return }
        let candidates = enabled.filter { $0 != .claude && tasks[$0] == nil }.map { provider in
            let poll = deadlines[provider] ?? .distantPast
            let attempt = attempts[provider] ?? .distantPast
            let reset = live[provider]?.windows.compactMap(\.reset).map { $0.addingTimeInterval(5) }
                .filter { $0 > attempt }.min()
            return (provider, retries[provider] == nil ? min(poll, reset ?? .distantFuture) : poll)
        }
        guard let next = candidates.map(\.1).min() else { return }
        schedule = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(0, next.timeIntervalSinceNow)))
            guard let self, !Task.isCancelled else { return }
            let current = Date()
            for (provider, due) in candidates where due <= current { refresh(provider) }
            plan()
        }
    }

    private func accept(_ snapshot: Snapshot) {
        let provider = snapshot.provider
        guard preferences[provider].enabled else { return }
        let previous = live[provider]
        guard previous.map({ $0.observed <= snapshot.observed }) ?? true else { return }
        live[provider] = snapshot
        if !mock {
            cache.snapshots[provider] = snapshot
            notify(snapshot, previous: previous?.account == snapshot.account ? previous : nil)
            persist()
        }
    }

    private func invalidate(_ provider: Provider) {
        live[provider] = nil
        cache.snapshots[provider] = nil
        cache.notificationCycles = cache.notificationCycles.filter { !$0.key.hasPrefix(provider.rawValue + ":") }
        persist()
    }

    private func persist() {
        guard !mock else { return }
        do {
            try Storage.prepare(cacheURL.deletingLastPathComponent())
            try Storage.write(cache, at: cacheURL)
            storageError = nil
        } catch {
            storageError = "Could not save local quota readings."
        }
    }

    private func watchClaude() {
        do { try Storage.prepare(ClaudeBridge.directory) }
        catch { status[.claude] = "Could not open Claude’s local snapshot directory."; return }
        let descriptor = open(ClaudeBridge.directory.path, O_EVTONLY)
        guard descriptor >= 0 else { status[.claude] = "Could not watch Claude’s local snapshot directory."; return }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor, eventMask: .write, queue: .main)
        source.setEventHandler { [weak self] in self?.readClaude() }
        source.setCancelHandler { close(descriptor) }
        watcher = source
        source.resume()
        readClaude()
    }

    private func readClaude() {
        guard preferences[.claude].enabled,
              let snapshot = Storage.read(Snapshot.self, at: ClaudeBridge.snapshotURL), snapshot.provider == .claude,
              (claudeObservation ?? .distantPast) < snapshot.observed else { return }
        claudeObservation = snapshot.observed
        accept(snapshot)
        status[.claude] = snapshot.windows.isEmpty ? "No current quota windows were reported." : "Claude status line connected"
    }

    private func notify(_ snapshot: Snapshot, previous: Snapshot?) {
        let settings = preferences[snapshot.provider]
        guard settings.notify else { return }
        let date = Date()
        cache.notificationCycles = cache.notificationCycles.filter { $0.value > date }
        for window in snapshot.windows {
            guard let reset = window.reset, reset > date,
                  !window.isStale(at: date, interval: preferences.interval),
                  let remaining = window.percentage(.remaining), remaining <= Double(settings.threshold),
                  let old = previous?.windows.first(where: { $0.id == window.id }), old.reset == reset,
                  !old.isStale(at: date, interval: preferences.interval),
                  let oldRemaining = old.percentage(.remaining), oldRemaining > Double(settings.threshold) else { continue }
            let key = "\(snapshot.provider.rawValue):\(window.id):\(reset.timeIntervalSince1970)"
            guard cache.notificationCycles[key] == nil else { continue }
            let content = UNMutableNotificationContent()
            content.title = "\(snapshot.provider.name) quota is low"
            content.body = "\(window.title) · \(remaining.formatted(.number.precision(.fractionLength(0))))% remaining"
            content.sound = .default
            cache.notificationCycles[key] = reset
            UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: key, content: content, trigger: nil)) { _ in }
        }
    }

    private func mockSnapshot(_ provider: Provider) -> Snapshot {
        let date = Date()
        let used: Double = switch provider { case .antigravity: 26; case .codex: 38; case .claude: 19 }
        let bucket = provider == .antigravity ? "Gemini Models" : provider.name
        return Snapshot(provider: provider, source: "Mock data", observed: date, windows: [
            QuotaWindow(bucket: provider.rawValue, bucketName: bucket, key: "short", label: "5-hour window",
                        minutes: 300, used: used, reset: date.addingTimeInterval(7_200), observed: date),
            QuotaWindow(bucket: provider.rawValue, bucketName: bucket, key: "weekly", label: "7-day window",
                        minutes: 10_080, used: used / 2, reset: date.addingTimeInterval(182_000), observed: date)
        ])
    }
}
