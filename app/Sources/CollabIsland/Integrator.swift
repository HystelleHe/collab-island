// Integrator.swift —— "接入"：把小程序 collab-hook 挂到各 AI 工具的钩子上，并管理派发规则。
// 原则：只在用户点"接入"时才改别人的配置；改之前先备份；只增删带我们标记的条目；能完全撤销。
import Foundation
import AppKit
import CollabMCP

struct DispatchRule: Codable, Identifiable, Equatable {
    var id = UUID()
    var enabled = true
    var pattern: String          // 命令开头，如 "codex exec"
    var target: String           // 交给哪个 agent
    var kind = ""
    var label = ""
    var selfLogged = false       // 这个命令自己会记录交接（如 ask_gpt.sh），钩子不重复记
    enum CodingKeys: String, CodingKey { case enabled, pattern, target, kind, label, selfLogged }
}

@MainActor final class Integrator: ObservableObject {
    static let marker = "--managed-by collab-island"
    @Published var claudeStatus = "检测中…"
    @Published var claudeConnected = false
    @Published var rules: [DispatchRule] = [] { didSet { if rules != oldValue { saveRules() } } }
    @Published var lastMessage: String?

    let support = ConfigStore.url.deletingLastPathComponent()
    private let paths = CollabPaths()
    var helperURL: URL { support.appendingPathComponent("bin/collab-hook") }
    private var dataOverride: URL? {
        guard let value = ProcessInfo.processInfo.environment["COLLAB_DATA_DIR"], !value.isEmpty else { return nil }
        return paths.dataDirectory
    }
    lazy var desktop = ClaudeDesktopIntegration(support: support, helperURL: helperURL, dataOverride: dataOverride) { [weak self] in
        self?.installHelper() == true
    }
    var rulesURL: URL { support.appendingPathComponent("rules.json") }
    var claudeSettings: URL {
        #if DEBUG
        if let p = ProcessInfo.processInfo.environment["COLLAB_CLAUDE_SETTINGS"] { return URL(fileURLWithPath: p) }   // 仅测试用
        #endif
        return URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".claude/settings.json")
    }

    static let defaultRules: [DispatchRule] = [
        .init(pattern: "codex exec", target: "gpt", label: "调用 Codex"),
        .init(pattern: "agy -p", target: "gemini", label: "调用 Gemini"),
        .init(pattern: "gemini -p", target: "gemini", label: "调用 Gemini"),
        .init(pattern: "claude -p", target: "claude", label: "调用 Claude"),
        .init(pattern: "ask_gpt.sh", target: "gpt", label: "", selfLogged: true),
        .init(pattern: "ask_gemini.sh", target: "gemini", label: "", selfLogged: true),
    ]

    init() {
        if let d = try? Data(contentsOf: rulesURL), let r = try? JSONDecoder().decode([DispatchRule].self, from: d) { rules = r }
        else { rules = Self.defaultRules }
        installHelper()
        refresh()
    }

    /// 把 App 里带的 collab-hook 复制到固定位置（App 被移动或更新后钩子路径也不变）
    static var bundledHelperURL: URL? {
        Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("collab-hook")
    }

    @discardableResult
    func installHelper() -> Bool {
        let fm = FileManager.default
        guard let src = Self.bundledHelperURL, fm.isExecutableFile(atPath: src.path),
              let scripts = CollabPaths.bundledScripts() else { return false }
        do {
            // 桌面端从固定位置启动 helper，App 移动后仍能运行同包附带的脚本。
            let bundled = try fm.contentsOfDirectory(at: scripts, includingPropertiesForKeys: [.isRegularFileKey])
            for script in bundled where try script.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true {
                try installFile(from: script, to: paths.installedScripts.appendingPathComponent(script.lastPathComponent),
                                mode: script.pathExtension == "sh" ? 0o755 : 0o644)
            }
            try installFile(from: src, to: helperURL, mode: 0o755)
            return true
        } catch {
            return false
        }
    }

    private func installFile(from source: URL, to destination: URL, mode: Int) throws {
        let fm = FileManager.default
        let contents = try Data(contentsOf: source, options: .mappedIfSafe)
        let attributes = try? fm.attributesOfItem(atPath: destination.path)
        if attributes?[.type] as? FileAttributeType == .typeRegular,
           attributes?[.posixPermissions] as? Int == mode,
           (try? Data(contentsOf: destination, options: .mappedIfSafe)) == contents { return }
        let directory = destination.deletingLastPathComponent()
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let temporary = directory.appendingPathComponent(".collab-install-\(UUID().uuidString)")
        try fm.copyItem(at: source, to: temporary)
        defer { try? fm.removeItem(at: temporary) }
        guard chmod(temporary.path, mode_t(mode)) == 0, rename(temporary.path, destination.path) == 0 else {
            throw ioError()
        }
    }

    private func saveRules() {
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted]
        if let d = try? enc.encode(rules) { try? d.write(to: rulesURL, options: .atomic) }
    }

    // MARK: Claude Code

    /// 钩子命令：helper 不存在时什么都不做（App 被删了也不会让 Claude 报错）
    var claudeCommand: String {
        let prefix = dataOverride.map { "export COLLAB_DATA_DIR=\(Self.shellArgument($0.path)); " } ?? ""
        return "\(prefix)H=\(Self.shellArgument(helperURL.path)); [ -x \"$H\" ] && \"$H\" hook --host claude --agent claude \(Self.marker) || true"
    }

    private static func shellArgument(_ path: String) -> String {
        "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    func refresh() {
        let fm = FileManager.default
        guard fm.fileExists(atPath: claudeSettings.deletingLastPathComponent().path) else {
            claudeStatus = "未安装 Claude Code"; claudeConnected = false; return
        }
        guard let obj = readJSON(claudeSettings) else {
            if fm.fileExists(atPath: claudeSettings.path) { claudeStatus = "配置文件格式无法识别，需手动添加"; claudeConnected = false }
            else { claudeStatus = "未接入"; claudeConnected = false }
            return
        }
        claudeConnected = Self.hasMarker(obj["hooks"])
        claudeStatus = claudeConnected ? (fm.isExecutableFile(atPath: helperURL.path) ? "已接入" : "已接入，但小程序缺失（重开 App 会自动修复）") : "未接入"
    }

    /// 只认我们自己生成的那条命令（形状完全一致），不会误删用户命令里碰巧带了标记文字的钩子
    static func isOurs(_ command: String) -> Bool {
        let tail = "/CollabIsland/bin/collab-hook'; [ -x \"$H\" ] && \"$H\" hook --host claude --agent claude \(marker) || true"
        guard command.hasPrefix("H='"), command.hasSuffix(tail) else { return false }
        let path = command.dropFirst(3).dropLast(tail.count)          // 中间只能是一段不含引号的路径
        return !path.contains("'") && !path.contains("\n")
    }

    static func hasMarker(_ hooks: Any?) -> Bool {
        guard let h = hooks as? [String: Any] else { return false }
        for (_, groups) in h {
            for g in (groups as? [[String: Any]]) ?? [] {
                for c in (g["hooks"] as? [[String: Any]]) ?? [] where isOurs((c["command"] as? String) ?? "") { return true }
            }
        }
        return false
    }

    func readJSON(_ url: URL) -> [String: Any]? {
        guard let d = try? Data(contentsOf: url) else { return nil }
        return (try? JSONSerialization.jsonObject(with: d)) as? [String: Any]
    }

    /// 接入：基于同一份原始字节做备份和修改；替换前再读一次，发现 Claude 期间改过文件就放弃
    func connectClaude() {
        if let o = readJSON(claudeSettings), Self.hasMarker(o["hooks"]) { refresh(); return }   // 已接入就不重复加
        modifyClaude { obj in
            var hooks = (obj["hooks"] as? [String: Any]) ?? [:]
            let cmd: [String: Any] = ["type": "command", "command": self.claudeCommand, "timeout": 5]
            for ev in ["UserPromptSubmit", "Stop", "StopFailure", "SessionEnd"] {
                var arr = (hooks[ev] as? [[String: Any]]) ?? []
                arr.append(["hooks": [cmd]]); hooks[ev] = arr
            }
            for ev in ["PreToolUse", "PostToolUse", "PostToolUseFailure"] {
                var arr = (hooks[ev] as? [[String: Any]]) ?? []
                arr.append(["matcher": "Bash", "hooks": [cmd]]); hooks[ev] = arr
            }
            obj["hooks"] = hooks
        }
    }

    /// 断开：只删我们生成的那条命令，其他保持原样
    func disconnectClaude() {
        modifyClaude { obj in
            var hooks = (obj["hooks"] as? [String: Any]) ?? [:]
            for (ev, groups) in hooks {
                var kept: [[String: Any]] = []
                for var g in (groups as? [[String: Any]]) ?? [] {
                    let all = (g["hooks"] as? [[String: Any]]) ?? []
                    let cs = all.filter { !Self.isOurs(($0["command"] as? String) ?? "") }
                    if cs.isEmpty && !all.isEmpty { continue }        // 这一组只有我们的条目 → 整组移除
                    g["hooks"] = cs; kept.append(g)
                }
                hooks[ev] = kept.isEmpty ? nil : kept
            }
            if hooks.isEmpty { obj.removeValue(forKey: "hooks") } else { obj["hooks"] = hooks }
        }
    }

    private func modifyClaude(_ change: (inout [String: Any]) -> Void) {
        let url = claudeSettings, fm = FileManager.default
        let existed = fm.fileExists(atPath: url.path)
        let original = existed ? (try? Data(contentsOf: url)) : Data()
        guard let original else { lastMessage = "读不到 ~/.claude/settings.json，没有修改任何东西"; return }
        var obj: [String: Any] = [:]
        if existed {
            guard let o = (try? JSONSerialization.jsonObject(with: original)) as? [String: Any] else {
                lastMessage = "~/.claude/settings.json 格式无法自动修改，请手动添加钩子（已复制到剪贴板）"; copySnippet(); return
            }
            obj = o
            guard backup(original, name: "claude-settings") else { lastMessage = "备份失败，没有修改任何东西"; return }
        }
        change(&obj)
        guard let d = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) else {
            lastMessage = "生成配置失败，没有修改任何东西"; return
        }
        let perms = (try? fm.attributesOfItem(atPath: url.path))?[.posixPermissions] as? NSNumber
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let tmp = url.deletingLastPathComponent().appendingPathComponent(".settings.collab-\(UUID().uuidString).json")
        do {
            try d.write(to: tmp)
            try fm.setAttributes([.posixPermissions: perms ?? NSNumber(value: 0o600)], ofItemAtPath: tmp.path)
            // 替换前最后核对一次：内容和我们读到的不一样，说明 Claude 刚改过 → 放弃
            let now = fm.fileExists(atPath: url.path) ? (try? Data(contentsOf: url)) : Data()
            guard now == (existed ? original : Data()) else {
                try? fm.removeItem(at: tmp); lastMessage = "Claude 的配置刚被修改过，请再点一次"; refresh(); return
            }
            if existed { _ = try fm.replaceItemAt(url, withItemAt: tmp) } else { try fm.moveItem(at: tmp, to: url) }
            lastMessage = nil
        } catch {
            try? fm.removeItem(at: tmp)
            lastMessage = "写入失败：\(error.localizedDescription)"
        }
        refresh()
    }

    private func backup(_ data: Data, name: String) -> Bool {
        let dir = support.appendingPathComponent("backups")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let first = dir.appendingPathComponent("\(name).initial.json")        // 第一次接入前的原样，永久保留
        if !FileManager.default.fileExists(atPath: first.path) { try? data.write(to: first) }
        let stamp = dir.appendingPathComponent("\(name)-\(Int(Date().timeIntervalSince1970)).json")
        return (try? data.write(to: stamp)) != nil
    }

    func copySnippet() {
        let snippet = "\"hooks\": { \"UserPromptSubmit\": [{\"hooks\": [{\"type\": \"command\", \"command\": \(jsonString(claudeCommand))}]}], ... }"
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(snippet, forType: .string)
    }
    private func jsonString(_ s: String) -> String {
        (try? String(data: JSONSerialization.data(withJSONObject: [s]), encoding: .utf8)).map { String($0.dropFirst().dropLast()) } ?? "\"\""
    }

    // MARK: 测试与通用命令

    func run(_ args: [String]) -> String {
        let p = Process(); p.executableURL = helperURL; p.arguments = args
        var environment = ProcessInfo.processInfo.environment
        environment["COLLAB_DATA_DIR"] = paths.dataDirectory.path
        p.environment = environment
        let out = Pipe(); p.standardOutput = out; p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return "" }
        p.waitUntilExit()
        return String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    }

    /// 发一对测试事件：Claude → GPT，1.5 秒后交回
    func sendTest() {
        let task = "test-\(Int(Date().timeIntervalSince1970))"
        _ = run(["emit", "dispatch", "claude", "gpt", task, "接入测试", ""])
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { MainActor.assumeIsolated { _ = self.run(["emit", "return", "gpt", "claude", task]) } }
    }

    func match(_ cmd: String) -> String {
        guard !cmd.trimmingCharacters(in: .whitespaces).isEmpty else { return "" }
        let out = run(["match", cmd])
        guard let d = out.data(using: .utf8), let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return "无法判断" }
        guard (o["matched"] as? Bool) == true else { return "不算交接（不会出现在刘海上）" }
        if (o["selfLogged"] as? Bool) == true { return "这个命令自己会记录交接，钩子不重复记" }
        return "算作交给 \(o["target"] as? String ?? "?")" + ((o["label"] as? String).map { $0.isEmpty ? "" : "（\($0)）" } ?? "")
    }

    var cliLink: URL { URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".local/bin/collab-island") }
    var cliInstalled: Bool { (try? FileManager.default.destinationOfSymbolicLink(atPath: cliLink.path)) == helperURL.path }
    /// 只在路径空着、或本来就是指向我们小程序的软链时才创建，不删除任何别的文件
    func installCLI() {
        let fm = FileManager.default
        try? fm.createDirectory(at: cliLink.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let dest = try? fm.destinationOfSymbolicLink(atPath: cliLink.path) {
            guard dest.contains("/CollabIsland/bin/collab-hook") else { lastMessage = "~/.local/bin/collab-island 已被别的程序占用，没有覆盖"; return }
            try? fm.removeItem(at: cliLink)
        } else if fm.fileExists(atPath: cliLink.path) {
            lastMessage = "~/.local/bin/collab-island 已存在同名文件，没有覆盖"; return
        }
        do { try fm.createSymbolicLink(at: cliLink, withDestinationURL: helperURL); lastMessage = "已安装：~/.local/bin/collab-island" }
        catch { lastMessage = "安装失败：\(error.localizedDescription)" }
        objectWillChange.send()
    }

    // MARK: 让 Claude 学会调用其他 AI（全局技能）

    var skillURL: URL { URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".claude/skills/collab-island-agents/SKILL.md") }
    var skillInstalled: Bool { (try? String(contentsOf: skillURL, encoding: .utf8))?.contains("managed-by: collab-island") ?? false }

    /// 技能内容按当前的 agent 和派发规则生成
    func skillText(agents: [AgentConfig], hub: String?) -> String {
        let me = hub ?? "claude"
        var lines: [String] = []
        let bin = paths.installedScripts
        let gemini = bin.appendingPathComponent("ask_gemini.sh").path
        let gpt = bin.appendingPathComponent("ask_gpt.sh").path
        let prefix = dataOverride.map { "env COLLAB_DATA_DIR=\(Self.shellArgument($0.path)) " } ?? ""
        let fm = FileManager.default
        if fm.isExecutableFile(atPath: gemini), agents.contains(where: { Presets.group(of: "gemini")!.contains($0.id.lowercased()) && $0.enabled }) {
            lines.append("- **Gemini**（出方案、点子、长文档、文案；只读）：`\(prefix)\(Self.shellArgument(gemini)) <工作目录> \"问题\"`；润色界面文案加 `--copy`。")
        }
        if fm.isExecutableFile(atPath: gpt), agents.contains(where: { Presets.group(of: "gpt")!.contains($0.id.lowercased()) && $0.enabled }) {
            lines.append("- **GPT**（后端、算法、数据处理）：`\(prefix)\(Self.shellArgument(gpt)) <工作目录> \"任务\"`；代码审查（只读）加 `--review`。")
        }
        var covered = Set<String>()       // 已经用专用脚本说明过的家族，不再重复列
        if lines.contains(where: { $0.contains("ask_gemini.sh") }) { covered.formUnion(Presets.group(of: "gemini")!) }
        if lines.contains(where: { $0.contains("ask_gpt.sh") }) { covered.formUnion(Presets.group(of: "gpt")!) }
        for r in rules where r.enabled && !r.selfLogged && !r.pattern.isEmpty && r.target != me {
            if covered.contains(r.target.lowercased()) { continue }
            let g = Presets.group(of: r.target) ?? [r.target]
            guard let a = agents.first(where: { g.contains($0.id.lowercased()) && $0.enabled }) else { continue }
            if lines.contains(where: { $0.contains("**\(a.name)**") }) { continue }
            lines.append("- **\(a.name)**：用以 `\(r.pattern)` 开头的命令调用。")
        }
        return """
        ---
        name: collab-island-agents
        description: 当用户让你去问、咨询、交给另一个 AI（如"问问 Gemini""让 GPT 写/审查"）时使用。用本机命令行调用，不要打开浏览器或网页版。managed-by: collab-island
        ---
        # 调用其他 AI（协同岛）

        用户让你去问或交给另一个 AI 时，**用下面的本机命令**，不要打开浏览器、网页版或桌面 App：

        \(lines.isEmpty ? "- （还没有可调用的 agent，请在协同岛设置里配置）" : lines.joined(separator: "\n"))

        其他 agent 或自定义命令：用 `collab-island wrap --from \(me) --to <agent> -- <命令>` 包住调用，交接会显示在刘海上。

        - 调用前设置环境变量 `COLLAB_SUMMARY="一句话摘要"`，刘海会显示在做什么。
        - 这些调用较慢（1~5 分钟），可以放到后台运行，同时做你自己的部分。
        - 对方给出的事实要自己核实后再用，汇报时说明谁做了什么。

        """
    }

    func installSkill(agents: [AgentConfig], hub: String?) {
        if fileExistsNotOurs(skillURL) { lastMessage = "~/.claude/skills/collab-island-agents 已有别的内容，没有覆盖"; return }
        do {
            try FileManager.default.createDirectory(at: skillURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try skillText(agents: agents, hub: hub).write(to: skillURL, atomically: true, encoding: .utf8)
            lastMessage = "已安装。新开的 Claude Code 会话就会用本机命令去问 Gemini / GPT。"
        } catch { lastMessage = "安装失败：\(error.localizedDescription)" }
        objectWillChange.send()
    }

    func removeSkill() {
        guard skillInstalled else { return }
        try? FileManager.default.removeItem(at: skillURL)
        try? FileManager.default.removeItem(at: skillURL.deletingLastPathComponent())   // 目录空了才会删掉
        lastMessage = "已移除"
        objectWillChange.send()
    }

    private func fileExistsNotOurs(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path) && !skillInstalled
    }
}
