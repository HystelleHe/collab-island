import Foundation

struct RuleMatcher {
    struct Rule: Decodable {
        let enabled: Bool
        let pattern: String
        var target: String
        let kind: String
        let label: String
        let selfLogged: Bool

        init(_ pattern: String, _ target: String, _ label: String, selfLogged: Bool = false) {
            self.enabled = true
            self.pattern = pattern
            self.target = target
            self.kind = ""
            self.label = label
            self.selfLogged = selfLogged
        }
    }

    private static let defaults = [
        Rule("codex exec", "gpt", "调用 Codex"),
        Rule("agy -p", "gemini", "调用 Gemini"),
        Rule("gemini -p", "gemini", "调用 Gemini"),
        Rule("claude -p", "claude", "调用 Claude"),
        Rule("ask_gpt.sh", "gpt", "", selfLogged: true),
        Rule("ask_gemini.sh", "gemini", "", selfLogged: true),
        Rule("collab-hook wrap", "", "派发任务", selfLogged: true),
        Rule("collab-island wrap", "", "派发任务", selfLogged: true),
    ]
    private static let wrappers: Set<String> = ["env", "nohup", "time", "exec", "command"]

    let support: URL

    func match(_ command: String) throws -> Rule? {
        guard let segments = ShellWords.segments(command) else { return nil }
        let commands = segments.map { words in
            words.drop { word in
                Self.wrappers.contains(Self.basename(word))
                    || word.range(of: "^[A-Za-z_][A-Za-z0-9_]*=", options: .regularExpression) != nil
            }
        }
        for var rule in try rules() where rule.enabled {
            guard let segments = ShellWords.segments(rule.pattern), segments.count == 1,
                  let pattern = segments.first, let name = pattern.first else { continue }
            let executable = Self.basename(name)
            let subcommand = pattern.dropFirst().first
            guard let words = commands.first(where: { words in
                words.first.map(Self.basename) == executable
                    && (subcommand == nil || words.dropFirst().first == subcommand)
            }) else { continue }
            if rule.selfLogged, subcommand == "wrap", ["collab-hook", "collab-island"].contains(executable) {
                rule.target = parseWrap(words.dropFirst(2))?.options["--to"] ?? rule.target
            }
            return rule
        }
        return nil
    }

    private func rules() throws -> [Rule] {
        let url = support.appendingPathComponent("rules.json")
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch let error as NSError where error.domain == NSCocoaErrorDomain
            && error.code == NSFileReadNoSuchFileError {
            return Self.defaults
        }
        return try JSONDecoder().decode([Rule].self, from: data)
    }

    private static func basename(_ word: String) -> String {
        word.split(separator: "/").last.map(String.init) ?? word
    }
}

private enum ShellWords {
    static func segments(_ command: String) -> [[String]]? {
        let characters = Array(command.unicodeScalars)
        var index = 0
        var quote: Unicode.Scalar?
        var word: String?
        var words: [String] = []
        var segments: [[String]] = []

        func append(_ character: Unicode.Scalar) {
            if word == nil { word = "" }
            word?.unicodeScalars.append(character)
        }
        func finishWord() {
            if let word { words.append(word) }
            word = nil
        }
        func finishSegment() {
            finishWord()
            if !words.isEmpty { segments.append(words) }
            words.removeAll()
        }

        // 引号内的管道符和分号是普通字符，空引号也会产生一个词。
        while index < characters.count {
            let character = characters[index]
            let next = index + 1 < characters.count ? characters[index + 1] : nil
            index += 1
            if character == quote {
                quote = nil
            } else if character == "\\" && quote != "'" {
                guard let next else { return nil }
                if quote == nil || ["$", "`", "\"", "\\", "\n"].contains(next) {
                    index += 1
                    if next != "\n" { append(next) }
                } else {
                    append(character)
                }
            } else if quote != nil {
                append(character)
            } else if character == "'" || character == "\"" {
                quote = character
                if word == nil { word = "" }
            } else if character == ";" || character == "|" || (character == "&" && next == "&") {
                finishSegment()
                if (character == "|" || character == "&") && next == character { index += 1 }
            } else if character == " " || character == "\t" || character == "\n" || character == "\r" {
                finishWord()
            } else {
                append(character)
            }
        }
        guard quote == nil else { return nil }
        finishSegment()
        return segments
    }
}
