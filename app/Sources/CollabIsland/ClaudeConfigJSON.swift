import CollabMCP
import Foundation

// Foundation 的 JSON 解析器接受尾逗号和重复键。这里严格扫描语法并保留字段位置，
// 避免重新编码 Claude 的 preferences（例如大整数、未知字段），也不触碰其他 MCP 条目。
struct ClaudeConfigJSON {
    struct Member {
        let key: String
        let keyStart: Int
        let value: Range<Int>
        let comma: Int?
    }

    struct Object {
        let members: [Member]
        let end: Int

        subscript(_ key: String) -> Member? { members.first { $0.key == key } }
    }

    private(set) var bytes: [UInt8]
    private var offset = 0
    private static let invalid = MCPToolError("Claude 配置不是有效的 JSON 对象，未修改。")

    init(_ data: Data) throws {
        guard String(data: data, encoding: .utf8) != nil else { throw Self.invalid }
        bytes = Array(data)
    }

    mutating func root() throws -> Object {
        let root = try object(depth: 0)
        space()
        guard offset == bytes.count else { throw Self.invalid }
        return root
    }

    mutating func servers(in root: Object) throws -> Object? {
        guard let member = root["mcpServers"] else { return nil }
        offset = member.value.lowerBound
        guard peek == 123 else { throw MCPToolError("Claude 配置中的 mcpServers 必须是 JSON 对象。") }
        return try object(depth: 1)
    }

    func data(_ range: Range<Int>) -> Data { Data(bytes[range]) }

    func inserting(_ field: Data, into object: Object) -> Data {
        var result = Data(bytes)
        var insertion = Data()
        let position: Int
        if let last = object.members.last {
            position = last.value.upperBound
            insertion.append(44)
            insertion.append(32)
        } else {
            position = object.end
        }
        insertion.append(field)
        result.insert(contentsOf: insertion, at: position)
        return result
    }

    func removing(_ member: Member, from object: Object) -> Data {
        let start: Int
        let end: Int
        if let comma = member.comma {
            start = member.keyStart
            end = comma + 1
        } else {
            start = object.members.last(where: { $0.keyStart < member.keyStart })?.comma ?? member.keyStart
            end = member.value.upperBound
        }
        var result = Data(bytes)
        result.removeSubrange(start..<end)
        return result
    }

    private var peek: UInt8? { offset < bytes.count ? bytes[offset] : nil }

    private mutating func take(_ byte: UInt8) -> Bool {
        guard peek == byte else { return false }
        offset += 1
        return true
    }

    private mutating func require(_ byte: UInt8) throws {
        guard take(byte) else { throw Self.invalid }
    }

    private mutating func space() {
        while let byte = peek, [9, 10, 13, 32].contains(byte) { offset += 1 }
    }

    private mutating func object(depth: Int) throws -> Object {
        space()
        try require(123)
        space()
        if take(125) { return Object(members: [], end: offset - 1) }
        var members: [Member] = []
        var keys = Set<Data>()
        repeat {
            space()
            let keyStart = offset
            let key = try string()
            // JSON 键按 Unicode 码点比较，Swift String 会额外合并规范等价的拼写。
            guard keys.insert(Data(key.utf8)).inserted else { throw Self.invalid }
            space()
            try require(58)
            space()
            let start = offset
            try value(depth: depth + 1)
            let range = start..<offset
            space()
            let comma = take(44) ? offset - 1 : nil
            members.append(Member(key: key, keyStart: keyStart, value: range, comma: comma))
            if comma == nil { break }
        } while true
        try require(125)
        return Object(members: members, end: offset - 1)
    }

    private mutating func value(depth: Int) throws {
        guard depth < 256 else { throw Self.invalid }
        switch peek {
        case 123: _ = try object(depth: depth)
        case 91:
            offset += 1
            space()
            if take(93) { return }
            repeat {
                space()
                try value(depth: depth + 1)
                space()
            } while take(44)
            try require(93)
        case 34: _ = try string()
        case 116: try literal("true")
        case 102: try literal("false")
        case 110: try literal("null")
        default:
            _ = take(45)
            if !take(48) { try digits() }
            if take(46) { try digits() }
            if take(69) || take(101) {
                if !take(43) { _ = take(45) }
                try digits()
            }
        }
    }

    private mutating func literal(_ word: String) throws {
        for byte in word.utf8 { try require(byte) }
    }

    private mutating func digits() throws {
        let start = offset
        while let byte = peek, (48...57).contains(byte) { offset += 1 }
        guard offset > start else { throw Self.invalid }
    }

    private mutating func string() throws -> String {
        let start = offset
        try require(34)
        while let byte = peek, byte >= 32 {
            offset += 1
            if byte == 34 {
                // 交给 Foundation 校验转义和 Unicode 代理对。传入的切片只含一个字符串。
                guard let decoded = (try? JSONSerialization.jsonObject(with: data(start..<offset),
                                                                      options: .fragmentsAllowed)) as? String else {
                    throw Self.invalid
                }
                return decoded
            }
            if byte == 92 {
                guard let escaped = peek, escaped >= 32 else { throw Self.invalid }
                offset += 1
            }
        }
        throw Self.invalid
    }
}
