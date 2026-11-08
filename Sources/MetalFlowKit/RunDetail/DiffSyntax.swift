import Foundation

/// A small, dependency-free syntax tokenizer for diff lines: keywords, string literals, line comments and numbers
/// for a handful of languages, chosen by the file's extension. It looks at one line at a time, so block comments and
/// multi-line strings are not recognised (a continuation line is left uncoloured). Pure: no UI types.
enum DiffSyntax {
    enum Language: Equatable {
        case swift, python, javascript, json, shell, markdown
    }

    enum Kind: Equatable {
        case keyword, string, comment, number
    }

    /// A coloured stretch of a line, as a range of `Character` offsets into it.
    struct Token: Equatable {
        let range: Range<Int>
        let kind: Kind
    }

    /// The language of a file path by its extension (case-insensitive); nil for anything else.
    static func language(forPath path: String) -> Language? {
        guard let dot = path.lastIndex(of: "."), path[dot...].count > 1,
              !path[dot...].contains("/") else { return nil }
        switch path[path.index(after: dot)...].lowercased() {
        case "swift": return .swift
        case "py": return .python
        case "js", "jsx", "mjs", "cjs", "ts", "tsx", "mts", "cts": return .javascript
        case "json": return .json
        case "sh", "bash", "zsh": return .shell
        case "md", "markdown": return .markdown
        default: return nil
        }
    }

    /// The tokens of one line of `language`, in order and not overlapping. No language, no tokens.
    static func tokens(in line: String, language: Language?) -> [Token] {
        guard let language else { return [] }
        let chars = Array(line)
        if language == .markdown { return markdownTokens(chars) }

        let spec = Spec.of(language)
        var tokens: [Token] = []
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if spec.lineComments.contains(where: { starts(chars, i, $0) })
                && (language != .shell || i == 0 || chars[i - 1].isWhitespace) {
                tokens.append(Token(range: i..<chars.count, kind: .comment))
                break
            }
            if spec.quotes.contains(c) {
                let end = stringEnd(chars, from: i)
                tokens.append(Token(range: i..<end, kind: .string))
                i = end
            } else if c.isASCII && c.isNumber && (i == 0 || !isIdentifier(chars[i - 1])) {
                var end = i + 1
                while end < chars.count, isIdentifier(chars[end]) || chars[end] == "." { end += 1 }
                tokens.append(Token(range: i..<end, kind: .number))
                i = end
            } else if isIdentifierStart(c) {
                var end = i + 1
                while end < chars.count, isIdentifier(chars[end]) { end += 1 }
                if spec.keywords.contains(String(chars[i..<end])) {
                    tokens.append(Token(range: i..<end, kind: .keyword))
                }
                i = end
            } else {
                i += 1
            }
        }
        return tokens
    }

    // MARK: - Private

    private struct Spec {
        let keywords: Set<String>
        let lineComments: [String]
        let quotes: [Character]

        static func of(_ language: Language) -> Spec {
            switch language {
            case .swift: return Spec(keywords: swiftKeywords, lineComments: ["//"], quotes: ["\""])
            case .python: return Spec(keywords: pythonKeywords, lineComments: ["#"], quotes: ["\"", "'"])
            case .javascript: return Spec(keywords: javascriptKeywords, lineComments: ["//"], quotes: ["\"", "'", "`"])
            case .json: return Spec(keywords: ["true", "false", "null"], lineComments: [], quotes: ["\""])
            case .shell: return Spec(keywords: shellKeywords, lineComments: ["#"], quotes: ["\"", "'"])
            case .markdown: return Spec(keywords: [], lineComments: [], quotes: [])
            }
        }
    }

    private static let swiftKeywords: Set<String> = [
        "associatedtype", "async", "await", "break", "case", "catch", "class", "continue", "default", "defer", "deinit",
        "do", "else", "enum", "extension", "fallthrough", "false", "fileprivate", "final", "for", "func", "guard", "if",
        "import", "in", "init", "inout", "internal", "is", "let", "nil", "nonisolated", "open", "operator", "override",
        "private", "protocol", "public", "repeat", "return", "self", "Self", "static", "struct", "subscript", "super",
        "switch", "throw", "throws", "true", "try", "typealias", "var", "where", "while", "actor", "some", "any",
        "rethrows", "as",
    ]

    private static let pythonKeywords: Set<String> = [
        "and", "as", "assert", "async", "await", "break", "class", "continue", "def", "del", "elif", "else", "except",
        "False", "finally", "for", "from", "global", "if", "import", "in", "is", "lambda", "None", "nonlocal", "not",
        "or", "pass", "raise", "return", "True", "try", "while", "with", "yield",
    ]

    private static let javascriptKeywords: Set<String> = [
        "async", "await", "break", "case", "catch", "class", "const", "continue", "default", "delete", "do", "else",
        "enum", "export", "extends", "false", "finally", "for", "function", "if", "implements", "import", "in",
        "instanceof", "interface", "let", "new", "null", "of", "private", "protected", "public", "readonly", "return",
        "static", "super", "switch", "this", "throw", "true", "try", "type", "typeof", "undefined", "var", "void",
        "while", "yield",
    ]

    private static let shellKeywords: Set<String> = [
        "if", "then", "else", "elif", "fi", "for", "while", "until", "do", "done", "case", "esac", "in", "function",
        "return", "exit", "export", "local", "readonly", "set", "unset", "source", "select",
    ]

    private static func starts(_ chars: [Character], _ index: Int, _ prefix: String) -> Bool {
        let p = Array(prefix)
        return index + p.count <= chars.count && Array(chars[index..<index + p.count]) == p
    }

    private static func isIdentifierStart(_ c: Character) -> Bool { c == "_" || c == "$" || c.isLetter }
    private static func isIdentifier(_ c: Character) -> Bool { isIdentifierStart(c) || c.isNumber }

    /// The end of the string starting at `start` (a quote): after the closing quote, or the line end if unterminated.
    private static func stringEnd(_ chars: [Character], from start: Int) -> Int {
        let quote = chars[start]
        var i = start + 1
        while i < chars.count {
            if chars[i] == "\\" { i += 2; continue }
            if chars[i] == quote { return i + 1 }
            i += 1
        }
        return chars.count
    }

    /// Headings (`#`…) are keywords as a whole line, list markers and `code spans` are coloured.
    private static func markdownTokens(_ chars: [Character]) -> [Token] {
        var hashes = 0
        while hashes < chars.count, chars[hashes] == "#" { hashes += 1 }
        if hashes > 0, hashes <= 6, hashes == chars.count || chars[hashes] == " " {
            return [Token(range: 0..<chars.count, kind: .keyword)]
        }
        var tokens: [Token] = []
        var i = 0
        while i < chars.count {
            if chars[i] == "`" {
                if let close = chars[(i + 1)...].firstIndex(of: "`") {
                    tokens.append(Token(range: i..<close + 1, kind: .string))
                    i = close + 1
                } else {
                    tokens.append(Token(range: i..<chars.count, kind: .string))
                    break
                }
            } else {
                i += 1
            }
        }
        return tokens
    }
}
