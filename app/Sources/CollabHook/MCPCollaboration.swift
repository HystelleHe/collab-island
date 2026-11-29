import CollabMCP
import Foundation

enum MCPCollaboration {
    private struct Edit {
        let path: String
        let content: Data?
        let expectsExisting: Bool?
    }

    static func proposal(job: MCPJob, task: String, snapshot: MCPProject, workspace: URL, reply: MCPOutput,
                         stop: () throws -> Void) throws -> MCPChangeSet? {
        guard let project = job.project, project.level == .collaborate else {
            throw MCPToolError("Project collaboration authorization is required.")
        }
        guard !reply.truncated, let response = String(data: reply.data, encoding: .utf8) else {
            throw MCPToolError("模型的变更输出被截断或无法解码。")
        }
        let text = response.trimmingCharacters(in: .whitespacesAndNewlines)
        let edits: [Edit]
        if text == "NO_CHANGES" {
            return nil
        } else if job.agent == .gpt {
            edits = try unifiedEdits(response, snapshot: snapshot, workspace: workspace)
        } else {
            edits = try fileEdits(text)
        }
        let deletes = edits.filter { $0.content == nil }.count
        guard deletes <= MCPChangeSet.maximumDeletions else {
            throw MCPToolError("写入被拒绝：删除文件数超过上限。")
        }
        guard deletes == 0 else { throw MCPToolError("写入被拒绝：协作模式暂不允许删除文件。") }
        guard edits.count <= MCPChangeSet.maximumFiles else { throw MCPToolError("变更文件数超过上限。") }

        var seen: Set<String> = []
        var changes: [MCPFileChange] = []
        for edit in edits {
            try stop()
            let path = edit.path
            let parts = try MCPProjectPaths.components(path)
            let parents = (1..<parts.count).map { parts.prefix($0).joined(separator: "/") }
            let key = MCPProjectPaths.key(path)
            guard seen.insert(key).inserted,
                  !snapshot.occupied.contains(key) || snapshot.identities[path] != nil,
                  parents.allSatisfy({ !snapshot.occupied.contains(MCPProjectPaths.key($0)) || snapshot.directories[$0] != nil }),
                  let content = edit.content,
                  edit.expectsExisting.map({ $0 == (snapshot.identities[path] != nil) }) ?? true else {
                throw MCPToolError("写入被拒绝：路径重复、已被过滤或与快照不符。")
            }
            let target = workspace.appendingPathComponent(path)
            let before = try snapshot.identities[path].map {
                try MCPFileVersion(data: Data(contentsOf: target), identity: $0)
            }
            if before?.data != content {
                changes.append(MCPFileChange(path: path, before: before, after: content))
            }
        }
        guard !changes.isEmpty else { return nil }
        let directories = snapshot.directories.filter { path, _ in
            changes.contains { $0.path.hasPrefix(path + "/") }
        }
        let changeSet = MCPChangeSet(jobID: job.id, project: project, agent: job.agent.rawValue, task: task,
                                    files: changes.sorted { $0.path < $1.path }, directories: directories)
        try changeSet.validated()
        // 两个适配器始终只读。runner 校验完整响应后才修改副本，并以副本实际内容生成待审记录。
        let files = try changeSet.files.map { change in
            try stop()
            let target = workspace.appendingPathComponent(change.path)
            if change.before == nil {
                try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            }
            try change.after.write(to: target, options: change.before == nil ? .withoutOverwriting : .atomic)
            return try MCPFileChange(path: change.path, before: change.before, after: Data(contentsOf: target))
        }
        return MCPChangeSet(jobID: job.id, project: project, agent: job.agent.rawValue, task: task,
                            files: files, directories: directories)
    }

    private static func fileEdits(_ text: String) throws -> [Edit] {
        struct Draft: Decodable {
            struct File: Decodable {
                let path: String
                let content: String?
                enum CodingKeys: String, CodingKey { case path, content }
                init(from decoder: Decoder) throws {
                    let object = try decoder.container(keyedBy: CodingKeys.self)
                    path = try object.decode(String.self, forKey: .path)
                    content = try object.decode(String?.self, forKey: .content)
                }
            }
            let files: [File]
        }
        guard let draft = try? JSONDecoder().decode(Draft.self, from: Data(unfence(text, language: "json").utf8)) else {
            throw MCPToolError("Gemini 未返回有效的文件变更 JSON。")
        }
        return draft.files.map { Edit(path: $0.path, content: $0.content.map { Data($0.utf8) }, expectsExisting: nil) }
    }

