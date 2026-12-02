// Settings.swift —— 正式的设置窗口：通用 / Agent / 关于。
// 入口：右键菜单"设置…"，或在 App 已运行时再次双击它。
import SwiftUI
import AppKit
import CollabMCP
import ServiceManagement
import UniformTypeIdentifiers

@MainActor final class SettingsWindowController {
    private var window: NSWindow?
    let cfg: ConfigStore, store: Store
    let integrator = Integrator()
    init(cfg: ConfigStore, store: Store) { self.cfg = cfg; self.store = store }

    func show() {
        if window == nil {
            let w = NSWindow(contentViewController: NSHostingController(rootView: SettingsView(cfg: cfg, store: store, integrator: integrator)))
            w.title = "协同岛设置"
            w.styleMask = [.titled, .closable, .miniaturizable]
            w.isReleasedWhenClosed = false
            w.acceptsMouseMovedEvents = true
            w.setContentSize(NSSize(width: 560, height: 520))
            w.center()
            window = w
        }
        integrator.refresh()
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        #if DEBUG
        // 调试：截设置窗口（截自己的窗口不需要屏幕录制权限）
        if let out = ProcessInfo.processInfo.environment["COLLAB_SETTINGS_RENDER"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
                guard let n = self?.window?.windowNumber,
                      let img = CGWindowListCreateImage(.null, .optionIncludingWindow, CGWindowID(n),
                                                        [.boundsIgnoreFraming, .bestResolution]) else { return }
                try? NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:])?
                    .write(to: URL(fileURLWithPath: out))
            }
        }
        #endif
    }
}

enum DemoRunner {
    static func run(paths: CollabPaths) {
        guard let script = paths.scripts()?.appendingPathComponent("collab_demo.sh") else { return }
        let p = Process()
        p.executableURL = script
        var environment = ProcessInfo.processInfo.environment
        environment["COLLAB_DATA_DIR"] = paths.dataDirectory.path
        p.environment = environment
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        try? p.run()
    }
}

struct SettingsView: View {
    @ObservedObject var cfg: ConfigStore
    @ObservedObject var store: Store
    @ObservedObject var integrator: Integrator
    // 调试：COLLAB_SETTINGS_TAB=0~3 直接打开某个标签页
    #if DEBUG
    @State private var tab = Int(ProcessInfo.processInfo.environment["COLLAB_SETTINGS_TAB"] ?? "").flatMap { (0...3).contains($0) ? $0 : nil } ?? 0
    #else
    @State private var tab = 0
    #endif
    var body: some View {
        TabView(selection: $tab) {
            AgentsTab(cfg: cfg, store: store).tabItem { Label("Agent", systemImage: "person.3") }.tag(0)
            IntegrationTab(cfg: cfg, ig: integrator).tabItem { Label("接入", systemImage: "point.3.connected.trianglepath.dotted") }.tag(1)
            GeneralTab(store: store).tabItem { Label("通用", systemImage: "gearshape") }.tag(2)
            AboutTab().tabItem { Label("关于", systemImage: "info.circle") }.tag(3)
        }
        .padding(16)
        .frame(width: 600, height: 560)
    }
}

// MARK: - 接入：让任何地方使用 AI 工具时，刘海都能看到

struct IntegrationTab: View {
    @ObservedObject var cfg: ConfigStore
    @ObservedObject var ig: Integrator
    @State private var testCmd = ""

