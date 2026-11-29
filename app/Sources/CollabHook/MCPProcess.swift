import CollabMCP
import Darwin
import Foundation

struct MCPProcess {
    static func spawn(_ program: String, _ arguments: [String], environment: [String: String],
                      directory: String, session: Bool = false, group: Bool = false,
                      descriptors: [Int32: Int32] = [:]) throws -> pid_t {
        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        try check(posix_spawn_file_actions_init(&actions))
        defer { posix_spawn_file_actions_destroy(&actions) }
        try check(posix_spawnattr_init(&attributes))
        defer { posix_spawnattr_destroy(&attributes) }

        // 只继承白名单描述符。脱离 Claude 的 runner 不持有 MCP 的任一端管道。
        for fd in Int32(0)...2 where descriptors[fd] == nil {
            try check(posix_spawn_file_actions_addopen(&actions, fd, "/dev/null", fd == 0 ? O_RDONLY : O_WRONLY, 0))
        }
        // 复制到目标编号之外，避免相互覆盖，以及 dup2(fd, fd) 保留 CLOEXEC。
        var copies: [Int32] = []
        defer { copies.forEach { close($0) } }
        let firstFree = max(3, (descriptors.keys.max() ?? 2) + 1)
        for (target, source) in descriptors {
            let copy = fcntl(source, F_DUPFD_CLOEXEC, firstFree)
            guard copy >= 0 else { throw ioError() }
            copies.append(copy)
            try check(posix_spawn_file_actions_adddup2(&actions, copy, target))
        }
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            try check(posix_spawn_file_actions_addchdir(&actions, directory))
        } else {
            try check(posix_spawn_file_actions_addchdir_np(&actions, directory))
        }
        #else
        try check(posix_spawn_file_actions_addchdir_np(&actions, directory))
        #endif

        var defaults = sigset_t()
        var mask = sigset_t()
        sigemptyset(&defaults)
        sigemptyset(&mask)
        for number in [SIGINT, SIGTERM, SIGHUP, SIGPIPE, SIGCHLD] { sigaddset(&defaults, number) }
        try check(posix_spawnattr_setsigdefault(&attributes, &defaults))
        try check(posix_spawnattr_setsigmask(&attributes, &mask))
        var flags = POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK
        if session { flags |= POSIX_SPAWN_SETSID }
        if group {
            try check(posix_spawnattr_setpgroup(&attributes, 0))
            flags |= POSIX_SPAWN_SETPGROUP
        }
        try check(posix_spawnattr_setflags(&attributes, Int16(flags)))

        var argv = ([program] + arguments).map { strdup($0) }
        var envp = environment.map { strdup("\($0.key)=\($0.value)") }
        defer { argv.forEach { free($0) }; envp.forEach { free($0) } }
        guard !argv.contains(nil), !envp.contains(nil) else { throw ioError(ENOMEM) }
        argv.append(nil)
        envp.append(nil)
        var pid: pid_t = 0
        try check(posix_spawn(&pid, program, &actions, &attributes, &argv, &envp))
        return pid
    }

    static func pipe() throws -> (read: Int32, write: Int32) {
        var ends: [Int32] = [-1, -1]
        guard Darwin.pipe(&ends) == 0 else { throw ioError() }
        guard fcntl(ends[0], F_SETFL, O_NONBLOCK) == 0 else {
            close(ends[0])
            close(ends[1])
            throw ioError()
        }
        return (ends[0], ends[1])
    }

    static func hasExited(_ pid: pid_t) throws -> Bool {
        // 在回收前保留组长 PID，避免向已经被复用的进程组发信号。
        var info = siginfo_t()
        while waitid(P_PID, id_t(pid), &info, WEXITED | WNOHANG | WNOWAIT) != 0 {
            if errno != EINTR { throw ioError() }
        }
        return info.si_pid == pid
    }

    static func reap(_ pid: pid_t) -> Int32 {
        var status: Int32 = 0
        var waited: pid_t
        repeat { waited = waitpid(pid, &status, 0) } while waited == -1 && errno == EINTR
        guard waited == pid else { return 125 }
        let sig = status & 0x7f
        return sig == 0 ? (status >> 8) & 0xff : 128 + sig
    }

    static func stopGroup(_ pid: pid_t) {
        kill(-pid, SIGKILL)
    }

    private static func check(_ status: Int32) throws {
        if status != 0 { throw ioError(status) }
    }
}

struct MCPOutput {
    let limit: Int
    private(set) var data = Data()
    private(set) var truncated = false

    // 每次只读有限批次，持续刷屏时仍及时检查取消和硬截止时间。
    mutating func drain(_ fd: Int32, batches: Int = 8) throws {
        var buffer = [UInt8](repeating: 0, count: 8192)
        for _ in 0..<batches {
            let size = read(fd, &buffer, buffer.count)
            if size < 0 {
                if errno == EINTR { continue }
                if errno == EAGAIN || errno == EWOULDBLOCK { return }
                throw ioError()
            }
            if size == 0 { return }
            let available = min(size, max(0, limit - data.count))
            data.append(contentsOf: buffer.prefix(available))
            truncated = truncated || available < size
        }
    }
}
