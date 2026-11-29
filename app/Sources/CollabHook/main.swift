import CollabMCP
import Darwin
import Foundation

func shortTask(_ prefix: String) -> String {
    prefix + UUID().uuidString.prefix(12).replacingOccurrences(of: "-", with: "").lowercased()
}

func parseOptions(_ arguments: ArraySlice<String>, allowed: Set<String>) -> [String: String]? {
    var options: [String: String] = [:]
    var iterator = arguments.makeIterator()
    while let name = iterator.next() {
        guard allowed.contains(name), let value = iterator.next(), options[name] == nil else { return nil }
        options[name] = value
    }
    return options
}

func run(_ arguments: [String]) throws -> Int32 {
    let environment = ProcessInfo.processInfo.environment
    let home = CollabPaths(environment: environment).home
    let support = home.appendingPathComponent("Library/Application Support/CollabIsland", isDirectory: true)
    let events = EventLog(home: home, environment: environment)

    switch arguments.first {
    case "emit":
        guard (5...7).contains(arguments.count), let event = EventName(rawValue: arguments[1]) else { break }
        try events.append(event, from: arguments[2], to: arguments[3], task: arguments[4],
                          summary: arguments.count > 5 ? arguments[5] : "",
                          kind: arguments.count > 6 ? arguments[6] : "")
    case "hook":
        var hookArguments = arguments.dropFirst()
        // 设置页用这个后缀标记自己安装的 Claude 钩子。
        if hookArguments.suffix(2).elementsEqual(["--managed-by", "collab-island"]) {
            hookArguments = hookArguments.dropLast(2)
        }
        guard let options = parseOptions(hookArguments, allowed: ["--host", "--agent"]),
              options["--host"] == "claude", let agent = options["--agent"], !agent.isEmpty else { break }
        try ClaudeHook(support: support, events: events).handle(agent: agent)
    case "match":
        guard arguments.count == 2 else { break }
        signal(SIGPIPE, SIG_IGN)
        let match = try RuleMatcher(support: support).match(arguments[1])
        var result: [String: Any] = ["matched": match != nil]
        if let match {
            result["target"] = match.target
            result["label"] = match.label
            result["selfLogged"] = match.selfLogged
        }
        var line = try JSONSerialization.data(withJSONObject: result)
        line.append(0x0A)
        try FileHandle.standardOutput.write(contentsOf: line)
    case "wrap":
        return wrap(arguments.dropFirst(), events: events)
    default:
        break
    }
    return 0
}

let arguments = Array(CommandLine.arguments.dropFirst())
// MCP 与独立进程的生命周期不受旧钩子的 800ms 看门狗限制。
if let command = arguments.first, ["mcp", "mcp-runner", "mcp-guardian", "mcp-authorize", "mcp-cli-status"].contains(command) {
    umask(0o077)
    let runtime = MCPRuntime(environment: ProcessInfo.processInfo.environment)
    do {
        switch command {
        case "mcp":
            guard arguments.count == 1 else { exit(2) }
            signal(SIGPIPE, SIG_IGN)
            // 继承的 SIGCHLD 忽略会提前收割进程，必须显式恢复默认行为。
            signal(SIGCHLD, SIG_DFL)
            try MCPServer(runtime: runtime).serve()
        case "mcp-runner":
            guard arguments.count == 3 else { exit(2) }
            try runtime.runJob(arguments[1], binary: arguments[2])
        case "mcp-guardian":
            exit(try MCPRuntime.guardAdapter(arguments.dropFirst(), environment: runtime.environment))
        case "mcp-cli-status":
            guard arguments.count == 1 else { exit(2) }
            try FileHandle.standardOutput.write(contentsOf: JSONEncoder().encode(runtime.checkCLIs()))
        case "mcp-authorize":
            guard (3...4).contains(arguments.count),
                  let level = ProjectLevel(rawValue: arguments.count == 4 ? arguments[3] : "read-only") else {
                FileHandle.standardError.write(Data("Usage: collab-hook mcp-authorize PROJECT_ID ABSOLUTE_PATH [read-only|collaborate]\n".utf8))
                exit(2)
            }
            try ProjectGrants(support: runtime.support).debugAuthorize(id: arguments[1], directory: arguments[2], level: level)
        default:
            break
        }
        exit(0)
    } catch {
        let message = (error as? MCPToolError)?.message ?? "Local operation failed (\((error as NSError).code))."
        FileHandle.standardError.write(Data("collab-hook: \(message)\n".utf8))
        exit(1)
    }
}
// wrap 的日志锁各有等待上限，整个流程以被包装命令的退出码为准。
if arguments.first != "wrap" {
    DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(800)) { _exit(0) }
}
exit((try? run(arguments)) ?? 0)
