import Foundation

struct TaskItem: Identifiable, Equatable {
    enum Status { case run, ok, bad, lost }
    let id: String
    let who: String
    var selfWork = false
    var summary: String
    var kind: String
    var start: Double
    let timeoutStart: Double     // 补录按事件时间超时，步骤链按写入时间排列。
    var end: Double?
    var status: Status
    var err: String?
}

enum StepColumns {
    static let cardWidth: CGFloat = 380
    static let nodeSize: CGFloat = 20
    static let columnWidth = nodeSize + 6
    static let connectorWidth: CGFloat = 24

    static func make(_ tasks: [TaskItem], now: TimeInterval, availableWidth: CGFloat = cardWidth) -> [[TaskItem]] {
        var columns: [[TaskItem]] = []
        for task in tasks.suffix(8) {
            // 只和当前列首项比较，避免重叠的尾端把后续任务连锁并入。
            if let last = columns.last, let first = last.first, last.count < 3,
               abs(task.start - first.start) <= 5,
               max(task.start, first.start) < min(task.end ?? now, first.end ?? now) {
                columns[columns.count - 1].append(task)
            } else {
                columns.append([task])
            }
        }
        while width(of: columns.count) > availableWidth && !columns.isEmpty {
            columns.removeFirst()
        }
        return columns
    }

    static func width(of count: Int) -> CGFloat {
        CGFloat(count) * columnWidth + CGFloat(max(0, count - 1)) * connectorWidth
    }
}
