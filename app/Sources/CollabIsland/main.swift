// 协同岛（原生版）—— 基于 DynamicNotchKit（MIT）的刘海组件。
// 刘海屏：平时在刘海左右显示 logo（compact），悬停展开卡片。
// 无刘海屏：空闲时完全隐藏；有任务时浮出一排 logo；鼠标碰屏幕顶部正中或悬停时显示完整卡片。
import AppKit
import SwiftUI
import Combine
import DynamicNotchKit

@MainActor final class UIState: ObservableObject {
    @Published var rowOnly = false
}

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate {
    let store = Store()
    let ui = UIState()
    let reviews = MCPReviewWindow()
    let cfg = ConfigStore()
    lazy var settings = SettingsWindowController(cfg: cfg, store: store)
    var notch: DynamicNotch<AnyView, AnyView, AnyView>!
    var bag = Set<AnyCancellable>()
    var hoverTask: Task<Void, Never>?
    var edgeMonitor: Any?
    var expandedForHover = false

    static let expandDelay = 0.30, collapseDelay = 0.35     // 悬停后延迟展开，离开后延迟收起。

    func applicationDidFinishLaunching(_ n: Notification) {
        let store = store, ui = ui, cfg = cfg, reviews = reviews
        store.hubProvider = { [weak cfg] in cfg?.hubId }
        store.canonical = { [weak cfg] id in cfg?.canonical(id) ?? id }
        AppActions.openSettings = { [weak self] in self?.settings.show() }
        AppActions.runDemo = { DemoRunner.run(paths: store.paths) }
        AppActions.openReviews = { [weak self] in self?.reviews.show() }
        #if DEBUG
        if let out = ProcessInfo.processInfo.environment["COLLAB_RENDER"] {     // 调试：把展开卡片渲染成图片
            store.start()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                let r = ImageRenderer(content: ExpandedView(store: store, cfg: cfg).padding(15).background(.black).environment(\.colorScheme, .dark))
                r.scale = 2
                if let img = r.nsImage, let tiff = img.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff) {
                    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: out))
                }
                NSApp.terminate(nil)
            }
            return
        }
        #endif
        notch = DynamicNotch(hoverBehavior: [.keepVisible], style: .auto) {
            AnyView(ExpandedRoot(store: store, ui: ui, cfg: cfg, reviews: reviews))
        } compactLeading: {
            AnyView(SideView(store: store, cfg: cfg, leading: true))
        } compactTrailing: {
            AnyView(SideView(store: store, cfg: cfg, leading: false))
        }
        notch.transitionConfiguration.skipIntermediateHides = true   // 收起/展开直接变形，不先消失再出现

        notch.$isHovering.removeDuplicates().sink { [weak self] h in self?.hoverChanged(h) }.store(in: &bag)
        store.onLiveChange = { [weak self] _ in self?.settle() }
        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .debounce(for: .seconds(0.6), scheduler: RunLoop.main)
            .sink { [weak self] _ in self?.settle(force: true) }.store(in: &bag)
        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)
            .sink { [weak self] _ in self?.store.reload(); self?.settle(force: true) }.store(in: &bag)

        // 无刘海屏且隐藏时：鼠标推到屏幕顶部正中就浮出（只在移动鼠标时触发，静止时没有唤醒）
        edgeMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved]) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkTopEdge() }
        }

        #if DEBUG
        if ProcessInfo.processInfo.environment["COLLAB_SETTINGS_RENDER"] != nil { DispatchQueue.main.async { self.settings.show() } }
        #endif
        _ = settings.integrator.desktop  // 启动时安装 helper，并恢复待生效的 Claude 配置操作
        cfg.$config.dropFirst().sink { [weak self] _ in DispatchQueue.main.async { self?.store.recompute() } }.store(in: &bag)
        store.start()
        store.startQuotaRefresh()
        reviews.start()
        reviews.$pendingCount.removeDuplicates().sink { [weak self] _ in
            DispatchQueue.main.async { self?.settle() }
        }.store(in: &bag)
        settle()
    }

    /// 已经在运行时再次双击 App（或从启动台打开）→ 打开设置窗口
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        settings.show(); return true
    }

    /// 有刘海的屏优先；没有就用主屏
    var screen: NSScreen? { NSScreen.screens.first(where: { $0.safeAreaInsets.top > 0 }) ?? NSScreen.main ?? NSScreen.screens.first }
    var hasNotch: Bool { (screen?.safeAreaInsets.top ?? 0) > 0 }
    var showsGeminiQuota: Bool { cfg.enabled.contains { Presets.find($0.id)?.quotaKey == "gemini" } }

    /// 根据"是否悬停 / 是否有任务 / 屏幕类型"决定该处于哪个状态
    func settle(force: Bool = false) {
        guard let s = screen else { return }          // 合盖且没接外接屏：等屏幕恢复再定位
        Task { @MainActor in
            if hasNotch {
                ui.rowOnly = false
                if expandedForHover { await notch.expand(on: s) } else { await notch.compact(on: s) }
            } else {
                if expandedForHover { ui.rowOnly = false; await notch.expand(on: s) }
                else if store.isLive || reviews.pendingCount > 0 { ui.rowOnly = true; await notch.expand(on: s) }
                else { await notch.hide() }
            }
        }
    }

    // 进出卡片时安排一次延迟，反向事件会取消尚未执行的切换。
    func hoverChanged(_ h: Bool) {
        hoverTask?.cancel()
        guard h != expandedForHover else { return }
        hoverTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(h ? Self.expandDelay : Self.collapseDelay))
            guard !Task.isCancelled, notch.isHovering == h else { return }
            expandedForHover = h
            if h { store.quotaCardOpened(refreshGemini: showsGeminiQuota) }
            settle()
        }
    }

    func checkTopEdge() {
        guard !hasNotch, !expandedForHover else { return }
        guard let s = screen else { return }
        let p = NSEvent.mouseLocation
        guard s.frame.contains(p), p.y >= s.frame.maxY - 3, abs(p.x - s.frame.midX) < 90 else { return }
        expandedForHover = true
        store.quotaCardOpened(refreshGemini: showsGeminiQuota)
        settle()
        // 浮出后若鼠标没移到卡片上，1.5 秒后按悬停状态收回
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.5))
            if !notch.isHovering { expandedForHover = false; settle() }
        }
    }
}

