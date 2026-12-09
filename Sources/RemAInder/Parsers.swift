import CoreFoundation
import Foundation

typealias JSONObject = [String: Any]

enum QuotaParser {
    static func object(_ data: Data) throws -> JSONObject {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? JSONObject else {
            throw QuotaError.message("The CLI returned an unrecognized JSON response. Check the installed version.")
        }
        return object
    }

    static func number(_ value: Any?) -> Double? {
        if let value = value as? NSNumber, CFBooleanGetTypeID() != CFGetTypeID(value), value.doubleValue.isFinite {
            return value.doubleValue
        }
        if let value = value as? String, let number = Double(value), number.isFinite { return number }
        return nil
    }

    static func date(_ value: Any?) -> Date? {
        if let seconds = number(value), seconds > 0, seconds < 32_503_680_000 {
            return Date(timeIntervalSince1970: seconds)
        }
        guard let string = value as? String else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let fractional = formatter.date(from: string)
        formatter.formatOptions = [.withInternetDateTime]
        guard let date = fractional ?? formatter.date(from: string), date.timeIntervalSince1970 > 0 else { return nil }
        return date
    }

    static func duration(_ minutes: Int) -> String {
        if minutes.isMultiple(of: 1440) { return "\(minutes / 1440)-day window" }
        if minutes.isMultiple(of: 60) { return "\(minutes / 60)-hour window" }
        return "\(minutes)-minute window"
    }

    static func antigravity(_ data: Data, at now: Date) throws -> Snapshot {
        let envelope = try object(data)
        guard let command = envelope["command"] as? JSONObject,
              let result = command["data"] as? JSONObject,
              let groups = result["groups"] as? [JSONObject] else {
            throw QuotaError.message("Antigravity returned no quota data. Sign in with a Google account in agy and retry.")
        }
        var windows: [QuotaWindow] = []
        for group in groups {
            let name = (group["name"] ?? group["label"] ?? group["display_name"] ?? group["title"]) as? String
            guard let id = group["id"] as? String ?? name else { continue }
            for bucket in group["buckets"] as? [JSONObject] ?? [] {
                let title = (bucket["label"] ?? bucket["name"] ?? bucket["title"] ?? bucket["display_name"]) as? String
                guard let key = bucket["id"] as? String ?? title else { continue }
                let combined = (key + " " + (title ?? "")).lowercased()
                let minutes: Int?
                if combined.contains("five") || combined.contains("5_hour") || combined.contains("5h") || combined.contains("5-hour") || combined.contains("5 hour") {
                    minutes = 300
                } else if combined.contains("week") || combined.contains("seven") || combined.contains("7d") || combined.contains("7-day") {
                    minutes = 10080
                } else if combined.contains("daily") || combined.contains("24h") {
                    minutes = 1440
                } else {
                    minutes = nil
                }
                let used = number(bucket["remaining_fraction"]).map { (1 - $0) * 100 }
                windows.append(QuotaWindow(bucket: id, bucketName: name ?? id, key: key,
                    label: title ?? minutes.map(duration) ?? key, minutes: minutes, used: used,
                    remainingCount: number(bucket["remaining_count"] ?? bucket["remaining"]),
                    limitCount: number(bucket["limit_count"] ?? bucket["total_count"] ?? bucket["limit"]),
                    countUnit: bucket["unit"] as? String, reset: date(bucket["reset_time"]), observed: now))
            }
        }
        return Snapshot(provider: .antigravity, source: "agy usage", observed: now,
                        windows: ordered(windows, preferred: windows.first { $0.key.hasPrefix("gemini-") }?.bucket))
    }

    static func codex(_ result: JSONObject, at now: Date, previous: Snapshot? = nil,
                      sparse: Bool = false) throws -> Snapshot {
        var buckets: [String: JSONObject] = [:]
        if let multi = result["rateLimitsByLimitId"] as? [String: JSONObject], !multi.isEmpty {
            buckets = multi
        } else if let legacy = result["rateLimits"] as? JSONObject {
            buckets[legacy["limitId"] as? String ?? "codex"] = legacy
        } else {
            throw QuotaError.message("Codex returned no rate limits. Check that the CLI is signed in to ChatGPT.")
        }
        var windows = sparse ? previous?.windows ?? [] : []
        for (id, bucket) in buckets {
            let previousName = windows.first { $0.bucket == id }?.bucketName
            let label = bucket["limitName"] as? String ?? previousName ?? (id == "codex" ? "Codex" : id)
            for key in ["primary", "secondary"] {
                guard let update = bucket[key] as? JSONObject else { continue }
                let old = windows.first { $0.bucket == id && $0.key == key }
                let parsedDuration = number(update["windowDurationMins"]).flatMap {
                    (1...525_600).contains($0) ? Int($0) : nil
                }
                let minutes = parsedDuration ?? old?.minutes
                let used = number(update["usedPercent"]) ?? old?.used
                let reset = date(update["resetsAt"]) ?? old?.reset
                windows.removeAll { $0.bucket == id && $0.key == key }
                windows.append(QuotaWindow(bucket: id, bucketName: label, key: key,
                    label: minutes.map(duration) ?? key.capitalized, minutes: minutes, used: used,
                    reset: reset, observed: number(update["usedPercent"]) == nil ? old?.observed ?? now : now))
            }
            if let credits = bucket["credits"] as? JSONObject, let balance = number(credits["balance"]) {
                windows.removeAll { $0.bucket == id && $0.key == "credits" }
                windows.append(QuotaWindow(bucket: id, bucketName: label, key: "credits",
                    label: "Credits", remainingCount: balance, countUnit: "credits", observed: now))
            }
        }
        return Snapshot(provider: .codex, source: "Codex App Server", observed: now,
                        windows: ordered(windows, preferred: "codex"), version: previous?.version, account: previous?.account)
    }

    static func claude(_ data: Data, at now: Date) throws -> Snapshot? {
        let json = try object(data)
        guard let limits = json["rate_limits"] as? JSONObject else { return nil }
        let allowed = [("five_hour", 300), ("seven_day", 10080), ("spend_limit", 0)]
        let windows = allowed.compactMap { key, length -> QuotaWindow? in
            guard let values = limits[key] as? JSONObject else { return nil }
            return QuotaWindow(bucket: "claude", bucketName: "Claude", key: key,
                label: length > 0 ? duration(length) : "Spend limit",
                minutes: length > 0 ? length : nil, used: number(values["used_percentage"]),
                remainingCount: key == "spend_limit" ? remainingSpend(values) : nil,
                limitCount: number(values["limit_usd"]), countUnit: key == "spend_limit" ? "USD" : nil,
                reset: date(values["resets_at"]), observed: now)
        }
        return Snapshot(provider: .claude, source: "Claude status line", observed: now, windows: windows)
    }

    private static func remainingSpend(_ values: JSONObject) -> Double? {
        guard let limit = number(values["limit_usd"]), let used = number(values["used_usd"]) else { return nil }
        return max(0, limit - used)
    }

    private static func ordered(_ values: [QuotaWindow], preferred: String? = nil) -> [QuotaWindow] {
        values.sorted {
            let lhs = ($0.bucket == preferred ? 0 : 1, $0.bucket, $0.minutes ?? Int.max, $0.key)
            let rhs = ($1.bucket == preferred ? 0 : 1, $1.bucket, $1.minutes ?? Int.max, $1.key)
            return lhs < rhs
        }
    }
}
