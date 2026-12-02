import AppKit
import CollabMCP
import Darwin
import SwiftUI

@MainActor
final class MCPReviewWindow: ObservableObject {
    struct Entry {
        let id: String
        let project: String
        let agent: String
        let task: String
        let status: MCPReviewStatus
        let pending: Bool

        init(_ review: MCPReview) {
            id = review.changes.jobID
            project = review.changes.project.id
            agent = review.changes.agent
            task = review.changes.taskSummary
            status = review.status
            pending = status == .awaitingApproval || review.needsRecovery
        }
    }

    private struct DirectoryStamp: Equatable {
        let inode: UInt64
        let seconds: Int
        let nanoseconds: Int
    }

    @Published private(set) var pendingCount = 0
    @Published private(set) var entries: [Entry] = []
    @Published private(set) var selectedReview: MCPReview?
    @Published var selection: String? {
        didSet {
            guard oldValue != selection else { return }
            message = nil
            loadSelection()
        }
    }
    @Published private(set) var message: String?
    @Published private(set) var busy = false

    private let store = MCPReviewStore(support: reviewSupport())
    private let worker = DispatchQueue(label: "com.collabisland.review", qos: .userInitiated)
    private var timer: Timer?
    private var window: NSWindow?
    private var lastStamp: DirectoryStamp?
    private var requestedJob: String?

    func start() {
        refresh(force: true)
        // 任务目录可能晚于 App 创建。通过目录修改时间发现原子替换和新增记录。
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        #if DEBUG
        if let id = ProcessInfo.processInfo.environment["COLLAB_MCP_REVIEW_JOB"] {
            show(id: id)
        }
        #endif
    }

    func showPending() {
        show(id: entries.first(where: \.pending)?.id)
    }

    func show(id: String? = nil) {
        if let id {
            requestedJob = id
        } else if !entries.contains(where: { $0.id == selection }) {
            selection = entries.first?.id
        }
        if window == nil {
            let view = MCPReviewView(model: self)
            let newWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 620),
                                     styleMask: [.titled, .closable, .miniaturizable, .resizable],
                                     backing: .buffered, defer: false)
            newWindow.title = "项目变更审批"
            newWindow.minSize = NSSize(width: 760, height: 480)
            newWindow.isReleasedWhenClosed = false
            newWindow.acceptsMouseMovedEvents = true
            newWindow.contentViewController = NSHostingController(rootView: view)
            newWindow.center()
            window = newWindow
        }
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        refresh(force: true)
        #if DEBUG
        // 调试：把审批窗口渲染成图片，方便无屏幕权限时验收
        if let out = ProcessInfo.processInfo.environment["COLLAB_REVIEW_RENDER"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                // 截自己的窗口不需要屏幕录制权限
                guard let number = self?.window?.windowNumber,
                      let image = CGWindowListCreateImage(.null, .optionIncludingWindow, CGWindowID(number),
                                                          [.boundsIgnoreFraming, .bestResolution]) else { return }
                let rep = NSBitmapImageRep(cgImage: image)
                try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: out))
            }
        }
        #endif
    }

    func decide(_ decision: MCPReviewDecision, review: MCPReview) {
        guard !busy else { return }
        busy = true
        message = nil
        let id = review.changes.jobID
        let displayedHash = review.hash
        let store = store
        worker.async { [weak self] in
            // 固定按钮点击时所见的哈希，后台读取的新版本不能替换本次批准。
            let result = Result { try store.decide(id, expectedHash: displayedHash, decision: decision) }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.busy = false
                switch result {
                case .success(let updated):
                    if self.selection == id { self.selectedReview = updated }
                case .failure(let error):
                    self.message = (error as? MCPToolError)?.message ?? "无法保存审批操作，请检查本机文件权限。"
                }
                self.refresh(force: true)
            }
        }
    }

    private func refresh(force: Bool = false) {
        guard !busy else { return }
        var info = stat()
        let stamp = lstat(store.root.path, &info) == 0
            ? DirectoryStamp(inode: info.st_ino, seconds: info.st_mtimespec.tv_sec, nanoseconds: info.st_mtimespec.tv_nsec)
            : nil
        guard force || stamp != lastStamp else { return }
        lastStamp = stamp
        let store = store
        worker.async { [weak self] in
            let entries = store.jobIDs().compactMap { id in (try? store.see(id)).map(Entry.init) }.sorted { lhs, rhs in
                if lhs.pending != rhs.pending { return lhs.pending }
                return lhs.id < rhs.id
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.busy else { return }
                self.entries = entries
                self.pendingCount = entries.count(where: \.pending)
                let previous = self.selection
                if let requested = self.requestedJob {
                    self.requestedJob = nil
                    if entries.contains(where: { $0.id == requested }) {
                        self.selection = requested
                    } else {
                        self.selection = nil
                        self.message = "找不到该任务的待审变更。"
                    }
                } else if self.selection == nil {
                    self.selection = entries.first?.id
                }
                if previous == self.selection { self.loadSelection() }
            }
        }
    }

    private func loadSelection() {
        guard let id = selection else { selectedReview = nil; return }
        let store = store
        worker.async { [weak self] in
            // 列表只缓存摘要，完整基线和 diff 内容只载入当前选中的任务。
            let current = try? store.see(id)
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.busy, self.selection == id else { return }
                self.selectedReview = current
            }
        }
    }

}

