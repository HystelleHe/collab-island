import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

// 所有时间均为单调时钟秒数。状态机不持有窗口或计时器，可直接离线驱动。
struct FloatingInteraction {
    static let dwell = 0.25, clickCooldown = 0.50, grace = 0.10, travel = 0.20, hold = 3.0

    enum Phase { case hidden, opening, open, closing }
    struct Hit {
        var trigger = false
        var card = false
        var keepsOpen: Bool { trigger || card }

        static func sample(at point: CGPoint, screen: CGRect, card: CGRect?) -> Hit {
            // AppKit 的屏幕坐标向上增长，命中区包含顶边，排除其他显示器。
            func contains(_ frame: CGRect) -> Bool {
                point.x >= frame.minX && point.x < frame.maxX && point.y > frame.minY && point.y <= frame.maxY
            }
            guard contains(screen) else { return Hit() }
            return Hit(trigger: abs(point.x - screen.midX) <= 100 && screen.maxY - point.y <= 2,
                       card: card.map(contains) ?? false)
        }
    }

    private struct Motion {
        let start: TimeInterval
        let duration: TimeInterval
        let from: Double
        let to: Double
    }

    private(set) var phase = Phase.hidden
    private(set) var fraction = 0.0
    private(set) var leftAt: TimeInterval?
    private var dwellUntil: TimeInterval?
    private var lastButtonChange: TimeInterval?
    private var holdUntil: TimeInterval?
    private var motion: Motion?

    mutating func mouseButtonChanged(at now: TimeInterval) {
        lastButtonChange = now
        dwellUntil = nil
    }

    mutating func resetCard() {
        let lastButtonChange = self.lastButtonChange
        self = FloatingInteraction()
        self.lastButtonChange = lastButtonChange
    }

    mutating func update(at now: TimeInterval, hit: Hit, pointerMoved: Bool = false, buttonsPressed: Bool = false,
                         showsCompletion: Bool = false, reduceMotion: Bool = false) {
        let hoverBlocked = buttonsPressed || lastButtonChange.map { now - $0 < Self.clickCooldown } == true
        if showsCompletion {
            holdUntil = now + Self.hold
            leftAt = nil
            if phase == .hidden || phase == .closing { move(open: true, at: now, reduced: reduceMotion) }
        }

        if phase == .hidden {
            leftAt = nil
            guard hit.trigger, !hoverBlocked, pointerMoved || dwellUntil != nil else {
                dwellUntil = nil
                return
            }
            if dwellUntil.map({ now >= $0 }) == true {
                move(open: true, at: now, reduced: reduceMotion)
            } else if dwellUntil == nil {
                dwellUntil = now + Self.dwell
            }
            return
        }

        // 先复查当前可见区域，再推进动画，即使最后一帧重入也能沿用同一窗口。
        if hit.keepsOpen {
            holdUntil = nil
            leftAt = nil
            if phase == .closing && !hoverBlocked { move(open: true, at: now, reduced: reduceMotion) }
        } else if phase != .closing {
            if let holdUntil, now < holdUntil {
                leftAt = nil
            } else {
                holdUntil = nil
                if let leftAt {
                    if now >= leftAt + Self.grace { move(open: false, at: now, reduced: reduceMotion) }
                } else {
                    leftAt = now
                }
            }
        }

        guard let motion else { return }
        let progress = reduceMotion ? 1 : min(1, (now - motion.start) / motion.duration)
        if progress >= 1 {
            finishMotion(open: motion.to == 1)
        } else {
            let eased = 1 - pow(1 - progress, 3)
            fraction = motion.from + (motion.to - motion.from) * eased
        }
    }

    func nextWake(after now: TimeInterval) -> TimeInterval? {
        let frame = motion.map { min(now + 1.0 / 60, $0.start + $0.duration) }
        let exit = phase == .opening || phase == .open ? leftAt.map { $0 + Self.grace } : nil
        // 鼠标监视器和 tracking area 负责位置变化，只为动画或明确的截止时间安排唤醒。
        return [frame, dwellUntil, holdUntil, exit].compactMap { $0 }.min()
    }

    private mutating func move(open: Bool, at now: TimeInterval, reduced: Bool) {
        dwellUntil = nil
        let target = open ? 1.0 : 0
        let distance = abs(target - fraction)
        guard !reduced, distance > 0 else { finishMotion(open: open); return }
        phase = open ? .opening : .closing
        motion = Motion(start: now, duration: max(0.08, Self.travel * distance), from: fraction, to: target)
    }

    private mutating func finishMotion(open: Bool) {
        phase = open ? .open : .hidden
        fraction = open ? 1 : 0
        motion = nil
        if !open { holdUntil = nil }
    }
}

struct FloatingTaskID: Hashable {
    let id: String
    let start: TimeInterval
    let round: String?
}

struct FloatingActivity: Equatable {
    var running: Set<FloatingTaskID> = []
    var finished: Set<FloatingTaskID> = []
}

struct FloatingCompletion {
    static let settle = 2.0

    private struct Candidate {
        let tasks: Set<FloatingTaskID>
        let deadline: TimeInterval
    }

    private var running: Set<FloatingTaskID> = []
    private var candidate: Candidate?
    private var shownRounds: Set<String> = []

    var deadline: TimeInterval? { candidate?.deadline }

    mutating func reset(to activity: FloatingActivity) {
        // 以当前为基线，取消旧屏幕的待展示提示，保留已经提示过的轮次。
        running = activity.running
        candidate = nil
    }

    mutating func observe(_ activity: FloatingActivity, at now: TimeInterval) {
        defer { running = activity.running }
        guard activity.running.isEmpty else { candidate = nil; return }
        if let candidate, !candidate.tasks.isSubset(of: activity.finished) { self.candidate = nil }
        // .lost 与日志被清理都没有显式回执，不能把它们算成任务结束。
        guard !running.isEmpty, running.isSubset(of: activity.finished),
              running.contains(where: { task in task.round.map { !shownRounds.contains($0) } ?? true }) else { return }
        candidate = Candidate(tasks: running, deadline: now + Self.settle)
    }

    mutating func takeNotice(at now: TimeInterval) -> Bool {
        guard let candidate, now >= candidate.deadline else { return false }
        self.candidate = nil
        shownRounds.formUnion(candidate.tasks.compactMap(\.round))
        return true
    }
}
