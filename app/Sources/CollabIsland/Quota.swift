import CoreFoundation
import Foundation

struct QuotaWindow {
    static let staleAfter: TimeInterval = 2 * 60 * 60
    let minutes: Int
    let remaining: Int
    let reset: Date?
    let sampledAt: Date?

    func hasReset(at now: Date) -> Bool { reset.map { $0 <= now } ?? false }
    func isStale(at now: Date) -> Bool {
        sampledAt.map { now.timeIntervalSince($0) >= Self.staleAfter } ?? true
    }
    func displayedRemaining(at now: Date) -> Int { hasReset(at: now) ? 100 : remaining }
    func isLow(at now: Date) -> Bool {
        !isStale(at: now) && displayedRemaining(at: now) < 15
    }
    var deadlines: [Date] { [reset, sampledAt?.addingTimeInterval(Self.staleAfter)].compactMap { $0 } }
}

struct QuotaRow {
    let windows: [QuotaWindow]
    let sampledAt: Date?

    /// 额度卡优先显示短窗口。只有长窗口的套餐显示其最长窗口。
    var displayWindow: QuotaWindow? {
        windows.filter { $0.minutes <= 360 }.min { $0.minutes < $1.minutes }
            ?? windows.max { $0.minutes < $1.minutes }
    }

    static func parse(_ data: Data) -> [String: QuotaRow] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        let iso = ISO8601DateFormatter()
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions.insert(.withFractionalSeconds)

        func number(_ value: Any?) -> Double? {
            guard let value = value as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(),
                  value.doubleValue.isFinite else { return nil }
            return value.doubleValue
        }

        func date(_ value: Any?, milliseconds: Bool = false) -> Date? {
            if let text = value as? String { return iso.date(from: text) ?? fractional.date(from: text) }
            guard let n = number(value) else { return nil }
            let seconds = milliseconds ? n / 1000 : n
            guard seconds > 0, seconds < 253402300800 else { return nil }
            return Date(timeIntervalSince1970: seconds)
        }

        func percentage(_ value: Any?) -> Int? {
            number(value).map { Int(max(0, min(100, $0)).rounded()) }
        }

        return Dictionary(uniqueKeysWithValues: root.compactMap { key, value -> (String, QuotaRow)? in
            guard let row = value as? [String: Any] else { return nil }
            let sampledAt = date(row["sampled_at"], milliseconds: true)
            let primary = percentage(row["remaining_pct"])
            let windows: [QuotaWindow] = (row["windows"] as? [Any] ?? []).enumerated().compactMap { index, item in
                guard let entry = item as? [String: Any],
                      let minutes = number(entry["minutes"]), (1...525600).contains(minutes),
                      minutes.rounded() == minutes, let remaining = percentage(entry["remaining_pct"]) else { return nil }
                var reset = date(entry["resets_at"])
                if reset == nil {
                    if key == "codex" {
                        if index == 0 { reset = date(row["resets_at"]) }
                    } else if minutes == 300 {
                        reset = date(row["five_hour_resets_at"])
                    } else if minutes == 10080 {
                        reset = date(row["resets_at"])
                    }
                }
                let sample = entry["sampled_at"] == nil ? sampledAt : date(entry["sampled_at"], milliseconds: true)
                return QuotaWindow(minutes: Int(minutes), remaining: remaining, reset: reset, sampledAt: sample)
            }
            // 兼容只写顶层字段的旧快照，包括 Codex 的 Unix 秒重置时间。
            if !windows.isEmpty { return (key, QuotaRow(windows: windows, sampledAt: sampledAt)) }
            var legacy: [QuotaWindow] = []
            if let short = percentage(row["five_hour_pct"]) {
                legacy.append(QuotaWindow(minutes: 300, remaining: short,
                                          reset: date(row["five_hour_resets_at"]), sampledAt: sampledAt))
            }
            if let primary {
                legacy.append(QuotaWindow(minutes: 10080, remaining: primary,
                                          reset: date(row["resets_at"]), sampledAt: sampledAt))
            }
            return legacy.isEmpty ? nil : (key, QuotaRow(windows: legacy, sampledAt: sampledAt))
        })
    }
}
