import CollabMCP
import Darwin
import Foundation

struct MCPRuntime {
    private static let invocationFD: Int32 = 8
    let environment: [String: String]
    let paths: CollabPaths
    let home: URL
    let support: URL
    let events: EventLog
    let executable: String

    init(environment: [String: String]) {
        paths = CollabPaths(environment: environment)
        home = paths.home
        // runner 会在项目目录启动，先固定当前进程解析出的数据路径。
        var resolvedEnvironment = environment
        resolvedEnvironment["COLLAB_DATA_DIR"] = paths.dataDirectory.path
        for name in ["COLLAB_EVENTS", "COLLAB_QUOTA"] {
            if let path = environment[name], !path.isEmpty {
                resolvedEnvironment[name] = URL(fileURLWithPath: path).standardizedFileURL.path
            }
        }
        self.environment = resolvedEnvironment
        support = home.appendingPathComponent("Library/Application Support/CollabIsland", isDirectory: true)
        events = EventLog(home: home, environment: resolvedEnvironment)
        executable = Bundle.main.executableURL?.resolvingSymlinksInPath().path
            ?? URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath().path
    }

    static func testing(_ environment: [String: String], home: URL) -> Bool {
        #if DEBUG
        guard environment["COLLAB_MCP_TESTING"] == "1",
              let nativeHome = getpwuid(getuid())?.pointee.pw_dir else { return false }
        return home.resolvingSymlinksInPath().path != URL(fileURLWithPath: String(cString: nativeHome))
            .resolvingSymlinksInPath().path
        #else
        return false
        #endif
    }

