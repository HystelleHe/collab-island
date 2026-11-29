import CryptoKit
import Darwin
import Foundation

import CollabMCP

enum MCPAgent: String, CaseIterable, Codable {
    case gemini, gpt

    var executable: String { self == .gpt ? "codex" : "agy" }
    var kind: String { self == .gpt ? "review" : "advisor" }
}

enum MCPJobStatus: String, Codable {
    case queued, running, succeeded, failed, cancelled, timedOut = "timed_out", interrupted
    case awaitingApproval = "awaiting_approval"
    var terminal: Bool { self != .queued && self != .running }

    var eventSummary: String {
        switch self {
        case .cancelled: return "已取消"
        case .timedOut: return "超时"
        case .interrupted: return "运行中断"
        case .failed: return "适配器失败"
        case .awaitingApproval: return "变更待审批"
        default: return ""
        }
    }
}

struct MCPJob: Codable {
    let id: String
    let agent: MCPAgent
    let mode: String
    let project: ProjectGrant?
    let fingerprint: String
    let createdAt: Date
    let deadline: UInt64
    var task: String?
    var status: MCPJobStatus = .queued
    var cancelRequested = false
    var startedAt: Date?
    var finishedAt: Date?
    var output: String?
    var truncated = false
    var error: String?
    var changeSetHash: String?
    var dispatched = false
    var eventComplete = false

    func view(includeOutput: Bool = false) -> [String: Any] {
        let formatter = ISO8601DateFormatter()
        var result: [String: Any] = ["job_id": id, "agent": agent.rawValue, "mode": mode,
                                     "status": status.rawValue, "created_at": formatter.string(from: createdAt)]
        if let project { result["project"] = project.id }
        if let startedAt { result["started_at"] = formatter.string(from: startedAt) }
        if let finishedAt { result["finished_at"] = formatter.string(from: finishedAt) }
        if cancelRequested && !status.terminal { result["cancel_requested"] = true }
        if let error { result["error"] = error }
        if includeOutput, let output {
            result["output"] = output
            result["truncated"] = truncated
        }
        return result
    }

    mutating func finish(_ status: MCPJobStatus, error: String? = nil, captured: MCPOutput? = nil) {
        self.status = status
        self.error = error
        finishedAt = Date()
        task = nil
        if let captured {
            let text = String(decoding: captured.data, as: UTF8.self)
            let bytes = text.utf8
            truncated = captured.truncated || bytes.count > MCPJobs.outputLimit
            if bytes.count > MCPJobs.outputLimit {
                // 非法 UTF-8 替换为多字节字符后仍遵守同一字节上限。
                var end = bytes.index(bytes.startIndex, offsetBy: MCPJobs.outputLimit)
                while bytes[end] & 0xc0 == 0x80 { bytes.formIndex(before: &end) }
                output = String(decoding: bytes[..<end], as: UTF8.self)
            } else {
                output = text
            }
            if truncated { output?.append("\n[输出已截断]") }
        }
    }
}

struct MCPJobs {
    static let leaseFD: Int32 = 9
    static let outputLimit = 64 * 1024
    static let maximumSeconds = 360.0
    let root: URL
    let grants: ProjectGrants
    let events: EventLog
    let reviews: MCPReviewStore

