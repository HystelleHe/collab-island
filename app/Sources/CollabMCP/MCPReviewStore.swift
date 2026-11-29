import Darwin
import Foundation

package enum MCPReviewStatus: String, Codable {
    case awaitingApproval = "awaiting_approval", applied, discarded, conflict, undone
}

package struct MCPReview {
    package let changes: MCPChangeSet
    package let hash: String
    package let status: MCPReviewStatus
    package let error: String?
    package let needsRecovery: Bool
    package let canUndo: Bool
}

package enum MCPReviewDecision: String { case apply, discard, undo, recover }

package struct MCPReviewStore {
    package let root: URL
    let grants: ProjectGrants

    package init(support: URL) {
        root = support.appendingPathComponent("jobs", isDirectory: true).standardizedFileURL
        grants = ProjectGrants(support: support)
    }

    package func publish(_ changes: MCPChangeSet) throws -> String {
        try validateRoot()
        try changes.validated()
        let bytes = try Self.encode(changes)
        try write(bytes, to: location(changes.jobID, "changes"))
        return MCPChangeSet.hash(bytes)
    }

    package func see(_ id: String) throws -> MCPReview {
        try validateRoot()
        let (changes, hash) = try published(id)
        return review(changes, hash, try transaction(id, for: hash))
    }

    package func jobIDs() -> [String] {
        guard (try? validateRoot()) != nil,
              let entries = try? FileManager.default.contentsOfDirectory(atPath: root.path) else { return [] }
        return entries.compactMap { name in
            guard name.hasSuffix(".changes") else { return nil }
            let id = String(name.dropLast(".changes".count))
            return MCPChangeSet.validJobID(id) ? id : nil
        }.sorted()
    }

    // 生产环境的唯一调用方是 App 的原生窗口。MCP 只调用 publish 和 see。
    package func decide(_ id: String, expectedHash: String, decision: MCPReviewDecision) throws -> MCPReview {
        try validateRoot()
        guard MCPChangeSet.validJobID(id) else { throw MCPToolError("任务 ID 无效。") }
        return try withFileLock(location(id, "lock"), deadline: .now() + .seconds(2)) {
            let (changes, hash) = try published(id)
            guard hash == expectedHash else { throw MCPToolError("变更集已变化，请重新打开窗口核对。") }
            var journal = try transaction(id, for: hash)
            let status = journal.status
            if decision == .discard {
                guard !journal.pending, journal.applied.isEmpty,
                      status == .awaitingApproval || status == .conflict else {
                    throw MCPToolError("当前状态无法放弃。")
                }
                journal.status = .discarded
                journal.error = nil
                try save(journal, id)
                return review(changes, hash, journal)
            }

            return try grants.locked {
                guard (try? grants.resolve(changes.project.id)) == changes.project else {
                    journal.error = "项目授权已变更或目录已移动。"
                    journal.status = .conflict
                    try save(journal, id)
                    return review(changes, hash, journal)
                }
                let files = MCPTransactionFiles(changes: changes)
                switch decision {
                case .apply:
                    guard !journal.pending, journal.applied.isEmpty, status == .awaitingApproval else {
                        throw MCPToolError("当前状态无法应用。")
                    }
                    try transact(files, id: id, undo: false, journal: &journal)
                case .undo:
                    guard !journal.pending, !journal.applied.isEmpty, status == .applied || status == .conflict else {
                        throw MCPToolError("当前状态无法撤销。")
                    }
                    try transact(files, id: id, undo: true, journal: &journal)
                case .recover:
                    guard journal.pending else { throw MCPToolError("没有待恢复的操作。") }
                    try rollback(files, id: id, journal: &journal)
                case .discard:
                    break
                }
                return review(changes, hash, journal)
            }
        }
    }

    private func transact(_ initialFiles: MCPTransactionFiles, id: String, undo: Bool, journal: inout Journal) throws {
        var files = initialFiles
        files.added = journal.added ?? [:]
        let changes = files.changes.files
        let order = undo ? Array(changes.indices.reversed()) : Array(changes.indices)
        do {
            let newDirectories = try files.changes.newDirectories()
            let pendingDirectories = undo ? Set<String>() : Set(newDirectories)
            // 预检缺失的最外层目录和所有已存在父目录下的文件。
            for path in newDirectories where !undo && !pendingDirectories.contains(parent(of: path)) {
                try files.withTarget(path) { try $0.expectMissing() }
            }
            for index in order {
                let change = changes[index]
                let before = undo ? journal.applied[change.path].map {
                    MCPFileVersion(data: change.after, identity: $0)
                } : change.before
                if undo && before == nil { throw MCPToolError("撤销日志缺少文件身份。") }
                if !pendingDirectories.contains(parent(of: change.path)) {
                    try files.check(change.path, expecting: before)
                }
            }
            journal.pending = true
            journal.error = nil
            journal.status = .conflict
            try save(journal, id)

            for path in newDirectories where !undo {
                let token = ".collab-island-" + UUID().uuidString.lowercased()
                let inode = try files.withTarget(path) { target in
                    let inode = try target.stageDirectory(token)
                    let step = DirectoryStep(path: path, token: token, inode: inode)
                    do {
                        journal.directories = (journal.directories ?? []) + [step]
                        try save(journal, id)
                    } catch {
                        journal.directories?.removeLast()
                        try? target.rollbackDirectory(step)
                        throw error
                    }
                    try target.installDirectory(step)
                    return inode
                }
                files.added[path] = inode
            }

            for index in order {
                let change = changes[index]
                let before = undo ? journal.applied[change.path].map {
                    MCPFileVersion(data: change.after, identity: $0)
                } : change.before
                let data = undo ? change.before?.data : change.after
                let token = ".collab-island-" + UUID().uuidString.lowercased()
                try files.withTarget(change.path) { target in
                    try target.check(expecting: before)
                    let identity = try data.map { try target.stage($0, as: token, inheriting: before?.identity) }
                    let step = Step(path: change.path, token: token, before: before, after: identity.flatMap { identity in
                        data.map { MCPFileVersion(data: $0, identity: identity) }
                    })
                    do {
                        journal.steps.append(step)
                        try save(journal, id)
                    } catch {
                        journal.steps.removeLast()
                        try? target.clean(token, expected: step.after)
                        throw error
                    }
                    try target.install(step)
                }
            }
            let completed = journal.steps
            var committed = journal
            committed.status = undo ? .undone : .applied
            committed.applied = undo ? [:] : Dictionary(uniqueKeysWithValues: completed.compactMap { step in
                step.after.map { (step.path, $0.identity) }
            })
            committed.pending = false
            committed.steps = []
            committed.directories = []
            committed.added = undo ? [:] : files.added
            try save(committed, id)
            journal = committed
            // 已提交后临时文件只用于清理。异常中断时保留它们，避免清掉不确定的文件。
            for step in completed {
                try? files.withTarget(step.path) { try $0.clean(step.token, expected: step.before) }
            }
            if undo {
                // 仅移除本次创建且仍为空的目录。用户后来放入的其他文件原样保留。
                for path in newDirectories.reversed() {
                    if let inode = files.added[path] {
                        try? files.withTarget(path) { try $0.removeDirectoryIfEmpty(inode) }
                    }
                }
            }
        } catch {
            journal.status = .conflict
            journal.error = (error as? MCPToolError)?.message ?? "项目写入失败（\((error as NSError).code)）。"
            if journal.pending {
                try rollback(files, id: id, journal: &journal)
            } else {
                try save(journal, id)
            }
        }
    }

    private func rollback(_ initialFiles: MCPTransactionFiles, id: String, journal: inout Journal) throws {
        var files = initialFiles
        files.added = journal.added ?? [:]
        for step in journal.directories ?? [] { files.added[step.path] = step.inode }
        while let step = journal.steps.last {
            do {
                try files.withTarget(step.path) { try $0.rollback(step) }
                journal.steps.removeLast()
                try save(journal, id)
            } catch {
                journal.error = "恢复遇到并发改动。已保留现场，请检查 \(step.path) 与同目录的 \(step.token)，再重试恢复。"
                try save(journal, id)
                return
            }
        }
        while let step = journal.directories?.last {
            do {
                try files.withTarget(step.path) { try $0.rollbackDirectory(step) }
                journal.directories?.removeLast()
                files.added[step.path] = nil
                try save(journal, id)
            } catch {
                journal.error = "恢复新增目录遇到冲突。已保留现场，请检查 \(step.path) 与同目录的 \(step.token)。"
                try save(journal, id)
                return
            }
        }
        journal.pending = false
        // 撤销中止后，回滚把实际应用时的 inode 恢复回去，可再次请求撤销。
        journal.status = .conflict
        if journal.error == nil { journal.error = "已恢复中断的操作。" }
        try save(journal, id)
    }

    private func parent(of path: String) -> String { String(path.prefix(upTo: path.lastIndex(of: "/") ?? path.startIndex)) }

    private func review(_ changes: MCPChangeSet, _ hash: String, _ journal: Journal) -> MCPReview {
        MCPReview(changes: changes, hash: hash, status: journal.status, error: journal.error,
                  needsRecovery: journal.pending, canUndo: !journal.pending && !journal.applied.isEmpty)
    }

    private struct Receipt: Decodable {
        let id: String
        let status: String
        let project: ProjectGrant
        let changeSetHash: String
    }

    private func published(_ id: String) throws -> (MCPChangeSet, String) {
        guard MCPChangeSet.validJobID(id) else { throw MCPToolError("任务 ID 无效。") }
        let receipt = try JSONDecoder().decode(Receipt.self, from: read(location(id, "json"), maximum: 128 * 1024))
        guard receipt.id == id, receipt.status == MCPReviewStatus.awaitingApproval.rawValue else {
            throw MCPToolError("任务还没有可审阅的变更。")
        }
        let bytes = try read(location(id, "changes"), maximum: 2 * 1024 * 1024)
        let hash = MCPChangeSet.hash(bytes)
        guard hash == receipt.changeSetHash else { throw MCPToolError("变更集哈希与任务回执不一致。") }
        let changes = try JSONDecoder().decode(MCPChangeSet.self, from: bytes)
        guard changes.jobID == id, changes.project == receipt.project else { throw MCPToolError("变更集与任务不匹配。") }
        try changes.validated()
        return (changes, hash)
    }

    struct Step: Codable {
        let path: String
        let token: String
        let before: MCPFileVersion?
        let after: MCPFileVersion?
    }

    struct DirectoryStep: Codable {
        let path: String
        let token: String
        let inode: UInt64
    }

    private struct Journal: Codable {
        let changeSetHash: String
        var status: MCPReviewStatus = .awaitingApproval
        var error: String?
        var pending = false
        var applied: [String: MCPFileIdentity] = [:]
        var steps: [Step] = []
        var directories: [DirectoryStep]?
        var added: [String: UInt64]?
    }

    private func transaction(_ id: String, for hash: String) throws -> Journal {
        do {
            let journal = try JSONDecoder().decode(Journal.self, from: read(location(id, "transaction"), maximum: 2 * 1024 * 1024))
            guard journal.changeSetHash == hash else { throw MCPToolError("事务日志与变更集哈希不一致。") }
            return journal
        } catch let error as NSError where error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT) {
            return Journal(changeSetHash: hash)
        }
    }

    private func save(_ journal: Journal, _ id: String) throws {
        try write(Self.encode(journal), to: location(id, "transaction"))
    }

    private func validateRoot() throws {
        var info = stat()
        guard lstat(root.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR,
              (info.st_mode & 0o7777) == 0o700, info.st_uid == geteuid() else {
            throw MCPToolError("任务目录不可用或权限不正确。")
        }
    }

    private func location(_ id: String, _ suffix: String) -> URL { root.appendingPathComponent(id + "." + suffix) }

    private static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }

    private func read(_ url: URL, maximum: Int) throws -> Data {
        let fd = open(url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw ioError() }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_nlink == 1,
              info.st_uid == geteuid(), (info.st_mode & 0o077) == 0, info.st_size <= maximum else {
            throw MCPToolError("任务记录的类型、权限或体积无效。")
        }
        return try readBounded(fd, maximum: maximum)
    }

    private func write(_ data: Data, to url: URL) throws {
        var temp = Array(root.appendingPathComponent(".review-XXXXXX").path.utf8CString)
        let fd = mkstemp(&temp)
        guard fd >= 0 else { throw ioError() }
        defer { close(fd); unlink(temp) }
        try FileHandle(fileDescriptor: fd, closeOnDealloc: false).write(contentsOf: data)
        guard fsync(fd) == 0, rename(temp, url.path) == 0 else { throw ioError() }
        syncDirectory(open(root.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW), closeAfter: true)
    }
}

func readBounded(_ fd: Int32, maximum: Int) throws -> Data {
    let file = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
    var bytes = Data()
    while bytes.count <= maximum, let part = try file.read(upToCount: min(65536, maximum + 1 - bytes.count)),
          !part.isEmpty {
        bytes.append(part)
    }
    guard bytes.count <= maximum else { throw ioError(EFBIG) }
    return bytes
}

func syncDirectory(_ fd: Int32, closeAfter: Bool = false) {
    guard fd >= 0 else { return }
    _ = fsync(fd)
    if closeAfter { close(fd) }
}