    static var jobClock: UInt64 { clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) }

    var timeout: Double {
        if Self.testing(environment, home: home), let value = environment["COLLAB_MCP_TEST_TIMEOUT"].flatMap(Double.init),
           (0.1...MCPJobs.maximumSeconds).contains(value) { return value }
        return MCPJobs.maximumSeconds
    }

    func launchRunner(_ id: String, lease: Int32, binary: String, root: URL) throws {
        let pid = try MCPProcess.spawn(executable, ["mcp-runner", id, binary], environment: environment,
                                       directory: root.path, session: true, descriptors: [MCPJobs.leaseFD: lease])
        DispatchQueue.global(qos: .utility).async { _ = MCPProcess.reap(pid) }
    }

    func runJob(_ id: String, binary: String) throws {
        guard MCPJobs.validID(id), binary.hasPrefix("/") else { throw ioError(EINVAL) }
        let jobs = try MCPJobs(support: support, events: events)
        guard let job = try jobs.runnerBegin(id), let task = job.task else { return }

        let work = jobs.work(id)
        var status = MCPJobStatus.failed
        var error: String?
        var output: MCPOutput?
        var changes: MCPChangeSet?
        var adapterStarted = false
        func checkStop() throws {
            if let reason = try jobs.stopReason(id, job) { throw JobStopped(reason: reason) }
        }
        do {
            try checkStop()
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            let workspace = work.appendingPathComponent("workspace", isDirectory: true)
            var snapshot = MCPProject(destination: workspace, stop: checkStop)
            try snapshot.populate(job.project, collectExcerpts: job.agent == .gpt)
            let context = job.project != nil && job.agent == .gpt ? try snapshot.context(for: task) : ""
            let adapter = try MCPAdapter(agent: job.agent, binary: binary, home: home, work: work,
                                         workspace: workspace, task: task, context: context, limited: snapshot.limited,
                                         collaborate: job.mode == "collaborate", testing: Self.testing(environment, home: home))
            try checkStop()
            guard MCPDiscovery.resolve(binary, agent: job.agent, home: home, environment: environment) == binary else {
                throw MCPToolError("Adapter executable changed or is unavailable.")
            }
            let (code, captured, diagnostics) = try execute(adapter, deadline: job.deadline, checkStop: checkStop) {
                adapterStarted = true
            }
            if job.agent == .gemini, Self.deniedGeminiRead(diagnostics, allowLegacy: code != 0) ||
                Self.deniedGeminiRead(captured, allowLegacy: code != 0) {
                error = "Gemini 尝试读取未授权的内容，已被拒绝"
            } else if code == 0 {
                if captured.data.isEmpty {
                    error = "Adapter exited without a result."
                } else if job.mode == "collaborate" {
                    changes = try MCPCollaboration.proposal(job: job, task: task, snapshot: snapshot,
                                                           workspace: workspace, reply: captured, stop: checkStop)
                    try checkStop()
                    status = changes == nil ? .succeeded : .awaitingApproval
                } else {
                    status = .succeeded
                    output = captured
                }
            } else {
                error = "Adapter exited with code \(code). Check the CLI version, local login and sandbox availability."
            }
        } catch let stopped as JobStopped {
            status = stopped.reason
            if status == .interrupted { error = "Project authorization was withdrawn or changed." }
        } catch let failure {
            error = (failure as? MCPToolError)?.message ?? "Could not prepare or execute the adapter."
        }
        if adapterStarted && job.agent == .gpt {
            refreshQuota(["--codex-session", work.appendingPathComponent("cli-home/.codex/sessions").path], wait: true)
        }
        try? FileManager.default.removeItem(at: work)
        try jobs.runnerFinish(id, status: status, error: error, captured: output, changes: changes)
        if adapterStarted && job.agent == .gemini,
           MCPDiscovery.resolve(binary, agent: .gemini, home: home, environment: environment) == binary {
            refreshQuota(["--gemini-only", binary], wait: false)
        }
    }

    private func refreshQuota(_ arguments: [String], wait: Bool) {
        guard let script = paths.scripts()?.appendingPathComponent("collab_quota.sh").path else { return }
        var env = ["HOME": home.path, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "en_US.UTF-8"]
        env["COLLAB_DATA_DIR"] = paths.dataDirectory.path
        env["COLLAB_QUOTA"] = environment["COLLAB_QUOTA"]
        guard FileManager.default.isReadableFile(atPath: script),
              let pid = try? MCPProcess.spawn("/bin/bash", [script] + arguments, environment: env,
                                              directory: home.path, session: !wait) else { return }
        if wait { _ = MCPProcess.reap(pid) }
        // 异步查询独立于 runner 和 MCP RPC 管道，受额度脚本的超时和单飞锁保护。
    }

    private static func deniedGeminiRead(_ output: MCPOutput, allowLegacy: Bool) -> Bool {
        // agy 可能以 0 退出、只在 stderr 给出拒绝通知。匹配诊断措辞，避免把普通权限错误当成越权读取。
        let text = String(decoding: output.data, as: UTF8.self).lowercased()
        return text.split(whereSeparator: \.isNewline).contains { line in
            (line.contains("\"read_file\"") && line.contains("headless mode cannot prompt") && line.contains("auto-denied"))
                || (allowLegacy && line.contains("tool call auto-denied in headless mode: permission denied"))
        }
    }

    private func execute(_ adapter: MCPAdapter, deadline: UInt64, checkStop: () throws -> Void, didStart: () -> Void)
        throws -> (Int32, MCPOutput, MCPOutput) {
        let invocation = try adapterInvocation(adapter)
        defer { close(invocation) }
        let output = try MCPProcess.pipe()
        defer { close(output.read) }
        var openWrites = [output.write]
        defer { openWrites.forEach { close($0) } }
        let diagnostics = try MCPProcess.pipe()
        openWrites.append(diagnostics.write)
        defer { close(diagnostics.read) }
        let liveness = try MCPProcess.pipe()
        openWrites.append(liveness.read)
        defer { close(liveness.write) }

        let pid: pid_t
        do {
            var childEnvironment = adapter.environment
            if Self.testing(environment, home: home) { childEnvironment["COLLAB_MCP_TEST_RUNNER_PID"] = String(getpid()) }
            pid = try MCPProcess.spawn(executable, ["mcp-guardian", String(deadline), adapter.program],
                                       environment: childEnvironment, directory: adapter.workingDirectory, group: true,
                                       descriptors: [STDIN_FILENO: liveness.read, STDOUT_FILENO: output.write,
                                                     STDERR_FILENO: diagnostics.write, Self.invocationFD: invocation, MCPJobs.leaseFD: MCPJobs.leaseFD])
        }
        didStart()
        openWrites.forEach { close($0) }
        openWrites.removeAll()
        var reaped = false
        defer {
            if !reaped {
                MCPProcess.stopGroup(pid)
                _ = MCPProcess.reap(pid)
            }
        }
        var captured = MCPOutput(limit: MCPJobs.outputLimit)
        var capturedDiagnostics = MCPOutput(limit: MCPJobs.outputLimit)
        var nextCheck: UInt64 = 0
        while true {
            try captured.drain(output.read)
            try capturedDiagnostics.drain(diagnostics.read)
            let now = Self.jobClock
            if now >= nextCheck || now >= deadline {
                try checkStop()
                nextCheck = now + 100_000_000
            }
            if try MCPProcess.hasExited(pid) {
                // 先清理组内剩余成员，再收割组长。正常完成时也处理后台子进程。
                MCPProcess.stopGroup(pid)
                let code = MCPProcess.reap(pid)
                reaped = true
                try captured.drain(output.read, batches: 32)
                try checkStop()
                try capturedDiagnostics.drain(diagnostics.read, batches: 32)
                return (code, captured, capturedDiagnostics)
            }
            usleep(25_000)
        }
    }

    private func adapterInvocation(_ adapter: MCPAdapter) throws -> Int32 {
        // 立即解除临时文件的目录项，仅通过 FD 传递参数。任务正文最终只出现在 CLI 的 prompt 参数中。
        let parent = URL(fileURLWithPath: adapter.workingDirectory).deletingLastPathComponent()
        var path = Array(parent.appendingPathComponent(".invocation-XXXXXX").path.utf8CString)
        let fd = mkstemp(&path)
        guard fd >= 0 else { throw ioError() }
        do {
            guard unlink(path) == 0 else { throw ioError() }
            let file = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
            try file.write(contentsOf: JSONEncoder().encode(adapter.arguments))
            try file.seek(toOffset: 0)
            return fd
        } catch {
            close(fd)
            throw error
        }
    }

    static func guardAdapter(_ arguments: ArraySlice<String>, environment: [String: String]) throws -> Int32 {
        guard arguments.count == 2, let deadline = UInt64(arguments[arguments.startIndex]),
              let program = arguments.last, program.hasPrefix("/"), getpid() == getpgrp(),
              fcntl(MCPJobs.leaseFD, F_SETFD, FD_CLOEXEC) == 0 else { throw ioError(EINVAL) }
        // 管道只传存活信号。runner 被强杀时写端自动关闭，守护者仍能清掉整组。
        func enforceLifetime() {
            var event = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
            let result = poll(&event, 1, 0)
            if result > 0 || (result < 0 && errno != EINTR) || Self.jobClock >= deadline {
                kill(0, SIGKILL)
                _exit(125)
            }
        }
        enforceLifetime()
        let fd = FileHandle(fileDescriptor: invocationFD, closeOnDealloc: true)
        let data = try fd.read(upToCount: 256 * 1024 + 1) ?? Data()
        try fd.close()
        guard data.count <= 256 * 1024 else { throw ioError(EFBIG) }
        let argv = try JSONDecoder().decode([String].self, from: data)
        enforceLifetime()
        let pid = try MCPProcess.spawn(program, argv, environment: environment,
                                       directory: FileManager.default.currentDirectoryPath,
                                       descriptors: [STDOUT_FILENO: STDOUT_FILENO, STDERR_FILENO: STDERR_FILENO])
        while true {
            enforceLifetime()
            if try MCPProcess.hasExited(pid) { return MCPProcess.reap(pid) }
            usleep(20_000)
        }
    }
}

private struct JobStopped: Error {
    let reason: MCPJobStatus
}
