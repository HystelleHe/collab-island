// Views.swift —— 原生 SwiftUI 视图：刘海两侧的 logo、交接光点、展开卡片。
// agent 由设置决定（顺序、主控、启用）；动效只在有状态时运行，空闲时没有任何重绘。
import SwiftUI
import AppKit

enum Palette {
    static let err = Color(red: 0.96, green: 0.34, blue: 0.43)
    static let warn = Color(red: 0.96, green: 0.71, blue: 0.27)
}

/// 右键菜单里的动作（由 AppDelegate 注入）
@MainActor enum AppActions {
    static var openSettings: () -> Void = {}
    static var openReviews: () -> Void = {}
    static var runDemo: () -> Void = {}
}

struct IslandMenu: ViewModifier {
    func body(content: Content) -> some View {
        content.contextMenu {
            Button("设置…") { AppActions.openSettings() }
            Button("项目变更审批…") { AppActions.openReviews() }
            Button("运行演示") { AppActions.runDemo() }
            Divider()
            Button("退出协同岛") { NSApp.terminate(nil) }
        }
    }
}

// MARK: - 布局：按设置的顺序从中间劈开，前一半放刘海左边、后一半放右边；每侧最多 3 个

@MainActor struct IslandLayout {
    static let node: CGFloat = 24, gap: CGFloat = 6, maxPerSide = 3
    let left: [String], right: [String], hidden: Int

    static func make(_ cfg: ConfigStore, _ store: Store) -> IslandLayout {
        var ids = cfg.enabled.map(\.id)
        // 交接记录里出现、但没在设置里的 agent：正在干活时也显示出来（首字母），不丢事件
        for s in store.seenAgents where cfg.agent(s) == nil && store.state(s).active { ids.append(s) }   // 已禁用的不补
        var vis = ids
        let cap = maxPerSide * 2
        if ids.count > cap {
            vis = Array(ids.prefix(cap))
            // 被折叠的 agent 正在干活时，顶替最靠后的空闲 agent 显示
            for a in ids.dropFirst(cap) where store.state(a).active {
                if let j = vis.lastIndex(where: { !store.state($0).active }) { vis[j] = a }
            }
        }
        let nL = (vis.count + 1) / 2
        return IslandLayout(left: Array(vis.prefix(nL)), right: Array(vis.dropFirst(nL)), hidden: ids.count - vis.count)
    }
    static func width(_ n: Int) -> CGFloat { n == 0 ? 0 : CGFloat(n) * node + CGFloat(n - 1) * gap }
    static func x(_ i: Int) -> CGFloat { node / 2 + CGFloat(i) * (node + gap) }

    /// 主控在等谁：-1 左边、1 右边、0 两边都有
    func waitDir(hub: String?, waiting: Set<String>) -> Int {
        guard let hub else { return 0 }
        let order = left + right
        guard let hi = order.firstIndex(of: hub) else { return 0 }
        let sides = Set(waiting.compactMap { order.firstIndex(of: $0) }.map { $0 < hi ? -1 : 1 })
        return sides.count == 1 ? sides.first! : 0
    }
}

// MARK: - 单个 agent 的 logo

