import SwiftUI
import UIKit

/// Precomputed rows and syntax tokens ready for `T3ReviewDiffView`.
struct FeatureReviewDiffPayload: Equatable, Sendable {
    let rows: [ReviewDiffNativeRow]
    let tokensByRowId: [String: [ReviewDiffNativeToken]]
}

/// Programmatic scroll request for `FeatureReviewDiffCanvasView`.
struct FeatureReviewDiffScrollTarget: Equatable, Sendable {
    enum Destination: Equatable, Sendable {
        case file(String)
        case row(String)
    }

    let destination: Destination
    let animated: Bool
    let token: Int

    init(destination: Destination, animated: Bool = true, token: Int = 0) {
        self.destination = destination
        self.animated = animated
        self.token = token
    }
}

/// Pure builders that transform `FeatureReviewFile` and `PullRequestDiffDocument`
/// models into `T3ReviewDiffView` rows, word-level diff ranges, inline comment rows,
/// and syntax-highlighted token runs via `T3SyntaxHighlighter.shared`.
enum FeatureReviewDiffBuilder {
    static let maxHighlightedLinesPerFile = 6_000

    static func pullRequestHeaderRowID(fileID: String) -> String {
        "\(fileID):header"
    }

    static func pullRequestRowID(fileID: String, lineID: Int) -> String {
        "\(fileID):line:\(lineID)"
    }

    static func strippedPullRequestLineContent(_ line: PullRequestDiffLine) -> String {
        switch line.kind {
        case .added:
            return line.text.hasPrefix("+") ? String(line.text.dropFirst()) : line.text
        case .deleted:
            return line.text.hasPrefix("-") ? String(line.text.dropFirst()) : line.text
        case .context:
            return line.text.hasPrefix(" ") ? String(line.text.dropFirst()) : line.text
        case .header:
            return line.text
        }
    }

    /// Converts `FeatureDiffTextSpan` runs into UTF-16 `ReviewDiffNativeWordDiffRange`s.
    static func wordDiffRanges(
        from spans: [FeatureDiffTextSpan]?
    ) -> [ReviewDiffNativeWordDiffRange]? {
        guard let spans, !spans.isEmpty else { return nil }
        var ranges: [ReviewDiffNativeWordDiffRange] = []
        var cursor = 0
        for span in spans {
            let length = span.text.utf16.count
            if span.kind == .changed, length > 0 {
                ranges.append(ReviewDiffNativeWordDiffRange(start: cursor, end: cursor + length))
            }
            cursor += length
        }
        return ranges.isEmpty ? nil : ranges
    }

    /// Builds virtualized rows and syntax tokens for a single `FeatureReviewFile`.
    static func buildReviewFile(
        file: FeatureReviewFile,
        lines: [FeatureDiffLine],
        isDark: Bool,
        includeFileHeader: Bool = false,
        highlighter: T3SyntaxHighlighter = .shared
    ) -> FeatureReviewDiffPayload {
        var rows: [ReviewDiffNativeRow] = []
        rows.reserveCapacity(lines.count + (includeFileHeader ? 1 : 0))

        if includeFileHeader {
            rows.append(
                ReviewDiffNativeRow(
                    kind: "file",
                    id: "\(file.id):header",
                    fileId: file.id,
                    filePath: file.path,
                    changeType: changeTypeString(for: file.change),
                    additions: file.additions,
                    deletions: file.deletions
                )
            )
        }

        let computedWordRanges = computePairedWordDiffRanges(for: lines)

        for (index, line) in lines.enumerated() {
            if line.kind == .hunk {
                rows.append(
                    ReviewDiffNativeRow(
                        kind: "hunk",
                        id: line.id,
                        fileId: file.id,
                        text: line.text
                    )
                )
            } else {
                let change: String
                switch line.kind {
                case .addition: change = "add"
                case .deletion: change = "delete"
                case .context, .hunk: change = "context"
                }
                let wordRanges = wordDiffRanges(from: line.spans) ?? computedWordRanges[index]
                rows.append(
                    ReviewDiffNativeRow(
                        kind: "line",
                        id: line.id,
                        fileId: file.id,
                        content: line.text,
                        change: change,
                        oldLineNumber: line.oldLine,
                        newLineNumber: line.newLine,
                        wordDiffRanges: wordRanges
                    )
                )
            }
        }

        let tokens = syntaxTokens(
            for: rows,
            filePath: file.path,
            isDark: isDark,
            highlighter: highlighter
        )
        return FeatureReviewDiffPayload(rows: rows, tokensByRowId: tokens)
    }

