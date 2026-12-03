import AppKit
import Carbon
import Combine
import DynamicNotchKit
import SwiftUI

struct FloatingPlacement: Equatable {
    let number: NSNumber?
    let frame: NSRect

    init(_ screen: NSScreen) {
        number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
        frame = screen.frame
    }

    func cardFrame(size: NSSize, fraction: Double) -> NSRect {
        let width = ceil(size.width)
        let height = max(1, ceil(size.height * fraction))
        return NSRect(x: frame.midX - width / 2, y: frame.maxY - height, width: width, height: height)
    }
}

@MainActor final class FloatingIsland {
    private struct MouseSample {
        let point: NSPoint
        let hit: FloatingInteraction.Hit
        let cardFrame: NSRect?
    }

    private let store: Store
    private let cfg: ConfigStore
    private let reviews: MCPReviewWindow
    private let onExpand: () -> Void
    private let debug = ProcessInfo.processInfo.environment["COLLAB_DEBUG"] == "1"
    private var placement: FloatingPlacement?
    private var activity = Store.TaskActivity()
    private var pendingReview = false
    private var hasFlight = false
    private var card: FloatingPanel?
    private let menuBar = FloatingMenuBar()
    private var menuRow: NSRect?
    private var monitors: [Any] = []
    private var observers = Set<AnyCancellable>()
    private var menuEvents: EventHandlerRef?
    private var menuBarIsHidden = false
    private var trackingMenu = false
    private var screenRecheck: Task<Void, Never>?
    private var interaction = FloatingInteraction()
    private var completion = FloatingCompletion()
    private var tick: (deadline: TimeInterval, task: Task<Void, Never>)?
    private var collapseStartedAt: TimeInterval?
    private lazy var frontWindow = FloatingFrontWindowObserver { [weak self] in self?.screenContextChanged() }

    private var hasIndicator: Bool { activity.showsIndicator || pendingReview || hasFlight }

    init(store: Store, cfg: ConfigStore, reviews: MCPReviewWindow, onExpand: @escaping () -> Void) {
        self.store = store
        self.cfg = cfg
        self.reviews = reviews
        self.onExpand = onExpand
    }

    func show(on screen: NSScreen) {
        let next = FloatingPlacement(screen)
        if placement != next {
            resetCard(reason: "display")
            completion.reset(to: activity.tasks)
            menuBar.hide()
            menuRow = nil
            placement = next
            refreshIndicatorContent()
            log("screen=\(next.number?.stringValue ?? "?") frame=\(NSStringFromRect(next.frame))")
        }
        if observers.isEmpty { installObservers() }
        screenContextChanged()
    }

    func deactivate() {
        guard placement != nil else { return }
        placement = nil
        resetCard(reason: "deactivate")
        completion.reset(to: activity.tasks)
        screenRecheck?.cancel()
        screenRecheck = nil
        menuRow = nil
        menuBar.hide()
        menuBar.setContent(nil)
        observers.removeAll()
        if let menuEvents { RemoveEventHandler(menuEvents) }
        menuEvents = nil
        menuBarIsHidden = false
        frontWindow.stop()
        monitors.forEach { NSEvent.removeMonitor($0) }
        monitors.removeAll()
        log("deactivated")
    }

    private func resetCard(reason: String) {
        tick?.task.cancel()
        tick = nil
        if card != nil { log("window closed reason=\(reason)") }
        interaction.resetCard()
        trackingMenu = false
        collapseStartedAt = nil
        closeCard()
    }

    func setActivity(_ activity: Store.TaskActivity, pendingReview: Bool, hasFlight: Bool) {
        let previous = self.activity
        let wasVisible = hasIndicator
        let reviewChanged = self.pendingReview != pendingReview
        self.activity = activity
        self.pendingReview = pendingReview
        self.hasFlight = hasFlight
        guard placement != nil else { return }
        if previous.tasks != activity.tasks {
            completion.observe(activity.tasks, at: ProcessInfo.processInfo.systemUptime)
        }
        if reviewChanged || wasVisible != hasIndicator { refreshIndicatorContent() }
        if !wasVisible && hasIndicator {
            screenContextChanged()
        } else {
            if !hasIndicator { frontWindow.stop() }
            drive()
        }
    }