struct NodeView: View {
    let look: AgentLook
    let state: NodeState
    let since: Date
    var size: CGFloat = 18
    var low = false
    var staticBright = false          // 展开卡片里"已完成"的步骤：全亮、静止
    var waitDir = 0
    var animated = true

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !state.active || !animated)) { ctx in
            let t = ctx.date.timeIntervalSince(since)
            let m = animated ? motion(t) : motion(0)
            ZStack {
                Circle().fill(low ? Palette.warn : look.color)
                    .frame(width: size * 1.1, height: size * 1.1).blur(radius: size * 0.33)
                    .opacity(low ? 0.45 : m.aura)
                icon
                    .frame(width: size, height: size)
                    .saturation(m.saturation)
                    .colorMultiply(state == .error ? Palette.err : .white)
                    .brightness(m.brightness)
                    .scaleEffect(m.scale)
                    .rotationEffect(.degrees(m.rotation))
                    .offset(x: m.dx)
                    .opacity(m.opacity)
            }
            .frame(width: size + 6, height: size + 6)
        }
        .animation(animated ? .smooth(duration: 0.35) : nil, value: state)
    }

    @ViewBuilder var icon: some View {
        if let img = look.image { Image(nsImage: img).resizable().interpolation(.high) }
        else {   // 没有图标：发光的首字母
            Text(look.initial).font(.system(size: size * 0.78, weight: .heavy, design: .rounded))
                .foregroundStyle(look.color)
                .shadow(color: look.color.opacity(0.8), radius: size * 0.18)
                .frame(width: size, height: size)
        }
    }

    struct Motion { var scale = 1.0, rotation = 0.0, dx = 0.0, opacity = 1.0, saturation = 1.0, brightness = 0.0, aura = 0.35 }

    func motion(_ t: Double) -> Motion {
        let s = { (p: Double) in sin(2 * .pi * t / p) }
        var m = Motion()
        switch state {
        case .idle: m.aura = 0; if !staticBright { m.scale = 0.86; m.opacity = 0.32; m.saturation = 0.45 }
        case .write: m.rotation = t * 36; m.scale = 1.09 + 0.03 * s(1.4)
        case .wait:
            m.aura = 0.15
            if waitDir == 0 { m.rotation = 12 * s(3.2); m.dx = 2 * s(3.2) }
            else { let b = (s(2.4) + 1) / 2; m.rotation = Double(waitDir) * (10 + 4 * b); m.dx = Double(waitDir) * (1.5 + b); m.opacity = 0.65 + 0.2 * b }
        case .synth: m.rotation = 10 * s(1.8); m.scale = 1.0 + 0.025 * s(1.8)
        case .working(let review):
            if review { m.scale = 1.1 + 0.06 * s(3); m.dx = 2 * s(3) }
            else {
                switch look.motion {
                case .spinSlow: m.rotation = t * 36; m.scale = 1.09 + 0.03 * s(1.4)
                case .twinkle: m.rotation = 8 * s(2.6); m.scale = 1.1 + 0.02 * s(2.6); m.brightness = 0.14 * (1 + s(2.6))
                case .spin: m.rotation = t * 120
                case .pulse: m.scale = 1.06 + 0.07 * s(1.1); m.brightness = 0.06 * (1 + s(1.1))
                }
            }
        case .error:
            m.aura = 0; m.saturation = 0.2
            m.dx = t < 0.8 ? 3 * sin(t * 40) * (1 - t / 0.8) : 0
            m.rotation = t < 0.8 ? 0 : -6
        case .lost:
            m.aura = 0; m.saturation = 0; m.scale = 0.92
            m.opacity = (t < 7 && Int(t * 10) % 35 > 31) ? 0.16 : 0.42     // 闪断两下就停
        }
        return m
    }
}

// MARK: - 交接光点：同一侧直接飞；跨刘海时从一边"钻进摄像头"，再从另一边钻出来

struct FlightLayer: View {
    let ids: [String]                 // 本侧的 agent（从左到右）
    let isLeading: Bool
    let flights: [Flight]
    let otherSide: [String]
    let colorOf: (String) -> Color
    var midY: CGFloat = 12
    var centerGap: CGFloat? = nil   // 模拟刘海的黑底连续，光点可以飞过中央。

