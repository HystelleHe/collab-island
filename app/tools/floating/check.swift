import Foundation

@main enum FloatingCheck {
    static let away = FloatingInteraction.Hit()
    static let trigger = FloatingInteraction.Hit(trigger: true)
    static let card = FloatingInteraction.Hit(card: true)

    static func main() {
        chromeCloseButton()
        clickAndDrag()
        hoverAndReverse()
        quickExit()
        completionHold()
        reducedMotion()
        actualCompletions()
        stepColumns()
        print("无刘海屏触发、状态机及步骤链检查通过")
    }

    static func chromeCloseButton() {
        let screen = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        func hit(_ x: CGFloat, _ y: CGFloat, card: CGRect? = nil) -> FloatingInteraction.Hit {
            .sample(at: CGPoint(x: x, y: y), screen: screen, card: card)
        }
        // Chrome 全屏标签页关闭按钮的真实日志范围，停留多久也不应该开窗。
        for x in 824...1067 {
            for y in 1050...1055 {
                let sample = hit(CGFloat(x), CGFloat(y))
                var state = FloatingInteraction()
                state.update(at: 1, hit: sample, pointerMoved: true)
                state.update(at: 1.12, hit: sample)
                state.update(at: 1.3, hit: sample)
                precondition(!sample.keepsOpen && state.phase == .hidden && state.nextWake(after: 1.3) == nil)
            }
        }
        precondition(hit(860, 1078).trigger && hit(1060, 1080).trigger)
        precondition(!hit(859.99, 1080).trigger && !hit(1060.01, 1080).trigger)
        precondition(!hit(960, 1077.99).trigger && !hit(960, 1080.01).trigger)
        precondition(!hit(960, 1068).keepsOpen, "命中模拟岛的范围不能触发")
        let panel = CGRect(x: 755, y: 940, width: 410, height: 140)
        precondition(hit(755, 1050, card: panel).keepsOpen && !hit(754, 1050, card: panel).keepsOpen)
        let shallowPanel = CGRect(x: 755, y: 1079, width: 410, height: 1)
        precondition(hit(960, 1078, card: shallowPanel).keepsOpen, "卡片正在收回时顶边带仍然有效")
    }

    static func clickAndDrag() {
        var state = FloatingInteraction()
        state.update(at: 1, hit: trigger, pointerMoved: true)
        state.mouseButtonChanged(at: 1.2)
        state.update(at: 1.21, hit: trigger, pointerMoved: true, buttonsPressed: true)
        state.update(at: 1.8, hit: trigger, pointerMoved: true, buttonsPressed: true)
        precondition(state.phase == .hidden && state.nextWake(after: 1.8) == nil, "持键拖动不能累计停留")

        state.mouseButtonChanged(at: 2)
        state.resetCard()
        state.update(at: 2.499, hit: trigger, pointerMoved: true)
        precondition(state.phase == .hidden && state.nextWake(after: 2.499) == nil, "松键后 500ms 内不能累计停留")
        state.update(at: 2.5, hit: trigger, pointerMoved: true)
        state.update(at: 2.749, hit: trigger)
        precondition(state.phase == .hidden)
        state.update(at: 2.75, hit: trigger)
        precondition(state.phase == .opening, "冷却结束后仍需完整停留")

        state = FloatingInteraction()
        state.update(at: 3, hit: trigger, pointerMoved: true)
        state.mouseButtonChanged(at: 3.1)
        state.mouseButtonChanged(at: 3.15)
        state.update(at: 3.25, hit: trigger)
        state.update(at: 3.9, hit: trigger)
        precondition(state.phase == .hidden && state.nextWake(after: 3.9) == nil, "点击取消已排定的悬停")
    }

