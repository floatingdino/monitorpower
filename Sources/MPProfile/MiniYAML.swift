import Foundation

/// A tiny YAML-subset reader, enough for CamillaDSP configs: block mappings and sequences
/// (including sequences at the same indent as their key), single-line flow collections
/// (`[0, 1]`, `{ type: Gain, parameters: { gain: -6 } }`), plain/single/double-quoted scalars,
/// `#` comments, and `---`/`...` markers. Not supported: anchors/aliases, tags, multi-line
/// scalars (`|`, `>`), multi-line flow collections, tabs for indentation.
indirect enum YAMLNode: Equatable {
    case scalar(String, quoted: Bool)
    case map([YAMLEntry])
    case seq([YAMLNode])
    case null

    subscript(key: String) -> YAMLNode? {
        if case .map(let entries) = self { return entries.first { $0.key == key }?.value }
        return nil
    }

    var string: String? {
        if case .scalar(let s, _) = self { return s }
        return nil
    }

    var isNull: Bool {
        switch self {
        case .null: return true
        case .scalar(let s, let quoted): return !quoted && ["null", "Null", "NULL", "~", ""].contains(s)
        default: return false
        }
    }
}

struct YAMLEntry: Equatable {
    var key: String
    var value: YAMLNode
    var line: Int
}

enum MiniYAML {
    struct Line { var indent: Int; var text: String; var number: Int }

    static func parse(_ text: String) throws -> YAMLNode {
        var lines: [Line] = []
        for (i, raw) in splitLines(text).enumerated() {
            let n = i + 1
            let stripped = stripComment(raw)
            let trimmed = stripped.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed == "---" || trimmed == "..." { continue }
            let lead = stripped.prefix { $0 == " " || $0 == "\t" }
            if lead.contains("\t") { throw ProfileCodecError.invalidDocument(line: n, reason: "tab used for indentation") }
            lines.append(Line(indent: lead.count, text: trimmed, number: n))
        }
        guard !lines.isEmpty else { return .null }
        var p = Parser(lines: lines)
        let node = try p.block(indent: lines[0].indent)
        if p.pos < p.lines.count {
            let l = p.lines[p.pos]
            throw ProfileCodecError.invalidDocument(line: l.number, reason: "unexpected indentation")
        }
        return node
    }

    /// Removes a `#` comment that starts the line or follows whitespace, outside quotes.
    static func stripComment(_ s: String) -> String {
        var out = "", quote: Character?, prev: Character = " "
        for ch in s {
            if let q = quote {
                if ch == q { quote = nil }
            } else if ch == "\"" || ch == "'" {
                quote = ch
            } else if ch == "#" && (prev == " " || prev == "\t") {
                break
            }
            out.append(ch); prev = ch
        }
        return out
    }

    struct Parser {
        var lines: [Line]
        var pos = 0

        mutating func block(indent: Int) throws -> YAMLNode {
            guard pos < lines.count else { return .null }
            let l = lines[pos]
            if l.text == "-" || l.text.hasPrefix("- ") { return try sequence(indent: indent) }
            return try mapping(indent: indent)
        }

        mutating func sequence(indent: Int) throws -> YAMLNode {
            var items: [YAMLNode] = []
            while pos < lines.count, lines[pos].indent == indent,
                  lines[pos].text == "-" || lines[pos].text.hasPrefix("- ") {
                let l = lines[pos]
                let rest = l.text == "-" ? "" : String(l.text.dropFirst(2)).trimmingCharacters(in: .whitespaces)
                if rest.isEmpty {
                    pos += 1
                    if pos < lines.count, lines[pos].indent > indent {
                        items.append(try block(indent: lines[pos].indent))
                    } else { items.append(.null) }
                } else if MiniYAML.splitKey(rest) != nil && !rest.hasPrefix("[") && !rest.hasPrefix("{") {
                    // "- key: value" starts a mapping whose entries sit at indent + 2.
                    let childIndent = indent + 2 + (l.text.dropFirst(1).prefix { $0 == " " }.count - 1)
                    lines[pos] = Line(indent: childIndent, text: rest, number: l.number)
                    items.append(try mapping(indent: childIndent))
                } else {
                    pos += 1
                    items.append(try MiniYAML.inline(rest, line: l.number))
                }
            }
            return .seq(items)
        }

        mutating func mapping(indent: Int) throws -> YAMLNode {
            var entries: [YAMLEntry] = []
            while pos < lines.count, lines[pos].indent == indent {
                let l = lines[pos]
                if l.text == "-" || l.text.hasPrefix("- ") { break }
                guard let (key, value) = MiniYAML.splitKey(l.text) else {
                    throw ProfileCodecError.invalidDocument(line: l.number, reason: "expected 'key: value'")
                }
                pos += 1
                let node: YAMLNode
                if !value.isEmpty {
                    node = try MiniYAML.inline(value, line: l.number)
                } else if pos < lines.count, lines[pos].indent > indent {
                    node = try block(indent: lines[pos].indent)
                } else if pos < lines.count, lines[pos].indent == indent,
                          lines[pos].text == "-" || lines[pos].text.hasPrefix("- ") {
                    node = try sequence(indent: indent)
                } else {
                    node = .null
                }
                entries.append(YAMLEntry(key: MiniYAML.unquote(key), value: node, line: l.number))
            }
            if pos < lines.count, lines[pos].indent > indent {
                throw ProfileCodecError.invalidDocument(line: lines[pos].number, reason: "unexpected indentation")
            }
            return .map(entries)
        }
    }

