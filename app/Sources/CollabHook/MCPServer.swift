import CollabMCP
import CoreFoundation
import Darwin
import Foundation

private struct MCPRPCError: Error {
    let code: Int
    let message: String

    init(_ code: Int, _ message: String) {
        self.code = code
        self.message = message
    }
}

private final class MCPRequest {
    private let lock = NSLock()
    private var cancelled = false

    var stopped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func stop() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }
}

final class MCPServer {
    private static let protocols = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
    private static let lineLimit = 256 * 1024
    private static let jobID = ["type": "string", "pattern": "^[0-9a-f]{64}$"]
    private static let tools: [[String: Any]] = [
        tool("list_agents", "List available agents and authorized project IDs. Use start_job to submit a task, then get_job with the returned job_id to retrieve its result.", [:]),
        tool("start_job", "First call start_job to submit a Gemini or GPT task and obtain job_id. Then call get_job with that ID to retrieve the result. Collaborate requires a project with collaboration authorization. The user must confirm any proposed changes in the CollabIsland review window. Use a new idempotency key for an intentional repeat.",
             ["agent": ["type": "string", "enum": ["gemini", "gpt"]],
              "mode": ["type": "string", "enum": ["read-only", "collaborate"]],
              "task": ["type": "string", "minLength": 1, "maxLength": 16384],
              "project": ["type": "string", "description": "Previously authorized project ID."],
              "idempotency_key": ["type": "string", "minLength": 1, "maxLength": 128]],
             required: ["agent", "mode", "task"]),
        tool("get_job", "Use the job_id returned by start_job. Each get_job call can wait up to 10 seconds. While the job is queued or running, call get_job again with the same ID until it finishes. If changes await approval, ask the user to confirm them in the CollabIsland review window, then query again for the final status.",
             ["job_id": jobID, "wait_seconds": ["type": "number", "minimum": 0, "maximum": 10, "default": 0]],
             required: ["job_id"]),
        tool("cancel_job", "Request cancellation by ID and wait briefly for process cleanup.",
             ["job_id": jobID], required: ["job_id"]),
    ]

    private let runtime: MCPRuntime
    private let jobs: MCPJobs
    private let discovery: MCPDiscovery
    private var initialized = false
    private let outputLock = NSLock()
    private let pendingLock = NSLock()
    private var pending: [String: MCPRequest] = [:]
    private var waiting = 0
    private let active = DispatchGroup()

    init(runtime: MCPRuntime) throws {
        self.runtime = runtime
        jobs = try MCPJobs(support: runtime.support, events: runtime.events)
        discovery = MCPDiscovery(home: runtime.home, environment: runtime.environment)
    }

    func serve() {
        var line = Data()
        var overflow = false
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        defer {
            pendingLock.lock()
            pending.values.forEach { $0.stop() }
            pendingLock.unlock()
            active.wait()
        }
        while true {
            let count = read(STDIN_FILENO, &buffer, buffer.count)
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { return }
            for byte in buffer.prefix(count) {
                if byte == 0x0a {
                    if overflow { reply(id: NSNull(), error: MCPRPCError(-32700, "Message exceeds input limit.")) }
                    else { receive(line) }
                    line.removeAll(keepingCapacity: true)
                    overflow = false
                } else if !overflow {
                    if line.count < Self.lineLimit { line.append(byte) }
                    else { overflow = true }
                }
            }
        }
    }

