// Config.swift —— agent 配置：有哪些 agent、什么顺序、谁是主控。存在
// ~/Library/Application Support/CollabIsland/agents.json，设置窗口修改后立即生效。
import SwiftUI
import AppKit

/// 常见厂商的名字、颜色、动效和额度读取方式（不含任何图标：图标由用户自己上传或从本机 App 选择）
struct AgentPreset: Identifiable {
    enum Motion { case spinSlow, twinkle, spin, pulse }
    let id: String, name: String, color: String, motion: Motion
    var quotaKey: String? = nil          // 额度文件里对应的键（目前只读得到这三家）
}

enum Presets {
    static let all: [AgentPreset] = [
        .init(id: "claude", name: "Claude", color: "#E8875F", motion: .spinSlow, quotaKey: "claude"),
        .init(id: "gemini", name: "Gemini", color: "#C77DFF", motion: .twinkle, quotaKey: "gemini"),
        .init(id: "gpt", name: "GPT", color: "#E5E7EB", motion: .spin, quotaKey: "codex"),
        .init(id: "codex", name: "Codex", color: "#7C8CFF", motion: .spin, quotaKey: "codex"),
        .init(id: "antigravity", name: "Antigravity", color: "#6C8CFF", motion: .twinkle, quotaKey: "gemini"),
        .init(id: "cursor", name: "Cursor", color: "#E5E7EB", motion: .pulse),
        .init(id: "copilot", name: "Copilot", color: "#E5E7EB", motion: .pulse),
        .init(id: "cline", name: "Cline", color: "#9AA4B2", motion: .pulse),
        .init(id: "kimi", name: "Kimi", color: "#3B82F6", motion: .pulse),
        .init(id: "qwen", name: "Qwen", color: "#8B5CF6", motion: .spin),
        .init(id: "grok", name: "Grok", color: "#E5E7EB", motion: .spin),
        .init(id: "trae", name: "Trae", color: "#22C55E", motion: .pulse),
        .init(id: "kiro", name: "Kiro", color: "#C4B5FD", motion: .pulse),
        .init(id: "opencode", name: "OpenCode", color: "#E5E7EB", motion: .pulse),
        .init(id: "qoder", name: "Qoder", color: "#34D399", motion: .pulse),
        .init(id: "factory", name: "Factory", color: "#F07A2E", motion: .spin),
        .init(id: "minimax", name: "MiniMax", color: "#F43F5E", motion: .pulse),
        .init(id: "mimo", name: "MiMo", color: "#F97316", motion: .pulse),
        .init(id: "stepfun", name: "StepFun", color: "#E5E7EB", motion: .pulse),
        .init(id: "codebuddy", name: "CodeBuddy", color: "#6C63FF", motion: .pulse),
        .init(id: "workbuddy", name: "WorkBuddy", color: "#6C63FF", motion: .pulse),
        .init(id: "openclaw", name: "OpenClaw", color: "#F97316", motion: .pulse),
        .init(id: "aiwork", name: "AiWork", color: "#5AA9F0", motion: .pulse),
        .init(id: "dsh", name: "DSH", color: "#6C7BFF", motion: .pulse),
        .init(id: "pi", name: "Pi", color: "#E5E7EB", motion: .pulse),
        .init(id: "hermes", name: "Hermes", color: "#D0D0D0", motion: .pulse),
    ]
    static func find(_ id: String) -> AgentPreset? { all.first { $0.id == id } ?? group(of: id).flatMap { g in all.first { g.contains($0.id) } } }

    /// 同一家的不同叫法：交接记录里写 gpt，设置里叫 chatgpt，也认成同一个
    static let aliasGroups: [Set<String>] = [
        ["gpt", "chatgpt", "codex", "openai"],
        ["gemini", "antigravity", "agy", "google"],
        ["claude", "claude-code", "anthropic"],
    ]
    static func group(of id: String) -> Set<String>? { aliasGroups.first { $0.contains(id.lowercased()) } }
}

struct AgentConfig: Codable, Identifiable, Equatable {
    var id: String              // 交接记录里用的名字（dispatch 的 to / return 的 from）
    var name: String
    var icon: String            // "file:/路径" = 用户提供并处理过的图标；空字符串 = 首字母光点
    var color: String           // #RRGGBB
    var enabled = true
}