    /// Builds multi-file virtualized rows, inline draft comment cards, word diffs,
    /// and per-file syntax tokens for a `PullRequestDiffDocument`.
    static func buildPullRequestDocument(
        _ diff: PullRequestDiffDocument,
        drafts: [PullRequestReviewCommentDraft],
        isDark: Bool,
        highlighter: T3SyntaxHighlighter = .shared
    ) -> FeatureReviewDiffPayload {
        var allRows: [ReviewDiffNativeRow] = []
        var allTokens: [String: [ReviewDiffNativeToken]] = [:]

        for file in diff.files {
            var additions = 0
            var deletions = 0
            for line in file.lines {
                switch line.kind {
                case .added: additions += 1
                case .deleted: deletions += 1
                case .context, .header: break
                }
            }

            let changeType: String
            if file.oldPath == nil, deletions == 0, additions > 0 {
                changeType = "added"
            } else if let oldPath = file.oldPath, oldPath != file.path {
                changeType = "renamed"
            } else if additions == 0, deletions > 0 {
                changeType = "deleted"
            } else {
                changeType = "modified"
            }

            var fileRows: [ReviewDiffNativeRow] = []
            fileRows.reserveCapacity(file.lines.count + 1)
            fileRows.append(
                ReviewDiffNativeRow(
                    kind: "file",
                    id: pullRequestHeaderRowID(fileID: file.id),
                    fileId: file.id,
                    filePath: file.path,
                    previousPath: file.oldPath != file.path ? file.oldPath : nil,
                    changeType: changeType,
                    additions: additions,
                    deletions: deletions
                )
            )

            let strippedLines = file.lines.map(strippedPullRequestLineContent)
            let wordRangesByIndex = computePairedPullRequestWordDiffRanges(
                lines: file.lines,
                strippedContents: strippedLines
            )

            let fileDrafts = drafts.filter { $0.path == file.path }

            for (index, line) in file.lines.enumerated() {
                let rowID = pullRequestRowID(fileID: file.id, lineID: line.id)
                if line.kind == .header {
                    fileRows.append(
                        ReviewDiffNativeRow(
                            kind: "hunk",
                            id: rowID,
                            fileId: file.id,
                            text: line.text
                        )
                    )
                } else {
                    let change: String
                    switch line.kind {
                    case .added: change = "add"
                    case .deleted: change = "delete"
                    case .context, .header: change = "context"
                    }
                    fileRows.append(
                        ReviewDiffNativeRow(
                            kind: "line",
                            id: rowID,
                            fileId: file.id,
                            content: strippedLines[index],
                            change: change,
                            oldLineNumber: line.oldLine,
                            newLineNumber: line.newLine,
                            wordDiffRanges: wordRangesByIndex[index]
                        )
                    )

                    if let position = line.position, !fileDrafts.isEmpty {
                        for draft in fileDrafts where draft.position == position {
                            fileRows.append(
                                ReviewDiffNativeRow(
                                    kind: "comment",
                                    id: "pr-draft:\(draft.id.uuidString)",
                                    fileId: file.id,
                                    commentText: draft.body,
                                    commentRangeLabel: "Line \(line.displayLineNumber)",
                                    commentSectionTitle: "Draft comment"
                                )
                            )
                        }
                    }
                }
            }

            let fileTokens = syntaxTokens(
                for: fileRows,
                filePath: file.path,
                isDark: isDark,
                highlighter: highlighter
            )
            allRows.append(contentsOf: fileRows)
            allTokens.merge(fileTokens) { _, newer in newer }
        }

        return FeatureReviewDiffPayload(rows: allRows, tokensByRowId: allTokens)
    }