    static func hoverAndReverse() {
        var state = FloatingInteraction()
        state.update(at: 1, hit: trigger, pointerMoved: true)
        state.update(at: 1.08, hit: away, pointerMoved: true)
        precondition(state.phase == .hidden && state.nextWake(after: 1.08) == nil, "扫过触发区应取消停留")

        state.update(at: 2, hit: trigger, pointerMoved: true)
        state.update(at: 2.24, hit: trigger, pointerMoved: true)
        precondition(state.phase == .hidden, "区内移动应沿用原来的停留截止时间")
        state.update(at: 2.25, hit: trigger)
        precondition(state.phase == .opening && state.fraction == 0)
        state.update(at: 2.451, hit: card)
        precondition(state.phase == .open && state.fraction == 1 && state.nextWake(after: 2.451) == nil)

        state.update(at: 3, hit: away, pointerMoved: true)
        state.update(at: 3.099, hit: away)
        precondition(state.phase == .open && state.leftAt == 3)
        state.update(at: 3.0995, hit: card)
        precondition(state.phase == .open && state.leftAt == nil, "擦边后移回应取消收回")

        state.update(at: 4, hit: away, pointerMoved: true)
        state.update(at: 4.101, hit: away)
        precondition(state.phase == .closing && state.fraction == 1 && state.leftAt == 4)
        state.update(at: 4.18, hit: away)
        let visible = state.fraction
        precondition((0..<1).contains(visible) && visible > 0)
        state.update(at: 4.19, hit: trigger, pointerMoved: true)
        precondition(state.phase == .opening && state.fraction == visible && state.leftAt == nil, "反转应复用当前高度")
        state.update(at: 4.4, hit: card)
        precondition(state.phase == .open && state.fraction == 1)

        state.update(at: 5, hit: away, pointerMoved: true)
        state.update(at: 5.101, hit: away)
        state.update(at: 5.300, hit: away)
        precondition(state.phase == .closing && state.fraction > 0)
        state.update(at: 5.302, hit: card)
        precondition(state.phase == .opening && state.fraction > 0, "关窗前最后一帧仍应响应重入")
        state.update(at: 5.503, hit: card)
        state.update(at: 6, hit: away, pointerMoved: true)
        state.update(at: 6.101, hit: away)
        state.update(at: 6.302, hit: away)
        precondition(state.phase == .hidden && state.fraction == 0 && state.nextWake(after: 6.302) == nil)
    }

    static func quickExit() {
        var state = FloatingInteraction()
        state.update(at: 9.75, hit: trigger, pointerMoved: true)
        precondition(state.phase == .hidden, "顶边也要等待")
        state.update(at: 10, hit: trigger)
        state.update(at: 10.02, hit: away, pointerMoved: true)
        state.update(at: 10.119, hit: away)
        precondition(state.phase == .opening)
        state.update(at: 10.121, hit: away)
        precondition(state.phase == .closing && state.fraction < 1, "快速甩开应在展开中进入收回")
        state.update(at: 10.33, hit: away)
        precondition(state.phase == .hidden)
        state.update(at: 10.4, hit: trigger, pointerMoved: true)
        state.update(at: 10.651, hit: trigger)
        precondition(state.phase == .opening && state.leftAt == nil, "下一次展开不能继承旧离开时间")
    }

    static func completionHold() {
        var state = FloatingInteraction()
        state.update(at: 20, hit: away, showsCompletion: true)
        state.update(at: 20.201, hit: away)
        precondition(state.phase == .open && state.nextWake(after: 20.201) == 20 + FloatingInteraction.hold)
        let end = 20 + FloatingInteraction.hold
        state.update(at: end - 0.001, hit: away)
        precondition(state.phase == .open && state.leftAt == nil)
        state.update(at: end, hit: away)
        state.update(at: end + 0.101, hit: away)
        state.update(at: end + 0.302, hit: away)
        precondition(state.phase == .hidden, "结束提示应自动收回并关闭")

        state.update(at: 30, hit: away, showsCompletion: true)
        state.update(at: 30.201, hit: card, pointerMoved: true)
        state.update(at: 34, hit: card)
        precondition(state.phase == .open && state.nextWake(after: 34) == nil, "悬停应接管结束提示")
        state.update(at: 35, hit: away, pointerMoved: true)
        state.update(at: 35.101, hit: away)
        state.update(at: 35.14, hit: away)
        let visible = state.fraction
        state.update(at: 35.15, hit: away, showsCompletion: true)
        precondition(state.phase == .opening && state.fraction == visible, "提示也应沿用正在收回的窗口")
    }

    static func reducedMotion() {
        var state = FloatingInteraction()
        state.update(at: 39.75, hit: trigger, pointerMoved: true, reduceMotion: true)
        precondition(state.phase == .hidden, "减弱动态也保留触发停留")
        state.update(at: 40, hit: trigger, reduceMotion: true)
        precondition(state.phase == .open && state.fraction == 1)
        state.update(at: 41, hit: away, pointerMoved: true, reduceMotion: true)
        state.update(at: 41.101, hit: away, reduceMotion: true)
        precondition(state.phase == .hidden && state.fraction == 0, "减弱动态仍保留离开宽限")

        state.update(at: 41.75, hit: trigger, pointerMoved: true)
        state.update(at: 42, hit: trigger)
        state.update(at: 42.05, hit: card, reduceMotion: true)
        precondition(state.phase == .open && state.fraction == 1, "动画中打开减弱动态应立即到达目标")
    }

