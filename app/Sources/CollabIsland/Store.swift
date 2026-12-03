// Store.swift —— 监听协同数据目录，算出每个 agent 的状态。
// agent 不再写死：交接记录里出现的任何名字都能显示；谁是主控由设置决定（默认 Claude）。
// 交接记录随文件变化重算。额度有单独的采样周期和显示截止点。
import Foundation
import SwiftUI
import CollabMCP

enum NodeState: Equatable {
    case idle, write, wait, synth, working(review: Bool), error, lost
    var label: String {
        switch self {
        case .idle: "有空"; case .write: "在写"; case .wait: "等回复"; case .synth: "在整理"
        case .working(let r): r ? "在把关" : "在做"; case .error: "出错了"; case .lost: "没回应"
        }
    }
    var active: Bool { self != .idle }
}

/// 交接光点：from → to（派发：主控→对方；回流：对方→主控）
struct Flight: Identifiable, Equatable {
    let id = UUID()
    let from: String, to: String, outbound: Bool
    let start: Date
}

@MainActor final class Store: ObservableObject {
    struct TaskActivity: Equatable {
        var tasks = FloatingActivity()
        var showsIndicator = false
    }

    static let timeout = 20.0 * 60, roundGap = 10.0 * 60, synth = 8.0, errShow = 10.0, lostShow = 60.0, live = 20.0
    static let flightDuration = 0.95

    @Published var states: [String: NodeState] = [:]
    @Published var stateSince: [String: Date] = [:]
    @Published var focusTask: [String: TaskItem] = [:]
    @Published var waitingOn: Set<String> = []          // 主控正在等谁
    @Published var round: [TaskItem] = []
    @Published var isLive = false
    @Published private(set) var taskActivity = TaskActivity()
    @Published var flights: [Flight] = []
    @Published private(set) var quota: [String: QuotaRow] = [:]
    @Published private(set) var quotaTime = Date()
    @Published var seenAgents: [String] = []            // 交接记录里出现过的所有名字

    var hubProvider: () -> String? = { "claude" }
    var canonical: (String) -> String = { $0 }      // 别名归一（gpt / chatgpt / codex 都算同一个）
    let paths = CollabPaths()
    var dataDir: URL { paths.dataDirectory }
    private struct LoggedEvent {
        let record: [String: Any]
        let noticeRound: String?
    }
    private var events: [LoggedEvent] = []
    private var lastKey = Store.Key(ts: Date().timeIntervalSince1970 * 1000, seq: Int.max)   // 启动前的事件不播放光点
    private var watcher: DispatchSourceFileSystemObject?
    private var fileWatchers: [String: DispatchSourceFileSystemObject] = [:]   // 记录文件本身（追加写入不一定触发目录通知）
    private var debounce: DispatchWorkItem?
    private var deadline: DispatchWorkItem?
    private var quotaDeadline: DispatchWorkItem?
    private var codexTimer: Timer?
    private var quotaProcesses: [String: Process] = [:]
    private var lastGeminiRequest: TimeInterval?
    private var lastQuotaData = Data()
    private var lastRaw = (real: "", demo: "")

    func start() { watch(); watchFiles(); reload() }