    var body: some View {
        Form {
            ClaudeDesktopCard(desktop: ig.desktop, grants: ProjectGrants(support: ig.support))
            Section("AI 工具") {
                HStack(spacing: 12) {
                    Image(systemName: "terminal").frame(width: 22)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Claude Code").font(.headline)
                        Text(ig.claudeStatus).font(.caption).foregroundStyle(ig.claudeConnected ? .green : .secondary)
                    }
                    Spacer()
                    if ig.claudeConnected {
                        Button("发测试事件") { ig.sendTest() }
                        Button("断开") { ig.disconnectClaude() }
                    } else {
                        Button("一键接入") { ig.connectClaude() }.buttonStyle(.borderedProminent)
                            .disabled(ig.claudeStatus.hasPrefix("未安装"))
                    }
                }
                Text("接入后，Claude Code 每开始和结束一轮、以及调用其他 AI 的命令，都会出现在刘海上。修改前会自动备份 ~/.claude/settings.json，断开时只删除我们加的部分。新打开的 Claude 会话才会生效。")
                    .font(.caption).foregroundStyle(.secondary)
                HStack(spacing: 12) {
                    Image(systemName: "graduationcap").frame(width: 22)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("让 Claude 学会调用其他 AI").font(.headline)
                        Text(ig.skillInstalled ? "已安装（~/.claude/skills/collab-island-agents）" : "未安装").font(.caption)
                            .foregroundStyle(ig.skillInstalled ? .green : .secondary)
                    }
                    Spacer()
                    if ig.skillInstalled {
                        Button("按当前设置更新") { ig.removeSkill(); ig.installSkill(agents: cfg.config.agents, hub: cfg.hubId) }
                        Button("移除") { ig.removeSkill() }
                    } else {
                        Button("安装") { ig.installSkill(agents: cfg.config.agents, hub: cfg.hubId) }.buttonStyle(.borderedProminent)
                    }
                }
                Text("装上后，任何文件夹里的 Claude Code 会话听到「问问 Gemini」「让 GPT 审查」，都会用本机命令调用，而不是打开浏览器；交接也会显示在刘海上。").font(.caption).foregroundStyle(.secondary)
                HStack { Text("Codex、Gemini（Antigravity）的钩子接入").foregroundStyle(.secondary); Spacer(); Text("下一期支持").font(.caption).foregroundStyle(.tertiary) }
                if let m = ig.lastMessage { Text(m).font(.caption).foregroundStyle(.orange) }
            }
            Section("派发规则：命令里出现什么，算作交给谁") {
                ForEach($ig.rules) { $r in
                    HStack {
                        Toggle("", isOn: $r.enabled).labelsHidden().controlSize(.mini)
                        TextField("命令开头，如 codex exec", text: $r.pattern).textFieldStyle(.roundedBorder).frame(width: 150)
                        Image(systemName: "arrow.right").foregroundStyle(.tertiary)
                        Picker("", selection: $r.target) {
                            ForEach(cfg.config.agents) { Text($0.name).tag($0.id) }
                            if cfg.agent(r.target) == nil { Text(r.target).tag(r.target) }
                        }.labelsHidden().frame(width: 100)
                        TextField("显示的摘要", text: $r.label).textFieldStyle(.roundedBorder)
                        Toggle("自带记录", isOn: $r.selfLogged).controlSize(.mini).help("这个命令自己会记录交接（如 ask_gpt.sh），钩子不重复记")
                        Button { ig.rules.removeAll { $0.id == r.id } } label: { Image(systemName: "minus.circle") }.buttonStyle(.borderless)
                    }
                }
                HStack {
                    Button("添加规则") { ig.rules.append(DispatchRule(pattern: "", target: cfg.config.agents.first?.id ?? "gpt")) }
                    Spacer()
                    Button("恢复默认") { ig.rules = Integrator.defaultRules }
                }
                HStack {
                    TextField("粘贴一条命令试试，如 codex exec \"审查改动\"", text: $testCmd).textFieldStyle(.roundedBorder)
                    Text(ig.match(testCmd)).font(.caption).foregroundStyle(.secondary).frame(width: 220, alignment: .leading)
                }
            }
            Section("通用命令：任何脚本或软件都能用") {
                Text("collab-island wrap --from claude --to gpt -- codex exec \"审查改动\"").font(.callout.monospaced()).textSelection(.enabled)
                Text("用它包住一次调用：开始时记「派发」，结束时按退出码记「交回」或「出错」，输出和退出码原样透传。").font(.caption).foregroundStyle(.secondary)
                HStack {
                    Text(ig.cliInstalled ? "已安装到 ~/.local/bin/collab-island" : "还没安装命令行工具").font(.caption)
                    Spacer()
                    Button(ig.cliInstalled ? "重新安装" : "安装命令行工具") { ig.installCLI() }
                }
            }
        }
        .formStyle(.grouped)
        .onAppear { ig.refresh() }
    }
}

// MARK: - Agent：加、删、拖动排序、选主控

struct AgentsTab: View {
    @ObservedObject var cfg: ConfigStore
    @ObservedObject var store: Store
    @State private var showAdd = false
    @State private var editingAgent: AgentConfig?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            NotchPreview(cfg: cfg)
            Text("拖动调整顺序：前一半在刘海左边，后一半在右边（每侧最多 3 个）。点星标选主控。")
                .font(.caption).foregroundStyle(.secondary)
            List {
                ForEach($cfg.config.agents) { $a in
                    AgentRow(agent: $a, isHub: cfg.config.hub == a.id, editIcon: { editingAgent = a },
                             toggleHub: { cfg.config.hub = (cfg.config.hub == a.id ? nil : a.id) },
                             remove: { cfg.config.agents.removeAll { $0.id == a.id } },
                             canRemove: cfg.config.agents.count > 1)
                }
                .onMove { cfg.config.agents.move(fromOffsets: $0, toOffset: $1) }
            }
            .listStyle(.inset(alternatesRowBackgrounds: true))
            HStack {
                Button { showAdd = true } label: { Label("添加 Agent", systemImage: "plus") }
                Spacer()
                Button("恢复默认") { cfg.config = .default }
            }
        }
        .sheet(isPresented: $showAdd) { AgentEditorSheet(cfg: cfg, store: store, editing: nil, done: { showAdd = false }) }
        .sheet(item: $editingAgent) { a in AgentEditorSheet(cfg: cfg, store: store, editing: a, done: { editingAgent = nil }) }
    }
}