    static func actualCompletions() {
        let first = FloatingTaskID(id: "first", start: 10, round: "one")
        let second = FloatingTaskID(id: "second", start: 11, round: "one")
        let third = FloatingTaskID(id: "third", start: 20, round: "two")
        let done = FloatingActivity(finished: [first, second])
        var completion = FloatingCompletion()

        completion.reset(to: done)
        completion.observe(done, at: 50)
        precondition(completion.deadline == nil, "启动时已有的结束记录不能触发")
        completion.observe(.init(running: [first, second]), at: 51)
        completion.observe(.init(running: [second], finished: [first]), at: 52)
        precondition(completion.deadline == nil, "还有任务正在执行")
        completion.observe(done, at: 53)
        precondition(completion.deadline == 55 && !completion.takeNotice(at: 54.999))

        completion.observe(.init(running: [second], finished: [first]), at: 54.999)
        precondition(!completion.takeNotice(at: 55), "两秒内的新任务应取消待展示提示")
        completion.observe(done, at: 56)
        precondition(completion.takeNotice(at: 58) && !completion.takeNotice(at: 58))

        completion.observe(.init(running: [first]), at: 59)
        completion.reset(to: .init(running: [first]))
        completion.observe(done, at: 60)
        precondition(completion.deadline == nil, "切屏不会抹掉已展示轮次")

        completion.observe(.init(running: [third]), at: 61)
        completion.observe(.init(), at: 62)
        precondition(completion.deadline == nil, "失联或清理任务并无明确回执")
        completion.observe(.init(running: [third]), at: 63)
        completion.observe(.init(finished: [third]), at: 64)
        completion.observe(.init(), at: 65)
        precondition(!completion.takeNotice(at: 66), "演示清理应取消尚未出现的提示")

        completion.observe(.init(running: [third]), at: 67)
        completion.observe(.init(finished: [third]), at: 68)
        completion.reset(to: .init(finished: [third]))
        precondition(!completion.takeNotice(at: 70), "切换目标屏应取消尚未出现的提示")

        let implicit = FloatingTaskID(id: "old-format", start: 30, round: nil)
        completion.observe(.init(running: [implicit]), at: 71)
        completion.observe(.init(finished: [implicit]), at: 72)
        precondition(completion.takeNotice(at: 74), "没有轮次字段的旧日志也应支持结束提示")
    }

    static func stepColumns() {
        func time(_ h: Double, _ m: Double, _ s: Double) -> Double { h * 3600 + m * 60 + s }
        func task(_ id: String, _ who: String, _ start: Double, _ end: Double?) -> TaskItem {
            TaskItem(id: id, who: who, summary: "", kind: "", start: start, timeoutStart: start,
                     end: end, status: end == nil ? .run : .ok)
        }
        func ids(_ columns: [[TaskItem]]) -> [[String]] { columns.map { $0.map(\.id) } }

        let real = [
            task("1", "claude", time(15, 53, 28), time(15, 54, 28)),
            task("2", "gpt", time(15, 54, 20), time(15, 58, 52)),
            task("3", "claude", time(15, 58, 33), time(15, 59, 7)),
            task("4", "gpt", time(15, 58, 55), time(16, 10, 39)),
            task("5", "gemini", time(16, 1, 13), time(16, 2, 48)),
            task("6", "claude", time(16, 10, 32), nil),
        ]
        precondition(ids(StepColumns.make(real, now: time(16, 11, 0))) == real.map { [$0.id] })

        // collab_showcase.sh 的梳理需求、紧邻派发、两次交回及后续写代码。
        let showcase = [task("brief", "claude", 4, 9), task("design", "gemini", 9.01, 17),
                        task("tech", "gpt", 9.10, 19.2), task("build", "gpt", 28, 33.5)]
        precondition(ids(StepColumns.make(showcase, now: 35)) == [["brief"], ["design", "tech"], ["build"]])

        let anchored = [task("a", "claude", 0, 30), task("b", "gpt", 5, 30), task("c", "gemini", 6, 30)]
        precondition(ids(StepColumns.make(anchored, now: 40)) == [["a", "b"], ["c"]], "恰好 5 秒可以并列，6 秒不可链式加入")
        let touching = [task("x", "claude", 0, 2), task("y", "gpt", 2, 8), task("z", "gemini", 4, 4)]
        precondition(ids(StepColumns.make(touching, now: 10)) == [["x"], ["y"], ["z"]], "端点相接或零时长无重叠")
        let simultaneous = (0..<4).map { task(String($0), "claude", 1, nil) }
        precondition(ids(StepColumns.make(simultaneous, now: 2)) == [["0", "1", "2"], ["3"]])

        let sequential = (1...10).map { task(String($0), "claude", Double($0) * 10, Double($0) * 10 + 1) }
        let fullWidth = StepColumns.make(sequential, now: 110)
        precondition(StepColumns.width(of: fullWidth.count) == 376)
        precondition(ids(fullWidth) == (3...10).map { [String($0)] }, "380pt 内应保留全部最近八步")
        precondition(ids(StepColumns.make(sequential, now: 110, availableWidth: 126)) == [["8"], ["9"], ["10"]])
        precondition(StepColumns.make(sequential, now: 110, availableWidth: 25).isEmpty)
    }
}
