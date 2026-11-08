import Foundation
import MetalUI
import Testing
@testable import MetalFlowKit

@Suite struct DiffSyntaxTests {
    /// The text of each token of `line`, with its kind.
    func found(_ line: String, _ language: DiffSyntax.Language?) -> [(String, DiffSyntax.Kind)] {
        let chars = Array(line)
        return DiffSyntax.tokens(in: line, language: language).map { (String(chars[$0.range]), $0.kind) }
    }

    @Test func extensionsMapToLanguages() {
        #expect(DiffSyntax.language(forPath: "Sources/A.swift") == .swift)
        #expect(DiffSyntax.language(forPath: "tool.PY") == .python)
        for ext in ["js", "jsx", "ts", "tsx"] { #expect(DiffSyntax.language(forPath: "a.\(ext)") == .javascript) }
        #expect(DiffSyntax.language(forPath: "package.json") == .json)
        for ext in ["sh", "bash", "zsh"] { #expect(DiffSyntax.language(forPath: "run.\(ext)") == .shell) }
        #expect(DiffSyntax.language(forPath: "README.md") == .markdown)
        #expect(DiffSyntax.language(forPath: "Makefile") == nil)
        #expect(DiffSyntax.language(forPath: "image.png") == nil)
        #expect(DiffSyntax.language(forPath: "dir.swift/file") == nil)
    }

    @Test func swiftTokens() {
        let tokens = found("let x = 42 // answer \"no\"", .swift)
        #expect(tokens.count == 3)
        #expect(tokens.map(\.0) == ["let", "42", "// answer \"no\""])
        #expect(tokens.map(\.1) == [.keyword, .number, .comment])
        let string = found("return \"a\\\"b\" + x1", .swift)
        #expect(string.map(\.0) == ["return", "\"a\\\"b\""])
        #expect(string[1].1 == .string)
    }

    @Test func pythonTokens() {
        let tokens = found("def f(n): return 'hi' # 3", .python)
        #expect(tokens.map(\.1) == [.keyword, .keyword, .string, .comment])
        #expect(tokens[2].0 == "'hi'")
        #expect(tokens[3].0 == "# 3")
        #expect(found("x = 3.14", .python).map(\.0) == ["3.14"])
        #expect(found("value2 = a1", .python).isEmpty, "digits inside identifiers are not numbers")
    }

    @Test func otherLanguages() {
        #expect(found("{\"a\": [1, true]}", .json).map(\.1) == [.string, .number, .keyword])
        #expect(found("echo $# # note", .shell).map(\.0) == ["# note"])
        #expect(found("## Title", .markdown).map(\.1) == [.keyword])
        #expect(found("use `code` here", .markdown).map(\.0) == ["`code`"])
        #expect(found("const a = `t`", .javascript).map(\.1) == [.keyword, .string])
    }

    @Test func unknownLanguageHasNoTokens() {
        #expect(DiffSyntax.tokens(in: "let x = 1 // c", language: nil).isEmpty)
        #expect(DiffSyntax.tokens(in: "let x = 1 // c", language: DiffSyntax.language(forPath: "a.xyz")).isEmpty)
    }

    @MainActor
    @Test func highlightingKeepsTheText() {
        let diff = """
        diff --git a/a.swift b/a.swift
        --- a/a.swift
        +++ b/a.swift
        @@ -1,2 +1,2 @@
         let a = 1
        -var b = "x" // old
        +var b = "y" // new
        """
        let chunks = diffAttributed(diff)
        #expect(chunks.map { String($0.characters) }.joined() == diff + "\n")
        let hunk = chunks[1]
        let keyword = hunk.runs.first { String(hunk[$0.range].characters) == "var" }
        #expect(keyword?.foregroundColor == Palette.accent)
        #expect(hunk.runs.contains { String(hunk[$0.range].characters) == "\"y\"" && $0.foregroundColor == Palette.warn })
        #expect(hunk.runs.contains { String(hunk[$0.range].characters).hasPrefix("// new") && $0.foregroundColor == Palette.muted })
        // The +/- backgrounds stay on the coloured tokens too.
        #expect(hunk.runs.filter { String(hunk[$0.range].characters) == "var" }.allSatisfy { $0.backgroundColor != nil })
    }

    @MainActor
    @Test func unknownExtensionStaysPlain() {
        let chunks = diffAttributed("diff --git a/a.txt b/a.txt\n@@ -1 +1 @@\n+let x = 1\n")
        #expect(chunks[1].runs.allSatisfy { $0.foregroundColor == Palette.muted || $0.foregroundColor == Palette.ok })
    }
}
