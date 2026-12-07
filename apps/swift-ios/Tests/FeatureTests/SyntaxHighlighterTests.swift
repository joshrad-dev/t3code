import Foundation
import Testing
import UIKit
@testable import T3Code

struct SyntaxHighlighterTests {
    @Test func resolvesLanguagesByNameAliasAndFilePath() {
        let highlighter = T3SyntaxHighlighter.shared

        #expect(highlighter.languageID(for: "swift") == 132)
        #expect(highlighter.languageID(for: "language-typescript") == 136)
        #expect(highlighter.languageID(for: "  .TSX  ") == 139)
        #expect(highlighter.languageID(for: "c++") == 25)
        #expect(highlighter.languageID(for: "zsh") == 11)
        #expect(highlighter.languageID(for: "unknown-lang") == 0)

        #expect(highlighter.languageID(for: nil, filePath: "Sources/App/Main.swift") == 132)
        #expect(highlighter.languageID(for: nil, filePath: "apps/web/Dockerfile") == 35)
        #expect(highlighter.languageID(for: nil, filePath: "Makefile") == 86)
        #expect(highlighter.languageID(for: nil, filePath: ".env.local") == 36)
        #expect(highlighter.languageID(for: nil, filePath: "Resources/Info.plist") == 150)
        #expect(highlighter.languageID(for: nil, filePath: "Shaders/Blur.metal") == 25)
        #expect(highlighter.languageID(for: nil, filePath: "README.unknownext") == 0)
    }

    @Test func tokenizesSwiftAndTypeScriptWithValidUTF16Ranges() {
        let highlighter = T3SyntaxHighlighter.shared
        let swiftCode = """
        // Greeting helper
        struct Greeter {
            let icon = "🚀"
            func hello(_ name: String) -> String {
                return "Hi, \\(name)"
            }
        }
        """
        let nsSwift = swiftCode as NSString
        let tokens = highlighter.tokens(for: swiftCode, language: "swift")
        #expect(!tokens.isEmpty)
        #expect(tokens.contains { !$0.isPlain })
        for token in tokens {
            #expect(token.range.location >= 0)
            #expect(token.range.location + token.range.length <= nsSwift.length)
            #expect(nsSwift.substring(with: token.range) == token.text)
        }

        let tsCode = "export const count: number = 42;\n"
        let tsTokens = highlighter.tokens(for: tsCode, language: "ts")
        #expect(tsTokens.contains { !$0.isPlain })
        #expect(tsTokens.map(\.text).joined() == "export const count: number = 42;")
    }

    @Test func groupsLinesAndPreservesMultiLineContext() {
        let highlighter = T3SyntaxHighlighter.shared
        let source = "/* block\ncomment */\nlet x = 1"
        let lines = highlighter.lineTokens(for: source, language: "swift")
        #expect(lines.count == 3)
        #expect(lines[0].allSatisfy { $0.lineIndex == 0 })
        #expect(lines[1].allSatisfy { $0.lineIndex == 1 })
        #expect(lines[2].allSatisfy { $0.lineIndex == 2 })
        #expect(lines[1].contains { !$0.isPlain })
    }

    @Test func collapsesOverlongMinifiedLineToSinglePlainToken() {
        let highlighter = T3SyntaxHighlighter.shared
        let longLine = "const x = \"" + String(repeating: "a", count: 1_200) + "\";"
        let lines = highlighter.lineTokens(for: longLine, language: "javascript")
        #expect(lines.count == 1)
        #expect(lines[0].count == 1)
        #expect(lines[0][0].tokenID == 0)
        #expect(lines[0][0].text == longLine)
    }

    @Test func buildsAttributedStringAndAttributedLines() {
        let highlighter = T3SyntaxHighlighter.shared
        let code = "let value = 123\nprint(value)"
        let font = UIFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        let baseColor = UIColor.label

        let attributed = highlighter.attributedString(
            for: code,
            language: "swift",
            font: font,
            baseColor: baseColor
        )
        #expect(attributed.string == code)

        var distinctColors = Set<UIColor>()
        attributed.enumerateAttribute(
            .foregroundColor,
            in: NSRange(location: 0, length: attributed.length)
        ) { value, _, _ in
            if let color = value as? UIColor {
                distinctColors.insert(color)
            }
        }
        #expect(distinctColors.count > 1)

        let lines = highlighter.attributedLines(
            for: code,
            language: "swift",
            font: font,
            baseColor: baseColor
        )
        #expect(lines.count == 2)
        #expect(lines[0].string == "let value = 123")
        #expect(lines[1].string == "print(value)")
    }

    @Test func serializesConcurrentTokenizationSafely() async {
        let highlighter = T3SyntaxHighlighter.shared
        let samples: [(String, String)] = [
            ("func a() -> Int { return 1 }", "swift"),
            ("const b: string = 'hello';", "typescript"),
            ("def c(x):\n    return x + 1", "python"),
            ("{\"key\": true, \"num\": 42}", "json"),
        ]

        await withTaskGroup(of: Bool.self) { group in
            for iteration in 0 ..< 24 {
                let sample = samples[iteration % samples.count]
                group.addTask {
                    let tokens = highlighter.tokens(for: sample.0, language: sample.1)
                    return !tokens.isEmpty && tokens.contains { !$0.isPlain }
                }
            }
            for await ok in group {
                #expect(ok)
            }
        }
    }
}