struct AgentRow: View {
    @Binding var agent: AgentConfig
    let isHub: Bool
    let editIcon: () -> Void
    let toggleHub: () -> Void
    let remove: () -> Void
    let canRemove: Bool

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "line.3.horizontal").foregroundStyle(.tertiary)
            Button(action: editIcon) {
                NodeView(look: AgentLook.make(agent), state: .idle, since: .distantPast, size: 20, staticBright: true)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Color.black))
            }.buttonStyle(.plain).help("更换图标")
            TextField("名字", text: $agent.name).textFieldStyle(.plain).frame(maxWidth: 160)
            Text(agent.id).font(.caption.monospaced()).foregroundStyle(.tertiary)
            Spacer()
            ColorPicker("", selection: Binding(get: { Color(hex: agent.color) }, set: { agent.color = $0.hex }), supportsOpacity: false)
                .labelsHidden().frame(width: 30)
            Button(action: toggleHub) { Image(systemName: isHub ? "star.fill" : "star").foregroundStyle(isHub ? .yellow : .secondary) }
                .buttonStyle(.borderless).help(isHub ? "主控（再点一次取消）" : "设为主控")
            Toggle("", isOn: $agent.enabled).labelsHidden().toggleStyle(.switch).controlSize(.mini).help("显示在刘海上")
            Button(action: remove) { Image(systemName: "minus.circle") }.buttonStyle(.borderless).disabled(!canRemove).help("移除")
        }
        .padding(.vertical, 2)
    }
}

/// 设置窗口顶部的迷你刘海：拖动排序时实时看到最终摆放
struct NotchPreview: View {
    @ObservedObject var cfg: ConfigStore
    var body: some View {
        let ids = cfg.enabled.map(\.id)
        let vis = Array(ids.prefix(IslandLayout.maxPerSide * 2))
        let nL = (vis.count + 1) / 2
        HStack(spacing: 0) {
            Spacer()
            HStack(spacing: 6) { ForEach(vis.prefix(nL), id: \.self) { icon($0) } }
                .padding(.horizontal, 10)
            RoundedRectangle(cornerRadius: 8).fill(Color.black).frame(width: 90, height: 26)
                .overlay(Circle().fill(Color(white: 0.12)).frame(width: 6))
            HStack(spacing: 6) {
                ForEach(vis.dropFirst(nL), id: \.self) { icon($0) }
                if ids.count > vis.count { Text("+\(ids.count - vis.count)").font(.caption2).foregroundStyle(.white.opacity(0.6)) }
            }
            .padding(.horizontal, 10)
            Spacer()
        }
        .frame(height: 34)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.black))
    }
    func icon(_ id: String) -> some View {
        ZStack(alignment: .topTrailing) {
            NodeView(look: cfg.look(id), state: .idle, since: .distantPast, size: 18, staticBright: true)
            if cfg.config.hub == id { Image(systemName: "star.fill").font(.system(size: 7)).foregroundStyle(.yellow).offset(x: 2, y: -1) }
        }
    }
}

/// 添加 / 编辑 agent：名字 + 图标（上传图片 / 从已安装的 App 选择 / 首字母），自动处理成发光样式并预览
struct AgentEditorSheet: View {
    @ObservedObject var cfg: ConfigStore
    @ObservedObject var store: Store
    var editing: AgentConfig?            // nil = 添加
    let done: () -> Void