struct ExpandedRoot: View {
    @ObservedObject var store: Store
    @ObservedObject var ui: UIState
    @ObservedObject var cfg: ConfigStore
    @ObservedObject var reviews: MCPReviewWindow
    var body: some View {

        VStack(spacing: 6) {
            if reviews.pendingCount > 0 {
                Button { reviews.showPending() } label: {
                    Label("\(reviews.pendingCount) 项项目变更待处理", systemImage: "doc.badge.ellipsis")
                }
                .buttonStyle(.bordered)
            }
            ExpandedView(store: store, cfg: cfg, floatingRowOnly: ui.rowOnly)
        }
    }
}

#if DEBUG
let fixtureEnv = ProcessInfo.processInfo.environment
if fixtureEnv["COLLAB_MCP_TEST_DECISION"] != nil || fixtureEnv["COLLAB_MCP_TEST_DESKTOP"] != nil {
    do {
        if let operation = fixtureEnv["COLLAB_MCP_TEST_DESKTOP"] {
            try runDesktopFixture(operation, directory: fixtureEnv["COLLAB_MCP_TEST_DIRECTORY"])
        } else {
            try runReviewFixture()
        }
        exit(0)
    } catch {
        FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
        exit(1)
    }
}
#endif

MainActor.assumeIsolated {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)          // 不在程序坞显示
    let delegate = AppDelegate()
    app.delegate = delegate
    withExtendedLifetime(delegate) { app.run() }
}
