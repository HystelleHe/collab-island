// 协同岛（原生版）—— 基于 DynamicNotchKit（MIT）的刘海组件。
// 刘海屏：平时在刘海左右显示 logo（compact），悬停展开卡片。
// 无刘海屏：空闲时隐藏，有任务时显示 logo，在屏顶中央或卡片上短暂停留后展开。
import AppKit
import SwiftUI
import Combine
import DynamicNotchKit

@MainActor final class UIState: ObservableObject {
    @Published var rowOnly = false
}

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
    let ui = UIState()
    let reviews = MCPReviewWindow()
    let cfg = ConfigStore()
    lazy var settings = SettingsWindowController(cfg: cfg, store: store)
    var notch: DynamicNotch<AnyView, AnyView, AnyView>!
    var bag = Set<AnyCancellable>()
    var hoverTask: Task<Void, Never>?
    var edgeMonitors: [Any] = []
    var expandedForHover = false
    private var displayTarget: DisplayTarget?

    static let expandDelay = 0.30, collapseDelay = 0.35     // 悬停后延迟展开，离开后延迟收起。
    static let floatingCollapseDelay = 0.50
    static let edgeHalfWidth: CGFloat = 160, minimumEdgeHeight: CGFloat = 24

    override init() {
        super.init()
        store.hubProvider = { [weak cfg] in cfg?.hubId }
        store.canonical = { [weak cfg] id in cfg?.canonical(id) ?? id }
    }

    func applicationDidFinishLaunching(_ n: Notification) {
        let store = store, ui = ui, cfg = cfg, reviews = reviews
        AppActions.openSettings = { [weak self] in self?.settings.show() }
        AppActions.runDemo = { DemoRunner.run(paths: store.paths) }
        AppActions.openReviews = { [weak self] in self?.reviews.show() }
        // App 统一决定显示器和悬停收回，避免框架另行搬移面板或延迟隐藏。
        notch = DynamicNotch(hoverBehavior: [], style: .auto, automaticallyRepositionsOnScreenChanges: false) {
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
            .sink { [weak self] _ in self?.settle() }.store(in: &bag)
        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)
            .sink { [weak self] _ in self?.store.reload(); self?.settle() }.store(in: &bag)

        // 全局监听收到其他 App 的事件，本地监听补上当前 App 自己收到的事件。
        if let global = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved], handler: { [weak self] _ in
            MainActor.assumeIsolated { self?.checkTopEdge() }
        }) {
            edgeMonitors.append(global)
        }
        if let local = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved], handler: { [weak self] event in
            self?.checkTopEdge()
            return event
        }) {
            edgeMonitors.append(local)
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

    func applicationWillTerminate(_ notification: Notification) {
        hoverTask?.cancel()
        edgeMonitors.forEach { NSEvent.removeMonitor($0) }
    }

    /// 刘海屏优先，否则用系统主显示器。设置窗口获得焦点时，面板仍留在原屏。
    var screen: NSScreen? {
        let screens = NSScreen.screens
        return screens.first(where: { $0.safeAreaInsets.top > 0 }) ?? screens.first
    }
    var showsGeminiQuota: Bool { cfg.enabled.contains { Presets.find($0.id)?.quotaKey == "gemini" } }

    /// 根据"是否悬停 / 是否有任务 / 屏幕类型"决定该处于哪个状态
    func settle() {
        Task { @MainActor in
            let screen = self.screen
            let target = screen.map(DisplayTarget.init)
            let displayChanged = displayTarget != target
            if displayChanged {
                displayTarget = target
                cancelHoverTask()
                expandedForHover = false
            }
            guard let screen, let target else { await notch.hide(); return }
            if target.hasNotch {
                ui.rowOnly = false
                if expandedForHover { await notch.expand(on: screen) } else { await notch.compact(on: screen) }
            } else {
                if expandedForHover || store.isLive || reviews.pendingCount > 0 || (!displayChanged && notch.isHovering) {
                    ui.rowOnly = !expandedForHover
                    await notch.expand(on: screen)
                } else {
                    await notch.hide()
                }
                checkTopEdge()
            }
        }
    }

    private func cancelHoverTask() {
        hoverTask?.cancel()
        hoverTask = nil
    }

    private func hoverChanged(_ cardHovered: Bool) {
        updateHoverIntent(cardHovered: cardHovered)
        // 任务可能在指针停留于 logo 行时结束，等指针离开后再隐藏。
        if !cardHovered, displayTarget?.hasNotch == false, !expandedForHover, !store.isLive, reviews.pendingCount == 0 {
            settle()
        }
    }

    private func updateHoverIntent(cardHovered: Bool) {
        guard let screen, let target = displayTarget, target == DisplayTarget(screen) else { return }
        let wantsExpanded = cardHovered || (!target.hasNotch && isInTopEdge(of: screen))
        if wantsExpanded == expandedForHover {
            cancelHoverTask()
            return
        }

        // 区域内移动不重置停留时间，回到原状态才取消计时。
        guard hoverTask == nil else { return }
        let delay = wantsExpanded ? Self.expandDelay : (target.hasNotch ? Self.collapseDelay : Self.floatingCollapseDelay)
        hoverTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            hoverTask = nil
            guard let screen = self.screen, target == DisplayTarget(screen) else { return }
            let stillWantsExpanded = notch.isHovering || (!target.hasNotch && isInTopEdge(of: screen))
            guard stillWantsExpanded == wantsExpanded else { return }
            expandedForHover = wantsExpanded
            if wantsExpanded { store.quotaCardOpened(refreshGemini: showsGeminiQuota) }
            settle()
        }
    }

    private func checkTopEdge() {
        guard displayTarget?.hasNotch == false else { return }
        updateHoverIntent(cardHovered: notch.isHovering)
    }

    private func isInTopEdge(of screen: NSScreen) -> Bool {
        let frame = screen.frame
        let point = NSEvent.mouseLocation
        // 菜单栏自动隐藏时仍保留最小触发高度。坐标使用 AppKit 的逻辑点。
        let height = max(Self.minimumEdgeHeight, frame.maxY - screen.visibleFrame.maxY)
        return point.x >= frame.minX && point.x < frame.maxX && abs(point.x - frame.midX) <= Self.edgeHalfWidth
            && point.y > frame.minY && point.y <= frame.maxY && point.y >= frame.maxY - height
    }

    #if DEBUG
    fileprivate func renderCard(to path: String) {
        let floating = ProcessInfo.processInfo.environment["COLLAB_RENDER_STYLE"] == "floating"
        store.reload()
        let content: AnyView
        if floating {
            let preview = DynamicNotch(style: .floating, automaticallyRepositionsOnScreenChanges: false) { [self] in
                ExpandedRoot(store: store, ui: ui, cfg: cfg, reviews: reviews)
            }
            content = AnyView(preview.floatingPreview.padding(20).background(Color(nsColor: .windowBackgroundColor))
                .environment(\.colorScheme, .light))
        } else {
            content = AnyView(ExpandedView(store: store, cfg: cfg).padding(15).background(.black).environment(\.colorScheme, .dark))
        }
        let renderer = ImageRenderer(content: content)
        renderer.scale = 2
        var image: CGImage?
        if let appearance = NSAppearance(named: floating ? .aqua : .darkAqua) {
            appearance.performAsCurrentDrawingAppearance { image = renderer.cgImage }
        } else {
            image = renderer.cgImage
        }
        guard let image,
              let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
            fputs("无法渲染卡片 PNG\n", stderr)
            exit(1)
        }
        do {
            try png.write(to: URL(fileURLWithPath: path))
        } catch {
            fputs("无法写入卡片 PNG：\(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }
    #endif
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
// 导出 SwiftUI 预览时跳过窗口事件循环，未接显示器也能验收配色。
if let path = fixtureEnv["COLLAB_RENDER"] {
    MainActor.assumeIsolated { AppDelegate().renderCard(to: path) }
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
