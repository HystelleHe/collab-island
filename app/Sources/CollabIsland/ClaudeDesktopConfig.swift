import CollabMCP
import CryptoKit
import Darwin
import Foundation

struct ClaudeDesktopConfig {
    enum Action: String, Codable { case connect, disconnect }

    private struct Entry: Codable, Equatable {
        let command: String
        let args: [String]
        let env: [String: String]?
    }

    private struct Ownership: Codable {
        let entry: Entry
        let writtenAt: Date
    }

    private struct FileID: Codable, Equatable {
        let device: Int32
        let inode: UInt64

        init(_ info: stat) {
            device = info.st_dev
            inode = info.st_ino
        }
    }

    // 先记录临时文件身份。若 App 在替换后、记录所有权前退出，只认确实落盘的这一份文件。
    private struct Staged: Codable {
        let file: FileID
        let digest: Data
        let ownership: Ownership
    }

    private struct State: Codable {
        var pending: Action?
        var owned: Ownership?
        var staged: Staged?
    }

    struct Status {
        let pending: Action?
        let writtenAt: Date?
        let issue: String?
    }

    private struct Snapshot {
        let info: stat
        let data: Data

        func matches(_ other: Snapshot) -> Bool {
            FileID(info) == FileID(other.info) && info.st_mode == other.info.st_mode &&
                info.st_ctimespec.tv_sec == other.info.st_ctimespec.tv_sec &&
                info.st_ctimespec.tv_nsec == other.info.st_ctimespec.tv_nsec && data == other.data
        }
    }

    private struct Document {
        let snapshot: Snapshot?
        let json: ClaudeConfigJSON
        let root: ClaudeConfigJSON.Object
        let servers: ClaudeConfigJSON.Object?
        let member: ClaudeConfigJSON.Member?

        init(_ snapshot: Snapshot?) throws {
            self.snapshot = snapshot
            var json = try ClaudeConfigJSON(snapshot?.data ?? Data("{}".utf8))
            let root = try json.root()
            let servers = try json.servers(in: root)
            self.root = root
            self.servers = servers
            member = servers?[ClaudeDesktopConfig.key]
            self.json = json
        }

        func matches(_ entry: Entry) -> Bool {
            guard let member,
                  let object = (try? JSONSerialization.jsonObject(with: json.data(member.value))) as? [String: Any],
                  object.count == (entry.env == nil ? 2 : 3), let command = object["command"] as? String,
                  command.utf8.elementsEqual(entry.command.utf8), let args = object["args"] as? [String] else {
                return false
            }
            if let env = entry.env {
                guard let stored = object["env"] as? [String: String], stored.count == env.count,
                      env.allSatisfy({ key, value in stored[key]?.utf8.elementsEqual(value.utf8) == true }) else {
                    return false
                }
            }
            return args == entry.args
        }

        func adding(_ entry: Entry) throws -> Data {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            var field = Data("\"\(ClaudeDesktopConfig.key)\": ".utf8)
            field.append(try encoder.encode(entry))
            if let servers { return json.inserting(field, into: servers) }
            var outer = Data("\"mcpServers\": {".utf8)
            outer.append(field)
            outer.append(125)
            return json.inserting(outer, into: root)
        }
    }

    private static let key = "collab-island"
    private static let conflict = "Claude 的 collab-island 条目与协同岛的接入记录不一致，配置未修改。"
    private static let changed = MCPToolError("Claude 配置在处理期间发生变化，请退出 Claude 后重试。")
    private static let fileLimit = 8 * 1024 * 1024

    let support: URL
    let url: URL
    let helper: URL
    let dataOverride: URL?

    private var stateURL: URL { support.appendingPathComponent("claude-desktop-integration.json") }
    private var desired: Entry {
        Entry(command: helper.path, args: ["mcp"], env: dataOverride.map { ["COLLAB_DATA_DIR": $0.path] })
    }