    private func receive(_ line: Data) {
        guard let value = try? JSONSerialization.jsonObject(with: line, options: [.fragmentsAllowed]) else {
            reply(id: NSNull(), error: MCPRPCError(-32700, "Parse error"))
            return
        }
        guard let message = value as? [String: Any], message["jsonrpc"] as? String == "2.0",
              let method = message["method"] as? String else {
            reply(id: NSNull(), error: MCPRPCError(-32600, "Invalid Request"))
            return
        }
        let params = message["params"] as? [String: Any] ?? [:]
        guard let id = message["id"] else {
            // MCP 通知取消的是等待请求。已提交任务只能用 cancel_job 取消。
            if method == "notifications/cancelled", let key = Self.idKey(params["requestId"]) {
                pendingLock.lock()
                pending[key]?.stop()
                pendingLock.unlock()
            }
            return
        }
        guard let key = Self.idKey(id) else {
            reply(id: NSNull(), error: MCPRPCError(-32600, "Invalid request ID"))
            return
        }
        if let supplied = message["params"], !(supplied is [String: Any]) {
            reply(id: id, error: MCPRPCError(-32602, "params must be an object"))
            return
        }

        switch method {
        case "initialize":
            guard !initialized else { reply(id: id, error: MCPRPCError(-32600, "Already initialized")); return }
            guard let version = params["protocolVersion"] as? String, !version.isEmpty else {
                reply(id: id, error: MCPRPCError(-32602, "protocolVersion must be a nonempty string"))
                return
            }
            initialized = true
            // 记录有效 initialize，诊断文件写入失败不影响协议响应。
            try? MCPHandshake.record(in: runtime.support)
            send(["id": id, "result": [
                "protocolVersion": Self.protocols.contains(version) ? version : Self.protocols[0],
                "capabilities": ["tools": [:] as [String: Any]],
                "serverInfo": ["name": "collab-island", "version": "0.2.0"],
            ]])
        case "ping":
            send(["id": id, "result": [:] as [String: Any]])
        case "tools/list", "tools/call":
            guard initialized else { reply(id: id, error: MCPRPCError(-32002, "Not initialized")); return }
            if method == "tools/list" {
                send(["id": id, "result": ["tools": Self.tools]])
            } else {
                call(id: id, key: key, params: params)
            }
        default:
            reply(id: id, error: MCPRPCError(-32601, "Method not found"))
        }
    }