private struct MCPReviewView: View {
    @ObservedObject var model: MCPReviewWindow
    @State private var selectedFile: String?
    @State private var displayed: DisplayedDiff?

    private struct DisplayedDiff {
        let hash: String
        let path: String
        let text: NSAttributedString
    }

    private var review: MCPReview? {
        guard let review = model.selectedReview, review.changes.jobID == model.selection else { return nil }
        return review
    }

    var body: some View {
        HStack(spacing: 0) {
            List(selection: $model.selection) {
                ForEach(model.entries, id: \.id) { entry in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(entry.project + " · " + agentName(entry.agent)).fontWeight(.medium)
                        Text(label(entry.status)).font(.caption).foregroundStyle(.secondary)
                        Text(verbatim: visual(entry.task)).font(.caption).lineLimit(2)
                    }
                    .padding(.vertical, 4)
                    .tag(entry.id)
                }
            }
            .frame(width: 204)
            Divider()
            if let review {
                details(review)
            } else {
                ContentUnavailableView("项目变更审批", systemImage: "doc.text.magnifyingglass",
                                       description: Text(model.message ?? "有协作任务完成后，待确认的变更会显示在这里。"))
            }
        }
        .onChange(of: model.selection, initial: true) { _, _ in syncSelection(reset: true) }
        .onChange(of: review?.hash) { _, _ in syncSelection(reset: true) }
        .onChange(of: selectedFile) { _, _ in syncSelection() }
    }

    private func details(_ review: MCPReview) -> some View {
        let displayed = displayed.flatMap { current in
            current.hash == review.hash && current.path == selectedFile ? current : nil
        }
        return VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text(review.changes.project.id).font(.title2.weight(.semibold))
                    Spacer()
                    Text(label(review.status)).foregroundStyle(.secondary)
                }
                Text(verbatim: visual(review.changes.project.directory))
                    .font(.caption.monospaced()).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle).help(visual(review.changes.project.directory))
                Text(agentName(review.changes.agent)).font(.subheadline.weight(.semibold))
                Text(verbatim: visual(review.changes.taskSummary)).font(.subheadline).lineLimit(4)
            }
            .textSelection(.enabled)
            Divider()
            HSplitView {
                List(selection: $selectedFile) {
                    ForEach(review.changes.files) { file in
                        Label {
                            Text(verbatim: visual(file.path)).lineLimit(1).truncationMode(.middle)
                        } icon: {
                            Image(systemName: file.before == nil ? "plus.square" : "pencil.line")
                                .foregroundStyle(file.before == nil ? Color.green : Color.accentColor)
                        }
                        .help(visual(file.path))
                        .tag(file.path)
                    }
                }
                .frame(minWidth: 210, idealWidth: 245)
                ReviewDiffScrollView(text: displayed?.text)
                    .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 6))
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    .frame(minWidth: 255, maxWidth: .infinity, maxHeight: .infinity)
            }
            if let message = model.message ?? review.error {
                Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            }
            Divider()
            HStack {
                Text("\(review.changes.files.count) 个文件")
                    .foregroundStyle(.secondary).font(.caption)
                Spacer()
                if model.busy { ProgressView().controlSize(.small) }
                if review.needsRecovery {
                    Button("恢复中断的操作") { model.decide(.recover, review: review) }
                } else if review.canUndo {
                    Button("撤销这次应用") { model.decide(.undo, review: review) }
                } else if review.status == .awaitingApproval || review.status == .conflict {
                    Button("放弃") { model.decide(.discard, review: review) }
                    if review.status == .awaitingApproval {
                        Button("应用改动") { model.decide(.apply, review: review) }
                            .buttonStyle(.borderedProminent)
                            .disabled(displayed == nil)
                    }
                }
            }
            .disabled(model.busy)
        }
        .padding(18)
    }

    private func syncSelection(reset: Bool = false) {
        guard let review else { selectedFile = nil; displayed = nil; return }
        let files = review.changes.files
        if reset || !files.contains(where: { $0.path == selectedFile }) { selectedFile = files.first?.path }
        displayed = files.first(where: { $0.path == selectedFile }).map {
            DisplayedDiff(hash: review.hash, path: $0.path, text: diff($0))
        }
    }

    private func label(_ status: MCPReviewStatus) -> String {
        switch status {
        case .awaitingApproval: return "等待确认"
        case .applied: return "已应用"
        case .discarded: return "已放弃"
        case .conflict: return "存在冲突"
        case .undone: return "已撤销"
        }
    }

    private func agentName(_ raw: String) -> String { raw == "gpt" ? "GPT" : "Gemini" }

    private func diff(_ file: MCPFileChange) -> NSAttributedString {
        let old = lines(file.before?.data ?? Data())
        let new = lines(file.after)
        // 两端共用的上下文只显示各三行，中间完整显示，避免大文件触发二次方 diff 计算。
        var first = 0
        while first < min(old.count, new.count), old[first].utf8.elementsEqual(new[first].utf8) { first += 1 }
        var tail = 0
        while tail < min(old.count, new.count) - first,
              old[old.count - 1 - tail].utf8.elementsEqual(new[new.count - 1 - tail].utf8) { tail += 1 }
        let start = max(0, first - 3)
        let lastOld = old.count - tail
        let lastNew = new.count - tail
        let context = min(tail, 3)
        let hunk = "@@ -\(old.isEmpty ? 0 : start + 1),\(lastOld + context - start) +\(new.isEmpty ? 0 : start + 1),\(lastNew + context - start) @@\n"
        let header = "--- " + (file.before == nil ? "/dev/null" : "a/" + visual(file.path)) + "\n+++ b/" + visual(file.path) + "\n"
        func render(_ rows: ArraySlice<String>, _ prefix: String) -> String {
            rows.map {
                let hasLF = $0.utf8.last == 10
                let line = hasLF ? String(decoding: $0.utf8.dropLast(), as: UTF8.self) : $0
                return prefix + visual(line) + "\n" + (hasLF ? "" : "\\ No newline at end of file\n")
            }.joined()
        }
        let result = NSMutableAttributedString()
        let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        for (text, color) in [
            (header + hunk, NSColor.secondaryLabelColor),
            (render(old[start..<first], " "), NSColor.labelColor),
            (render(old[first..<lastOld], "-"), NSColor.systemRed),
            (render(new[first..<lastNew], "+"), NSColor.systemGreen),
            (render(new[lastNew..<(lastNew + context)], " "), NSColor.labelColor),
        ] {
            result.append(NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color]))
        }
        return result
    }

    private func lines(_ data: Data) -> [String] {
        guard !data.isEmpty else { return [] }
        var rows = String(decoding: data, as: UTF8.self).components(separatedBy: "\n")
        let last = rows.removeLast()
        rows = rows.map { $0 + "\n" }
        if !last.isEmpty { rows.append(last) }
        return rows
    }

    private func visual(_ text: String) -> String {
        text.unicodeScalars.map { scalar in
            if scalar == "\t" { return "\t" }
            if CharacterSet.controlCharacters.contains(scalar) {
                return "\\u{" + String(scalar.value, radix: 16) + "}"
            }
            return String(scalar)
        }.joined()
    }
}

