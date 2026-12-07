import Foundation
import Testing
import UIKit
@testable import T3Code

@Suite("Chat and file syntax highlighting UI")
struct FeatureSyntaxUIHighlightTests {
    @Test
    @MainActor
    func chatCodeBlocksHighlightKnownLanguagesAndFallbackForPlainOrOversized() throws {
        let swiftCode = "struct Greeting {\n    let message = \"hello\"\n}\n"
        let tokens = try #require(MarkdownCodeSyntaxHighlighter.tokens(for: swiftCode, language: "swift"))
        #expect(tokens.contains { !$0.isPlain })

        // Repeated calls hit the token cache cleanly.
        let cached = try #require(MarkdownCodeSyntaxHighlighter.tokens(for: swiftCode, language: "swift"))
        #expect(cached == tokens)

        let baseColor = T3Colors.uiTextPrimary
        let font = UIFont.monospacedSystemFont(ofSize: 14, weight: .regular)
        let attributed = try #require(
            MarkdownCodeSyntaxHighlighter.attributedString(
                code: swiftCode,
                language: "swift",
                font: font,
                baseColor: baseColor,
                lineSpacing: 3,
                wrapsLines: true
            )
        )
        #expect(attributed.string == swiftCode)

        // Unsupported or nil language returns nil so MarkdownSelectableTextAttributes uses plain monospace.
        #expect(MarkdownCodeSyntaxHighlighter.tokens(for: swiftCode, language: nil) == nil)
        #expect(MarkdownCodeSyntaxHighlighter.tokens(for: swiftCode, language: "plaintext") == nil)
        #expect(MarkdownCodeSyntaxHighlighter.tokens(for: swiftCode, language: "unknownlang-xyz") == nil)

        // Oversized code blocks bypass lexing to avoid main-thread stalls.
        let hugeCode = String(repeating: "let x = 1\n", count: (MarkdownCodeSyntaxHighlighter.maximumUTF16Length / 10) + 10)
        #expect(hugeCode.utf16.count > MarkdownCodeSyntaxHighlighter.maximumUTF16Length)
        #expect(MarkdownCodeSyntaxHighlighter.tokens(for: hugeCode, language: "swift") == nil)
    }

    @Test
    func filePreviewHighlighterResolvesByPathAndPreservesMultilineAndPlainFallbacks() {
        let source = "/* multi\nline comment */\nconst value: number = 42;\n"
        let lines = FeatureFileSyntaxHighlighter.lines(
            text: source,
            language: nil,
            filePath: "src/app/index.ts"
        )
        #expect(lines.count >= 3)
        #expect(lines[0].number == 1)
        #expect(lines[1].number == 2)
        #expect(lines[2].number == 3)
        // Both comment lines and TypeScript keywords/numbers produce highlighted tokens.
        #expect(lines[0].segments.contains { !$0.isPlain })
        #expect(lines[1].segments.contains { !$0.isPlain })
        #expect(lines[2].segments.contains { !$0.isPlain })

        // Plain/unknown files keep exact line numbering with plain segments only.
        let plainLines = FeatureFileSyntaxHighlighter.lines(
            text: "alpha\n\nbeta",
            language: nil,
            filePath: "NOTES.unknownext"
        )
        #expect(plainLines.count == 3)
        let firstLinePlain = plainLines[0].segments.allSatisfy { $0.isPlain }
        #expect(firstLinePlain)
        #expect(plainLines[1].segments.isEmpty)
        #expect(plainLines[2].segments.map(\.text) == ["beta"])
    }

    @Test
    func filePreviewHighlighterGuardsHugeFilesByLengthAndLineCount() {
        let manyLines = (0...FeatureFileSyntaxHighlighter.maximumHighlightedLines)
            .map { "let v\($0) = \($0)" }
            .joined(separator: "\n")
        let guardedByLines = FeatureFileSyntaxHighlighter.lines(
            text: manyLines,
            language: "swift",
            filePath: "Huge.swift"
        )
        #expect(guardedByLines.count == FeatureFileSyntaxHighlighter.maximumHighlightedLines + 1)
        let allGuardedLinesPlain = guardedByLines.allSatisfy { line in line.segments.allSatisfy { $0.isPlain } }
        #expect(allGuardedLinesPlain)

        let hugePayload = String(
            repeating: "const a = 1;\n",
            count: (FeatureFileSyntaxHighlighter.maximumHighlightedUTF16Length / 13) + 20
        )
        let guardedByLength = FeatureFileSyntaxHighlighter.lines(
            text: hugePayload,
            language: "typescript",
            filePath: "bundle.ts"
        )
        #expect(!guardedByLength.isEmpty)
        let allLengthGuardedPlain = guardedByLength.allSatisfy { line in line.segments.allSatisfy { $0.isPlain } }
        #expect(allLengthGuardedPlain)
    }
}
