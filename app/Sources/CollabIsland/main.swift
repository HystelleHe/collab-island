// 协同岛（原生版）—— 基于 DynamicNotchKit（MIT）的刘海组件。
// 刘海屏：平时在刘海左右显示 logo（compact），悬停展开卡片。
// 无刘海屏：有活动时显示贴顶黑岛，屏顶中央短暂停留后展开。
import AppKit
import SwiftUI
import Combine
import DynamicNotchKit

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate {
    private struct DisplayTarget: Equatable {
        let number: NSNumber?
        let frame: NSRect
        let hasNotch: Bool

        init(_ screen: NSScreen) {
            number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
            frame = screen.frame
            hasNotch = screen.safeAreaInsets.top > 0
        }
    }

    let store = Store()
    let reviews = MCPReviewWindow()
    let cfg = ConfigStore()
    lazy var settings = SettingsWindowController(cfg: cfg, store: store)
    private lazy var floating = FloatingIsland(store: store, cfg: cfg, reviews: reviews) { [weak self] in
        self?.refreshCardQuota()
    }
    private var notch: DynamicNotch<AnyView, AnyView, AnyView>!
    private var bag = Set<AnyCancellable>()
    private var hoverTask: Task<Void, Never>?
    private var expandedForHover = false
    private var displayTarget: DisplayTarget?

    private static let expandDelay = 0.30, collapseDelay = 0.35  // 刘海屏的原有悬停延时。

    override init() {
        super.init()
        store.hubProvider = { [weak cfg] in cfg?.hubId }
        store.canonical = { [weak cfg] id in cfg?.canonical(id) ?? id }
    }

    func applicationDidFinishLaunching(_ n: Notification) {
        let store = store, cfg = cfg, reviews = reviews
        AppActions.openSettings = { [weak self] in self?.settings.show() }
        AppActions.runDemo = { DemoRunner.run(paths: store.paths) }
        AppActions.openReviews = { [weak self] in self?.reviews.show() }
        // App 统一决定显示器和悬停收回，避免框架另行搬移面板或延迟隐藏。
        notch = DynamicNotch(hoverBehavior: [], style: .notch, automaticallyRepositionsOnScreenChanges: false) {
            AnyView(ExpandedRoot(store: store, cfg: cfg, reviews: reviews))
        } compactLeading: {
            AnyView(SideView(store: store, cfg: cfg, leading: true))
        } compactTrailing: {
            AnyView(SideView(store: store, cfg: cfg, leading: false))
        }
        notch.transitionConfiguration.skipIntermediateHides = true   // 收起/展开直接变形，不先消失再出现

        notch.$isHovering.removeDuplicates().sink { [weak self] h in self?.hoverChanged(h) }.store(in: &bag)
        Publishers.CombineLatest3(
            store.$taskActivity,
            reviews.$pendingCount.map { $0 > 0 }.removeDuplicates(),
            store.$flights.map { !$0.isEmpty }.removeDuplicates()
        ).sink { [weak self] activity, pending, hasFlight in
            self?.floating.setActivity(activity, pendingReview: pending, hasFlight: hasFlight)
        }.store(in: &bag)
        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .handleEvents(receiveOutput: { [weak self] _ in self?.refreshFloatingDisplay() })
            .debounce(for: .seconds(0.6), scheduler: RunLoop.main)
            .sink { [weak self] _ in self?.settle() }.store(in: &bag)
        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)
            .sink { [weak self] _ in self?.store.reload(); self?.settle() }.store(in: &bag)

        #if DEBUG
        if ProcessInfo.processInfo.environment["COLLAB_SETTINGS_RENDER"] != nil { DispatchQueue.main.async { self.settings.show() } }
        #endif
        _ = settings.integrator.desktop  // 启动时安装 helper，并恢复待生效的 Claude 配置操作
        cfg.$config.dropFirst().sink { [weak self] _ in
            DispatchQueue.main.async { self?.store.recompute() }
        }.store(in: &bag)
        store.start()
        store.startQuotaRefresh()
        reviews.start()
        settle()
    }

    /// 已经在运行时再次双击 App（或从启动台打开）→ 打开设置窗口
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        settings.show(); return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        hoverTask?.cancel()
        floating.deactivate()
    }

    /// 刘海屏优先，否则用系统主显示器。设置窗口获得焦点时，面板仍留在原屏。
    private var screen: NSScreen? {
        let screens = NSScreen.screens
        return screens.first(where: { $0.safeAreaInsets.top > 0 }) ?? screens.first
    }
    private func refreshCardQuota() {
        let showsGeminiQuota = cfg.enabled.contains { Presets.find($0.id)?.quotaKey == "gemini" }
        store.quotaCardOpened(refreshGemini: showsGeminiQuota)
    }

    private func refreshFloatingDisplay() {
        // 外接屏窗口即时移走，避免旧窗口或计时器在显示器稳定前继续运行。
        guard displayTarget?.hasNotch == false else { return }
        if let screen, screen.safeAreaInsets.top == 0 { floating.show(on: screen) }
        else { floating.deactivate() }
    }

    private func settle() {
        let screen = self.screen
        let target = screen.map(DisplayTarget.init)
        if displayTarget != target {
            displayTarget = target
            cancelHoverTask()
            expandedForHover = false
        }
        if let screen, target?.hasNotch == false {
            floating.show(on: screen)
        } else {
            floating.deactivate()
        }
        Task { @MainActor in
            guard displayTarget == target else { return }
            guard let screen, target?.hasNotch == true else { await notch.hide(); return }
            if expandedForHover { await notch.expand(on: screen) } else { await notch.compact(on: screen) }
        }
    }

    private func cancelHoverTask() {
        hoverTask?.cancel()
        hoverTask = nil
    }

    private func hoverChanged(_ wantsExpanded: Bool) {
        guard let screen, let target = displayTarget, target.hasNotch, target == DisplayTarget(screen) else { return }
        if wantsExpanded == expandedForHover {
            cancelHoverTask()
            return
        }

        // 区域内移动不重置停留时间，回到原状态才取消计时。
        guard hoverTask == nil else { return }
        let delay = wantsExpanded ? Self.expandDelay : Self.collapseDelay
        hoverTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            hoverTask = nil
            guard let screen = self.screen, target == DisplayTarget(screen) else { return }
            guard notch.isHovering == wantsExpanded else { return }
            expandedForHover = wantsExpanded
            if wantsExpanded { refreshCardQuota() }
            settle()
        }
    }

    #if DEBUG
    fileprivate func renderPreview(to path: String) {
        let env = ProcessInfo.processInfo.environment
        let style = env["COLLAB_RENDER_STYLE"]
        let light = style == "floating" || (style == "indicator" && env["COLLAB_RENDER_MENU_BAR"] != "dark")
        let content: AnyView
        if style == "indicator" {
            content = AnyView(indicatorPreview(mode: env["COLLAB_RENDER_STATUS"])
                .frame(width: 420, height: 24)
                .background(light ? Color(white: 0.9) : Color(white: 0.16)))
        } else if style == "floating" {
            store.reload()
            content = AnyView(FloatingCard(content: ExpandedRoot(store: store, cfg: cfg, reviews: reviews), squareTop: true)
                .padding([.horizontal, .bottom], 20)
                .background(Color(white: 0.9)))
        } else {
            store.reload()
            content = AnyView(ExpandedView(store: store, cfg: cfg).padding(15).background(.black))
        }
        let renderer = ImageRenderer(content: content.environment(\.colorScheme, light ? .light : .dark))
        renderer.scale = 2
        var image: CGImage?
        if let appearance = NSAppearance(named: light ? .aqua : .darkAqua) {
            appearance.performAsCurrentDrawingAppearance { image = renderer.cgImage }
        } else {
            image = renderer.cgImage
        }
        guard let image,
              let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
            fputs("无法渲染预览 PNG\n", stderr)
            exit(1)
        }
        do {
            try png.write(to: URL(fileURLWithPath: path))
        } catch {
            fputs("无法写入预览 PNG：\(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }
    private func indicatorPreview(mode: String?) -> FloatingMenuIndicator {
        let sample = Store()
        let ids = cfg.enabled.map(\.id)
        var states: [String: NodeState] = [:]
        if mode != "review", let first = ids.first {
            states[first] = mode == "live" ? .working(review: false) : .error
        }
        if mode == "live", let hub = cfg.hubId, let worker = ids.first(where: { $0 != hub }) {
            states[worker] = .working(review: false)
            states[hub] = .wait
            sample.waitingOn = [worker]
        }
        if mode != "review" && mode != "error" && mode != "live" {
            // 补足七个 agent，预览两侧布局和溢出计数。
            let extras = (1...7).map { "demo-agent-\($0)" }.filter { cfg.agent($0) == nil }
                .prefix(max(0, 7 - ids.count))
            sample.seenAgents = Array(extras)
            for id in extras { states[id] = .working(review: false) }
        }
        sample.states = states
        return FloatingMenuIndicator(store: sample, cfg: cfg, pendingReview: mode != "error" && mode != "live")
    }
    #endif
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
// 导出 SwiftUI 预览时跳过窗口事件循环，未接显示器也能验收配色。
if let path = fixtureEnv["COLLAB_RENDER"] {
    MainActor.assumeIsolated { AppDelegate().renderPreview(to: path) }
    exit(0)
}
#endif

MainActor.assumeIsolated {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)          // 不在程序坞显示
    let delegate = AppDelegate()
    app.delegate = delegate
    withExtendedLifetime(delegate) { app.run() }
}