    /// Highlights one file's diff rows using `T3SyntaxHighlighter`.
    ///
    /// Runs the lexer separately over the new-side lines (`context` + `add`) and
    /// old-side lines (`context` + `delete`) so multi-line comments and strings
    /// keep accurate state without deleted and added hunks bleeding into each other.
    static func syntaxTokens(
        for rows: [ReviewDiffNativeRow],
        filePath: String,
        isDark: Bool,
        highlighter: T3SyntaxHighlighter = .shared
    ) -> [String: [ReviewDiffNativeToken]] {
        guard highlighter.languageID(for: nil, filePath: filePath) != 0 else {
            return [:]
        }

        var newSideRows: [(id: String, content: String)] = []
        var oldSideRows: [(id: String, content: String, isDeletion: Bool)] = []
        var hasDeletion = false

        for row in rows where row.kind == "line" {
            let content = row.content ?? ""
            switch row.change {
            case "add":
                newSideRows.append((row.id, content))
            case "delete":
                hasDeletion = true
                oldSideRows.append((row.id, content, true))
            default:
                newSideRows.append((row.id, content))
                oldSideRows.append((row.id, content, false))
            }
        }

        guard newSideRows.count <= maxHighlightedLinesPerFile,
              oldSideRows.count <= maxHighlightedLinesPerFile else {
            return [:]
        }

        var tokensByRowId: [String: [ReviewDiffNativeToken]] = [:]
        tokensByRowId.reserveCapacity(newSideRows.count + (hasDeletion ? oldSideRows.count : 0))

        if !newSideRows.isEmpty {
            let joined = newSideRows.map(\.content).joined(separator: "\n")
            let highlightedLines = highlighter.lineTokens(for: joined, language: nil, filePath: filePath)
            for (index, entry) in newSideRows.enumerated() where index < highlightedLines.count {
                let converted = convertTokens(highlightedLines[index], isDark: isDark)
                if !converted.isEmpty {
                    tokensByRowId[entry.id] = converted
                }
            }
        }

        if hasDeletion, !oldSideRows.isEmpty {
            let joined = oldSideRows.map(\.content).joined(separator: "\n")
            let highlightedLines = highlighter.lineTokens(for: joined, language: nil, filePath: filePath)
            for (index, entry) in oldSideRows.enumerated()
            where entry.isDeletion && index < highlightedLines.count {
                let converted = convertTokens(highlightedLines[index], isDark: isDark)
                if !converted.isEmpty {
                    tokensByRowId[entry.id] = converted
                }
            }
        }

        return tokensByRowId
    }

    private static func convertTokens(
        _ tokens: [T3SyntaxToken],
        isDark: Bool
    ) -> [ReviewDiffNativeToken] {
        guard !tokens.isEmpty else { return [] }
        return tokens.map { token in
            let color: String? = token.tokenID == 0
                ? nil
                : hexString(isDark ? token.darkHex : token.lightHex)
            let fontStyle: Int? = token.fontStyle.isEmpty ? nil : Int(token.fontStyle.rawValue)
            return ReviewDiffNativeToken(
                content: token.text,
                color: color,
                fontStyle: fontStyle
            )
        }
    }

    private static func hexString(_ rgb: UInt32) -> String {
        String(format: "#%06X", rgb & 0xFFFFFF)
    }

    private static func changeTypeString(for change: FeatureReviewChangeKind) -> String {
        switch change {
        case .added: "added"
        case .modified: "modified"
        case .deleted: "deleted"
        case .renamed: "renamed"
        case .binary: "modified"
        }
    }

    private static func computePairedWordDiffRanges(
        for lines: [FeatureDiffLine]
    ) -> [Int: [ReviewDiffNativeWordDiffRange]] {
        var result: [Int: [ReviewDiffNativeWordDiffRange]] = [:]
        var index = 0
        while index < lines.count {
            guard lines[index].kind == .deletion else {
                index += 1
                continue
            }
            let deleteStart = index
            while index < lines.count, lines[index].kind == .deletion { index += 1 }
            let deleteEnd = index
            let addStart = index
            while index < lines.count, lines[index].kind == .addition { index += 1 }
            let addEnd = index
            let pairCount = min(deleteEnd - deleteStart, addEnd - addStart)
            guard pairCount > 0 else { continue }
            for offset in 0 ..< pairCount {
                let delIndex = deleteStart + offset
                let addIndex = addStart + offset
                if lines[delIndex].spans != nil && lines[addIndex].spans != nil { continue }
                let spans = FeatureDiffWordHighlighter.spans(
                    old: lines[delIndex].text,
                    new: lines[addIndex].text
                )
                if let oldRanges = wordDiffRanges(from: spans.old) {
                    result[delIndex] = oldRanges
                }
                if let newRanges = wordDiffRanges(from: spans.new) {
                    result[addIndex] = newRanges
                }
            }
        }
        return result
    }