    var width: CGFloat { IslandLayout.width(ids.count) }
    var canvasWidth: CGFloat {
        centerGap.map { width + $0 + IslandLayout.width(otherSide.count) } ?? width
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 60, paused: flights.isEmpty)) { ctx in
            Canvas { g, _ in
                var dots: [(CGPoint, Double, Color)] = []
                for f in flights {
                    let p = min(1, ctx.date.timeIntervalSince(f.start) / Store.flightDuration)
                    guard let seg = segment(f, p) else { continue }
                    let e = 1 - pow(1 - seg.p, 3)
                    let pt = CGPoint(x: seg.from + (seg.to - seg.from) * e, y: midY - 5 * sin(.pi * e))
                    let c = p < 0.5 ? colorOf(f.from) : colorOf(f.to)
                    dots.append((pt, f.outbound ? 2.6 : 3.4, c))
                }
                g.drawLayer { l in
                    l.addFilter(.blur(radius: 3))
                    for (pt, r, c) in dots { l.fill(Path(ellipseIn: CGRect(x: pt.x - r * 2, y: pt.y - r * 2, width: r * 4, height: r * 4)), with: .color(c.opacity(0.45))) }
                }
                for (pt, r, c) in dots { g.fill(Path(ellipseIn: CGRect(x: pt.x - r, y: pt.y - r, width: r * 2, height: r * 2)), with: .color(c)) }
            }
        }
        .frame(width: canvasWidth)
        .allowsHitTesting(false)
    }

    func segment(_ f: Flight, _ p: Double) -> (from: CGFloat, to: CGFloat, p: Double)? {
        let a = ids.firstIndex(of: f.from).map(IslandLayout.x), b = ids.firstIndex(of: f.to).map(IslandLayout.x)
        if let centerGap {
            let offset = width + centerGap
            let from = a ?? otherSide.firstIndex(of: f.from).map { offset + IslandLayout.x($0) }
            let to = b ?? otherSide.firstIndex(of: f.to).map { offset + IslandLayout.x($0) }
            guard let from, let to else { return nil }
            return (from, to, p)
        }
        if let a, let b { return (a, b, p) }                       // 同一侧
        let edge = isLeading ? width + 6 : -6                       // 刘海那一边
        if let a, otherSide.contains(f.to), p <= 0.45 { return (a, edge, p / 0.45) }
        if let b, otherSide.contains(f.from), p >= 0.55 { return (edge, b, (p - 0.55) / 0.45) }
        return nil
    }
}

/// 刘海一侧的一排 agent
struct SideView: View {
    @ObservedObject var store: Store
    @ObservedObject var cfg: ConfigStore
    let leading: Bool
    var layout: IslandLayout? = nil
    var animated = true
    var showsFlights = true

    var body: some View {
        let lay = layout ?? IslandLayout.make(cfg, store)
        let ids = leading ? lay.left : lay.right
        let dir = lay.waitDir(hub: cfg.hubId, waiting: store.waitingOn)
        return HStack(spacing: IslandLayout.gap) {
            ForEach(ids, id: \.self) { id in
                let look = cfg.look(id)
                NodeView(look: look, state: store.state(id), since: store.stateSince[id] ?? .distantPast,
                         low: isLow(store, look), waitDir: dir, animated: animated)
            }
            if !leading && lay.hidden > 0 {
                Text("+\(lay.hidden)").font(.system(size: 9, weight: .semibold)).foregroundStyle(.white.opacity(0.5))
            }
        }
        .overlay(alignment: .leading) {
            if showsFlights {
                FlightLayer(ids: ids, isLeading: leading, flights: store.flights, otherSide: leading ? lay.right : lay.left,
                            colorOf: { cfg.look($0).color })
            }
        }
        .contentShape(Rectangle())
        .modifier(IslandMenu())
    }
}

@MainActor func isLow(_ s: Store, _ look: AgentLook) -> Bool {
    guard let k = look.quotaKey, let w = s.quota[k]?.displayWindow else { return false }
    return w.isLow(at: s.quotaTime)
}

func fmtDur(_ sec: Double) -> String {
    let s = Int(max(0, sec).rounded()); return s < 60 ? "\(s)秒" : "\(s / 60)分\(String(format: "%02d", s % 60))秒"
}

/// 没有 5 小时限额的套餐：一整条连通的条（周余额），表面有一道缓慢流动的光，和 5 格的区分开
struct FlowBar: View {
    let fraction: Double
    let color: Color
    let animated: Bool
    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.08))
                Capsule().fill(color).frame(width: geo.size.width * fraction)
                    .overlay {
                        if animated {
                            TimelineView(.animation(minimumInterval: 1.0 / 30)) { ctx in
                                let p = ctx.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 2.8) / 2.8
                                LinearGradient(colors: [.clear, .white.opacity(0.55), .clear], startPoint: .leading, endPoint: .trailing)
                                    .frame(width: 36)
                                    .offset(x: -36 + (geo.size.width * fraction + 36) * p)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .clipShape(Capsule())
                        }
                    }
            }
        }
        .frame(height: 7)
    }
}