    @State private var name = ""
    @State private var source: NSImage?          // 用户给的原始图标
    @State private var mode: IconMode = .mono
    @State private var tint = "#FFFFFF"           // 单色模式下图形的颜色
    @State private var palette: [String] = []     // 从图标里提取的主题色
    @State private var processed: NSImage?
    @State private var color = "#E5E7EB"
    @State private var failed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(editing == nil ? "添加 Agent" : "编辑 \(editing!.name)").font(.headline)
            if editing == nil {
                let unknown = store.seenAgents.filter { cfg.agent($0) == nil }
                if !unknown.isEmpty {
                    HStack {
                        Text("交接记录里出现过：").font(.caption).foregroundStyle(.secondary)
                        ForEach(unknown, id: \.self) { id in Button(id) { name = Presets.find(id)?.name ?? id; color = Presets.find(id)?.color ?? color } }
                    }
                }
            }
            HStack {
                Text("名字").frame(width: 40, alignment: .leading)
                TextField("与交接记录里的名字一致，如 Kimi", text: $name).textFieldStyle(.roundedBorder).disabled(editing != nil && false)
            }
            HStack(alignment: .top, spacing: 16) {
                // 预览：放在黑底上，和刘海里看到的一样
                VStack(spacing: 6) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 14).fill(Color.black).frame(width: 96, height: 96)
                        NodeView(look: previewLook, state: .working(review: false), since: Date(), size: 40)
                    }
                    Text("预览").font(.caption).foregroundStyle(.secondary)
                }
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Button("从已安装的 App 选择…") { pickApp() }
                        Button("上传图片…") { pickImage() }
                        Button("用首字母") { source = nil; processed = nil; failed = false }
                    }
                    if source != nil {
                        Picker("样式", selection: $mode) { ForEach(IconMode.allCases) { Text($0.rawValue).tag($0) } }
                            .pickerStyle(.segmented).frame(width: 220)
                            .onChange(of: mode) { _, _ in reprocess() }
                        if mode == .mono {
                            // 单色用什么颜色：图标里的主题色 + 白色 + 自定义；光晕跟着一起变
                            HStack(spacing: 8) {
                                Text("颜色").font(.callout)
                                ForEach(["#FFFFFF"] + palette.filter { $0 != "#FFFFFF" }, id: \.self) { hex in
                                    Circle().fill(Color(hex: hex)).frame(width: 20, height: 20)
                                        .overlay(Circle().stroke(Color.primary.opacity(tint == hex ? 0.9 : 0.15), lineWidth: tint == hex ? 2.5 : 1))
                                        .onTapGesture { tint = hex; color = hex; reprocess() }
                                        .help(hex == "#FFFFFF" ? "白色" : "从图标里取的颜色")
                                }
                                ColorPicker("", selection: Binding(get: { Color(hex: tint) }, set: { tint = $0.hex; color = tint; reprocess() }), supportsOpacity: false)
                                    .labelsHidden().help("自定义颜色")
                            }
                        }
                    }
                    HStack {
                        Text("光晕颜色")
                        ColorPicker("", selection: Binding(get: { Color(hex: color) }, set: { color = $0.hex }), supportsOpacity: false).labelsHidden()
                    }
                    if failed { Text("这个图标自动处理不出来，换一张试试，或用首字母。").font(.caption).foregroundStyle(.orange) }
                    if let e = error { Text(e).font(.caption).foregroundStyle(.red) }
                    if working { ProgressView().controlSize(.small) }
                    Text("图标只在你的电脑上处理和保存。会自动去掉方形底板、只留图形。").font(.caption).foregroundStyle(.secondary)
                }
            }
            HStack {
                Spacer()
                Button("取消", action: done)
                Button(editing == nil ? "添加" : "保存") { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 520)
        .onAppear {
            if let a = editing { name = a.name; color = a.color; processed = AgentLook.image(for: a.icon) }
        }
    }

    /// 新 agent 的 id：名字转小写，只保留字母、数字、- 和 _
    var agentId: String {
        editing?.id ?? String(name.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_" }.map(Character.init))
    }
    @State private var error: String?
    @State private var working = false

    var previewLook: AgentLook {
        AgentLook(id: agentId, name: name.isEmpty ? "?" : name, color: Color(hex: color), image: processed,
                  initial: String((name.isEmpty ? "?" : name).prefix(1)).uppercased(), motion: Presets.find(agentId)?.motion ?? .pulse,
                  quotaKey: nil)
    }

    func reprocess() {      // 在后台处理，大图也不会卡住界面
        guard let s = source else { return }
        let m = mode, tn = tint; working = true
        Task {
            let r = await Task.detached { IconProcessor.process(s, mode: m, tint: tn) }.value
            working = false
            if let r { processed = r.image; failed = false } else { processed = nil; failed = true }
        }
    }

    /// 第一次处理时自动挑样式：图形偏暗（如黑色花结）在黑色刘海上看不见，用单色发光；彩色图形保留原色
    func setSource(_ img: NSImage) {
        source = img; working = true; tint = "#FFFFFF"
        Task {
            palette = await Task.detached { IconProcessor.palette(img) }.value
            let probe = await Task.detached { IconProcessor.process(img, mode: .original) }.value
            if let r = probe {
                mode = r.looksDark ? .mono : .original
                // 认识的厂商用它的品牌色做光晕；不认识的用图标里提取的主色
                color = Presets.find(agentId)?.color ?? (r.looksDark ? "#E5E7EB" : r.suggestedColor)
            }
            reprocess()
        }
    }

    func pickApp() {
        let p = NSOpenPanel(); p.allowedContentTypes = [.application]; p.directoryURL = URL(fileURLWithPath: "/Applications")
        if p.runModal() == .OK, let u = p.url {
            setSource(IconProcessor.appIcon(at: u))
            if name.isEmpty { name = u.deletingPathExtension().lastPathComponent }
        }
    }

    func pickImage() {
        let p = NSOpenPanel(); p.allowedContentTypes = [.png, .jpeg, .tiff, .heic, .icns]
        if p.runModal() == .OK, let u = p.url, let img = NSImage(contentsOf: u) { setSource(img) }
    }

    func save() {
        let id = agentId
        guard !id.isEmpty else { error = "名字里至少要有一个字母或数字"; return }
        if editing == nil && cfg.agent(id) != nil { error = "已经有一个叫 \(id) 的 agent 了"; return }
        var icon = editing?.icon ?? ""
        if source != nil, let img = processed {
            guard let saved = IconProcessor.save(img, for: id) else { error = "图标保存失败，请重试"; return }
            icon = saved
        }
        else if source == nil && processed == nil { icon = "" }
        if let a = editing, let i = cfg.config.agents.firstIndex(where: { $0.id == a.id }) {
            cfg.config.agents[i].name = name; cfg.config.agents[i].icon = icon; cfg.config.agents[i].color = color
        } else if cfg.agent(id) == nil {
            cfg.config.agents.append(AgentConfig(id: id, name: name, icon: icon, color: color))
        }
        AgentLook.clearCache()
        if let e = cfg.saveError { error = e; return }      // 写配置失败：不关窗，提示用户
        done()
    }
}

