import Darwin
import Foundation

package struct MCPToolError: Error, LocalizedError {
    package let message: String
    package var errorDescription: String? { message }
    package init(_ message: String) { self.message = message }
}

package enum ProjectLevel: String, Codable {
    case readOnly = "read-only", collaborate
}

package struct ProjectGrant: Codable, Equatable {
    package let id: String
    package let directory: String
    package let device: Int32
    package let inode: UInt64
    package let generation: UUID
    package let level: ProjectLevel

    private enum CodingKeys: String, CodingKey { case id, directory, device, inode, generation, level }

    package init(from decoder: Decoder) throws {
        let record = try decoder.container(keyedBy: CodingKeys.self)
        id = try record.decode(String.self, forKey: .id)
        directory = try record.decode(String.self, forKey: .directory)
        device = try record.decode(Int32.self, forKey: .device)
        inode = try record.decode(UInt64.self, forKey: .inode)
        generation = try record.decode(UUID.self, forKey: .generation)
        // 阶段 2 的授权记录没有 level，按只读解释。
        level = try record.decodeIfPresent(ProjectLevel.self, forKey: .level) ?? .readOnly
    }

    private init(id: String, directory: String, info: stat, level: ProjectLevel) {
        self.id = id
        self.directory = directory
        device = info.st_dev
        inode = info.st_ino
        generation = UUID()
        self.level = level
    }

    package static func validID(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 64 && value.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
        }
    }

    static func create(id: String, directory: String, level: ProjectLevel) throws -> Self {
        guard validID(id), directory.hasPrefix("/") else { throw MCPToolError("Invalid project ID or absolute directory.") }
        let path = URL(fileURLWithPath: directory).resolvingSymlinksInPath().path
        var info = stat()
        guard path != "/", lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else {
            throw MCPToolError("Project directory is unavailable.")
        }
        return Self(id: id, directory: path, info: info, level: level)
    }

    func changingLevel(to level: ProjectLevel) throws -> Self {
        let fd = try openRoot()
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw ioError() }
        // 档位变更换代，现有任务和审批会沿用阶段 2/3 的授权复查。
        return Self(id: id, directory: directory, info: info, level: level)
    }

    package func openRoot() throws -> Int32 {
        guard directory.hasPrefix("/"), directory != "/" else { throw MCPToolError("Invalid authorized directory.") }
        let fd = open(directory, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        var info = stat()
        guard fd >= 0, fstat(fd, &info) == 0, info.st_dev == device, info.st_ino == inode else {
            if fd >= 0 { close(fd) }
            throw MCPToolError("Authorized project directory changed or is unavailable.")
        }
        return fd
    }
}

package struct ProjectGrants {
    package let support: URL
    package init(support: URL) { self.support = support }
    var url: URL { support.appendingPathComponent("project-grants.json") }

    package func load() throws -> [ProjectGrant] {
        do {
            let grants = try JSONDecoder().decode([ProjectGrant].self, from: Data(contentsOf: url))
            guard grants.allSatisfy({ ProjectGrant.validID($0.id) }),
                  Set(grants.map(\.id)).count == grants.count else {
                throw MCPToolError("Invalid project authorization store.")
            }
            return grants
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return []
        }
    }

    package func resolve(_ id: String) throws -> ProjectGrant {
        guard ProjectGrant.validID(id), let grant = try load().first(where: { $0.id == id }) else {
            throw MCPToolError("Project ID is not authorized.")
        }
        try validate(grant)
        return grant
    }

    package func validate(_ grant: ProjectGrant) throws {
        try checkScope(grant)
        close(try grant.openRoot())
    }

    private func checkScope(_ grant: ProjectGrant) throws {
        guard MCPProjectPaths.safeGrantRoot(grant.directory, support: support) else {
            throw MCPToolError("授权目录不能包括版本库内部、凭证或协同岛运行数据。")
        }
    }

    func locked<T>(_ body: () throws -> T) throws -> T {
        try withFileLock(support.appendingPathComponent(".project-grants.lock"), deadline: .now() + .seconds(2), body)
    }

    // 本机调试授权与 App 共用一把锁。MCP 没有授权写入口。
    package func debugAuthorize(id: String, directory: String, level: ProjectLevel) throws {
        let grant = try ProjectGrant.create(id: id, directory: directory, level: level)
        try checkScope(grant)
        try update { grants in
            grants.removeAll { $0.id == id }
            grants.append(grant)
        }
    }

    package func add(directory: URL) throws {
        guard directory.isFileURL else { throw MCPToolError("请选择本机的项目文件夹。") }
        try update { grants in
            let name = directory.lastPathComponent
            let id = ProjectGrant.validID(name) && !grants.contains(where: { $0.id == name })
                ? name : "project-" + UUID().uuidString.lowercased()
            let grant = try ProjectGrant.create(id: id, directory: directory.path, level: .readOnly)
            try validate(grant)
            if let index = grants.firstIndex(where: { $0.directory == grant.directory }) {
                let previous = grants[index]
                if previous.device != grant.device || previous.inode != grant.inode {
                    grants[index] = try ProjectGrant.create(id: previous.id, directory: grant.directory, level: .readOnly)
                }
            } else {
                grants.append(grant)
            }
        }
    }

    package func setLevel(_ level: ProjectLevel, for expected: ProjectGrant) throws {
        try update { grants in
            let index = try index(of: expected, in: grants)
            try checkScope(expected)
            if expected.level != level { grants[index] = try expected.changingLevel(to: level) }
        }
    }

    package func revoke(_ expected: ProjectGrant) throws {
        try update { grants in
            grants.remove(at: try index(of: expected, in: grants))
        }
    }

    private func index(of expected: ProjectGrant, in grants: [ProjectGrant]) throws -> Int {
        guard let index = grants.firstIndex(of: expected) else {
            throw MCPToolError("该项目授权已更新，请核对列表后重试。")
        }
        return index
    }

    private func update(_ change: (inout [ProjectGrant]) throws -> Void) throws {
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try locked {
            let previous = try load()
            var grants = previous
            try change(&grants)
            if grants != previous { try JSONEncoder().encode(grants).write(to: url, options: .atomic) }
        }
    }
}

package func ioError(_ code: Int32 = errno) -> NSError {
    NSError(domain: NSPOSIXErrorDomain, code: Int(code))
}

package func fileLockDeadline() -> DispatchTime { .now() + .milliseconds(120) }

package func withFileLock<T>(_ url: URL, deadline: DispatchTime, _ body: () throws -> T) throws -> T {
    let descriptor = open(url.path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW, 0o644)
    guard descriptor >= 0 else { throw ioError() }
    defer { close(descriptor) }
    // 用单调时钟限制争用等待。锁文件保持原位，记录原子替换后仍用这把锁。
    while flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
        let code = errno
        guard code == EWOULDBLOCK || code == EINTR else { throw ioError(code) }
        let now = DispatchTime.now().uptimeNanoseconds
        guard now < deadline.uptimeNanoseconds else { throw ioError(ETIMEDOUT) }
        let remaining = deadline.uptimeNanoseconds - now
        usleep(useconds_t(min(5_000, (remaining + 999) / 1_000)))
    }
    return try body()
}