    func status() throws -> Status {
        let state = try load()
        do {
            let doc = try Document(readConfig())
            let owned = ownership(state, doc)
            let issue = doc.member != nil && owned.map({ doc.matches($0.entry) }) != true ? Self.conflict : nil
            return Status(pending: state.pending, writtenAt: issue == nil && doc.member != nil ? owned?.writtenAt : nil,
                          issue: issue)
        } catch {
            return Status(pending: state.pending, writtenAt: nil, issue: error.localizedDescription)
        }
    }

    func schedule(_ action: Action) throws {
        try locked {
            var state = try load()
            let doc = try Document(readConfig())
            settleStaging(&state, doc)
            try checkOwnership(state, doc)
            state.pending = action
            try save(state)
        }
    }

    func cancel() throws {
        try locked {
            var state = try load()
            // 取消等待时保留未核实的过渡记录，下一次读配置仍能恢复所有权。
            state.pending = nil
            try save(state)
        }
    }

    func applyPending(canWrite: () -> Bool) throws {
        try locked {
            var state = try load()
            guard let action = state.pending, canWrite() else { return }
            let doc = try Document(readConfig())
            settleStaging(&state, doc)
            try checkOwnership(state, doc)

            let updated: Data
            switch action {
            case .connect where doc.member == nil:
                updated = try doc.adding(desired)
            case .disconnect where doc.member != nil:
                // checkOwnership 已确认条目完整匹配，移除范围只包含该条目和相邻的分隔逗号。
                guard let servers = doc.servers, let member = doc.member else { throw Self.changed }
                updated = doc.json.removing(member, from: servers)
            default:
                if action == .disconnect { state.owned = nil }
                state.pending = nil
                try save(state)
                return
            }

            let fm = FileManager.default
            let directory = url.deletingLastPathComponent()
            let backups = support.appendingPathComponent("backups", isDirectory: true)
            try fm.createDirectory(at: backups, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let token = UUID().uuidString
            if let snapshot = doc.snapshot {
                let backup = backups.appendingPathComponent("claude-desktop-\(Int(Date().timeIntervalSince1970))-\(token).json")
                try Self.writeNew(snapshot.data, to: backup)
            }
            try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let temporary = directory.appendingPathComponent(".collab-island-\(token).tmp")
            try Self.writeNew(updated, to: temporary)
            defer { try? fm.removeItem(at: temporary) }

            if doc.snapshot != nil {
                // 在替换前复制原文件权限、ACL 和扩展属性。
                guard copyfile(url.path, temporary.path, nil, copyfile_flags_t(COPYFILE_METADATA | COPYFILE_NOFOLLOW_SRC)) == 0 else {
                    throw ioError()
                }
            }
            if action == .connect {
                var info = stat()
                guard lstat(temporary.path, &info) == 0 else { throw ioError() }
                let record = Ownership(entry: desired, writtenAt: Date())
                state.staged = Staged(file: FileID(info), digest: Data(SHA256.hash(data: updated)), ownership: record)
                try save(state)
            }

            // 备份、合并和复查基于同一份快照。Claude 如已启动，保留待生效操作。
            let current = try readConfig()
            let unchanged = doc.snapshot.map { old in current.map(old.matches) == true } ?? (current == nil)
            guard unchanged else { throw Self.changed }
            guard canWrite() else { return }
            let result = doc.snapshot == nil ? renamex_np(temporary.path, url.path, UInt32(RENAME_EXCL))
                : rename(temporary.path, url.path)
            guard result == 0 else { throw ioError() }

            let verified = try Document(readConfig())
            guard verified.snapshot?.data == updated else { throw Self.changed }
            state.owned = action == .connect ? state.staged?.ownership : nil
            state.staged = nil
            state.pending = nil
            try save(state)
        }
    }

    private func checkOwnership(_ state: State, _ doc: Document) throws {
        guard doc.member == nil || state.owned.map({ doc.matches($0.entry) }) == true else {
            throw MCPToolError(Self.conflict)
        }
    }

    private func ownership(_ state: State, _ doc: Document) -> Ownership? {
        if let staged = state.staged, let snapshot = doc.snapshot, staged.file == FileID(snapshot.info),
           doc.matches(staged.ownership.entry), staged.digest == Data(SHA256.hash(data: snapshot.data)) {
            return staged.ownership
        }
        return state.owned
    }

    private func settleStaging(_ state: inout State, _ doc: Document) {
        state.owned = doc.member == nil ? nil : ownership(state, doc)
        state.staged = nil
    }

    private func load() throws -> State {
        do {
            return try JSONDecoder().decode(State.self, from: Data(contentsOf: stateURL))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return State()
        } catch {
            throw MCPToolError("无法读取协同岛的 Claude 接入记录，配置未修改。")
        }
    }

    private func save(_ state: State) throws {
        let temporary = support.appendingPathComponent(".claude-desktop-\(UUID().uuidString).tmp")
        try Self.writeNew(JSONEncoder().encode(state), to: temporary)
        defer { try? FileManager.default.removeItem(at: temporary) }
        guard rename(temporary.path, stateURL.path) == 0 else { throw ioError() }
    }

    private func locked<T>(_ body: () throws -> T) throws -> T {
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        return try withFileLock(support.appendingPathComponent(".claude-desktop.lock"), deadline: fileLockDeadline(), body)
    }

    private func readConfig() throws -> Snapshot? {
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        if descriptor < 0 && errno == ENOENT { return nil }
        guard descriptor >= 0 else { throw MCPToolError("无法安全读取 Claude 配置，请检查文件类型或权限。") }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              info.st_size <= Self.fileLimit else {
            throw MCPToolError("Claude 配置必须是 8 MB 内的普通文件。")
        }
        let data = try handle.read(upToCount: Self.fileLimit + 1) ?? Data()
        guard data.count <= Self.fileLimit else { throw Self.changed }
        return Snapshot(info: info, data: data)
    }

    private static func writeNew(_ data: Data, to url: URL) throws {
        let descriptor = open(url.path, O_WRONLY | O_CLOEXEC | O_NOFOLLOW | O_CREAT | O_EXCL, 0o600)
        guard descriptor >= 0 else { throw ioError() }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: data)
            try handle.synchronize()
            try handle.close()
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }
}