    private static func computePairedPullRequestWordDiffRanges(
        lines: [PullRequestDiffLine],
        strippedContents: [String]
    ) -> [Int: [ReviewDiffNativeWordDiffRange]] {
        var result: [Int: [ReviewDiffNativeWordDiffRange]] = [:]
        var index = 0
        while index < lines.count {
            guard lines[index].kind == .deleted else {
                index += 1
                continue
            }
            let deleteStart = index
            while index < lines.count, lines[index].kind == .deleted { index += 1 }
            let deleteEnd = index
            let addStart = index
            while index < lines.count, lines[index].kind == .added { index += 1 }
            let addEnd = index
            let pairCount = min(deleteEnd - deleteStart, addEnd - addStart)
            guard pairCount > 0 else { continue }
            for offset in 0 ..< pairCount {
                let delIndex = deleteStart + offset
                let addIndex = addStart + offset
                let spans = FeatureDiffWordHighlighter.spans(
                    old: strippedContents[delIndex],
                    new: strippedContents[addIndex]
                )
                if let oldRanges = wordDiffRanges(from: spans.old) {
                    result[delIndex] = oldRanges
                }
                if let newRanges = wordDiffRanges(from: spans.new) {
                    result[addIndex] = newRanges
                }
            }
        }
        return result
    }
}

/// SwiftUI `UIViewRepresentable` wrapper around the virtualized `T3ReviewDiffView`.
struct FeatureReviewDiffCanvasView: UIViewRepresentable {
    let contentResetKey: String
    let rows: [ReviewDiffNativeRow]
    let tokensByRowId: [String: [ReviewDiffNativeToken]]
    let colorScheme: ColorScheme
    var wordWrap: Bool = false
    var collapsedFileIds: Set<String> = []
    var viewedFileIds: Set<String> = []
    var selectedRowIds: Set<String> = []
    var collapsedCommentIds: Set<String> = []
    var scrollTarget: FeatureReviewDiffScrollTarget? = nil
    var refreshEnabled: Bool = false
    var isRefreshing: Bool = false
    var onPressLine: ((ReviewDiffLinePressEvent) -> Void)? = nil
    var onToggleFile: ((String) -> Void)? = nil
    var onToggleViewedFile: ((String) -> Void)? = nil
    var onToggleComment: ((String) -> Void)? = nil
    var onPressNotice: ((String, String) -> Void)? = nil
    var onVisibleFileChange: ((String?) -> Void)? = nil
    var onPullToRefresh: (() -> Void)? = nil

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> T3ReviewDiffView {
        let view = T3ReviewDiffView()
        apply(to: view, coordinator: context.coordinator, isInitial: true)
        return view
    }

    func updateUIView(_ view: T3ReviewDiffView, context: Context) {
        apply(to: view, coordinator: context.coordinator, isInitial: false)
    }

