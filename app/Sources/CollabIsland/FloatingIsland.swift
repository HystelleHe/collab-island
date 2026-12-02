import AppKit
import DynamicNotchKit
import SwiftUI

enum FloatingStatus: String {
    case live, error, review

    init?(running: Bool, error: Bool, pendingReview: Bool) {
        // 同时发生时优先提示故障，其次是待审批。
        if error { self = .error }
        else if pendingReview { self = .review }
        else if running { self = .live }
        else { return nil }
    }
}

struct FloatingIndicator: View {
    nonisolated static let size = NSSize(width: 120, height: 6)
    let status: FloatingStatus
    var animated = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dimmed = false

    private var breathes: Bool { animated && status == .live && !reduceMotion }

    private var color: Color {
        switch status {
        case .live: Color(red: 0.34, green: 0.57, blue: 0.82)
        case .error: Palette.err
        case .review: Palette.warn
        }
    }

    var body: some View {
        Capsule().fill(color)
            .overlay { Capsule().strokeBorder(.black.opacity(0.2), lineWidth: 0.5) }
            .opacity(breathes && dimmed ? 0.58 : 0.95)
            .frame(width: Self.size.width, height: Self.size.height)
            .task(id: breathes) {
                if breathes {
                    withAnimation(.easeInOut(duration: 1.4).repeatForever(autoreverses: true)) { dimmed = true }
                } else {
                    dimmed = false
                }
            }
    }
}

struct FloatingPlacement: Equatable {
    let number: NSNumber?
    let frame: NSRect
    let menuBottom: CGFloat
    private static let triggerHalfWidth: CGFloat = 160
    private static let triggerHeight: CGFloat = 30
    private static let instantHeight: CGFloat = 2
    private static let margin: CGFloat = 8

    var indicatorFrame: NSRect {
        let size = FloatingIndicator.size
        // 外接屏没有刘海，指示条直接贴屏幕最上沿（点击可穿透，不影响菜单栏）。
        return NSRect(x: frame.midX - size.width / 2, y: frame.maxY - size.height,
                      width: size.width, height: size.height)
    }

    func cardFrame(size: NSSize) -> NSRect {
        let width = ceil(size.width), height = ceil(size.height)
        return NSRect(x: frame.midX - width / 2, y: frame.maxY - height, width: width, height: height)
    }

    struct Hit {
        var trigger = false
        var instant = false
        var card = false
        var keepsCardOpen: Bool { trigger || card }
    }

    func hit(at point: NSPoint, cardFrame: NSRect?, nearIndicator: Bool) -> Hit {
        // AppKit 使用全局坐标，先排除其他屏幕，再计算触发区和卡片。
        guard NSMouseInRect(point, frame, false) else { return Hit() }
        let centered = abs(point.x - frame.midX) <= Self.triggerHalfWidth
        let depth = frame.maxY - point.y
        let nearStrip = nearIndicator && NSMouseInRect(point, indicatorFrame.insetBy(dx: -Self.margin, dy: -Self.margin), false)
        let insideCard = cardFrame.map { NSMouseInRect(point, $0.insetBy(dx: -Self.margin, dy: -Self.margin), false) } ?? false
        return Hit(trigger: (centered && depth <= Self.triggerHeight) || nearStrip,
                   instant: centered && depth <= Self.instantHeight, card: insideCard)
    }
}

extension FloatingPlacement {
    init(_ screen: NSScreen) {
        self.init(number: screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
                  frame: screen.frame, menuBottom: screen.visibleFrame.maxY)
    }
}

@MainActor final class FloatingIsland {
    private enum Transition: String {
        case expand, collapse
        var delay: Duration { self == .expand ? .milliseconds(120) : .milliseconds(350) }
    }

    private struct MouseSample {
        let point: NSPoint
        let hit: FloatingPlacement.Hit
        let cardFrame: NSRect?
    }

    private let content: () -> ExpandedRoot
    private let onExpand: () -> Void
    private let debug = ProcessInfo.processInfo.environment["COLLAB_DEBUG"] == "1"
    private var placement: FloatingPlacement?
    private var status: FloatingStatus?
    private var indicator: FloatingPanel?
    private var card: FloatingPanel?
    private var monitors: [Any] = []
    private var pending: Transition?
    private var timer: Task<Void, Never>?
    private var watchTask: Task<Void, Never>?

    init(content: @escaping () -> ExpandedRoot, onExpand: @escaping () -> Void) {
        self.content = content
        self.onExpand = onExpand
    }

    func show(on screen: NSScreen) {
        let nextPlacement = FloatingPlacement(screen)
        if placement != nextPlacement {
            cancelTimer()
            removePanels()
            placement = nextPlacement
            log("screen=\(nextPlacement.number?.stringValue ?? "?") frame=\(NSStringFromRect(nextPlacement.frame)) menuBottom=\(nextPlacement.menuBottom)")
        }
        if monitors.isEmpty { installMonitors() }
        updateIndicator()
        checkMouse()
    }

    func deactivate() {
        guard placement != nil else { return }
        placement = nil
        cancelTimer()
        removePanels()
        monitors.forEach { NSEvent.removeMonitor($0) }
        monitors.removeAll()
        log("deactivated")
    }

    func setStatus(_ status: FloatingStatus?) {
        guard self.status != status else { return }
        self.status = status
        updateIndicator()
        checkMouse()
    }