// MARK: - 通用

struct GeneralTab: View {
    @ObservedObject var store: Store
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled
    @State private var loginError: String?

    var body: some View {
        Form {
            Section {
                Toggle("开机时自动启动", isOn: $launchAtLogin)
                    .onChange(of: launchAtLogin) { _, on in
                        do { if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }; loginError = nil }
                        catch { loginError = "设置失败：\(error.localizedDescription)"; launchAtLogin = SMAppService.mainApp.status == .enabled }
                    }
                if let e = loginError { Text(e).font(.caption).foregroundStyle(.red) }
            }
            Section("演示") {
                HStack {
                    Text("约 20 秒跑一遍并行 + 串行的全流程，不调用任何模型。")
                    Spacer()
                    Button("运行演示") { DemoRunner.run(paths: store.paths) }
                }
            }
            Section("数据") {
                HStack {
                    Text(store.dataDir.path.replacingOccurrences(of: NSHomeDirectory(), with: "~")).font(.callout.monospaced())
                    Spacer()
                    Button("在访达中显示") { NSWorkspace.shared.activateFileViewerSelecting([store.dataDir]) }
                }
                Text("交接记录和额度只保存在本机，不上传。").font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - 关于

struct AboutTab: View {
    var body: some View {
        VStack(spacing: 12) {
            Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 96, height: 96)
            Text("协同岛").font(.title2.bold())
            Text("版本 \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0")").foregroundStyle(.secondary)
            Text("在刘海里看见多个 AI 之间的任务交接和额度。").font(.callout)
            VStack(alignment: .leading, spacing: 4) {
                Text("使用前提").font(.caption.bold())
                Text("• 需要在本机安装并登录各家的命令行版：GPT 用 Codex CLI，Gemini 用 Antigravity CLI（agy），Claude 用终端版 Claude Code。")
                Text("• 额度从各家命令行版的本地数据读取；没装对应命令行版的那一家不显示额度。")
                Text("• Claude 的额度在终端版 Claude Code 运行时自动更新。")
            }
            .font(.caption).foregroundStyle(.secondary).frame(maxWidth: 420, alignment: .leading)
            Divider().padding(.horizontal, 60)
            Text("刘海窗口基于 DynamicNotchKit（MIT，© Kai Azim，有修改）。\n本 App 不附带任何厂商图标；各 agent 的图标由用户自行提供，\n只在本机处理和显示。各厂商名称为其商标所有者所有，与本 App 无关联。")
                .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
            Spacer()
        }
        .padding(.top, 20)
    }
}
