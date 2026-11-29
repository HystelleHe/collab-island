import CryptoKit
import Darwin
import Foundation

package struct MCPFileIdentity: Codable, Equatable {
    let inode: UInt64
    let mode: UInt16
    let owner: UInt32
    let group: UInt32

    package init(_ info: stat) {
        inode = info.st_ino
        mode = info.st_mode & 0o7777
        owner = info.st_uid
        group = info.st_gid
    }
}

package struct MCPFileVersion: Codable, Equatable {
    package let data: Data
    package let identity: MCPFileIdentity

    package init(data: Data, identity: MCPFileIdentity) {
        self.data = data
        self.identity = identity
    }
}

package struct MCPFileChange: Codable, Equatable, Identifiable {
    package let path: String
    package let before: MCPFileVersion?
    package let after: Data
    package var id: String { path }
    package var operation: String { before == nil ? "add" : "modify" }

    package init(path: String, before: MCPFileVersion?, after: Data) {
        self.path = path
        self.before = before
        self.after = after
    }
}

package struct MCPChangeSet: Codable {
    package static let maximumFiles = 24
    package static let maximumDeletions = 3
    package static let maximumFileBytes = 2 * 1024 * 1024
    package static let maximumReviewBytes = 512 * 1024

    package let jobID: String
    package let project: ProjectGrant
    package let agent: String
    package let taskSummary: String
    package let files: [MCPFileChange]
    // 记录快照中原有的父目录。新增目录在应用日志中记录身份。
    package let directories: [String: UInt64]

    package init(jobID: String, project: ProjectGrant, agent: String, task: String,
                 files: [MCPFileChange], directories: [String: UInt64]) {
        self.jobID = jobID
        self.project = project
        self.agent = agent
        taskSummary = String(task.split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(280))
        self.files = files
        self.directories = directories
    }

    package static func validJobID(_ id: String) -> Bool {
        id.utf8.count == 64 && id.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    func newDirectories() throws -> [String] {
        var new: Set<String> = []
        for file in files {
            let parts = try MCPProjectPaths.components(file.path)
            for depth in 1..<parts.count {
                let parent = parts.prefix(depth).joined(separator: "/")
                if directories[parent] == nil { new.insert(parent) }
            }
        }
        return new.sorted {
            let left = $0.split(separator: "/").count
            let right = $1.split(separator: "/").count
            return left == right ? $0 < $1 : left < right
        }
    }

    package func validated() throws {
        guard Self.validJobID(jobID), project.level == .collaborate, !files.isEmpty,
              files.count <= Self.maximumFiles else { throw MCPToolError("变更集无效或超出文件数上限。") }
        let new = try newDirectories()
        guard new.count <= Self.maximumFiles else { throw MCPToolError("新增目录数超过上限。") }
        var seen: Set<String> = []
        for path in Array(directories.keys) + new {
            _ = try MCPProjectPaths.components(path)
            guard seen.insert(MCPProjectPaths.key(path)).inserted else {
                throw MCPToolError("变更集包含同名目录。")
            }
        }
        var bytes = 0
        for file in files {
            let parts = try MCPProjectPaths.components(file.path)
            let key = MCPProjectPaths.key(file.path)
            guard seen.insert(key).inserted, file.before?.data != file.after else {
                throw MCPToolError("变更集包含重复路径或无变化的文件。")
            }
            for depth in 1..<parts.count {
                if file.before != nil && directories[parts.prefix(depth).joined(separator: "/")] == nil {
                    throw MCPToolError("修改文件的父目录不在快照中。")
                }
            }
            for content in [file.before?.data, file.after].compactMap({ $0 }) {
                bytes += content.count
                guard content.count <= Self.maximumFileBytes, bytes <= Self.maximumReviewBytes,
                      !content.contains(0), String(data: content, encoding: .utf8) != nil else {
                    throw MCPToolError("仅可审批可完整展示的 UTF-8 文本变更，变更体积上限为 512 KiB。")
                }
            }
        }
    }

    static func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