    private func installMonitors() {
        let events: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
        let global = NSEvent.addGlobalMonitorForEvents(matching: events) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkMouse() }
        }
        let local = NSEvent.addLocalMonitorForEvents(matching: events) { [weak self] event in
            self?.checkMouse()
            return event
        }
        monitors = [global, local].compactMap { $0 }
        log("mouse monitors global=\(global != nil) local=\(local != nil)")
    }

    private func sampleMouse() -> MouseSample? {
        guard let placement else { return nil }
        let point = NSEvent.mouseLocation
        let cardFrame = card?.frame  // 卡片内容变化后，始终读取面板最新的实际窗口尺寸。
        let hit = placement.hit(at: point, cardFrame: cardFrame, nearIndicator: status != nil)
        return MouseSample(point: point, hit: hit, cardFrame: cardFrame)
    }

    private func checkMouse() {
        guard let sample = sampleMouse() else { return }
        if card != nil {
            schedule(sample.hit.keepsCardOpen ? nil : .collapse, sample: sample)
        } else if sample.hit.instant {
            cancelTimer()
            log("expand immediately", sample: sample)
            openCard()
        } else {
            schedule(sample.hit.trigger ? .expand : nil, sample: sample)
        }
    }

    private func schedule(_ transition: Transition?, sample: MouseSample) {
        guard transition != pending else { return }
        if let pending { log("cancel \(pending.rawValue)", sample: sample) }
        cancelTimer()
        guard let transition else { return }
        pending = transition
        log("schedule \(transition.rawValue)", sample: sample)
        // 用一次计时在截止时复查静止指针。区域内移动不重置计时，离开即取消。
        timer = Task { @MainActor [weak self] in
            try? await Task.sleep(for: transition.delay)
            guard !Task.isCancelled else { return }
            self?.finish(transition)
        }
    }

    private func finish(_ transition: Transition) {
        pending = nil
        timer = nil
        guard let sample = sampleMouse() else { return }
        switch transition {
        case .expand where sample.hit.trigger:
            log("expand after dwell", sample: sample)
            openCard()
        case .collapse where !sample.hit.keepsCardOpen:
            log("collapse after exit", sample: sample)
            removePanels()
            updateIndicator()
        default:
            log("skip \(transition.rawValue) after recheck", sample: sample)
        }
    }

    private func cancelTimer() {
        timer?.cancel()
        timer = nil
        pending = nil
    }

    private func updateIndicator() {
        guard let placement, let status, card == nil else {
            indicator?.close()
            indicator = nil
            return
        }
        let view = FloatingIndicator(status: status)
        if let hosting = indicator?.contentView as? NSHostingView<FloatingIndicator> {
            if hosting.rootView.status != status { hosting.rootView = view }
        } else {
            let panel = FloatingPanel(interactive: false)
            panel.contentView = NSHostingView(rootView: view)
            panel.setFrame(placement.indicatorFrame, display: false)
            panel.orderFrontRegardless()
            indicator = panel
        }
    }

    private func openCard() {
        guard let placement else { return }
        let panel = FloatingPanel(interactive: true)
        let view = FloatingCard(content: content(), squareTop: true).onGeometryChange(for: CGSize.self, of: \.size) { [weak self, weak panel] size in
            // 视图布局完成后，按当前内容调整窗口，再对静止指针复查。
            DispatchQueue.main.async {
                guard let self, let panel, self.card === panel, let placement = self.placement else { return }
                let frame = placement.cardFrame(size: size)
                guard panel.frame != frame else { return }
                panel.setFrame(frame, display: true)
                self.checkMouse()
            }
        }
        let hosting = NSHostingController(rootView: view)
        hosting.sizingOptions = []
        hosting.safeAreaRegions = []
        panel.contentViewController = hosting
        panel.setFrame(placement.cardFrame(size: hosting.sizeThatFits(in: placement.frame.size)), display: false)
        card = panel
        updateIndicator()

        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        panel.alphaValue = reduceMotion ? 1 : 0
        panel.orderFrontRegardless()
        if !reduceMotion {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.12
                panel.animator().alphaValue = 1
            }
        }
        checkMouse()
        onExpand()
        // 卡片打开期间每 120ms 复查一次鼠标位置，不依赖系统是否投递移动事件；卡片关闭后循环自然结束
        watchTask?.cancel()
        watchTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(120))
                guard let self, self.card === panel else { return }
                self.checkMouse()
            }
        }
    }

    private func removePanels() {
        watchTask?.cancel()
        watchTask = nil
        card?.close()
        card = nil
        indicator?.close()
        indicator = nil
    }

    private func log(_ message: @autoclosure () -> String, sample: MouseSample? = nil) {
        guard debug else { return }
        let details = sample.map {
            " mouse=\(NSStringFromPoint($0.point)) trigger=\($0.hit.trigger) top2pt=\($0.hit.instant) insideCard=\($0.hit.card) card=\($0.cardFrame.map(NSStringFromRect) ?? "none")"
        } ?? ""
        NSLog("[CollabIsland floating] %@%@", message(), details)
    }
}

private final class FloatingPanel: NSPanel {
    init(interactive: Bool) {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        isReleasedWhenClosed = false
        isOpaque = false
        isMovable = false
        backgroundColor = .clear
        hasShadow = interactive
        hidesOnDeactivate = false
        animationBehavior = .none
        ignoresMouseEvents = !interactive
        acceptsMouseMovedEvents = interactive
        level = .screenSaver
        collectionBehavior = [.canJoinAllSpaces, .stationary]
        if interactive { appearance = NSAppearance(named: .darkAqua) }
    }

    override var canBecomeKey: Bool { !ignoresMouseEvents }
}
