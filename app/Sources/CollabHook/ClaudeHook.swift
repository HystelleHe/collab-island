import CollabMCP
import Foundation

struct ClaudeHook {
    private struct Turn: Codable {
        let task: String
        let agent: String
    }

    private struct Dispatch: Codable {
        let from: String
        let to: String
    }

    private struct Session: Codable {
        var turn: Turn?
        var tools: [String: Dispatch] = [:]
        var isEmpty: Bool { turn == nil && tools.isEmpty }
    }

    private struct PendingEvent {
        let name: EventName
        let from: String
        let to: String
        let task: String
        var summary = ""
        var kind = ""
    }

    private enum HookEvent: String {
        case prompt = "UserPromptSubmit"
        case stop = "Stop"
        case stopFailure = "StopFailure"
        case sessionEnd = "SessionEnd"
        case preTool = "PreToolUse"
        case postTool = "PostToolUse"
        case toolFailure = "PostToolUseFailure"
    }

    let support: URL
    let events: EventLog

    func handle(agent: String) throws {
        guard let data = try FileHandle.standardInput.readToEnd(),
              let input = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let name = input["hook_event_name"] as? String, let event = HookEvent(rawValue: name),
              let id = input["session_id"] as? String, !id.isEmpty,
              !id.contains("/"), !id.utf8.contains(0) else { return }

        let run = support.appendingPathComponent("run", isDirectory: true)
        let state = run.appendingPathComponent("claude-\(id).json")
        let files = FileManager.default
        try files.createDirectory(at: run, withIntermediateDirectories: true)
        let deadline = fileLockDeadline()
        // 串行更新会话，避免同时到达的 Stop 和工具回调重复结算。
        let pending: [PendingEvent] = try withFileLock(run.appendingPathComponent(".sessions.lock"), deadline: deadline) {
            removeExpired(in: run)
            var session = Session()
            if files.fileExists(atPath: state.path) {
                session = try JSONDecoder().decode(Session.self, from: Data(contentsOf: state))
            }

            let tool = input["tool_use_id"] as? String
            var pending: [PendingEvent] = []
            switch event {
            case .prompt:
                guard session.turn == nil, let prompt = input["prompt"] as? String else { return [] }
                let task = shortTask("turn-")
                // 去掉提示里的 <标签>（系统通知、程序生成的消息常以标签开头），没剩下文字就用固定摘要
                let plain = prompt.replacingOccurrences(of: "<[^>]*>", with: " ", options: .regularExpression)
                    .split(whereSeparator: \.isWhitespace).joined(separator: " ")
                pending.append(PendingEvent(name: .claudeStart, from: agent, to: agent, task: task, summary: plain.isEmpty ? "新一轮" : plain))
                session.turn = Turn(task: task, agent: agent)
            case .stop, .stopFailure, .sessionEnd:
                guard !session.isEmpty else { return [] }
                if let turn = session.turn {
                    pending.append(PendingEvent(name: .claudeDone, from: turn.agent, to: turn.agent, task: turn.task))
                }
                for (id, dispatch) in session.tools.sorted(by: { $0.key < $1.key }) {
                    pending.append(finishTool(id, dispatch: dispatch, event: .error, summary: "中断"))
                }
                session = Session()
            case .preTool:
                guard input["tool_name"] as? String == "Bash", let tool, !tool.isEmpty,
                      session.tools[tool] == nil,
                      let toolInput = input["tool_input"] as? [String: Any],
                      let command = toolInput["command"] as? String,
                      let rule = try RuleMatcher(support: support).match(command), !rule.selfLogged else { return [] }
                pending.append(PendingEvent(name: .dispatch, from: agent, to: rule.target, task: "tool-" + tool,
                                            summary: rule.label, kind: rule.kind))
                session.tools[tool] = Dispatch(from: agent, to: rule.target)
            case .postTool, .toolFailure:
                guard let tool, let dispatch = session.tools[tool] else { return [] }
                let failed = event == .toolFailure
                pending.append(finishTool(tool, dispatch: dispatch, event: failed ? .error : .return,
                                          summary: failed ? "失败" : ""))
                session.tools.removeValue(forKey: tool)
            }

            if session.isEmpty {
                try files.removeItem(at: state)
            } else {
                try JSONEncoder().encode(session).write(to: state, options: .atomic)
            }
            return pending
        }

        // 释放会话锁后再写日志，本次钩子的所有锁共用同一等待截止时间。
        for entry in pending {
            try? events.append(entry.name, from: entry.from, to: entry.to, task: entry.task,
                               summary: entry.summary, kind: entry.kind, deduplicate: true, deadline: deadline)
        }
    }

    private func finishTool(_ id: String, dispatch: Dispatch, event: EventName, summary: String) -> PendingEvent {
        PendingEvent(name: event, from: dispatch.to, to: dispatch.from, task: "tool-" + id, summary: summary)
    }

    private func removeExpired(in run: URL) {
        let files = FileManager.default
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .isRegularFileKey]
        guard let entries = try? files.contentsOfDirectory(at: run, includingPropertiesForKeys: Array(keys),
                                                           options: [.skipsHiddenFiles]) else { return }
        let cutoff = Date().addingTimeInterval(-24 * 60 * 60)
        for entry in entries where entry.lastPathComponent.hasPrefix("claude-") && entry.pathExtension == "json" {
            if let values = try? entry.resourceValues(forKeys: keys), values.isRegularFile == true,
               let modified = values.contentModificationDate, modified < cutoff {
                try? files.removeItem(at: entry)
            }
        }
    }
}
