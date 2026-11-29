import Foundation

func parseWrap(_ arguments: ArraySlice<String>) -> (options: [String: String], command: ArraySlice<String>?)? {
    var index = arguments.startIndex
    while index < arguments.endIndex, arguments[index] != "--" {
        guard index + 1 < arguments.endIndex else { return nil }
        index += 2
    }
    guard let options = parseOptions(arguments.prefix(upTo: index),
                                     allowed: ["--from", "--to", "--kind", "--summary"]) else { return nil }
    let command = index == arguments.endIndex ? nil : arguments.suffix(from: index + 1)
    return (options, command)
}

func wrap(_ arguments: ArraySlice<String>, events: EventLog) -> Int32 {
    guard let (options, command) = parseWrap(arguments), let command,
          let from = options["--from"], !from.isEmpty, let to = options["--to"], !to.isEmpty else { return 0 }
    guard let program = command.first, !program.isEmpty else { return 0 }

    let task = shortTask("wrap-")
    let signals = ChildSignals()
    try? events.append(.dispatch, from: from, to: to, task: task,
                       summary: options["--summary"] ?? command.joined(separator: " "),
                       kind: options["--kind"] ?? "")

    let status = runChild(program, arguments: command, task: task, signals: signals)
    try? events.append(status == 0 ? .return : .error, from: to, to: from, task: task,
                       summary: status == 0 ? "" : "退出码 \(status)")
    return status
}

private func runChild(_ program: String, arguments: ArraySlice<String>, task: String, signals: ChildSignals) -> Int32 {
    guard setenv("COLLAB_HANDOFF", task, 1) == 0 else { return 126 }
    var attributes: posix_spawnattr_t?
    guard posix_spawnattr_init(&attributes) == 0 else { return 126 }
    defer { posix_spawnattr_destroy(&attributes) }

    // 父进程监听信号，子进程显式恢复默认处理且解除对这两个信号的屏蔽。
    var defaults = sigset_t()
    sigemptyset(&defaults)
    sigaddset(&defaults, SIGINT)
    sigaddset(&defaults, SIGTERM)
    var mask = sigset_t()
    pthread_sigmask(SIG_SETMASK, nil, &mask)
    sigdelset(&mask, SIGINT)
    sigdelset(&mask, SIGTERM)
    guard posix_spawnattr_setsigdefault(&attributes, &defaults) == 0,
          posix_spawnattr_setsigmask(&attributes, &mask) == 0,
          posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK)) == 0
    else { return 126 }

    var argv = arguments.map { strdup($0) }
    defer { argv.forEach { free($0) } }
    guard !argv.contains(where: { $0 == nil }) else { return 126 }
    argv.append(nil)
    var pid: pid_t = 0
    let spawnError = posix_spawnp(&pid, program, nil, &attributes, &argv, environ)
    guard spawnError == 0 else { return spawnError == ENOENT ? 127 : 126 }

    signals.attach(pid)
    var status: Int32 = 0
    var result: pid_t
    repeat {
        result = waitpid(pid, &status, 0)
    } while result == -1 && errno == EINTR
    signals.detach()
    guard result == pid else { return 126 }
    let terminatingSignal = status & 0x7F
    return terminatingSignal == 0 ? (status >> 8) & 0xFF : 128 + terminatingSignal
}

private final class ChildSignals {
    private let queue = DispatchQueue(label: "collab-hook.child-signals")
    private var pending: Set<Int32> = []
    private var pid: pid_t?
    private var sources: [DispatchSourceSignal] = []

    init() {
        for number in [SIGINT, SIGTERM] {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: queue)
            source.setEventHandler { [weak self] in
                guard let self else { return }
                if let pid = self.pid {
                    kill(pid, number)
                } else {
                    self.pending.insert(number)
                }
            }
            sources.append(source)
            source.resume()
        }
    }

    deinit {
        sources.forEach { $0.cancel() }
    }

    func attach(_ pid: pid_t) {
        queue.sync {
            self.pid = pid
            for number in pending { kill(pid, number) }
            pending.removeAll()
        }
    }

    func detach() {
        queue.sync { pid = nil }
    }
}