    /// Splits "key: value" at the first ": " (or trailing ":") outside quotes/brackets.
    static func splitKey(_ s: String) -> (String, String)? {
        var quote: Character?, depth = 0
        let chars = Array(s)
        for i in chars.indices {
            let ch = chars[i]
            if let q = quote { if ch == q { quote = nil }; continue }
            switch ch {
            case "\"", "'": quote = ch
            case "[", "{": depth += 1
            case "]", "}": depth -= 1
            case ":" where depth == 0 && (i == chars.count - 1 || chars[i + 1] == " "):
                let key = String(chars[..<i]).trimmingCharacters(in: .whitespaces)
                let value = String(chars[(i + 1)...]).trimmingCharacters(in: .whitespaces)
                return key.isEmpty ? nil : (key, value)
            default: break
            }
        }
        return nil
    }

    static func unquote(_ s: String) -> String {
        if case .scalar(let v, _) = scalar(s) { return v }
        return s
    }

    static func scalar(_ s: String) -> YAMLNode {
        if s.count >= 2, s.hasPrefix("\""), s.hasSuffix("\"") {
            var out = "", escape = false
            for ch in s.dropFirst().dropLast() {
                if escape {
                    switch ch { case "n": out.append("\n"); case "t": out.append("\t"); default: out.append(ch) }
                    escape = false
                } else if ch == "\\" { escape = true } else { out.append(ch) }
            }
            return .scalar(out, quoted: true)
        }
        if s.count >= 2, s.hasPrefix("'"), s.hasSuffix("'") {
            return .scalar(String(s.dropFirst().dropLast()).replacingOccurrences(of: "''", with: "'"), quoted: true)
        }
        return .scalar(s, quoted: false)
    }

    /// Parses an inline value: flow sequence, flow mapping, or scalar.
    static func inline(_ s: String, line: Int) throws -> YAMLNode {
        var p = FlowParser(chars: Array(s), line: line)
        let node = try p.value()
        p.skipSpaces()
        if p.i < p.chars.count {
            throw ProfileCodecError.invalidDocument(line: line, reason: "unexpected text after value")
        }
        return node
    }

    struct FlowParser {
        let chars: [Character]
        let line: Int
        var i = 0

        init(chars: [Character], line: Int) { self.chars = chars; self.line = line }

        mutating func skipSpaces() { while i < chars.count, chars[i] == " " { i += 1 } }

        mutating func value(inFlow: Bool = false) throws -> YAMLNode {
            skipSpaces()
            guard i < chars.count else { return .null }
            if chars[i] == "[" { return try seq() }
            if chars[i] == "{" { return try map() }
            return scalarToken(inFlow: inFlow)
        }

        mutating func scalarToken(inFlow: Bool) -> YAMLNode {
            let start = i
            if chars[i] == "\"" || chars[i] == "'" {
                let q = chars[i]; i += 1
                while i < chars.count, chars[i] != q { if chars[i] == "\\" && q == "\"" { i += 1 }; i += 1 }
                i = min(i + 1, chars.count)
                return MiniYAML.scalar(String(chars[start..<i]))
            }
            while i < chars.count {
                let c = chars[i]
                if inFlow && (c == "," || c == "]" || c == "}") { break }
                if inFlow && c == ":" && (i + 1 == chars.count || chars[i + 1] == " ") { break }
                i += 1
            }
            return MiniYAML.scalar(String(chars[start..<i]).trimmingCharacters(in: .whitespaces))
        }

        mutating func expect(_ c: Character) throws {
            skipSpaces()
            guard i < chars.count, chars[i] == c else {
                throw ProfileCodecError.invalidDocument(line: line, reason: "expected '\(c)' in flow collection")
            }
            i += 1
        }

        mutating func seq() throws -> YAMLNode {
            try expect("[")
            var items: [YAMLNode] = []
            skipSpaces()
            if i < chars.count, chars[i] == "]" { i += 1; return .seq([]) }
            while true {
                items.append(try value(inFlow: true))
                skipSpaces()
                guard i < chars.count else { throw ProfileCodecError.invalidDocument(line: line, reason: "unterminated '['") }
                if chars[i] == "," { i += 1; continue }
                if chars[i] == "]" { i += 1; return .seq(items) }
                throw ProfileCodecError.invalidDocument(line: line, reason: "expected ',' or ']'")
            }
        }

        mutating func map() throws -> YAMLNode {
            try expect("{")
            var entries: [YAMLEntry] = []
            skipSpaces()
            if i < chars.count, chars[i] == "}" { i += 1; return .map([]) }
            while true {
                skipSpaces()
                guard case .scalar(let key, _) = scalarToken(inFlow: true), !key.isEmpty else {
                    throw ProfileCodecError.invalidDocument(line: line, reason: "expected key in flow mapping")
                }
                try expect(":")
                let v = try value(inFlow: true)
                entries.append(YAMLEntry(key: key, value: v, line: line))
                skipSpaces()
                guard i < chars.count else { throw ProfileCodecError.invalidDocument(line: line, reason: "unterminated '{'") }
                if chars[i] == "," { i += 1; continue }
                if chars[i] == "}" { i += 1; return .map(entries) }
                throw ProfileCodecError.invalidDocument(line: line, reason: "expected ',' or '}'")
            }
        }
    }
}
