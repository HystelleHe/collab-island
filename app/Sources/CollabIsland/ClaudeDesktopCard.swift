import AppKit
import CollabMCP
import SwiftUI
import UniformTypeIdentifiers

@MainActor
struct ClaudeDesktopCard: View {
    @ObservedObject var desktop: ClaudeDesktopIntegration
    let grants: ProjectGrants
    @State private var projects: [ProjectGrant] = []
    @State private var projectError: String?
    @State private var proposedLevel: ProjectGrant?
    @State private var confirmRestart = false
    @State private var dropTarget = false

    var body: some View {
        Group {
            Section("Claude 桌面端") {
                HStack {
                    Image(systemName: "desktopcomputer").frame(width: 22)
                    Text(desktop.status).font(.headline)
                        .foregroundStyle(desktop.connected ? .green : .primary)
                    Spacer()
                    if desktop.pending != nil {
                        if desktop.restarting {
                            ProgressView().controlSize(.small)
                        } else {
                            Button("取消安排") { desktop.cancelPending() }
                            if desktop.installed && desktop.running {
                                Button("现在重启 Claude") { confirmRestart = true }
                                    .disabled(desktop.issue != nil)
                            }
                        }
                    } else if desktop.written {
                        Button("断开") { desktop.request(.disconnect) }
                    } else {
                        Button("接入 Claude") { desktop.request(.connect) }
                            .buttonStyle(.borderedProminent)
                            .disabled(!desktop.installed || desktop.issue != nil)
                    }
                }
                if desktop.restarting {
                    Text("正在等待 Claude 正常退出…").font(.caption).foregroundStyle(.secondary)
                } else if desktop.pending != nil {
                    Text(desktop.running ? "已安排，下次退出 Claude 时生效。" : "有待生效的配置操作。")
                        .font(.caption).foregroundStyle(.secondary)
                    if !desktop.running {
                        Button("重试配置") { desktop.retryPending() }
                    }
                } else if !desktop.installed {
                    Text("未检测到 Claude 桌面端。").font(.caption).foregroundStyle(.secondary)
                }
                if let problem = desktop.message ?? desktop.issue {
                    Label(problem, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
                }
                agentRow("GPT", binary: "codex", key: "gpt",
                         install: "https://learn.chatgpt.com/docs/cli",
                         login: "https://learn.chatgpt.com/docs/auth?surface=cli")
                agentRow("Gemini", binary: "agy", key: "gemini",
                         install: "https://antigravity.google/docs/cli-getting-started",
                         login: "https://antigravity.google/docs/install?tab=cli")
            }
            .task {
                desktop.refreshChecks()
                var elapsed = 0
                while !Task.isCancelled {
                    desktop.refresh()
                    do { try await Task.sleep(for: .seconds(2)) } catch { return }
                    elapsed += 2
                    // 浏览器或终端仍处于前台时，只要设置页可见也会复查。
                    if elapsed.isMultiple(of: 12), desktop.probeFailed ||
                        desktop.checks.values.contains(where: { $0 != .signedIn }) {
                        desktop.refreshChecks()
                    }
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                desktop.refresh()
                desktop.refreshChecks()
            }
            .alert("现在重启 Claude？", isPresented: $confirmRestart) {
                Button("取消", role: .cancel) {}
                Button("退出并重新打开") { desktop.restartClaude() }
            } message: {
                Text("会中断 Claude 里正在进行的对话和 Code 任务。")
            }
            Section("Claude 项目授权") {
                ForEach(projects, id: \.id) { project in
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(URL(fileURLWithPath: project.directory).lastPathComponent).font(.subheadline.weight(.medium))
                            Text(project.directory).font(.caption).foregroundStyle(.secondary)
                                .lineLimit(1).truncationMode(.middle).help(project.directory)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        Menu(project.level == .readOnly ? "只读" : "协作") {
                            Button("改为只读") { change(project, to: .readOnly) }.disabled(project.level == .readOnly)
                            Button("改为协作…") { proposedLevel = project }.disabled(project.level == .collaborate)
                        }
                        .fixedSize()
                        Button("撤销") { updateGrants { try grants.revoke(project) } }
                    }
                }
                HStack {
                    Label("拖入项目文件夹", systemImage: "folder.badge.plus").foregroundStyle(.secondary)
                    Spacer()
                    Button("选择文件夹…", action: chooseFolders)
                }
                .padding(6)
                .background(dropTarget ? Color.accentColor.opacity(0.14) : .clear, in: RoundedRectangle(cornerRadius: 6))
                .onDrop(of: [UTType.fileURL], isTargeted: $dropTarget, perform: acceptDrop)
                if let projectError {
                    Label(projectError, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
                }
            }
            .onAppear { loadGrants() }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                loadGrants()
            }
            .alert("改为协作档？", isPresented: Binding(get: { proposedLevel != nil },
                                                          set: { if !$0 { proposedLevel = nil } }),
                   presenting: proposedLevel) { project in
                Button("取消", role: .cancel) {}
                Button("改为协作") { change(project, to: .collaborate) }
            } message: { project in
                Text("GPT 和 Gemini 可读取「\(URL(fileURLWithPath: project.directory).lastPathComponent)」并提出文件改动。每次写入都要在协同岛审批窗口确认。")
            }
        }
    }

    private func agentRow(_ name: String, binary: String, key: String, install: String, login: String) -> some View {
        let check = desktop.checks[key]
        return HStack(spacing: 8) {
            Text("\(name)（\(binary)）")
            Text(loginStatus(check)).font(.caption).foregroundStyle(check == .signedIn ? .green : .secondary)
            Spacer()
            if check != nil && check != .signedIn, let url = URL(string: check == .missing ? install : login) {
                Button(check == .missing ? "官方安装说明" : "官方登录说明") { NSWorkspace.shared.open(url) }
            }
            if desktop.checking && key == "gpt" {
                ProgressView().controlSize(.small).accessibilityLabel("复查 CLI 状态")
            }
        }
    }

    private func loginStatus(_ check: MCPCLICheck?) -> String {
        switch check {
        case nil: return desktop.probeFailed ? "暂无法确认安装与登录状态" : "检测中…"
        case .missing: return "未安装"
        case .signedIn: return "已安装 · 已登录"
        case .signedOut: return "已安装 · 未登录"
        case .apiKey: return "已安装 · 已登录（需切换到 ChatGPT 登录）"
        case .unknown: return "已安装 · 暂无法确认登录状态"
        }
    }

    private func chooseFolders() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = "授权只读"
        panel.begin { response in
            guard response == .OK else { return }
            let urls = panel.urls
            Task { @MainActor in
                for url in urls { add(url) }
            }
        }
    }

    private func acceptDrop(_ providers: [NSItemProvider]) -> Bool {
        for provider in providers {
            provider.loadDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier) { data, _ in
                let url = data.flatMap { URL(dataRepresentation: $0, relativeTo: nil) }
                Task { @MainActor in
                    if let url { add(url) }
                    else { projectError = "无法读取拖入的文件夹。" }
                }
            }
        }
        return !providers.isEmpty
    }

    private func add(_ url: URL) { updateGrants { try grants.add(directory: url) } }

    private func change(_ project: ProjectGrant, to level: ProjectLevel) {
        updateGrants { try grants.setLevel(level, for: project) }
    }

    private func loadGrants() {
        do {
            projects = try grants.load().sorted { $0.directory.localizedStandardCompare($1.directory) == .orderedAscending }
        } catch {
            projects = []
            projectError = "无法读取项目授权记录。"
        }
    }

    private func updateGrants(_ change: () throws -> Void) {
        do {
            try change()
            projectError = nil
        } catch {
            projectError = (error as? MCPToolError)?.message ?? "无法更新项目授权，请检查文件夹权限。"
        }
        loadGrants()
    }
}