    private static func unfence(_ text: String, language: String) -> String {
        for prefix in ["```" + language + "\n", "```\n"] where text.hasPrefix(prefix) && text.hasSuffix("\n```") {
            return String(text.dropFirst(prefix.count).dropLast(4))
        }
        return text
    }

    private static func unifiedEdits(_ text: String, snapshot: MCPProject, workspace: URL) throws -> [Edit] {
        var utf8 = text.utf8[...]
        while utf8.last == 0x0a { utf8 = utf8.dropLast() }
        let framing = String(decoding: utf8, as: UTF8.self)
        var lines = unfence(framing, language: "diff").components(separatedBy: "\n")
        while lines.last == "" { lines.removeLast() }
        let invalid = MCPToolError("GPT 返回的统一 diff 无效，或补丁上下文与快照不符。")
        var index = 0
        var edits: [Edit] = []
        let range = #/\A@@ -([0-9]+)(?:,([0-9]+))? \+([0-9]+)(?:,([0-9]+))? @@(?: .*)?\z/#

        while index < lines.count {
            guard edits.count < MCPChangeSet.maximumFiles else { throw MCPToolError("变更文件数超过上限。") }
            guard lines[index].hasPrefix("--- "), index + 1 < lines.count,
                  lines[index + 1].hasPrefix("+++ ") else { throw invalid }
            let source = String(lines[index].dropFirst(4))
            let target = String(lines[index + 1].dropFirst(4))
            let deleting = target == "/dev/null"
            let adding = source == "/dev/null"
            let path = String((deleting ? source : target).dropFirst(2))
            _ = try MCPProjectPaths.components(path)
            guard (adding || source == "a/" + path), (deleting || target == "b/" + path),
                  !(adding && deleting) else { throw invalid }
            index += 2
            if deleting {
                edits.append(Edit(path: path, content: nil, expectsExisting: true))
                while index < lines.count && !lines[index].hasPrefix("--- ") { index += 1 }
                continue
            }

            let original: [String]
            if adding {
                original = []
            } else {
                guard snapshot.identities[path] != nil,
                      let sourceText = String(data: try Data(contentsOf: workspace.appendingPathComponent(path)),
                                              encoding: .utf8), !sourceText.contains("\0") else { throw invalid }
                original = fileLines(sourceText)
            }
            var consumed = 0
            var output: [String] = []
            var hunks = 0
            while index < lines.count, let match = lines[index].wholeMatch(of: range) {
                guard let oldStart = Int(match.1), let newStart = Int(match.3),
                      let oldCount = Int(match.2 ?? "1"), let newCount = Int(match.4 ?? "1") else { throw invalid }
                let oldIndex = oldCount == 0 ? oldStart : oldStart - 1
                let newIndex = newCount == 0 ? newStart : newStart - 1
                guard oldIndex >= consumed, oldIndex <= original.count,
                      oldCount <= original.count - oldIndex, newCount <= lines.count else { throw invalid }
                output += original[consumed..<oldIndex]
                guard newIndex == output.count else { throw invalid }
                consumed = oldIndex
                var removed = 0
                var added = 0
                hunks += 1
                index += 1
                while removed < oldCount || added < newCount {
                    guard index < lines.count, let operation = lines[index].first,
                          [" ", "-", "+"].contains(operation) else { throw invalid }
                    var line = String(lines[index].dropFirst())
                    index += 1
                    if index < lines.count && lines[index] == "\\ No newline at end of file" {
                        index += 1
                    } else {
                        line += "\n"
                    }
                    if operation != "+" {
                        guard removed < oldCount, consumed < original.count,
                              original[consumed].utf8.elementsEqual(line.utf8) else { throw invalid }
                        consumed += 1
                        removed += 1
                    }
                    if operation != "-" {
                        guard added < newCount else { throw invalid }
                        output.append(line)
                        added += 1
                    }
                }
            }
            guard hunks > 0 else { throw invalid }
            output += original[consumed...]
            guard output.dropLast().allSatisfy({ $0.utf8.last == 0x0a }) else { throw invalid }
            edits.append(Edit(path: path, content: Data(output.joined().utf8), expectsExisting: !adding))
        }
        return edits
    }

    private static func fileLines(_ text: String) -> [String] {
        if text.isEmpty { return [] }
        var lines = text.components(separatedBy: "\n")
        let tail = lines.removeLast()
        lines = lines.map { $0 + "\n" }
        if !tail.isEmpty { lines.append(tail) }
        return lines
    }
}
