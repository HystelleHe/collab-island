import AppKit
import ApplicationServices
import SwiftUI

struct FloatingMenuIndicator: View {
    @ObservedObject var store: Store
    @ObservedObject var cfg: ConfigStore
    let pendingReview: Bool
    var rowHeight: CGFloat = 24
    var animated = false
    var onSizeChange: ((CGSize) -> Void)?
    private let centerGap: CGFloat = 46

    var body: some View {
        let layout = IslandLayout.make(cfg, store)
        let overflowWidth = layout.hidden == 0 ? 0 : max(24, CGFloat(String(layout.hidden).count + 1) * 6 + IslandLayout.gap)
        let sideWidth = IslandLayout.width(max(layout.left.count, layout.right.count))
            + overflowWidth + (pendingReview ? 22 : 0)
        let shape = UnevenRoundedRectangle(topLeadingRadius: 0, bottomLeadingRadius: 9,
                                           bottomTrailingRadius: 9, topTrailingRadius: 0, style: .continuous)
        HStack(spacing: centerGap) {
            SideView(store: store, cfg: cfg, leading: true, layout: layout, animated: animated, showsFlights: false)
                .fixedSize()
                .frame(width: sideWidth, alignment: .trailing)
            HStack(spacing: 4) {
                SideView(store: store, cfg: cfg, leading: false, layout: layout, animated: animated, showsFlights: false)
                if pendingReview {
                    Image(systemName: "doc.badge.ellipsis")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Palette.warn).frame(width: 18)
                }
            }
            .fixedSize()
            .frame(width: sideWidth, alignment: .leading)
        }
        .frame(height: rowHeight)
        .overlay {
            if animated && !store.flights.isEmpty {
                // 与两侧 logo 使用同一套横坐标，光点经过间隔时也有画布。
                FlightLayer(ids: layout.left, isLeading: true, flights: store.flights, otherSide: layout.right,
                            colorOf: { cfg.look($0).color }, midY: rowHeight / 2, centerGap: centerGap)
                    .padding(.leading, sideWidth - IslandLayout.width(layout.left.count))
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.horizontal, 10)
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
        .fixedSize()
        .background(.black, in: shape)
        .clipShape(shape)
        .allowsHitTesting(false)
        .onGeometryChange(for: CGSize.self, of: \.size) { onSizeChange?($0) }
    }
}

@MainActor final class FloatingMenuBar {
    private var content: FloatingMenuIndicator?
    private var panel: NSPanel?
    private var hosting: NSHostingView<FloatingMenuIndicator>?
    private var width: CGFloat = 0
    private var row: NSRect?
    private var opacity = 0.0
    private var fade: (start: TimeInterval, from: Double, to: Double)?
    private var contentChanged = false
    private let fadeTime = 0.15

    var hasPanel: Bool { panel != nil }

    func setContent(_ content: FloatingMenuIndicator?) {
        self.content = content
        contentChanged = true
    }

    func hide() {
        row = nil
        closePanel()
        fade = nil
        opacity = 0
    }

    func update(at now: TimeInterval, row: NSRect?, visibleCardHeight: CGFloat, reduced: Bool) -> TimeInterval? {
        guard let row else { hide(); return nil }
        self.row = row
        if let fade {
            let progress = min(1, (now - fade.start) / fadeTime)
            opacity = fade.from + (fade.to - fade.from) * (1 - pow(1 - progress, 2))
            if progress == 1 { self.fade = nil }
        }

        let target = content == nil ? 0.0 : 1.0
        // 随卡片高度让位，开合反转时同步恢复。
        let uncovered = max(0, 1 - visibleCardHeight / row.height)
        if reduced || uncovered == 0 {
            fade = nil
            opacity = target
        } else if target != (fade?.to ?? opacity) {
            fade = (now, opacity, target)
        }

        if uncovered == 0 || (target == 0 && fade == nil) {
            closePanel()
        } else {
            let animated = !reduced && target > 0
            if let hosting,
               contentChanged || hosting.rootView.rowHeight != row.height || hosting.rootView.animated != animated {
                var view = content ?? hosting.rootView
                view.rowHeight = row.height
                view.animated = animated
                view.onSizeChange = hosting.rootView.onSizeChange
                hosting.rootView = view
                width = hosting.fittingSize.width
                contentChanged = false
            }
            if panel == nil, var view = content {
                view.rowHeight = row.height
                view.animated = animated
                openPanel(view)
                contentChanged = false
            }
            if let panel {
                layout(panel, in: row)
                panel.alphaValue = opacity * uncovered
                if !panel.isVisible { panel.orderFrontRegardless() }
            }
        }
        return fade.map { min(now + 1.0 / 60, $0.start + fadeTime) }
    }

