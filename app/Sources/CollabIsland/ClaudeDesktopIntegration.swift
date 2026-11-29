import AppKit
import CollabMCP
import Combine
import Foundation

@MainActor
final class ClaudeDesktopIntegration: ObservableObject {
    // 只观察主程序，忽略 Electron Helper。
    private static let bundleID = "com.anthropic.claudefordesktop"

    @Published private(set) var status = "未接入"
    @Published private(set) var connected = false
    @Published private(set) var running = false
    @Published private(set) var installed = false
    @Published private(set) var written = false
    @Published private(set) var pending: ClaudeDesktopConfig.Action?
    @Published private(set) var restarting = false
    @Published private(set) var checking = false
    @Published private(set) var probeFailed = false
    @Published private(set) var checks: [String: MCPCLICheck] = [:]
    @Published private(set) var issue: String?
    @Published private(set) var message: String?

    private let workspace = NSWorkspace.shared
    private let config: ClaudeDesktopConfig
    private let installHelper: () -> Bool
    private var observers = Set<AnyCancellable>()
    private var restartTimeout: Task<Void, Never>?

    init(support: URL, helperURL: URL, dataOverride: URL?, installHelper: @escaping () -> Bool) {
        let url = support.deletingLastPathComponent().appendingPathComponent("Claude/claude_desktop_config.json")
        config = ClaudeDesktopConfig(support: support, url: url, helper: helperURL, dataOverride: dataOverride)
        self.installHelper = installHelper
        workspace.notificationCenter.publisher(for: NSWorkspace.didTerminateApplicationNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] notification in
                let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                guard app?.bundleIdentifier == Self.bundleID else { return }
                self?.applyWhenClosed()
            }
            .store(in: &observers)
        applyWhenClosed()
    }

    private var runningClaude: [NSRunningApplication] {
        NSRunningApplication.runningApplications(withBundleIdentifier: Self.bundleID).filter { !$0.isTerminated }
    }

    private var claudeURL: URL? { workspace.urlForApplication(withBundleIdentifier: Self.bundleID) }

    func refresh() {
        let active = runningClaude
        running = !active.isEmpty
        installed = claudeURL != nil || running
        do {
            let current = try config.status()
            pending = current.pending
            issue = current.issue
            written = current.writtenAt != nil
            let handshake = MCPHandshake.read(in: config.support)
            // 新写入或新启动的 Claude 必须收到新的 initialize，旧握手只用作历史记录。
            connected = current.writtenAt.flatMap { writtenAt in
                handshake.map { time in
                    time >= writtenAt && active.contains { $0.launchDate.map { time >= $0 } ?? false }
                }
            } ?? false
        } catch {
            issue = error.localizedDescription
            pending = nil
            written = false
            connected = false
        }
        if let pending {
            status = pending == .connect ? "待生效 · 接入" : "待生效 · 断开"
        } else if connected {
            status = "已连接"
        } else {
            status = written ? "已写入配置" : "未接入"
        }
    }

    func request(_ action: ClaudeDesktopConfig.Action) {
        message = nil
        do {
            try config.schedule(action)
            if runningClaude.isEmpty {
                applyWhenClosed(openAfterward: action == .connect)
            } else {
                refresh()
            }
        } catch {
            refresh()
            message = error.localizedDescription
        }
    }

    func cancelPending() {
        do {
            try config.cancel()
            message = nil
        } catch {
            message = error.localizedDescription
        }
        refresh()
    }

    func retryPending() { applyWhenClosed() }

    func restartClaude() {
        refresh()
        guard pending != nil, issue == nil, !restarting else { return }
        message = nil
        let active = runningClaude
        guard !active.isEmpty else { applyWhenClosed(openAfterward: true); return }
        restarting = true
        // 只发正常退出请求，写配置和重新打开由真实退出通知驱动。
        let requested = active.map { $0.terminate() }
        guard requested.allSatisfy({ $0 }) else {
            restarting = false
            message = "Claude 未接受退出请求。已保留待生效操作。"
            return
        }
        restartTimeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(20))
            guard !Task.isCancelled, let self else { return }
            self.restarting = false
            self.restartTimeout = nil
            self.message = "Claude 尚未退出。已保留待生效操作。"
        }
    }

    private func applyWhenClosed(openAfterward: Bool = false) {
        refresh()
        guard let action = pending, runningClaude.isEmpty else { return }
        let reopen = openAfterward || restarting
        restartTimeout?.cancel()
        restartTimeout = nil
        restarting = false
        message = nil
        do {
            if action == .connect && !installHelper() {
                throw MCPToolError("无法安装协同岛小程序，请检查 App 和其应用支持目录。")
            }
            try config.applyPending { runningClaude.isEmpty }
            refresh()
            guard pending == nil, issue == nil, reopen, runningClaude.isEmpty else { return }
            openClaude()
        } catch {
            refresh()
            message = error.localizedDescription
        }
    }

    private func openClaude() {
        guard let url = claudeURL else {
            message = "找不到 Claude 桌面端，请安装后打开。"
            return
        }
        workspace.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration()) { [weak self] _, error in
            Task { @MainActor in
                if error != nil { self?.message = "无法打开 Claude，请从应用程序中打开。" }
                self?.refresh()
            }
        }
    }

    func refreshChecks() {
        guard !checking else { return }
        checking = true
        let helper = Integrator.bundledHelperURL
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let result = helper.flatMap(Self.runChecks) ?? [:]
            DispatchQueue.main.async {
                self?.probeFailed = result.isEmpty
                if !result.isEmpty { self?.checks = result }
                self?.checking = false
            }
        }
    }

    nonisolated private static func runChecks(_ helper: URL) -> [String: MCPCLICheck]? {
        let process = Process()
        let output = Pipe()
        process.executableURL = helper
        process.arguments = ["mcp-cli-status"]
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        // helper 只输出固定结构，内部的 CLI 探针都有大小和时间上限。
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        return try? JSONDecoder().decode([String: MCPCLICheck].self, from: data)
    }
}