    private func refreshIndicatorContent() {
        guard hasIndicator else { menuBar.setContent(nil); return }
        menuBar.setContent(FloatingMenuIndicator(store: store, cfg: cfg, pendingReview: pendingReview))
    }

    private func installObservers() {
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didActivateApplicationNotification, NSWorkspace.didHideApplicationNotification,
                     NSWorkspace.didUnhideApplicationNotification] {
            workspace.publisher(for: name).receive(on: RunLoop.main)
                .sink { [weak self] _ in self?.screenContextChanged() }.store(in: &observers)
        }
        workspace.publisher(for: NSWorkspace.activeSpaceDidChangeNotification).receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.activeSpaceChanged() }.store(in: &observers)
        workspace.publisher(for: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification).receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.drive() }.store(in: &observers)
        NotificationCenter.default.publisher(for: NSMenu.didBeginTrackingNotification)
            .sink { [weak self] _ in self?.cardMenuTracking(true) }.store(in: &observers)
        NotificationCenter.default.publisher(for: NSMenu.didEndTrackingNotification)
            .sink { [weak self] _ in self?.cardMenuTracking(false) }.store(in: &observers)
        NSApp.publisher(for: \.currentSystemPresentationOptions, options: [.new])
            .removeDuplicates().receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.screenContextChanged() }.store(in: &observers)
        installMenuBarEvents()
        installMonitors()
    }

    private func cardMenuTracking(_ tracking: Bool) {
        guard card != nil else { return }
        trackingMenu = tracking
        if !tracking { drive() }
    }

    private func installMenuBarEvents() {
        // 系统会向后台进程发送前台菜单栏收放事件，包括自动隐藏。
        let events = [kEventMenuBarShown, kEventMenuBarHidden].map {
            EventTypeSpec(eventClass: OSType(kEventClassMenu), eventKind: UInt32($0))
        }
        InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
            guard let event, let context else { return OSStatus(eventNotHandledErr) }
            let target = Unmanaged<FloatingIsland>.fromOpaque(context).takeUnretainedValue()
            let hidden = GetEventKind(event) == UInt32(kEventMenuBarHidden)
            DispatchQueue.main.async { [weak target] in target?.menuBarVisibilityChanged(hidden: hidden) }
            return OSStatus(eventNotHandledErr)
        }, events.count, events, Unmanaged.passUnretained(self).toOpaque(), &menuEvents)
    }

    private func menuBarVisibilityChanged(hidden: Bool) {
        guard placement != nil else { return }
        menuBarIsHidden = hidden
        if hidden {
            menuRow = nil
            drive()
        } else {
            screenContextChanged()
        }
    }

    private func activeSpaceChanged() {
        guard placement != nil else { return }
        resetCard(reason: "space")
        menuBar.hide()
        menuRow = nil
        menuBarIsHidden = false
        drive()
        recheckScreenAfterTransition()
    }

    private func screenContextChanged() {
        guard placement != nil, hasIndicator || menuBar.hasPanel else { return }
        readScreenContext()
        recheckScreenAfterTransition()
    }

    private func readScreenContext() {
        guard let placement else { return }
        if hasIndicator { frontWindow.trackFrontApp() }
        if menuBarIsHidden {
            menuRow = nil
        } else {
            let screen = NSScreen.screens.first { FloatingPlacement($0) == placement }
            menuRow = screen.flatMap(FloatingScreenContext.menuRow(for:))
        }
        drive()
    }

    private func recheckScreenAfterTransition() {
        // Space 和窗口通知可能比 WindowServer 的最终位置早，只补测一次。
        screenRecheck?.cancel()
        screenRecheck = nil
        guard hasIndicator || menuBar.hasPanel else { return }
        screenRecheck = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled, let self else { return }
            self.screenRecheck = nil
            self.readScreenContext()
        }
    }

    private func installMonitors() {
        let events: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
        let global = NSEvent.addGlobalMonitorForEvents(matching: events) { [weak self] _ in
            MainActor.assumeIsolated { self?.drive(pointerMoved: true) }
        }
        let local = NSEvent.addLocalMonitorForEvents(matching: events) { [weak self] event in
            self?.drive(pointerMoved: true)
            return event
        }
        // 无辅助功能权限时，鼠标操作窗口之后也重新核对一次前台窗口。
        let buttons: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown,
                                              .leftMouseUp, .rightMouseUp, .otherMouseUp]
        let globalButtons = NSEvent.addGlobalMonitorForEvents(matching: buttons) { [weak self] event in
            MainActor.assumeIsolated { self?.mouseButtonChanged(event) }
        }
        let localButtons = NSEvent.addLocalMonitorForEvents(matching: buttons) { [weak self] event in
            self?.mouseButtonChanged(event)
            return event
        }
        monitors = [global, local, globalButtons, localButtons].compactMap { $0 }
        log("mouse monitors global=\(global != nil) local=\(local != nil)")
    }

    private func mouseButtonChanged(_ event: NSEvent) {
        interaction.mouseButtonChanged(at: ProcessInfo.processInfo.systemUptime)
        guard hasIndicator || menuBar.hasPanel else { drive(); return }
        switch event.type {
        case .leftMouseUp, .rightMouseUp, .otherMouseUp:
            screenContextChanged()
        default:
            drive()
        }
    }

    private func drive(pointerMoved: Bool = false) {
        guard let placement else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let point = NSEvent.mouseLocation
        var hit = FloatingInteraction.Hit.sample(at: point, screen: placement.frame, card: card?.frame)
        // 右键菜单可能延伸到卡片之外，菜单关闭后再判断离开。
        if trackingMenu { hit.card = true }
        let sample = MouseSample(point: point, hit: hit, cardFrame: card?.frame)
        let previous = interaction
        let notice = completion.takeNotice(at: now)
        if notice { log("show request=completion", sample: sample) }
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        interaction.update(at: now, hit: sample.hit, pointerMoved: pointerMoved,
                           buttonsPressed: NSEvent.pressedMouseButtons != 0, showsCompletion: notice, reduceMotion: reduceMotion)
        if previous.leftAt == nil, interaction.leftAt != nil {
            log("leave", sample: sample)
        }

        if interaction.phase == .closing && previous.phase != .closing ||
            interaction.phase == .hidden && previous.phase != .hidden && previous.phase != .closing {
            collapseStartedAt = now
            log("collapse animation start leaveToStartMs=\(elapsed(since: interaction.leftAt, at: now)) reduced=\(reduceMotion)", sample: sample)
        } else if previous.phase == .closing && interaction.phase != .closing && interaction.phase != .hidden {
            collapseStartedAt = nil
            log("collapse reversed", sample: sample)
        } else if previous.leftAt != nil && interaction.leftAt == nil && previous.phase != .closing {
            log("leave grace cancelled", sample: sample)
        }

        if interaction.phase == .hidden {
            if card != nil {
                closeCard()
                let closedAt = ProcessInfo.processInfo.systemUptime
                log("window closed leaveToCloseMs=\(elapsed(since: interaction.leftAt, at: closedAt)) startToCloseMs=\(elapsed(since: collapseStartedAt, at: closedAt))", sample: sample)
                collapseStartedAt = nil
            }
        } else if let card {
            layout(card, on: placement)
        } else {
            if !notice {
                log("expand after dwell", sample: sample)
            }
            openCard(on: placement, sample: sample)
        }

        let updatedAt = ProcessInfo.processInfo.systemUptime
        let menuWake = menuBar.update(at: updatedAt, row: menuRow, visibleCardHeight: card?.frame.height ?? 0, reduced: reduceMotion)
        scheduleTick(after: updatedAt, menuWake: menuWake)
    }

    private func scheduleTick(after now: TimeInterval, menuWake: TimeInterval?) {
        guard let next = [interaction.nextWake(after: now), completion.deadline, menuWake].compactMap({ $0 }).min() else {
            tick?.task.cancel()
            tick = nil
            return
        }
        // 高频鼠标事件复用已经排好的唤醒，避免每个事件都取消或新建计时器。
        if let tick, tick.deadline <= next { return }
        tick?.task.cancel()
        tick = (next, Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(max(0, next - ProcessInfo.processInfo.systemUptime)))
            guard !Task.isCancelled, let self else { return }
            self.tick = nil
            self.drive()
        })
    }

    private func openCard(on placement: FloatingPlacement, sample: MouseSample) {
        let panel = FloatingPanel()
        let root = ExpandedRoot(store: store, cfg: cfg, reviews: reviews, followsReduceMotion: true)
        let view = FloatingCard(content: root, squareTop: true)
            .onGeometryChange(for: CGSize.self, of: \.size) { [weak self, weak panel] size in
                // 布局回调结束后再调整窗口，并防止已关闭面板的回调影响新面板。
                DispatchQueue.main.async {
                    guard let self, let panel, self.card === panel, let placement = self.placement,
                          panel.cardSize != size, size.width > 0, size.height > 0 else { return }
                    panel.setCardSize(size)
                    self.layout(panel, on: placement)
                    self.drive()
                }
            }
        panel.setCardView(view)
        card = panel
        panel.onPointerBoundary = { [weak self, weak panel] in
            guard let self, let panel, self.card === panel else { return }
            self.drive()
        }
        layout(panel, on: placement)
        panel.orderFrontRegardless()
        log("window opened frame=\(NSStringFromRect(panel.frame))", sample: sample)
        onExpand()
    }

    private func layout(_ panel: FloatingPanel, on placement: FloatingPlacement) {
        let frame = placement.cardFrame(size: panel.cardSize, fraction: interaction.fraction)
        if panel.frame != frame { panel.setFrame(frame, display: true) }
    }

    private func closeCard() {
        let previous = card
        card = nil
        previous?.close()
    }

    private func elapsed(since start: TimeInterval?, at now: TimeInterval) -> String {
        start.map { String(format: "%.0f", (now - $0) * 1000) } ?? "n/a"
    }

    private func log(_ message: @autoclosure () -> String, sample: MouseSample? = nil) {
        guard debug else { return }
        let details = sample.map {
            " mouse=\(NSStringFromPoint($0.point)) top2pt=\($0.hit.trigger) insideCard=\($0.hit.card) card=\($0.cardFrame.map(NSStringFromRect) ?? "none")"
        } ?? ""
        NSLog("[CollabIsland floating] %@%@", message(), details)
    }
}

