import Foundation

public struct CollabPaths {
    public static let bundleIdentifier = "local.ai-collab.island.native"
    public let home: URL
    public let dataDirectory: URL

    public init(environment: [String: String] = ProcessInfo.processInfo.environment, home: URL? = nil) {
        let base = home ?? environment["HOME"].flatMap { path in
            path.hasPrefix("/") ? URL(fileURLWithPath: path, isDirectory: true) : nil
        } ?? FileManager.default.homeDirectoryForCurrentUser
        self.home = base
        let standard = base.appendingPathComponent("Library/Application Support/CollabIsland/data", isDirectory: true)
        let legacy = base.appendingPathComponent("ai-collab/viz/data", isDirectory: true)
        let files = FileManager.default
        var isDirectory: ObjCBool = false
        if let path = environment["COLLAB_DATA_DIR"], !path.isEmpty {
            dataDirectory = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
        } else if !files.fileExists(atPath: standard.path),
                  files.fileExists(atPath: legacy.path, isDirectory: &isDirectory), isDirectory.boolValue {
            // 旧目录原地使用，避免复制或覆盖已有记录。
            dataDirectory = legacy
        } else {
            dataDirectory = standard
        }
    }

    public var installedScripts: URL {
        home.appendingPathComponent("Library/Application Support/CollabIsland/bin/scripts", isDirectory: true)
    }

    public static func bundledScripts(executable: URL? = Bundle.main.executableURL) -> URL? {
        let macOS = executable?.deletingLastPathComponent()
        guard let macOS, macOS.lastPathComponent == "MacOS" else { return nil }
        let contents = macOS.deletingLastPathComponent()
        guard contents.lastPathComponent == "Contents",
              contents.deletingLastPathComponent().pathExtension.lowercased() == "app" else { return nil }
        return contents.appendingPathComponent("Resources/scripts", isDirectory: true)
    }

    public func scripts(executable: URL? = Bundle.main.executableURL) -> URL? {
        guard let executable else { return nil }
        let resolved = executable.resolvingSymlinksInPath()
        if let bundled = Self.bundledScripts(executable: resolved) { return bundled }
        let installed = installedScripts.deletingLastPathComponent().appendingPathComponent("collab-hook")
        if resolved == installed.resolvingSymlinksInPath() { return installedScripts }
        #if DEBUG
        // SwiftPM 调试二进制没有 App Bundle，可直接运行同一份仓库脚本。
        return URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("scripts", isDirectory: true)
        #else
        return nil
        #endif
    }
}
