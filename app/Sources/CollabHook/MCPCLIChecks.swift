import CollabMCP
import Darwin
import Foundation

extension MCPRuntime {
    func checkCLIs() -> [String: MCPCLICheck] {
        let executables = MCPDiscovery(home: home, environment: environment).executables()
        return Dictionary(uniqueKeysWithValues: MCPAgent.allCases.map { agent in
            (agent.rawValue, executables[agent].map { checkLogin(agent, $0) } ?? .missing)
        })
    }

    private func checkLogin(_ agent: MCPAgent, _ program: String) -> MCPCLICheck {
        guard MCPDiscovery.resolve(program, agent: agent, home: home, environment: environment) == program else {
            return .missing
        }
        // 只把状态返回给设置页。探针不传 API 密钥、项目路径或模型提示词。
        let env = ["HOME": home.path, "CFFIXED_USER_HOME": home.path, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
                   "LANG": "en_US.UTF-8", "TERM": "dumb", "AGY_CLI_DISABLE_AUTO_UPDATE": "true",
                   "CASCADE_ENABLE_MCP_TOOLS": "false"]
        return (try? (agent == .gpt ? checkCodex(program, env) : checkAgy(program, env))) ?? .unknown
    }

    private func checkCodex(_ program: String, _ env: [String: String]) throws -> MCPCLICheck {
        let pipe = try MCPProcess.pipe()
        defer { close(pipe.read); close(pipe.write) }
        let pid = try MCPProcess.spawn(program, ["login", "status"], environment: env, directory: home.path, group: true,
                                       descriptors: [STDOUT_FILENO: pipe.write, STDERR_FILENO: pipe.write])
        var reaped = false
        defer {
            if !reaped { MCPProcess.stopGroup(pid); _ = MCPProcess.reap(pid) }
        }
        var output = MCPOutput(limit: 16_384)
        let deadline = DispatchTime.now() + .seconds(3)
        while DispatchTime.now() < deadline {
            try output.drain(pipe.read)
            if try MCPProcess.hasExited(pid) {
                try output.drain(pipe.read)
                let code = MCPProcess.reap(pid)
                reaped = true
                let status = String(decoding: output.data, as: UTF8.self).lowercased()
                if status.contains("not logged in") { return .signedOut }
                if code == 0 && status.contains("api key") { return .apiKey }
                return code == 0 ? .signedIn : .unknown
            }
            usleep(20_000)
        }
        return .unknown
    }

    private func checkAgy(_ program: String, _ env: [String: String]) throws -> MCPCLICheck {
        // 只发送 ACP 初始化和会话列表请求，不创建会话、不发模型任务，也不直接读凭据。
        let input = try MCPProcess.pipe()
        defer { close(input.read); close(input.write) }
        guard fcntl(input.read, F_SETFL, 0) == 0 else { throw ioError() }
        func send(_ id: Int, _ method: String, _ params: [String: Any]) throws {
            var request = try JSONSerialization.data(withJSONObject: [
                "jsonrpc": "2.0", "id": id, "method": method, "params": params,
            ])
            request.append(10)
            // 固定的小消息可用一次写入，父进程保留读端直到探针结束。
            try request.withUnsafeBytes {
                guard write(input.write, $0.baseAddress, $0.count) == $0.count else { throw ioError() }
            }
        }
        try send(1, "initialize", ["protocolVersion": 1, "clientCapabilities": [:]])
        let output = try MCPProcess.pipe()
        defer { close(output.read); close(output.write) }
        let pid = try MCPProcess.spawn(program, ["acp", "--disable-telemetry", "--include-default-customizations=false", "--sandbox"],
                                       environment: env, directory: home.path, group: true,
                                       descriptors: [STDIN_FILENO: input.read, STDOUT_FILENO: output.write])
        defer {
            MCPProcess.stopGroup(pid)
            _ = MCPProcess.reap(pid)
        }
        var captured = MCPOutput(limit: 65_536)
        var cursor = 0
        var initialized = false
        let deadline = DispatchTime.now() + .seconds(4)
        while DispatchTime.now() < deadline {
            try captured.drain(output.read)
            while let newline = captured.data[cursor...].firstIndex(of: 10) {
                let line = captured.data[cursor..<newline]
                cursor = newline + 1
                guard let message = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                      let id = message["id"] as? Int else { continue }
                if id == 1 && !initialized {
                    guard message["result"] is [String: Any] else { return .unknown }
                    initialized = true
                    try send(2, "session/list", [:])
                    continue
                }
                guard id == 2 && initialized else { continue }
                if let result = message["result"] as? [String: Any], result["sessions"] is [Any] { return .signedIn }
                if let error = message["error"] as? [String: Any],
                   (error["message"] as? String)?.lowercased() == "authentication required" {
                    return .signedOut
                }
                return .unknown
            }
            if captured.truncated || (try? MCPProcess.hasExited(pid)) == true { break }
            usleep(20_000)
        }
        return .unknown
    }
}
