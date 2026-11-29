import Darwin
import Foundation

struct MCPTransactionFiles {
    let changes: MCPChangeSet
    var added: [String: UInt64] = [:]

    func check(_ path: String, expecting version: MCPFileVersion?) throws {
        try withTarget(path) { try $0.check(expecting: version) }
    }

    func withTarget<T>(_ path: String, _ body: (Target) throws -> T) throws -> T {
        let parts = try MCPProjectPaths.components(path)
        let directory = try openParent(parts, path: path)
        defer { close(directory) }
        return try body(Target(directory: directory, name: parts[parts.count - 1], path: path,
                               device: changes.project.device) {
            // 持有目录描述符仍需复核路径。目录被改名或换到授权树外后停止后续写入。
            let current = try openParent(parts, path: path)
            close(current)
        })
    }

    private func openParent(_ parts: [String], path: String) throws -> Int32 {
        var fd = try changes.project.openRoot()
        do {
            for depth in 1..<parts.count {
                let relative = parts.prefix(depth).joined(separator: "/")
                let expected = changes.directories[relative] ?? added[relative]
                let child = openat(fd, parts[depth - 1], O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
                guard child >= 0 else { throw conflict(path) }
                var info = stat()
                guard fstat(child, &info) == 0, info.st_dev == changes.project.device, info.st_ino == expected else {
                    close(child)
                    throw conflict(path)
                }
                close(fd)
                fd = child
            }
            return fd
        } catch {
            close(fd)
            throw error
        }
    }

    struct Target {
        let directory: Int32
        let name: String
        let path: String
        let device: Int32
        let validateParent: () throws -> Void

        func check(expecting version: MCPFileVersion?) throws {
            try validateParent()
            guard try read(name) == version else { throw conflict(path) }
        }

        func stageDirectory(_ token: String) throws -> UInt64 {
            let token = try validToken(token)
            try expectAbsent(name)
            try validateParent()
            guard mkdirat(directory, token, 0o755) == 0 else { throw ioError() }
            guard let inode = try directoryInode(token) else { throw conflict(path) }
            syncDirectory(directory)
            return inode
        }

        func installDirectory(_ step: MCPReviewStore.DirectoryStep) throws {
            let token = try validToken(step.token)
            try expectAbsent(name)
            guard try directoryInode(token) == step.inode else { throw conflict(path) }
            try rename(token, name, flags: UInt32(RENAME_EXCL))
            guard try directoryInode(name) == step.inode else { throw conflict(path) }
        }

        func rollbackDirectory(_ step: MCPReviewStore.DirectoryStep) throws {
            let token = try validToken(step.token)
            if try directoryInode(token) == step.inode {
                try removeDirectory(token, inode: step.inode)
            } else if try directoryInode(name) == step.inode {
                try removeDirectory(name, inode: step.inode)
            } else {
                try expectAbsent(name)
            }
        }

        func removeDirectoryIfEmpty(_ inode: UInt64) throws {
            try removeDirectory(name, inode: inode)
        }

        func expectMissing() throws { try expectAbsent(name) }

        private func expectAbsent(_ leaf: String) throws {
            guard try !exists(leaf) else { throw conflict(path) }
        }

        private func exists(_ leaf: String) throws -> Bool {
            var info = stat()
            if fstatat(directory, leaf, &info, AT_SYMLINK_NOFOLLOW) == 0 { return true }
            if errno == ENOENT { return false }
            throw conflict(path)
        }

        private func directoryInode(_ leaf: String) throws -> UInt64? {
            var info = stat()
            if fstatat(directory, leaf, &info, AT_SYMLINK_NOFOLLOW) != 0 {
                if errno == ENOENT { return nil }
                throw conflict(path)
            }
            guard (info.st_mode & S_IFMT) == S_IFDIR, info.st_dev == device else { throw conflict(path) }
            return info.st_ino
        }

        private func removeDirectory(_ leaf: String, inode: UInt64) throws {
            try validateParent()
            guard try directoryInode(leaf) == inode, unlinkat(directory, leaf, AT_REMOVEDIR) == 0 else {
                throw conflict(path)
            }
            syncDirectory(directory)
        }

        func stage(_ data: Data, as token: String, inheriting identity: MCPFileIdentity?) throws -> MCPFileIdentity {
            try validateParent()
            let fd = openat(directory, token, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw ioError() }
            var staged = false
            defer {
                close(fd)
                if !staged { _ = unlinkat(directory, token, 0) }
            }
            try FileHandle(fileDescriptor: fd, closeOnDealloc: false).write(contentsOf: data)
            if let identity {
                let source = try openRegular(name)
                defer { close(source) }
                var existing = stat()
                guard fstat(source, &existing) == 0, MCPFileIdentity(existing) == identity,
                      identity.owner == geteuid(), identity.mode & 0o7000 == 0 else { throw conflict(path) }
                // 写入先于权限复制，保留原有 POSIX 权限、组、ACL 和扩展属性。
                guard fchown(fd, uid_t.max, identity.group) == 0,
                      fchmod(fd, mode_t(identity.mode)) == 0,
                      fcopyfile(source, fd, nil, copyfile_flags_t(COPYFILE_ACL | COPYFILE_XATTR)) == 0 else {
                    throw ioError()
                }
            } else {
                guard fchmod(fd, 0o644) == 0 else { throw ioError() }
            }
            var info = stat()
            guard fsync(fd) == 0, fstat(fd, &info) == 0 else { throw ioError() }
            if let identity {
                guard info.st_uid == identity.owner, info.st_gid == identity.group,
                      info.st_mode & 0o7777 == identity.mode else { throw conflict(path) }
            }
            staged = true
            syncDirectory(directory)
            return MCPFileIdentity(info)
        }

        func install(_ step: MCPReviewStore.Step) throws {
            let token = try validToken(step.token)
            guard try read(token) == step.after else { throw conflict(path) }
            try check(expecting: step.before)
            switch (step.before, step.after) {
            case (nil, .some):
                // EXCL 保证并发创建的同名文件不会被覆盖。
                try rename(token, name, flags: UInt32(RENAME_EXCL))
            case (.some, .some):
                // 交换保留被替换的 inode。外部应用在预检后抢先写入时仍可恢复。
                try rename(token, name, flags: UInt32(RENAME_SWAP))
            case (.some, nil):
                try rename(name, token, flags: UInt32(RENAME_EXCL))
            case (nil, nil):
                throw conflict(path)
            }
            guard try read(name) == step.after, try read(token) == step.before else { throw conflict(path) }
        }

        func rollback(_ step: MCPReviewStore.Step) throws {
            let token = try validToken(step.token)
            let current = try read(name)

            if current == step.before {
                // 操作未执行或已回滚，清理仅限本事务创建的文件。
                try clean(token, expected: step.after)
                return
            }

            if let installed = step.after, current == installed {
                if step.before != nil, try exists(token) {
                    // 交换时捕获的原件可能已经被外部应用改过。优先按原样放回。
                    try rename(token, name, flags: UInt32(RENAME_SWAP))
                } else if step.before == nil, try !exists(token) {
                    try rename(name, token, flags: UInt32(RENAME_EXCL))
                } else {
                    throw conflict(path)
                }
                guard try read(token) == installed else {
                    if step.before != nil {
                        try? rename(token, name, flags: UInt32(RENAME_SWAP))
                    } else {
                        try? rename(token, name, flags: UInt32(RENAME_EXCL))
                    }
                    throw conflict(path)
                }
                try clean(token, expected: installed)
            } else if step.after == nil, current == nil, try exists(token) {
                try rename(token, name, flags: UInt32(RENAME_EXCL))
            } else if let staged = step.after, try read(token) == staged {
                // 安装前真实文件发生变化。只删除本事务尚未应用的暂存文件。
                try clean(token, expected: staged)
            } else {
                throw conflict(path)
            }
        }

        func clean(_ token: String, expected: MCPFileVersion?) throws {
            let token = try validToken(token)
            guard let actual = try read(token) else { return }
            guard actual == expected else { throw conflict(path) }
            try validateParent()
            guard unlinkat(directory, token, 0) == 0 else { throw ioError() }
            syncDirectory(directory)
        }

        private func validToken(_ token: String) throws -> String {
            let prefix = ".collab-island-"
            guard token.hasPrefix(prefix), UUID(uuidString: String(token.dropFirst(prefix.count))) != nil else {
                throw MCPToolError("事务暂存路径无效。")
            }
            return token
        }

        private func rename(_ from: String, _ to: String, flags: UInt32) throws {
            try validateParent()
            guard renameatx_np(directory, from, directory, to, flags) == 0 else { throw conflict(path) }
            syncDirectory(directory)
        }

        private func read(_ leaf: String) throws -> MCPFileVersion? {
            let fd: Int32
            do {
                fd = try openRegular(leaf)
            } catch let error as NSError where error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT) {
                return nil
            }
            defer { close(fd) }
            var before = stat()
            guard fstat(fd, &before) == 0, before.st_size <= MCPChangeSet.maximumFileBytes else {
                throw conflict(path)
            }
            let bytes = try readBounded(fd, maximum: MCPChangeSet.maximumFileBytes)
            var after = stat()
            var named = stat()
            guard fstat(fd, &after) == 0, fstatat(directory, leaf, &named, AT_SYMLINK_NOFOLLOW) == 0,
                  named.st_ino == before.st_ino, named.st_dev == before.st_dev,
                  after.st_nlink == 1, after.st_size == bytes.count, before.st_mode == after.st_mode,
                  before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
                  before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
                  before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec,
                  before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec else { throw conflict(path) }
            return MCPFileVersion(data: bytes, identity: MCPFileIdentity(after))
        }

        private func openRegular(_ leaf: String) throws -> Int32 {
            let fd = openat(directory, leaf, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
            if fd < 0 {
                if errno == ENOENT { throw ioError() }
                throw conflict(path)
            }
            var info = stat()
            guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_dev == device,
                  info.st_nlink == 1 else {
                close(fd)
                throw conflict(path)
            }
            return fd
        }
    }
}

private func conflict(_ path: String) -> MCPToolError {
    MCPToolError("文件或目录已变化：\(path)")
}