    private func call(id: Any, key: String, params: [String: Any]) {
        guard let name = params["name"] as? String, Self.tools.contains(where: { $0["name"] as? String == name }),
              let arguments = (params["arguments"] ?? [:] as [String: Any]) as? [String: Any] else {
            reply(id: id, error: MCPRPCError(-32602, "Unknown tool or invalid arguments"))
            return
        }
        let isWaiting = name == "get_job"
        let request = MCPRequest()
        pendingLock.lock()
        guard pending[key] == nil, pending.count < 16, !isWaiting || waiting < 8 else {
            pendingLock.unlock()
            reply(id: id, error: MCPRPCError(-32000, "Duplicate request ID or too many requests"))
            return
        }
        pending[key] = request
        if isWaiting { waiting += 1 }
        pendingLock.unlock()
        active.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            defer {
                self.pendingLock.lock()
                self.pending.removeValue(forKey: key)
                if isWaiting { self.waiting -= 1 }
                self.pendingLock.unlock()
                self.active.leave()
            }
            do {
                let result = try self.run(name, arguments: arguments, request: request)
                if !request.stopped {
                    let encoded = try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys])
                    self.toolReply(id: id, text: String(decoding: encoded, as: UTF8.self), error: false)
                }
            } catch {
                if !request.stopped {
                    let message = (error as? MCPToolError)?.message ?? "Local job operation failed (\((error as NSError).code))."
                    self.toolReply(id: id, text: message, error: true)
                }
            }
        }
    }

    private func run(_ name: String, arguments: [String: Any], request: MCPRequest) throws -> [String: Any] {
        switch name {
        case "list_agents":
            try Self.rejectUnknown(arguments, allowed: [])
            let cli = discovery.executables()
            let projects = try jobs.grants.load().sorted { $0.id < $1.id }.map { grant -> [String: Any] in
                guard (try? jobs.grants.validate(grant)) != nil else {
                    return ["id": grant.id, "status": "unavailable", "level": grant.level.rawValue]
                }
                return ["id": grant.id, "status": "authorized", "level": grant.level.rawValue]
            }
            return ["agents": MCPAgent.allCases.map { agent -> [String: Any] in
                let ready = cli[agent] != nil
                return ["agent": agent.rawValue, "ready": ready, "mode": "read-only",
                        "modes": ["read-only", "collaborate"],
                        "authentication": ready ? "unverified" : "unavailable"]
            }, "projects": projects]
        case "start_job":
            try Self.rejectUnknown(arguments, allowed: ["agent", "mode", "task", "project", "idempotency_key"])
            guard let name = arguments["agent"] as? String, let agent = MCPAgent(rawValue: name),
                  let mode = arguments["mode"] as? String, ["read-only", "collaborate"].contains(mode),
                  let task = arguments["task"] as? String, !task.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  task.utf8.count <= 16_384, !task.utf8.contains(0) else {
                throw MCPToolError("Expected gemini or gpt, read-only or collaborate mode, and a nonempty UTF-8 task up to 16 KiB.")
            }
            let project = try Self.optionalString(arguments, key: "project", maximum: 64).map(jobs.grants.resolve)
            guard mode != "collaborate" || project?.level == .collaborate else {
                throw MCPToolError("Project collaboration authorization is required.")
            }
            let key = try Self.optionalString(arguments, key: "idempotency_key", maximum: 128)
            let binary = discovery.executables()[agent]
            return try jobs.start(agent: agent, mode: mode, task: task, project: project, key: key,
                                  timeout: runtime.timeout) { jobID, lease in
                guard let binary else { throw MCPToolError("Adapter executable is unavailable.") }
                try runtime.launchRunner(jobID, lease: lease, binary: binary, root: jobs.root)
            }
        case "get_job", "cancel_job":
            let cancelling = name == "cancel_job"
            try Self.rejectUnknown(arguments, allowed: cancelling ? ["job_id"] : ["job_id", "wait_seconds"])
            guard let id = arguments["job_id"] as? String, MCPJobs.validID(id) else {
                throw MCPToolError("Invalid job_id.")
            }
            let wait: Double
            if cancelling {
                wait = 2
            } else if let value = arguments["wait_seconds"] {
                guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                      (0...10).contains(number.doubleValue) else {
                    throw MCPToolError("wait_seconds must be a number between 0 and 10.")
                }
                wait = number.doubleValue
            } else {
                wait = 0
            }
            let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(wait * 1_000_000_000)
            var result = try jobs.read(id, cancel: cancelling, includeOutput: !cancelling)
            while ["queued", "running"].contains(result["status"] as? String ?? ""), !request.stopped {
                let now = DispatchTime.now().uptimeNanoseconds
                guard now < deadline else { break }
                usleep(useconds_t(min(75_000, (deadline - now) / 1_000)))
                result = try jobs.read(id, includeOutput: !cancelling)
            }
            return result
        default:
            throw MCPToolError("Unknown tool.")
        }
    }

    private func toolReply(id: Any, text: String, error: Bool) {
        send(["id": id, "result": ["content": [["type": "text", "text": text]], "isError": error]])
    }

    private func reply(id: Any, error: MCPRPCError) {
        send(["id": id, "error": ["code": error.code, "message": error.message]])
    }

    private func send(_ fields: [String: Any]) {
        var message = fields
        message["jsonrpc"] = "2.0"
        guard var line = try? JSONSerialization.data(withJSONObject: message) else { return }
        line.append(0x0a)
        outputLock.lock()
        defer { outputLock.unlock() }
        try? FileHandle.standardOutput.write(contentsOf: line)
    }

    private static func idKey(_ id: Any?) -> String? {
        if let text = id as? String { return "s:" + text }
        if let number = id as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
           number.doubleValue.rounded() == number.doubleValue { return "n:" + number.stringValue }
        return nil
    }

    private static func rejectUnknown(_ arguments: [String: Any], allowed: Set<String>) throws {
        guard arguments.keys.allSatisfy(allowed.contains) else { throw MCPToolError("Unexpected argument.") }
    }

    private static func optionalString(_ arguments: [String: Any], key: String, maximum: Int) throws -> String? {
        guard let value = arguments[key] else { return nil }
        guard let text = value as? String, !text.isEmpty, text.utf8.count <= maximum, !text.utf8.contains(0) else {
            throw MCPToolError("Invalid \(key).")
        }
        return text
    }

    private static func tool(_ name: String, _ description: String, _ properties: [String: Any],
                             required: [String] = []) -> [String: Any] {
        ["name": name, "description": description, "inputSchema": [
            "type": "object", "properties": properties, "required": required, "additionalProperties": false,
        ]]
    }
}