private struct ReviewDiffScrollView: NSViewRepresentable {
    let text: NSAttributedString?

    final class Coordinator {
        var displayed: NSAttributedString?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasHorizontalScroller = true
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false

        // AppKit 文本视图使用左上的零点。不换行，超出部分只在滚动视口内显示。
        let view = NSTextView()
        view.isEditable = false
        view.isSelectable = true
        view.drawsBackground = false
        view.isHorizontallyResizable = true
        view.isVerticallyResizable = true
        view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        view.textContainerInset = NSSize(width: 12, height: 12)
        view.textContainer?.widthTracksTextView = false
        view.textContainer?.heightTracksTextView = false
        view.textContainer?.containerSize = view.maxSize
        scroll.documentView = view
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard text !== context.coordinator.displayed,
              let view = scroll.documentView as? NSTextView,
              let container = view.textContainer, let layout = view.layoutManager else { return }
        context.coordinator.displayed = text
        view.textStorage?.setAttributedString(text ?? NSAttributedString())
        layout.ensureLayout(for: container)
        let content = layout.usedRect(for: container)
        view.setFrameSize(NSSize(width: ceil(content.maxX) + view.textContainerInset.width * 2,
                                 height: ceil(content.maxY) + view.textContainerInset.height * 2))
        scroll.contentView.scroll(to: .zero)
        scroll.reflectScrolledClipView(scroll.contentView)
    }
}

