import Foundation
import Testing
@testable import T3Code

struct NativeReviewDiffAdapterTests {
    @Test func convertsReviewFileLinesWordSpansAndSyntaxTokens() {
        let file = FeatureReviewFile(
            path: "Sources/Greeter.swift",
            change: .modified,
            additions: 1,
            deletions: 1,
            lines: [
                FeatureDiffLine(id: "h1", kind: .hunk, text: "@@ -1,3 +1,3 @@"),
                FeatureDiffLine(id: "l1", kind: .context, oldLine: 1, newLine: 1, text: "struct Greeter {"),
                FeatureDiffLine(
                    id: "l2",
                    kind: .deletion,
                    oldLine: 2,
                    newLine: nil,
                    text: "    let greeting = \"hi 🚀\"",
                    spans: [
                        FeatureDiffTextSpan(text: "    let greeting = \"", kind: .unchanged),
                        FeatureDiffTextSpan(text: "hi 🚀", kind: .changed),
                        FeatureDiffTextSpan(text: "\"", kind: .unchanged),
                    ]
                ),
                FeatureDiffLine(
                    id: "l3",
                    kind: .addition,
                    oldLine: nil,
                    newLine: 2,
                    text: "    let greeting = \"hello 🚀\""
                ),
                FeatureDiffLine(id: "l4", kind: .context, oldLine: 3, newLine: 3, text: "}"),
            ]
        )

        let darkPayload = FeatureReviewDiffBuilder.buildReviewFile(
            file: file,
            lines: file.lines,
            isDark: true,
            includeFileHeader: true
        )

        #expect(darkPayload.rows.count == 6)
        #expect(darkPayload.rows[0].kind == "file")
        #expect(darkPayload.rows[0].filePath == "Sources/Greeter.swift")
        #expect(darkPayload.rows[0].additions == 1)
        #expect(darkPayload.rows[0].deletions == 1)
        #expect(darkPayload.rows[1].kind == "hunk")
        #expect(darkPayload.rows[2].change == "context")
        #expect(darkPayload.rows[3].change == "delete")
        #expect(darkPayload.rows[4].change == "add")

        // UTF-16 range for "hi 🚀": prefix is 20 UTF-16 units, "hi 🚀" is 5 UTF-16 units (h, i, space, surrogate pair).
        let deletionRanges = darkPayload.rows[3].wordDiffRanges
        #expect(deletionRanges == [ReviewDiffNativeWordDiffRange(start: 20, end: 25)])

        // Addition line had spans == nil, so paired word diff should compute a changed range.
        #expect(!(darkPayload.rows[4].wordDiffRanges ?? []).isEmpty)

        // Real syntax tokens produced by T3SyntaxHighlighter for Swift.
        let darkTokens = darkPayload.tokensByRowId["l3"] ?? []
        #expect(!darkTokens.isEmpty)
        #expect(darkTokens.contains { $0.color != nil })
        #expect(darkTokens.map(\.content).joined() == "    let greeting = \"hello 🚀\"")

        // Light mode resolves distinct light-palette hex colors.
        let lightPayload = FeatureReviewDiffBuilder.buildReviewFile(
            file: file,
            lines: file.lines,
            isDark: false
        )
        let darkColors = Set(darkTokens.compactMap(\.color))
        let lightColors = Set((lightPayload.tokensByRowId["l3"] ?? []).compactMap(\.color))
        #expect(!lightColors.isEmpty)
        #expect(darkColors != lightColors)
    }

    @Test func skipsSyntaxHighlightingForUnsupportedExtensions() {
        let file = FeatureReviewFile(
            path: "notes/readme.unknownext",
            change: .modified,
            additions: 1,
            deletions: 0,
            lines: [
                FeatureDiffLine(id: "l1", kind: .addition, oldLine: nil, newLine: 1, text: "plain text line"),
            ]
        )

        let payload = FeatureReviewDiffBuilder.buildReviewFile(
            file: file,
            lines: file.lines,
            isDark: true
        )
        #expect(payload.rows.count == 1)
        #expect(payload.tokensByRowId.isEmpty)
    }

    @Test func buildsPullRequestDocumentWithStrippedPrefixesInlineDraftsAndSyntaxTokens() {
        let patch = """
        diff --git a/src/app.ts b/src/app.ts
        --- a/src/app.ts
        +++ b/src/app.ts
        @@ -1,3 +1,3 @@
         export function run() {
        -  const total = 1;
        +  const total = 2;
         }
        """
        let files = PullRequestDiffParser.parse(patch)
        let document = PullRequestDiffDocument(files: files)
        let draft = PullRequestReviewCommentDraft(
            path: "src/app.ts",
            oldPath: "src/app.ts",
            position: .added(2),
            body: "Should this be a named constant?"
        )

        let payload = FeatureReviewDiffBuilder.buildPullRequestDocument(
            document,
            drafts: [draft],
            isDark: true
        )

        #expect(payload.rows.first?.kind == "file")
        #expect(payload.rows.first?.additions == 1)
        #expect(payload.rows.first?.deletions == 1)

        let addedRow = payload.rows.first { $0.kind == "line" && $0.change == "add" }
        #expect(addedRow?.content == "  const total = 2;")
        #expect(addedRow?.newLineNumber == 2)
        #expect(!(addedRow?.wordDiffRanges ?? []).isEmpty)

        let commentRow = payload.rows.first { $0.kind == "comment" }
        #expect(commentRow?.commentText == "Should this be a named constant?")
        #expect(commentRow?.commentRangeLabel == "Line 2")

        if let addedRow {
            let tokens = payload.tokensByRowId[addedRow.id] ?? []
            #expect(tokens.contains { $0.color != nil })
            #expect(tokens.map(\.content).joined() == "  const total = 2;")
        }
    }
}