struct IslandConfig: Codable, Equatable {
    var agents: [AgentConfig]
    var hub: String?            // 主控（nil = 没有主控，大家平级）
    static let `default` = IslandConfig(agents: [
        AgentConfig(id: "gemini", name: "Gemini", icon: "", color: "#C77DFF"),
        AgentConfig(id: "claude", name: "Claude", icon: "", color: "#E8875F"),
        AgentConfig(id: "gpt", name: "GPT", icon: "", color: "#E5E7EB"),
    ], hub: "claude")
}

@MainActor final class ConfigStore: ObservableObject {
    @Published var config: IslandConfig { didSet { if config != oldValue { saveError = save() ? nil : "配置保存失败，修改只在本次运行有效" } } }
    @Published var saveError: String?
    static let url: URL = {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("CollabIsland")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("agents.json")
    }()

    init() {
        if let d = try? Data(contentsOf: Self.url) {
            if let c = try? JSONDecoder().decode(IslandConfig.self, from: d), !c.agents.isEmpty { config = c; return }
            // 读不懂：先把原文件改名备份，再用默认配置，避免之后保存时把它覆盖掉
            let bak = Self.url.deletingLastPathComponent().appendingPathComponent("agents.broken-\(Int(Date().timeIntervalSince1970)).json")
            try? FileManager.default.moveItem(at: Self.url, to: bak)
        }
        config = .default
    }
    private func save() -> Bool {
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let d = try? enc.encode(config), (try? d.write(to: Self.url, options: .atomic)) != nil else { return false }
        // 配置写好后，顺手删掉没人用的图标文件
        IconProcessor.cleanup(keeping: Set(config.agents.compactMap { $0.icon.hasPrefix("file:") ? URL(fileURLWithPath: String($0.icon.dropFirst(5))).standardizedFileURL.path : nil }))
        return true
    }

    var enabled: [AgentConfig] { config.agents.filter(\.enabled) }
    var hubId: String? { config.hub.flatMap { h in enabled.contains { $0.id == h } ? h : nil } }
    func agent(_ id: String) -> AgentConfig? { config.agents.first { $0.id == id } }

    /// 把记录里的名字换成设置里对应的 agent id（考虑别名）；找不到就原样返回
    func canonical(_ id: String) -> String {
        if agent(id) != nil { return id }
        if let g = Presets.group(of: id), let a = config.agents.first(where: { g.contains($0.id.lowercased()) }) { return a.id }
        return id
    }

    /// 显示用的外观：认识的 id 用配置；完全陌生的名字也显示（首字母 + 灰色），不丢事件
    func look(_ id: String) -> AgentLook {
        if let a = agent(id) { return AgentLook.make(a) }
        if let p = Presets.find(id) { return AgentLook.make(AgentConfig(id: id, name: p.name, icon: "", color: p.color)) }
        return AgentLook.make(AgentConfig(id: id, name: id, icon: "", color: "#9CA3AF"))
    }
}

struct AgentLook {
    let id: String, name: String, color: Color, image: NSImage?, initial: String, motion: AgentPreset.Motion, quotaKey: String?
    private static var cache: [String: NSImage] = [:]

    @MainActor static func make(_ a: AgentConfig) -> AgentLook {
        let preset = Presets.find(a.id)
        return AgentLook(id: a.id, name: a.name, color: Color(hex: a.color), image: image(for: a.icon),
                         initial: String(a.name.prefix(1)).uppercased(), motion: preset?.motion ?? .pulse,
                         quotaKey: preset?.quotaKey)
    }

    static func clearCache() { cache.removeAll() }

    static func image(for icon: String) -> NSImage? {
        guard !icon.isEmpty else { return nil }
        if let c = cache[icon] { return c }
        var img: NSImage?
        if icon.hasPrefix("file:") { img = NSImage(contentsOfFile: String(icon.dropFirst(5))) }
        cache[icon] = img
        return img
    }
}

extension Color {
    init(hex: String) {
        var v: UInt64 = 0
        Scanner(string: hex.trimmingCharacters(in: CharacterSet(charactersIn: "#"))).scanHexInt64(&v)
        self.init(red: Double((v >> 16) & 0xFF) / 255, green: Double((v >> 8) & 0xFF) / 255, blue: Double(v & 0xFF) / 255)
    }
    var hex: String {
        let c = NSColor(self).usingColorSpace(.sRGB) ?? .white
        return String(format: "#%02X%02X%02X", Int(c.redComponent * 255), Int(c.greenComponent * 255), Int(c.blueComponent * 255))
    }
}