func reviewSupport() -> URL {
    let home = ProcessInfo.processInfo.environment["HOME"].flatMap { path in
        path.hasPrefix("/") ? URL(fileURLWithPath: path, isDirectory: true) : nil
    } ?? FileManager.default.homeDirectoryForCurrentUser
    return home.appendingPathComponent("Library/Application Support/CollabIsland", isDirectory: true)
}

#if DEBUG
// 自动化只能处理 verify.py 建立的隔离 HOME，真实项目审批仍只从窗口进入。
func fixtureSupport() throws -> URL {
    let env = ProcessInfo.processInfo.environment
    let support = reviewSupport()
    let home = support.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .resolvingSymlinksInPath()
    let fixtureRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent(".build").resolvingSymlinksInPath()
    let fixture = home.deletingLastPathComponent()
    guard let passwd = getpwuid(getuid())?.pointee.pw_dir, env["COLLAB_MCP_TESTING"] == "1",
          home.path != URL(fileURLWithPath: String(cString: passwd)).resolvingSymlinksInPath().path,
          home.lastPathComponent == "home",
          fixture.lastPathComponent.hasPrefix("mcp-runtime-verify-"),
          fixture.deletingLastPathComponent().path == fixtureRoot.path else {
        throw MCPToolError("无效的隔离测试环境。")
    }
    return support
}

func runReviewFixture() throws {
    let support = try fixtureSupport()
    let home = support.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .resolvingSymlinksInPath()
    let env = ProcessInfo.processInfo.environment
    guard let id = env["COLLAB_MCP_TEST_JOB"], let hash = env["COLLAB_MCP_TEST_HASH"],
          let action = env["COLLAB_MCP_TEST_DECISION"], let decision = MCPReviewDecision(rawValue: action) else {
        throw MCPToolError("无效的审批测试环境。")
    }
    let store = MCPReviewStore(support: support)
    let current = try store.see(id)
    guard current.changes.project.directory.hasPrefix(home.path + "/") else {
        throw MCPToolError("测试项目必须在隔离 HOME 中。")
    }
    let review = try store.decide(id, expectedHash: hash, decision: decision)
    print(review.status.rawValue)
}
#endif