private final class FloatingPanel: NSPanel {
    private let hosting = CardHostingView(rootView: AnyView(EmptyView()))
    private let viewport = CardViewport()
    private(set) var cardSize = NSSize.zero
    var onPointerBoundary: (() -> Void)? {
        get { viewport.onPointerBoundary }
        set { viewport.onPointerBoundary = newValue }
    }

    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        isReleasedWhenClosed = false
        isOpaque = false
        isMovable = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = false
        animationBehavior = .none
        acceptsMouseMovedEvents = true
        level = .screenSaver
        collectionBehavior = [.canJoinAllSpaces, .transient, .ignoresCycle, .fullScreenAuxiliary, .canJoinAllApplications]
        appearance = NSAppearance(named: .darkAqua)

        // 宿主保持完整尺寸、贴裁切容器底边。窗口高度缩小时，卡片整体向顶边滑出。
        viewport.clipsToBounds = true
        hosting.safeAreaRegions = []
        hosting.autoresizingMask = []
        hosting.sizingOptions = [.intrinsicContentSize]
        viewport.addSubview(hosting)
        contentView = viewport
    }

    func setCardView(_ view: some View) {
        hosting.rootView = AnyView(view)
        setCardSize(hosting.fittingSize)
    }

    func setCardSize(_ size: NSSize) {
        cardSize = size
        // 像素取整的余量放在两侧与底边，完整展开时黑底始终到达窗口顶边。
        hosting.frame = NSRect(x: (ceil(size.width) - size.width) / 2, y: ceil(size.height) - size.height,
                               width: size.width, height: size.height)
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    private final class CardHostingView: NSHostingView<AnyView> {
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    }

    private final class CardViewport: NSView {
        var onPointerBoundary: (() -> Void)?
        private var tracker: NSTrackingArea?

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            guard tracker == nil else { return }
            let tracker = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways,
                                                               .inVisibleRect, .enabledDuringMouseDrag],
                                         owner: self, userInfo: nil)
            addTrackingArea(tracker)
            self.tracker = tracker
        }

        override func mouseEntered(with event: NSEvent) { notifyBoundary() }
        override func mouseExited(with event: NSEvent) { notifyBoundary() }

        private func notifyBoundary() {
            DispatchQueue.main.async { [weak self] in self?.onPointerBoundary?() }
        }
    }
}