    init(support: URL, events: EventLog) throws {
        root = support.appendingPathComponent("jobs", isDirectory: true).standardizedFileURL
        grants = ProjectGrants(support: support)
        self.events = events
        reviews = MCPReviewStore(support: support)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        var info = stat()
        guard lstat(root.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR,
              info.st_uid == geteuid(), (info.st_mode & 0o7777) == 0o700 else {
            throw MCPToolError("Jobs directory must be owned by this user with mode 0700.")
        }
    }

    static func validID(_ id: String) -> Bool {
        MCPChangeSet.validJobID(id)
    }

    private func location(_ id: String, _ suffix: String) -> URL { root.appendingPathComponent(id + suffix) }
    func work(_ id: String) -> URL { location(id, ".work") }

    func start(agent: MCPAgent, mode: String, task: String, project: ProjectGrant?, key: String?,
               timeout: Double, launch: (String, Int32) throws -> Void) throws -> [String: Any] {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        struct ProjectScope: Encodable {
            let id: String
            let directory: String
            let device: Int32
            let inode: UInt64
            let generation: UUID
            let level: ProjectLevel?

            init(_ grant: ProjectGrant) {
                id = grant.id
                directory = grant.directory
                device = grant.device
                inode = grant.inode
                generation = grant.generation
                // 阶段 2 的只读任务指纹没有 level，保留已有回执的幂等行为。
                level = grant.level == .readOnly ? nil : grant.level
            }
        }
        struct Request: Encodable {
            let agent: MCPAgent
            let mode: String
            let task: String
            let project: ProjectScope?
        }
        let payload = try encoder.encode(Request(agent: agent, mode: mode, task: task, project: project.map(ProjectScope.init)))
        let fingerprint = Self.hex(SHA256.hash(data: payload))
        // 同一条原子记录同时存放幂等信息和回执，避免状态写入与索引写入之间的崩溃窗口。
        let input = Data((key.map { "explicit:" + $0 } ?? "implicit:" + fingerprint).utf8)
        let id = Self.hex(HMAC<SHA256>.authenticationCode(for: input, using: try receiptKey()))
        return try locked(id) {
            try checkGrant(project)
            if var existing = try load(id) {
                guard existing.fingerprint == fingerprint else {
                    throw MCPToolError("Idempotency key already belongs to a different request.")
                }
                try recover(&existing)
                syncEvents(&existing)
                var result = try view(existing)
                result["deduplicated"] = true
                return result
            }

            let lease = try openLease(id)
            defer { close(lease) }
            guard flock(lease, LOCK_EX | LOCK_NB) == 0 else { throw ioError() }
            var job = MCPJob(id: id, agent: agent, mode: mode, project: project,
                             fingerprint: fingerprint, createdAt: Date(),
                             deadline: MCPRuntime.jobClock + UInt64(timeout * 1_000_000_000),
                             task: task)
            try save(job)
            syncEvents(&job)
            do {
                try launch(id, lease)
            } catch {
                job.finish(.failed, error: (error as? MCPToolError)?.message ?? "Could not start the detached runner.")
                try save(job)
                syncEvents(&job)
            }
            var result = job.view()
            result["deduplicated"] = false
            return result
        }
    }

    func read(_ id: String, cancel: Bool = false, includeOutput: Bool = false) throws -> [String: Any] {
        try locked(id) {
            guard var job = try load(id) else { throw MCPToolError("Unknown job_id.") }
            try recover(&job)
            syncEvents(&job)
            try checkGrant(job.project)
            if cancel && !job.status.terminal && !job.cancelRequested {
                job.cancelRequested = true
                try save(job)
            }
            return try view(job, includeOutput: includeOutput)
        }
    }

    func runnerBegin(_ id: String) throws -> MCPJob? {
        var pathInfo = stat()
        var fdInfo = stat()
        guard lstat(location(id, ".lease").path, &pathInfo) == 0,
              fstat(Self.leaseFD, &fdInfo) == 0, fdInfo.st_dev == pathInfo.st_dev, fdInfo.st_ino == pathInfo.st_ino,
              flock(Self.leaseFD, LOCK_EX | LOCK_NB) == 0,
              fcntl(Self.leaseFD, F_SETFD, FD_CLOEXEC) == 0 else { throw ioError(EPERM) }
        return try locked(id) {
            guard var job = try load(id), job.status == .queued else { return nil }
            job.status = .running
            job.startedAt = Date()
            try save(job)
            return job
        }
    }

    func stopReason(_ id: String, _ job: MCPJob) throws -> MCPJobStatus? {
        if MCPRuntime.jobClock >= job.deadline { return .timedOut }
        guard let current = try load(id), !current.status.terminal else { return .interrupted }
        if current.cancelRequested { return .cancelled }
        do { try checkGrant(job.project) } catch { return .interrupted }
        return nil
    }

    func runnerFinish(_ id: String, status: MCPJobStatus, error: String?, captured: MCPOutput?,
                      changes: MCPChangeSet?) throws {
        try locked(id) {
            guard var job = try load(id), !job.status.terminal else { return }
            // 与取消落盘使用同一把锁。先成功登记取消的请求不能被普通退出覆盖。
            var final = job.cancelRequested ? .cancelled : status
            var detail = final == status ? error : nil
            if final == .awaitingApproval {
                do {
                    guard let changes else { throw MCPToolError("缺少待审变更。") }
                    try checkGrant(job.project)
                    job.changeSetHash = try reviews.publish(changes)
                } catch {
                    final = .failed
                    detail = (error as? MCPToolError)?.message ?? "无法保存待审变更。"
                }
            }
            job.finish(final, error: detail, captured: final == .succeeded ? captured : nil)
            try save(job)
            syncEvents(&job)
        }
    }

    private func view(_ job: MCPJob, includeOutput: Bool = false) throws -> [String: Any] {
        var result = job.view(includeOutput: includeOutput)
        if job.status == .awaitingApproval {
            let review = try reviews.see(job.id)
            result["status"] = review.status.rawValue
            result["change_set_hash"] = review.hash
            result["files"] = review.changes.files.map { ["path": $0.path, "operation": $0.operation] }
            result["error"] = review.error
        }
        return result
    }

    private func checkGrant(_ project: ProjectGrant?) throws {
        if let project, try grants.resolve(project.id) != project {
            throw MCPToolError("Project authorization changed.")
        }
    }

    private func locked<T>(_ id: String, _ body: () throws -> T) throws -> T {
        guard Self.validID(id) else { throw MCPToolError("Invalid job_id.") }
        return try withFileLock(location(id, ".lock"), deadline: .now() + .seconds(2), body)
    }

    private func openLease(_ id: String) throws -> Int32 {
        let fd = open(location(id, ".lease").path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw ioError() }
        return fd
    }

    private func recover(_ job: inout MCPJob) throws {
        guard !job.status.terminal else { return }
        let lease = try openLease(job.id)
        defer { close(lease) }
        guard flock(lease, LOCK_EX | LOCK_NB) == 0 else {
            if errno == EWOULDBLOCK { return }
            throw ioError()
        }
        // runner 的描述符随进程退出或重启释放。只收尾，不重新执行。
        try? FileManager.default.removeItem(at: work(job.id))
        job.finish(job.cancelRequested ? .cancelled : .interrupted, error: "Runner exited before saving a result.")
        try save(job)
    }

    private func load(_ id: String) throws -> MCPJob? {
        do {
            return try JSONDecoder().decode(MCPJob.self, from: Data(contentsOf: location(id, ".json")))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        }
    }

    private func save(_ job: MCPJob) throws {
        try JSONEncoder().encode(job).write(to: location(job.id, ".json"), options: .atomic)
    }

    private func syncEvents(_ job: inout MCPJob) {
        guard !job.dispatched || (job.status.terminal && !job.eventComplete) else { return }
        // 刘海事件可以公开展示，使用单向派生 ID，避免把可取回结果的回执写进共享日志。
        let eventID = "mcp-" + Self.hex(SHA256.hash(data: Data(job.id.utf8)))
        do {
            if !job.dispatched {
                try events.append(.dispatch, from: "claude", to: job.agent.rawValue, task: eventID,
                                  summary: job.agent == .gpt ? "GPT 技术审查" : "Gemini 方案分析",
                                  kind: job.agent.kind, deduplicate: true)
                job.dispatched = true
                try save(job)
            }
            if job.status.terminal && !job.eventComplete {
                try events.append((job.status == .succeeded || job.status == .awaitingApproval) ? .return : .error, from: job.agent.rawValue,
                                  to: "claude", task: eventID, summary: job.status.eventSummary,
                                  deduplicate: true)
                job.eventComplete = true
                try save(job)
            }
        } catch {
            // 事件是独立日志。查询或结束时补记，任务状态始终先落盘。
        }
    }

    private func receiptKey() throws -> SymmetricKey {
        try withFileLock(root.appendingPathComponent(".receipt.lock"), deadline: .now() + .seconds(2)) {
            let url = root.appendingPathComponent(".receipt-key")
            do {
                let data = try Data(contentsOf: url)
                guard data.count == 32 else { throw ioError(EINVAL) }
                return SymmetricKey(data: data)
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
                let key = SymmetricKey(size: .bits256)
                try key.withUnsafeBytes { try Data($0).write(to: url, options: .atomic) }
                return key
            }
        }
    }

    private static func hex(_ bytes: some Sequence<UInt8>) -> String {
        bytes.map { String(format: "%02x", $0) }.joined()
    }
}