/// 步骤之间的连线：两端颜色渐变的发光亮线
struct GlowLine: View {
    let from: Color, to: Color
    var body: some View {
        let g = LinearGradient(colors: [from, to], startPoint: .leading, endPoint: .trailing)
        ZStack {
            Capsule().fill(g).frame(height: 5).blur(radius: 3).opacity(0.55)
            Capsule().fill(g).frame(height: 1.6)
        }
        .padding(.horizontal, 2)
        .frame(width: StepColumns.connectorWidth, height: 8)
    }
}

// MARK: - 展开卡片：有任务时显示步骤链 + 额度；空闲时只显示额度

struct ExpandedRoot: View {
    @ObservedObject var store: Store
    @ObservedObject var cfg: ConfigStore
    @ObservedObject var reviews: MCPReviewWindow
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var followsReduceMotion = false

    var body: some View {
        VStack(spacing: 6) {
            if reviews.pendingCount > 0 {
                Button { reviews.showPending() } label: {
                    Label("\(reviews.pendingCount) 项项目变更待处理", systemImage: "doc.badge.ellipsis")
                }
                .buttonStyle(.bordered)
            }
            ExpandedView(store: store, cfg: cfg, animated: !followsReduceMotion || !reduceMotion)
        }
    }
}

struct ExpandedView: View {
    @ObservedObject var store: Store
    @ObservedObject var cfg: ConfigStore
    var animated = true
    #if DEBUG
    @State private var hoveredStep: String? = ProcessInfo.processInfo.environment["COLLAB_HOVER_STEP"]   // 调试：渲染时直接展开某一步的气泡
    #else
    @State private var hoveredStep: String?
    #endif

    var body: some View {
        VStack(spacing: 10) {
            if store.isLive && !store.round.isEmpty { steps }
            if !quotaAgents.isEmpty { quotaRows }
        }
        .frame(width: StepColumns.cardWidth)
        .modifier(IslandMenu())
    }

