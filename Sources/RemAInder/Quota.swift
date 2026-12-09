import Foundation

enum Provider: String, Codable, CaseIterable, Identifiable, Sendable {
    case antigravity, codex, claude
    var id: Self { self }
    var name: String {
        switch self {
        case .antigravity: "Antigravity CLI"
        case .codex: "Codex CLI"
        case .claude: "Claude Code"
        }
    }
    var executable: String {
        switch self {
        case .antigravity: "agy"
        case .codex: "codex"
        case .claude: "claude"
        }
    }
    var glyph: String {
        switch self {
        case .antigravity: "sparkle"
        case .codex: "terminal.fill"
        case .claude: "asterisk"
        }
    }
}

enum PercentageMode: String, Codable, CaseIterable {
    case remaining, consumed
    var title: String { rawValue.capitalized }
}

enum IntervalUnit: String, Codable, CaseIterable {
    case seconds, minutes, hours
    var multiplier: Int {
        switch self {
        case .seconds: 1
        case .minutes: 60
        case .hours: 3600
        }
    }
    var range: ClosedRange<Int> {
        switch self {
        case .seconds: 5...300
        case .minutes: 1...120
        case .hours: 1...24
        }
    }

    func value(for seconds: Int) -> Int {
        min(range.upperBound, max(range.lowerBound, Int((Double(seconds) / Double(multiplier)).rounded())))
    }

    func duration(for value: Int) -> Int? {
        range.contains(value) ? value * multiplier : nil
    }
}

struct ProviderSettings: Codable, Equatable {
    var enabled = true
    var path: String?
    var selection: String?
    var notify = false
    var threshold = 15
}

struct Preferences: Codable, Equatable {
    var automatic = true
    var refreshOnOpen = true
    var interval = 180
    var unit: IntervalUnit = .minutes
    var mode: PercentageMode = .remaining
    var compact = false
    var order = Provider.allCases
    var providers: [Provider: ProviderSettings] = [:]
    subscript(provider: Provider) -> ProviderSettings {
        get { providers[provider, default: ProviderSettings()] }
        set { providers[provider] = newValue }
    }
}

struct QuotaWindow: Codable, Equatable, Identifiable, Sendable {
    var bucket: String
    var bucketName: String
    var key: String
    var label: String
    var minutes: Int?
    var used: Double?
    var remainingCount: Double?
    var limitCount: Double?
    var countUnit: String?
    var reset: Date?
    var observed: Date
    var id: String { "\(bucket.count):\(bucket)\(key)" }
    var title: String { "\(bucketName) · \(label)" }

    func percentage(_ mode: PercentageMode) -> Double? {
        guard let used, used.isFinite else { return nil }
        let bounded = min(100, max(0, used))
        return mode == .consumed ? bounded : 100 - bounded
    }

    func hasReset(at date: Date) -> Bool {
        reset.map { $0 <= date } ?? false
    }

    func isStale(at date: Date, interval: Int) -> Bool {
        hasReset(at: date) || date.timeIntervalSince(observed) > Double(max(300, interval * 2))
    }
}

struct Snapshot: Codable, Equatable, Sendable {
    var provider: Provider
    var source: String
    var observed: Date
    var windows: [QuotaWindow]
    var version: String?
    var account: String?

    func window(selection: String?) -> QuotaWindow? {
        if let selection { return windows.first { $0.id == selection } }
        return windows.first { $0.used != nil || $0.remainingCount != nil } ?? windows.first
    }
}

enum QuotaError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self { case let .message(value): value }
    }
}

enum Storage {
    static var directory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/RemAInder", isDirectory: true)
    }

    static func prepare(_ directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                               attributes: [.posixPermissions: 0o700])
    }

    static func read<T: Decodable>(_ type: T.Type, at url: URL) -> T? {
        guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              size <= 4_194_304, let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    static func write<T: Encodable>(_ value: T, at url: URL) throws {
        try JSONEncoder().encode(value).write(to: url, options: .atomic)
    }
}

struct Cache: Codable {
    var schema = 1
    var snapshots: [Provider: Snapshot] = [:]
    var notificationCycles: [String: Date] = [:]
}

let developerURL: URL = {
    var url = URLComponents()
    url.scheme = "https"
    url.host = "vriksh.ca"
    url.path = "/"
    url.queryItems = [
        URLQueryItem(name: "utm_source", value: "remainder"),
        URLQueryItem(name: "utm_medium", value: "desktop_app"),
        URLQueryItem(name: "utm_campaign", value: "remainder_macos"),
        URLQueryItem(name: "utm_content", value: "about_developer_link")
    ]
    return url.url!
}()


func resetCountdown(until reset: Date, from now: Date) -> String {
    let difference = reset.timeIntervalSince(now)
    guard difference >= 60 else { return "less than 1 min" }
    let total = Int(difference / 60)
    let days = total / 1_440
    let hours = total / 60 % 24
    let minutes = total % 60
    var parts: [String] = []
    if days > 0 { parts.append("\(days) " + (days == 1 ? "day" : "days")) }
    if hours > 0 { parts.append("\(hours) " + (hours == 1 ? "hr" : "hrs")) }
    if minutes > 0 { parts.append("\(minutes) " + (minutes == 1 ? "min" : "mins")) }
    return parts.joined(separator: ", ")
}