#if DEBUG
// verify.py 只操作隔离 HOME，用生产配置合并和授权存储验证接入流程。
func runDesktopFixture(_ operation: String, directory: String?) throws {
    let support = try fixtureSupport()
    let override = ProcessInfo.processInfo.environment["COLLAB_MCP_TEST_DESKTOP_DATA_DIR"]
        .map { URL(fileURLWithPath: $0, isDirectory: true) }
    let config = ClaudeDesktopConfig(support: support,
                                     url: support.deletingLastPathComponent().appendingPathComponent("Claude/claude_desktop_config.json"),
                                     helper: support.appendingPathComponent("bin/collab-hook"), dataOverride: override)
    switch operation {
    case "connect", "disconnect":
        guard let action = ClaudeDesktopConfig.Action(rawValue: operation) else { throw ioError(EINVAL) }
        try config.schedule(action)
        try config.applyPending { true }
    case "defer", "defer-disconnect":
        try config.schedule(operation == "defer" ? .connect : .disconnect)
        try config.applyPending { false }
    case "apply":
        try config.applyPending { true }
    case "cancel":
        try config.cancel()
    case "status":
        break
    case "add-project", "collaborate", "read-only", "revoke-project":
        let home = support.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .resolvingSymlinksInPath()
        guard let directory else { throw ioError(EINVAL) }
        let url = URL(fileURLWithPath: directory).resolvingSymlinksInPath()
        guard url.path.hasPrefix(home.path + "/") else { throw MCPToolError("测试项目必须在隔离 HOME 中。") }
        let grants = ProjectGrants(support: support)
        if operation == "add-project" {
            try grants.add(directory: url)
        } else if let project = try grants.load().first(where: { $0.directory == url.path }) {
            if operation == "revoke-project" { try grants.revoke(project) }
            else if let level = ProjectLevel(rawValue: operation) { try grants.setLevel(level, for: project) }
        } else {
            throw MCPToolError("找不到测试项目授权。")
        }
    default:
        throw ioError(EINVAL)
    }
    let status = try config.status()
    if let issue = status.issue { throw MCPToolError(issue) }
    print(status.pending?.rawValue ?? (status.writtenAt == nil ? "unconfigured" : "written"))
}
#endif