    var steps: some View {
        let cols = StepColumns.make(store.round, now: Date().timeIntervalSince1970)
        return HStack(alignment: .center, spacing: 0) {
            ForEach(Array(cols.enumerated()), id: \.offset) { i, col in
                VStack(spacing: 6) {
                    ForEach(col) { t in stepNode(t, side: i < cols.count / 2 ? .leading : i >= (cols.count + 1) / 2 ? .trailing : .center) }
                }
                .frame(width: StepColumns.columnWidth)
                if i < cols.count - 1 {
                    GlowLine(from: cfg.look(col.last!.who).color, to: cfg.look(cols[i + 1].first!.who).color)
                }
            }
        }
        .frame(maxWidth: .infinity)
        .zIndex(1)
        .padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 12).fill(.white.opacity(0.05)))
    }

    /// side：气泡往哪边展开——靠左的步骤向右展开、靠右的向左展开，避免超出卡片被裁掉
    func stepNode(_ t: TaskItem, side: HorizontalAlignment) -> some View {
        let look = cfg.look(t.who)
        let st: NodeState = t.status == .run ? (t.selfWork ? .write : .working(review: t.kind == "review"))
            : t.status == .bad ? .error : t.status == .lost ? .lost : .idle
        let done = t.status == .ok
        // 状态文字统一成短句：主控自己的回合只写"处理消息"，派出去的任务摘要最多 14 个字
        let what: String = t.id.hasPrefix("turn-") ? "处理消息"
            : t.summary.isEmpty ? "任务" : (t.summary.count > 14 ? String(t.summary.prefix(14)) + "…" : t.summary)
        let text = "\(look.name) · \(what) · " +
            (t.status == .run ? "进行中 \(fmtDur(Date().timeIntervalSince1970 - t.start))" : done ? fmtDur((t.end ?? t.start) - t.start) : t.status == .lost ? "没回应" : "出错了")
        return NodeView(look: look, state: st, since: Date(timeIntervalSince1970: t.start), size: StepColumns.nodeSize,
                        staticBright: done, animated: animated)
            .contentShape(Rectangle())
            .onHover { hoveredStep = $0 ? t.id : (hoveredStep == t.id ? nil : hoveredStep) }
            .overlay(alignment: Alignment(horizontal: side, vertical: .bottom)) {
                if hoveredStep == t.id {
                    // 限宽、最多两行自动换行，保证气泡不超出卡片
                    Text(text).font(.system(size: 11)).foregroundStyle(.white.opacity(0.92))
                        .lineLimit(2).multilineTextAlignment(side == .trailing ? .trailing : .leading)
                        .frame(width: text.count > 22 ? 190 : nil, alignment: side == .trailing ? .trailing : .leading)
                        .fixedSize(horizontal: text.count <= 22, vertical: true)
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(RoundedRectangle(cornerRadius: 7).fill(Color(white: 0.16)))
                        .overlay(RoundedRectangle(cornerRadius: 7).stroke(.white.opacity(0.1)))
                        .fixedSize().offset(y: 30).transition(.opacity).allowsHitTesting(false)
                }
            }
            .zIndex(hoveredStep == t.id ? 2 : 0)
            .animation(animated ? .easeOut(duration: 0.12) : nil, value: hoveredStep)
    }

    /// 只显示读得到额度的 agent（读不到的不画空条）
    var quotaAgents: [AgentLook] {
        cfg.enabled.map { cfg.look($0.id) }.filter { l in l.quotaKey.flatMap { store.quota[$0] } != nil }
    }

    var quotaRows: some View {
        VStack(spacing: 9) {
            ForEach(quotaAgents, id: \.id) { quotaRow($0) }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 12).fill(.white.opacity(0.05)))
    }

    /// 一家一行，按订阅自动适配：有 5 小时限额 → 5 格 + 刷新时刻；没有 → 一整条周余额（流光）+ 周刷新时刻
    func quotaRow(_ look: AgentLook) -> some View {
        let win = look.quotaKey.flatMap { store.quota[$0]?.displayWindow }
        let now = store.quotaTime
        let segmented = (win?.minutes ?? .max) <= 360
        let reset = win?.hasReset(at: now) ?? false
        let stale = win?.isStale(at: now) ?? true
        let muted = reset || stale
        let pct = win?.displayedRemaining(at: now) ?? 0
        let col: Color = muted ? look.color : pct < 15 ? Palette.err : pct < 30 ? Palette.warn : look.color
        let sampleText = win?.sampledAt.map { "采样 \($0.formatted(.dateTime.month(.twoDigits).day(.twoDigits).hour(.twoDigits(amPM: .omitted)).minute(.twoDigits)))" } ?? "采样时间未知"
        return HStack(spacing: 10) {
            NodeView(look: look, state: .idle, since: .distantPast, size: 14, staticBright: true).frame(width: 16, height: 16)
            Group {
                if segmented {
                    HStack(spacing: 5) {
                        ForEach(0..<5, id: \.self) { i in
                            let fill = max(0, min(1, Double(pct - i * 20) / 20))
                            GeometryReader { geo in
                                ZStack(alignment: .leading) {
                                    RoundedRectangle(cornerRadius: 2.5).fill(.white.opacity(0.08))
                                    RoundedRectangle(cornerRadius: 2.5).fill(col).frame(width: geo.size.width * fill)
                                }
                            }.frame(height: 7)
                        }
                    }
                } else {
                    FlowBar(fraction: Double(pct) / 100, color: col, animated: animated && !muted && pct > 0)
                }
            }
            .opacity(muted ? 0.48 : 1)
            .accessibilityLabel(reset ? "预计剩余 \(pct)%，待刷新" : "剩余 \(pct)%")
            HStack(spacing: 3) {
                Image(systemName: "hourglass").font(.system(size: 9.5))
                Text(reset ? "待刷新" : refreshText(win?.reset, now: now)).font(.system(size: 10.5).monospacedDigit())
            }
            .foregroundStyle(.white.opacity(0.55))
            .frame(width: 84, alignment: .leading).lineLimit(1)
            // 数据新鲜时不显示采样时间，保持卡片简洁；旧了才提示
            if stale {
                Text(sampleText)
                    .font(.system(size: 9.5).monospacedDigit())
                    .foregroundStyle(.white.opacity(0.45))
                    .lineLimit(1).fixedSize()
            }
        }
    }

    func refreshText(_ d: Date?, now: Date) -> String {
        guard let d else { return "—" }
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = Calendar.current.isDate(d, inSameDayAs: now) ? "HH:mm" : "EEE HH:mm"
        return f.string(from: d)
    }
}