    private func openPanel(_ view: FloatingMenuIndicator) {
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = true
        panel.animationBehavior = .none
        panel.level = .statusBar
        // 普通桌面切换后在新 Space 重建，常驻面板不跨 Space。
        panel.collectionBehavior = [.transient, .ignoresCycle, .fullScreenNone]
        var view = view
        view.onSizeChange = { [weak self, weak panel] size in
            // Agent 数量变化可直接改变 SwiftUI 的理想尺寸，等布局完成再重置面板。
            DispatchQueue.main.async {
                guard let self, let panel, self.panel === panel, let row = self.row, size.width > 0 else { return }
                self.width = size.width
                self.layout(panel, in: row)
            }
        }
        let hosting = NSHostingView(rootView: view)
        hosting.safeAreaRegions = []
        // 保留理想尺寸测量，窗口仍由外部按菜单栏位置布局。
        hosting.sizingOptions = [.intrinsicContentSize]
        panel.contentView = hosting
        width = hosting.fittingSize.width
        self.panel = panel
        self.hosting = hosting
    }

    private func layout(_ panel: NSPanel, in row: NSRect) {
        let frame = NSRect(x: row.midX - width / 2, y: row.minY, width: width, height: row.height)
        if panel.frame != frame { panel.setFrame(frame, display: true) }
    }

    private func closePanel() {
        panel?.close()
        panel = nil
        hosting = nil
    }
}

@MainActor enum FloatingScreenContext {
    static func menuRow(for screen: NSScreen) -> NSRect? {
        let options = NSApp.currentSystemPresentationOptions
        guard options.intersection([.fullScreen, .hideMenuBar, .autoHideMenuBar]).isEmpty else { return nil }
        let frame = screen.frame
        let bottom = screen.visibleFrame.maxY
        let height = frame.maxY - bottom
        guard height > 2, !frontAppCovers(screen) else { return nil }
        return NSRect(x: frame.minX, y: bottom, width: frame.width, height: height)
    }

    private static func frontAppCovers(_ screen: NSScreen) -> Bool {
        guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
              let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier,
              let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] else { return false }
        // WindowServer 与 AppKit 的坐标原点不同，直接使用对应显示器的 CG 坐标。
        let display = CGDisplayBounds(number.uint32Value)
        return windows.contains { window in
            guard window[kCGWindowOwnerPID as String] as? pid_t == pid,
                  let layer = window[kCGWindowLayer as String] as? Int, layer >= 0,
                  let raw = window[kCGWindowBounds as String] as? [String: Any],
                  let bounds = CGRect(dictionaryRepresentation: raw as CFDictionary) else { return false }
            return bounds.insetBy(dx: -2, dy: -2).contains(display)
        }
    }
}

// 已获得辅助功能授权时，额外接收前台窗口的程序化移动、缩放和焦点变化。
@MainActor final class FloatingFrontWindowObserver {
    private static let appEvents = [kAXFocusedWindowChangedNotification, kAXWindowCreatedNotification,
                                    kAXWindowMovedNotification, kAXWindowResizedNotification]
    private static let windowEvents = [kAXMovedNotification, kAXResizedNotification,
                                       kAXUIElementDestroyedNotification, kAXWindowMiniaturizedNotification]
    private let onChange: () -> Void
    private var observer: AXObserver?
    private var application: AXUIElement?
    private var window: AXUIElement?
    private var pid: pid_t?

    init(onChange: @escaping () -> Void) { self.onChange = onChange }

    func trackFrontApp() {
        guard AXIsProcessTrusted(), let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier,
              pid != ProcessInfo.processInfo.processIdentifier else {
            stop()
            return
        }
        guard self.pid != pid else { return }
        stop()
        var found: AXObserver?
        let result = AXObserverCreate(pid, { _, _, notification, context in
            guard let context else { return }
            let target = Unmanaged<FloatingFrontWindowObserver>.fromOpaque(context).takeUnretainedValue()
            let focusedWindowChanged = (notification as String) == kAXFocusedWindowChangedNotification
            // 下一轮主循环再更换 AX 订阅，避免回调执行中移除自己的 run loop source。
            DispatchQueue.main.async { [weak target] in
                if focusedWindowChanged { target?.trackFocusedWindow() }
                target?.onChange()
            }
        }, &found)
        guard result == .success, let found else { return }
        let app = AXUIElementCreateApplication(pid)
        // 外部 App 卡住时，限制同步读取焦点窗口的等待时间。
        AXUIElementSetMessagingTimeout(app, 0.1)
        self.pid = pid
        observer = found
        application = app
        for name in Self.appEvents { observe(name, on: app, with: found) }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(found), .commonModes)
        trackFocusedWindow()
    }

    func stop() {
        if let observer {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        }
        observer = nil
        application = nil
        window = nil
        pid = nil
    }

    private func trackFocusedWindow() {
        guard let observer, let application else { return }
        var value: CFTypeRef?
        AXUIElementCopyAttributeValue(application, kAXFocusedWindowAttribute as CFString, &value)
        let next: AXUIElement?
        if let value, CFGetTypeID(value) == AXUIElementGetTypeID() {
            next = (value as! AXUIElement)
        } else {
            next = nil
        }
        if let window, let next, CFEqual(window, next) { return }
        if let window {
            for name in Self.windowEvents { AXObserverRemoveNotification(observer, window, name as CFString) }
        }
        window = next
        if let next {
            for name in Self.windowEvents { observe(name, on: next, with: observer) }
        }
    }

    private func observe(_ name: String, on element: AXUIElement, with observer: AXObserver) {
        AXObserverAddNotification(observer, element, name as CFString, Unmanaged.passUnretained(self).toOpaque())
    }
}