    private func apply(to view: T3ReviewDiffView, coordinator: Coordinator, isInitial: Bool) {
        view.onPressLine = onPressLine
        view.onToggleFile = onToggleFile
        view.onToggleViewedFile = onToggleViewedFile
        view.onToggleComment = onToggleComment
        view.onPressNotice = onPressNotice
        view.onVisibleFileChange = onVisibleFileChange
        view.onPullToRefresh = onPullToRefresh

        let scheme = colorScheme == .dark ? "dark" : "light"
        if isInitial || coordinator.lastScheme != scheme {
            coordinator.lastScheme = scheme
            view.setAppearanceScheme(scheme)
            view.setTheme(Self.themePayload(isDark: colorScheme == .dark))
        }

        let style = Self.stylePayload(wordWrap: wordWrap)
        if isInitial || coordinator.lastStyle != style {
            coordinator.lastStyle = style
            view.setStyle(style)
        }

        if isInitial || coordinator.lastContentResetKey != contentResetKey {
            coordinator.lastContentResetKey = contentResetKey
            coordinator.lastRows = nil
            coordinator.lastTokensByRowId = nil
            view.setContentResetKey(contentResetKey)
        }

        if isInitial || coordinator.lastRows != rows {
            coordinator.lastRows = rows
            view.setRows(rows)
        }

        if isInitial || coordinator.lastTokensByRowId != tokensByRowId {
            coordinator.lastTokensByRowId = tokensByRowId
            view.setTokensByRowId(tokensByRowId)
        }

        if isInitial || coordinator.lastCollapsedFileIds != collapsedFileIds {
            coordinator.lastCollapsedFileIds = collapsedFileIds
            view.setCollapsedFileIds(collapsedFileIds)
        }

        if isInitial || coordinator.lastViewedFileIds != viewedFileIds {
            coordinator.lastViewedFileIds = viewedFileIds
            view.setViewedFileIds(viewedFileIds)
        }

        if isInitial || coordinator.lastSelectedRowIds != selectedRowIds {
            coordinator.lastSelectedRowIds = selectedRowIds
            view.setSelectedRowIds(selectedRowIds)
        }

        if isInitial || coordinator.lastCollapsedCommentIds != collapsedCommentIds {
            coordinator.lastCollapsedCommentIds = collapsedCommentIds
            view.setCollapsedCommentIds(collapsedCommentIds)
        }

        if isInitial || coordinator.lastRefreshEnabled != refreshEnabled {
            coordinator.lastRefreshEnabled = refreshEnabled
            view.setRefreshEnabled(refreshEnabled)
        }

        if isInitial || coordinator.lastIsRefreshing != isRefreshing {
            coordinator.lastIsRefreshing = isRefreshing
            view.setRefreshing(isRefreshing)
        }

        if let scrollTarget, coordinator.lastScrollTarget != scrollTarget {
            coordinator.lastScrollTarget = scrollTarget
            switch scrollTarget.destination {
            case let .file(fileID):
                view.scrollToFile(fileID, animated: scrollTarget.animated)
            case let .row(rowID):
                view.scrollToRow(id: rowID, animated: scrollTarget.animated)
            }
        }
    }

    private static func stylePayload(wordWrap: Bool) -> ReviewDiffNativeStylePayload {
        ReviewDiffNativeStylePayload(
            wordWrap: wordWrap,
            rowHeight: 23,
            changeBarWidth: 3,
            gutterWidth: 48,
            codePadding: 8,
            textVerticalInset: 3,
            fileHeaderHeight: 50,
            codeFontSize: 12.5,
            codeFontWeight: "regular",
            lineNumberFontSize: 11,
            lineNumberFontWeight: "regular",
            hunkFontSize: 12,
            hunkFontWeight: "semibold"
        )
    }

    private static func themePayload(isDark: Bool) -> ReviewDiffNativeThemePayload {
        if isDark {
            return ReviewDiffNativeThemePayload(
                background: "#000000",
                text: "#F5F5F5",
                mutedText: "#8E8E93",
                headerBackground: "#171717",
                border: "#262626",
                hunkBackground: "#0A2533",
                hunkText: "#68CDF2",
                addBackground: "#092617",
                deleteBackground: "#2D0E14",
                addBar: "#30D158",
                deleteBar: "#FF453A",
                addText: "#60D199",
                deleteText: "#FF678D",
                warningText: "#FF9F0A",
                warningBackground: "#2A1F08"
            )
        }
        return ReviewDiffNativeThemePayload(
            background: "#F2F2F7",
            text: "#262626",
            mutedText: "#737373",
            headerBackground: "#FFFFFF",
            border: "#DCDCE0",
            hunkBackground: "#DCEEFB",
            hunkText: "#007AFF",
            addBackground: "#E4F5EC",
            deleteBackground: "#FCE7EB",
            addBar: "#16A34A",
            deleteBar: "#DC2626",
            addText: "#16A34A",
            deleteText: "#DC2626",
            warningText: "#B45309",
            warningBackground: "#FEF3C7"
        )
    }

    @MainActor
    final class Coordinator {
        var lastScheme: String?
        var lastStyle: ReviewDiffNativeStylePayload?
        var lastContentResetKey: String?
        var lastRows: [ReviewDiffNativeRow]?
        var lastTokensByRowId: [String: [ReviewDiffNativeToken]]?
        var lastCollapsedFileIds: Set<String> = []
        var lastViewedFileIds: Set<String> = []
        var lastSelectedRowIds: Set<String> = []
        var lastCollapsedCommentIds: Set<String> = []
        var lastRefreshEnabled = false
        var lastIsRefreshing = false
        var lastScrollTarget: FeatureReviewDiffScrollTarget?
    }
}
