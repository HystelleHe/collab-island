import CollabMCP
import Foundation

enum EventName: String {
    case dispatch, `return`, error
    case claudeStart = "claude_start"
    case claudeDone = "claude_done"
    case roundStart = "round_start"

    var pairedStart: EventName? {
        switch self {
        case .return, .error: return .dispatch
        case .claudeDone: return .claudeStart
        default: return nil
        }
    }

    var isStart: Bool { self == .dispatch || self == .claudeStart }
}

struct EventLog {
    private static let byteLimit = 256 * 1024
    private static let maxAge = 7 * 24 * 60 * 60 * 1000
    private static let activeAge = 20 * 60 * 1000
    private static let summaryRedactions: [(NSRegularExpression, String)] = {
        // 同一个值可由普通文本、引号片段和转义字符拼接而成。
        let value = #"(?: "(?:\\.|[^"\\]++)*+"? | '[^']*+'? | `[^`]*+`? | \\. | [^\s"'`\\]++ )++"#
        let patterns = [
            (#"(?ix)(\bBearer\s+)"# + value, "$1***"),
            (#"(?ix)(?<![A-Za-z0-9_])((?:[A-Za-z0-9_]+_)?(?:TOKEN|API_KEY|APIKEY|PASSWORD|PASSWD|SECRET)\s*=\s*)"# + value, "$1***"),
            (#"(?i)(?:sk-[A-Za-z0-9_-]{12,}|(?:ghp_|github_pat_|xox[bp]-)[A-Za-z0-9_-]+)"#, "***"),
            (#"[A-Za-z0-9+/_-]{32,}={0,2}"#, "***"),
        ]
        return patterns.map { (try! NSRegularExpression(pattern: $0.0), $0.1) }
    }()

    private let url: URL
    private let environment: [String: String]

    init(home: URL, environment: [String: String]) {
        self.environment = environment
        if let path = environment["COLLAB_EVENTS"], !path.isEmpty {
            url = URL(fileURLWithPath: path).standardizedFileURL
        } else {
            url = CollabPaths(environment: environment, home: home).dataDirectory.appendingPathComponent("events.jsonl")
        }
    }

    func append(_ event: EventName, from: String, to: String, task: String, summary: String = "",
                kind: String = "", deduplicate: Bool = false, deadline: DispatchTime = fileLockDeadline()) throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let summary = Self.normalize(summary)
        try withFileLock(directory.appendingPathComponent(".events.lock"), deadline: deadline) {
            let descriptor = open(url.path, O_RDWR | O_APPEND | O_CREAT | O_CLOEXEC | O_NONBLOCK, 0o644)
            guard descriptor >= 0 else { throw ioError() }
            let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            defer { try? file.close() }
            // 日志必须是普通文件，避免误配成管道后卡住 wrap。
            var status = stat()
            guard fstat(descriptor, &status) == 0 else { throw ioError() }
            guard (status.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG) else { throw ioError(EINVAL) }

            let existing = try file.readToEnd() ?? Data()
            var records = existing.split(separator: 0x0A).compactMap(Record.init)
            let taskHistory = records.reversed().filter { $0.task == task }
            if deduplicate, taskHistory.contains(where: {
                $0.event == event || (event.pairedStart == .dispatch && $0.event?.pairedStart == .dispatch)
            }) { return }

            let now = Int(Date().timeIntervalSince1970 * 1000)
            let (seq, overflow) = (records.compactMap(\.seq).max() ?? 0).addingReportingOverflow(1)
            guard !overflow else { throw ioError(EOVERFLOW) }
            var fields: [String: Any] = ["ts": now, "event": event.rawValue, "from": from, "to": to,
                                         "task": task, "seq": seq]
            if !summary.isEmpty { fields["summary"] = summary }
            if !kind.isEmpty { fields["kind"] = kind }
            for (key, variable) in [("step", "COLLAB_STEP"), ("round", "COLLAB_ROUND")] {
                if let value = environment[variable], !value.isEmpty { fields[key] = value }
            }
            if let start = event.pairedStart, let record = taskHistory.first(where: { $0.event == start }) {
                let (duration, overflow) = now.subtractingReportingOverflow(record.ts)
                if !overflow { fields["duration_ms"] = duration }
            }

            let line = try JSONSerialization.data(withJSONObject: fields, options: [.withoutEscapingSlashes])
            let separatorNeeded = existing.last.map { $0 != 0x0A } ?? false
            if existing.count + line.count + 1 + (separatorNeeded ? 1 : 0) > Self.byteLimit {
                records.append(Record(task: task, event: event, ts: now, seq: seq, line: line))
                try replace(with: Self.compact(records, now: now), in: directory)
            } else {
                var append = separatorNeeded ? Data([0x0A]) : Data()
                append.append(line)
                append.append(0x0A)
                try file.write(contentsOf: append)
            }
        }
    }

    private func replace(with data: Data, in directory: URL) throws {
        // 临时文件与日志处于同一目录，持锁完成原子替换。
        var path = Array(directory.appendingPathComponent(".events-XXXXXX").path.utf8CString)
        let descriptor = mkstemp(&path)
        guard descriptor >= 0 else { throw ioError() }
        defer { unlink(path) }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        try file.write(contentsOf: data)
        try file.close()
        guard rename(path, url.path) == 0 else { throw ioError() }
    }

    private static func normalize(_ summary: String) -> String {
        guard !summary.isEmpty else { return "" }
        // 先检查完整摘要，避免截断后留下无法识别的密钥前缀。
        var redacted = summary
        for (pattern, replacement) in summaryRedactions {
            redacted = pattern.stringByReplacingMatches(in: redacted, range: NSRange(redacted.startIndex..., in: redacted),
                                                         withTemplate: replacement)
        }
        let collapsed = redacted.unicodeScalars.split {
            $0.properties.isWhitespace || (0x1C...0x1F).contains($0.value)
        }.map { String(String.UnicodeScalarView($0)) }.joined(separator: " ")
        let scalars = collapsed.unicodeScalars
        return scalars.count > 24 ? String(String.UnicodeScalarView(scalars.prefix(24))) + "…" : collapsed
    }

    private struct Record {
        let task: String
        let event: EventName?
        let ts: Int
        let seq: Int?
        let line: Data

        init(task: String, event: EventName?, ts: Int, seq: Int?, line: Data) {
            self.task = task
            self.event = event
            self.ts = ts
            self.seq = seq
            self.line = line
        }

        init?(_ line: Data) {
            guard let fields = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let task = fields["task"] as? String, let event = fields["event"] as? String,
                  let ts = Self.integer(fields["ts"]) else { return nil }
            self.init(task: task, event: EventName(rawValue: event), ts: ts, seq: Self.integer(fields["seq"]),
                      line: line)
        }

        private static func integer(_ field: Any?) -> Int? {
            guard let number = field as? NSNumber,
                  !"cfd".contains(String(cString: number.objCType)) else { return nil }
            return Int(number.stringValue)
        }
    }

    private struct TaskGroup {
        var last = (Int.min, Int.min)
        var size = 0
        var starts: Set<EventName> = []
        var startedAt: Int?
        var ended = false

        func priority(now: Int) -> Int {
            if ended { return 0 }
            if let startedAt, startedAt > now - EventLog.activeAge { return 2 }
            return 1
        }
    }

    private static func compact(_ records: [Record], now: Int) -> Data {
        var groups: [String: TaskGroup] = [:]
        var paired: [Record] = []
        for (index, record) in records.enumerated() {
            var group = groups[record.task, default: TaskGroup()]
            if let start = record.event?.pairedStart {
                guard group.starts.contains(start) else { continue }
                group.ended = true
            }
            if let event = record.event, event.isStart {
                group.starts.insert(event)
                group.startedAt = record.ts
            }
            let position = (record.ts, record.seq ?? index + 1)
            if position > group.last { group.last = position }
            group.size += record.line.count + 1
            groups[record.task] = group
            paired.append(record)
        }

        // 以任务为单位淘汰：先过期，再按已结束、非活跃、活跃和各组最后时间排序。
        let candidates = groups.filter { $0.value.last.0 >= now - maxAge }.sorted {
            ($0.value.priority(now: now), $0.value.last.0, $0.value.last.1, $0.key) <
            ($1.value.priority(now: now), $1.value.last.0, $1.value.last.1, $1.key)
        }
        var kept = Set(candidates.map(\.key))
        var size = candidates.reduce(0) { $0 + $1.value.size }
        for (task, group) in candidates {
            if kept.count <= 100 && size <= byteLimit { break }
            kept.remove(task)
            size -= group.size
        }

        var result = Data()
        result.reserveCapacity(size)
        for record in paired where kept.contains(record.task) {
            result.append(record.line)
            result.append(0x0A)
        }
        return result
    }
}
