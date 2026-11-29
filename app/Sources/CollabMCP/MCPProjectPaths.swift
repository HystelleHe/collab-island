import Foundation

package enum MCPProjectPaths {
    private static let excluded = Set([
        "node_modules", "vendor", "build", "dist", "deriveddata", "__pycache__", "target",
        "agents.md", "claude.md", "gemini.md", "mcp_config.json", "mcp.json", "hooks.json",
        "id_rsa", "id_ed25519", "auth.json", "token.json", "tokens.json", "service-account.json",
        "secrets", "credentials", "keychains", "git-credentials", "project-grants.json",
    ])
    private static let sensitive = ["secret", "credential", "apikey", "api-key", "api_key", "private-key", "access-token", "refresh-token", "password", "passwd"]
    private static let keyExtensions = Set(["key", "p12", "pfx", "pem", "keystore", "mobileprovision"])
    private static let protectedDirectories: Set<String> = [
        ".git", ".hg", ".svn", ".ssh", ".aws", ".gnupg", ".codex", ".gemini", ".antigravity",
    ]

    static func safeGrantRoot(_ path: String, support: URL) -> Bool {
        let dir = key(path)
        let runtime = key(support.resolvingSymlinksInPath().path)
        return dir != runtime && !dir.hasPrefix(runtime + "/") && !runtime.hasPrefix(dir + "/")
            && !path.split(separator: "/").contains {
                protectedDirectories.contains(key(String($0)))
                    || ["credentials", "secrets", "keychains"].contains(key(String($0)))
            }
    }

    package static func allowed(_ name: String) -> Bool {
        let lower = name.lowercased()
        return !lower.isEmpty && !lower.hasPrefix(".") && !lower.hasSuffix(".env")
            && !excluded.contains(lower) && !keyExtensions.contains(URL(fileURLWithPath: lower).pathExtension)
            && !sensitive.contains(where: lower.contains)
    }

    package static func components(_ path: String) throws -> [String] {
        let parts = path.components(separatedBy: "/")
        guard path.utf8.count <= 1024, parts.count <= 32,
              !path.contains("\\"), !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              parts.allSatisfy({ $0.utf8.count <= 255 && allowed($0) }) else {
            throw MCPToolError("写入被拒绝：路径必须位于授权项目内，且不能是隐藏项、凭证或排除项。")
        }
        return parts
    }

    package static func key(_ path: String) -> String {
        path.precomposedStringWithCanonicalMapping.folding(options: [.caseInsensitive], locale: nil)
    }
}