    func startQuotaRefresh() {
        guard codexTimer == nil else { return }
        refreshQuota("--no-gemini")
        let timer = Timer(timeInterval: 5 * 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshQuota("--no-gemini") }
        }
        timer.tolerance = 30
        RunLoop.main.add(timer, forMode: .common)
        codexTimer = timer
    }

    func quotaCardOpened(refreshGemini: Bool) {
        let now = Date()
        refreshQuotaTime(now)
        // 录屏只展示已缓存的额度，悬停时不运行用量查询 CLI。
        guard refreshGemini, !events.contains(where: { ($0.record["round"] as? String)?.hasPrefix("showcase-") == true }) else { return }
        if let sampled = quota["gemini"]?.sampledAt,
           (0..<30 * 60).contains(now.timeIntervalSince(sampled)) { return }
        let uptime = ProcessInfo.processInfo.systemUptime
        // 快速反复悬停时避免频繁启动脚本，跨进程的 30 分钟冷却由脚本控制。
        if let lastGeminiRequest, uptime - lastGeminiRequest < 60 { return }
        lastGeminiRequest = uptime
        refreshQuota("--gemini-only")
    }

    private func refreshQuota(_ mode: String) {
        guard quotaProcesses[mode] == nil else { return }
        let process = Process()
        guard let script = paths.scripts()?.appendingPathComponent("collab_quota.sh"),
              FileManager.default.isReadableFile(atPath: script.path) else { return }
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = [script.path, mode]
        var environment = ProcessInfo.processInfo.environment
        environment["COLLAB_DATA_DIR"] = dataDir.path
        environment.removeValue(forKey: "COLLAB_QUOTA")
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { [weak self] _ in
            DispatchQueue.main.async { self?.quotaProcesses[mode] = nil }
        }
        if (try? process.run()) != nil { quotaProcesses[mode] = process }
    }

    private func refreshQuotaTime(_ now: Date = Date()) {
        quotaTime = now
        quotaDeadline?.cancel()
        quotaDeadline = nil
        let next = quota.values.compactMap(\.displayWindow).flatMap(\.deadlines).filter { $0 > now }.min()
        guard let next else { return }
        let item = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.refreshQuotaTime() } }
        quotaDeadline = item
        DispatchQueue.main.asyncAfter(deadline: .now() + next.timeIntervalSince(now), execute: item)
    }

    /// 同时监听两个记录文件的内容变化；文件被替换（rename）或删除后重新打开
    private func watchFiles() {
        for name in ["events.jsonl", "demo-events.jsonl", "quota.json"] {
            fileWatchers[name]?.cancel(); fileWatchers[name] = nil
            let fd = open(dataDir.appendingPathComponent(name).path, O_EVTONLY)
            guard fd >= 0 else { continue }
            let src = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .extend, .rename, .delete], queue: .main)
            src.setEventHandler { [weak self, weak src] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if let ev = src?.data, ev.contains(.delete) || ev.contains(.rename) {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { MainActor.assumeIsolated { self.watchFiles() } }
                    }
                    self.scheduleReload()
                }
            }
            src.setCancelHandler { close(fd) }
            src.resume()
            fileWatchers[name] = src
        }
    }
    func state(_ id: String) -> NodeState { states[id] ?? .idle }

    // MARK: 监听
    private func watch() {
        try? FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)
        let fd = open(dataDir.path, O_EVTONLY)
        guard fd >= 0 else { return }
        let src = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename, .delete, .extend], queue: .main)
        src.setEventHandler { [weak self, weak src] in
            MainActor.assumeIsolated {
                guard let self else { return }
                if let ev = src?.data, ev.contains(.delete) || ev.contains(.rename) {
                    src?.cancel(); self.watcher = nil
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1) { MainActor.assumeIsolated { self.watch(); self.watchFiles(); self.scheduleReload() } }
                    return
                }
                self.watchFiles()
                self.scheduleReload()
            }
        }
        src.setCancelHandler { close(fd) }
        src.resume()
        watcher = src
    }

    private func scheduleReload() {
        debounce?.cancel()
        let w = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.reload() } }
        debounce = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: w)
    }

    func reload() {
        // 真实交接记录 + 演示记录（演示单独存一个文件，不会挤掉真实记录）
        let real = (try? String(contentsOf: dataDir.appendingPathComponent("events.jsonl"), encoding: .utf8)) ?? ""
        let demo = (try? String(contentsOf: dataDir.appendingPathComponent("demo-events.jsonl"), encoding: .utf8)) ?? ""
        let qd = (try? Data(contentsOf: dataDir.appendingPathComponent("quota.json"))) ?? Data()
        if qd != lastQuotaData {
            lastQuotaData = qd
            quota = QuotaRow.parse(qd)
        }
        refreshQuotaTime()
        if (real, demo) != lastRaw {
            lastRaw = (real, demo)
            events = Self.decodeEvents(real: real, demo: demo)
            spawnFlights()
        }
        recompute()
    }

    private static func decodeEvents(real: String, demo: String) -> [LoggedEvent] {
        func records(_ text: String, source: String) -> [(record: [String: Any], source: String)] {
            text.split(separator: "\n").compactMap { line in
                guard let data = line.data(using: .utf8),
                      let record = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      valid(record) else { return nil }
                return (record, source)
            }
        }
        let sorted = (records(real, source: "real") + records(demo, source: "demo"))
            .sorted { key($0.record) < key($1.record) }
        var markers: [String: String] = [:]
        var previous: [String: Double] = [:]
        return sorted.map { record, source in
            let time = key(record).ts / 1000
            // 各自使用真实日志和演示日志的轮次标记，演示不会给真实任务分组。
            if let last = previous[source], time - last > roundGap { markers[source] = nil }
            if record["event"] as? String == "round_start", let id = record["task"] as? String {
                markers[source] = "\(source):marker:\(id):\(time)"
            }
            previous[source] = time
            let named = (record["round"] as? String).flatMap { $0.isEmpty ? nil : "\(source):round:\($0)" }
            return LoggedEvent(record: record, noticeRound: named ?? markers[source])
        }
    }

    /// 排序键：先按写入时间（普通事件即 ts），同一毫秒再按序号（seq）。
    struct Key: Comparable {      // 先按时间、同一毫秒再按序号（完整比较，不取模）
        let ts: Double, seq: Int
        static func < (a: Key, b: Key) -> Bool { a.ts != b.ts ? a.ts < b.ts : a.seq < b.seq }
    }
    static func key(_ e: [String: Any]) -> Key {
        Key(ts: (e["recorded_ts"] as? NSNumber ?? e["ts"] as! NSNumber).doubleValue,
            seq: (e["seq"] as? NSNumber)?.intValue ?? 0)
    }

    static func valid(_ e: [String: Any]) -> Bool {
        guard e["ts"] is NSNumber, e["task"] is String, let ev = e["event"] as? String else { return false }
        let named = { (k: String) in !((e[k] as? String) ?? "").isEmpty }
        switch ev {
        case "dispatch": return named("to")
        case "return", "error": return named("from")
        case "claude_start", "claude_done", "round_start": return true
        default: return false
        }
    }

    private func spawnFlights() {
        let now = Date().timeIntervalSince1970 * 1000
        let hub = hubProvider() ?? "claude"
        var mx = lastKey, batch: [Flight] = []
        for entry in events {
            let e = entry.record
            let ts = (e["ts"] as! NSNumber).doubleValue, k = Store.key(e)
            guard k > lastKey else { continue }
            mx = max(mx, k)
            guard now - ts < 30_000 else { continue }
            let ev = e["event"] as! String
            if ev == "dispatch", let to = e["to"] as? String {
                batch.append(Flight(from: canonical((e["from"] as? String) ?? hub), to: canonical(to), outbound: true, start: Date()))
            }
            if ev == "return", let from = e["from"] as? String {
                batch.append(Flight(from: canonical(from), to: canonical((e["to"] as? String) ?? hub), outbound: false, start: Date()))
            }
        }
        lastKey = mx
        if !batch.isEmpty {
            flights.append(contentsOf: batch)
            let ids = Set(batch.map(\.id))      // 按这一批的 ID 到点移除（不依赖系统时间，时间回拨也不会残留）
            DispatchQueue.main.asyncAfter(deadline: .now() + Store.flightDuration + 0.1) { MainActor.assumeIsolated {
                self.flights.removeAll { ids.contains($0.id) }
            } }
        }
    }

    // MARK: 状态计算
    func recompute() {
        let now = Date().timeIntervalSince1970
        let hub = hubProvider()
        var tasks: [String: TaskItem] = [:], order: [String] = [], roundFrom = -1, seen: [String] = []
        var noticeRounds: [String: String] = [:]
        func see(_ s: String) { if !seen.contains(s) { seen.append(s) } }
        for entry in events {
            let e = entry.record
            let ev = e["event"] as! String, id = e["task"] as! String, ts = (e["ts"] as! NSNumber).doubleValue / 1000
            if ev == "round_start" { roundFrom = order.count; continue }
            if ev == "dispatch" || ev == "claude_start" {
                // 归属以记录为准：claude_start 是 from 自己动手，dispatch 是派给 to；主控只决定怎么展示
                let selfWork = ev == "claude_start"
                let who = canonical(selfWork ? ((e["from"] as? String) ?? "claude") : (e["to"] as! String))
                see(who)
                tasks[id] = TaskItem(id: id, who: who, selfWork: selfWork, summary: e["summary"] as? String ?? "", kind: e["kind"] as? String ?? "",
                                     start: Store.key(e).ts / 1000, timeoutStart: ts, end: nil, status: .run)
                noticeRounds[id] = entry.noticeRound
                order.append(id)
            } else if var t = tasks[id], ["return", "error", "claude_done"].contains(ev) {
                t.end = Store.key(e).ts / 1000; t.status = ev == "error" ? .bad : .ok; t.err = e["summary"] as? String
                tasks[id] = t
            }
        }
        var list = order.compactMap { tasks[$0] }
        for i in list.indices where list[i].status == .run && now - list[i].timeoutStart > Store.timeout { list[i].status = .lost }
        var rs = 0, pe = list.first.map { $0.end ?? $0.start } ?? 0
        for i in list.indices.dropFirst() {
            if list[i].start - pe > Store.roundGap { rs = i }
            pe = max(pe, list[i].end ?? list[i].start)
        }
        if roundFrom >= rs { rs = roundFrom }
        let rnd = rs < list.count ? Array(list[rs...]) : []

        let isHub = { (w: String) in hub != nil && w == hub }
        let mineTask = { (t: TaskItem) in t.selfWork && isHub(t.who) }      // 主控自己动手
        let ext = list.filter { $0.status == .run && !mineTask($0) }
        // 钩子记录的"一整轮"（turn-…）在主控调用别的 AI 时，主控其实是在等，不算自己在写
        let mine = list.filter { $0.status == .run && mineTask($0) && !($0.id.hasPrefix("turn-") && !ext.isEmpty) }
        let lastRet = list.filter { !mineTask($0) && $0.status == .ok }.max { ($0.end ?? 0) < ($1.end ?? 0) }
        var st: [String: NodeState] = [:], focus: [String: TaskItem] = [:]
        for t in ext { st[t.who] = t.selfWork ? .write : .working(review: t.kind == "review"); focus[t.who] = t }
        var next: Double = .infinity
        var taskActivity = TaskActivity()
        for task in list {
            let id = FloatingTaskID(id: task.id, start: task.start, round: noticeRounds[task.id])
            if task.status == .run {
                taskActivity.tasks.running.insert(id)
            } else if let end = task.end, now - end < Store.live {
                taskActivity.tasks.finished.insert(id)
            }
        }
        for k in Set(list.map(\.who)) {
            guard let last = list.last(where: { $0.who == k }) else { continue }
            if last.status == .bad, let e = last.end, now - e < Store.errShow {
                st[k] = .error; focus[k] = last; next = min(next, e + Store.errShow)
            }
            if last.status == .lost, now - last.timeoutStart - Store.timeout < Store.lostShow { st[k] = .lost; focus[k] = last; next = min(next, last.timeoutStart + Store.timeout + Store.lostShow) }
        }
        var waiting: Set<String> = []
        if let h = hub {
            if let m = mine.last { st[h] = .write; focus[h] = m }
            else if !ext.contains(where: { $0.who == h }), !ext.isEmpty { st[h] = .wait; waiting = Set(ext.map(\.who)) }
            else if let r = lastRet, let e = r.end, now - e < Store.synth { st[h] = .synth; focus[h] = r; next = min(next, e + Store.synth) }
        }
        for t in list where t.status == .run { next = min(next, t.timeoutStart + Store.timeout) }
        let lastAct = rnd.compactMap(\.end).max() ?? 0
        // 展开卡片保留已完成步骤，刘海的活跃状态沿用原有口径。
        let running = !ext.isEmpty || !mine.isEmpty
        let live = running || (lastAct > 0 && now - lastAct < Store.live)
        if live && !running { next = min(next, lastAct + Store.live) }

        for k in Set(states.keys).union(st.keys) where states[k] != st[k] { stateSince[k] = Date() }
        if states != st { states = st }
        focusTask = focus
        if waitingOn != waiting { waitingOn = waiting }
        if round != rnd { round = rnd }
        if seenAgents != seen { seenAgents = seen }
        if isLive != live { isLive = live }
        taskActivity.showsIndicator = running || st.values.contains { $0.active && $0 != .lost }
        if self.taskActivity != taskActivity { self.taskActivity = taskActivity }

        deadline?.cancel()
        if next.isFinite {
            let w = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.recompute() } }
            deadline = w
            DispatchQueue.main.asyncAfter(deadline: .now() + max(0.2, next - now + 0.05), execute: w)
        }
    }
}
