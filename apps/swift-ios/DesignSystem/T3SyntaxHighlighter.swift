import Foundation
import SwiftUI
import UIKit

/// Font style flags matching `@pierre/highlights` (`italic = 1`, `bold = 2`).
struct T3SyntaxFontStyle: OptionSet, Hashable, Sendable {
    let rawValue: UInt8

    static let italic = Self(rawValue: 1 << 0)
    static let bold = Self(rawValue: 1 << 1)
}

/// A highlighted token slice within a source string using UTF-16 `NSRange` offsets.
struct T3SyntaxToken: Equatable, Hashable, Sendable {
    let range: NSRange
    let text: String
    let tokenID: UInt32
    let lineIndex: Int
    let lightHex: UInt32
    let darkHex: UInt32
    let fontStyle: T3SyntaxFontStyle

    var isPlain: Bool { tokenID == 0 && fontStyle.isEmpty }

    var uiColor: UIColor {
        T3SyntaxHighlighter.uiColor(forTokenID: tokenID)
    }

    var color: Color {
        Color(uiColor: uiColor)
    }
}

/// Thread-safe Swift wrapper over the vendored pure-C `@pierre/highlights` lexer.
///
/// The underlying C lexer keeps a single static wasm2c instance and reuses its
/// output record buffer across calls, so every call into `t3_highlights_tokenize`
/// is serialized via `lock` and materialized into Swift values before unlocking.
final class T3SyntaxHighlighter: @unchecked Sendable {
    static let shared = T3SyntaxHighlighter()

    /// Cap single-line highlighting to match `apps/mobile/src/lib/highlights.ts`,
    /// keeping minified lines as one plain run rather than thousands of attributes.
    static let maxHighlightedLineUTF16Length = 1_000

    private static let lineEndTokenID: UInt32 = .max

    private let lock = NSLock()

    init() {}

    // MARK: - Language Resolution

    /// Resolves a `@pierre/highlights` language identifier (`0` = plain text) from
    /// an explicit fence/language hint and/or a file path.
    func languageID(for language: String?, filePath: String? = nil) -> UInt8 {
        if let language {
            let normalized = Self.normalizeLanguageHint(language)
            if !normalized.isEmpty, let id = Self.languageIDs[normalized], id != 0 {
                return id
            }
        }
        if let filePath {
            let trimmed = filePath.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                let nsPath = trimmed as NSString
                let fileName = nsPath.lastPathComponent.lowercased()
                if let id = Self.fileNameLanguageIDs[fileName], id != 0 {
                    return id
                }
                if fileName.hasPrefix(".env.") || fileName == ".env" {
                    return Self.languageIDs["dotenv"] ?? 0
                }
                if fileName.hasPrefix("dockerfile.") {
                    return Self.languageIDs["dockerfile"] ?? 0
                }
                if fileName.hasPrefix("makefile.") {
                    return Self.languageIDs["makefile"] ?? 0
                }
                let ext = nsPath.pathExtension.lowercased()
                if !ext.isEmpty {
                    if let id = Self.languageIDs[ext], id != 0 {
                        return id
                    }
                    if let id = Self.extraExtensionLanguageIDs[ext], id != 0 {
                        return id
                    }
                }
            }
        }
        return 0
    }

    /// Returns whether a language hint or file path maps to a supported non-plain grammar.
    func supports(language: String?, filePath: String? = nil) -> Bool {
        languageID(for: language, filePath: filePath) != 0
    }

    // MARK: - Tokenization

    /// Tokenizes `source` into a flat list of `T3SyntaxToken` values with UTF-16 ranges.
    func tokens(
        for source: String,
        language: String?,
        filePath: String? = nil
    ) -> [T3SyntaxToken] {
        lineTokens(for: source, language: language, filePath: filePath).flatMap { $0 }
    }

    /// Tokenizes `source` grouped by 0-based line index.
    ///
    /// Preserves full multi-line lexer state (e.g. block comments and multi-line strings)
    /// while returning per-line slices suitable for line-oriented views such as diffs.
    func lineTokens(
        for source: String,
        language: String?,
        filePath: String? = nil
    ) -> [[T3SyntaxToken]] {
        let nsSource = source as NSString
        let totalUTF16 = nsSource.length
        guard totalUTF16 > 0 else { return [] }

        let langID = languageID(for: language, filePath: filePath)
        guard langID != 0 else {
            return Self.plainLineTokens(for: nsSource)
        }

        guard let records = tokenizeRecords(source: source, languageID: langID) else {
            return Self.plainLineTokens(for: nsSource)
        }

        return Self.buildLineTokens(
            nsSource: nsSource,
            totalUTF16: totalUTF16,
            records: records
        )
    }

    // MARK: - Attributed Strings

    /// Produces a highlighted `NSAttributedString` for UIKit views (`UITextView`, `UILabel`, diffs).
    ///
    /// Plain tokens (`tokenID == 0`) keep `baseColor`, while highlighted tokens use the
    /// adaptive light/dark `@pierre/highlights` palette and optional italic/bold font traits.
    func attributedString(
        for source: String,
        language: String?,
        font: UIFont,
        baseColor: UIColor = T3Colors.uiTextPrimary,
        filePath: String? = nil
    ) -> NSAttributedString {
        let result = NSMutableAttributedString(
            string: source,
            attributes: [
                .font: font,
                .foregroundColor: baseColor,
            ]
        )
        let allTokens = tokens(for: source, language: language, filePath: filePath)
        guard !allTokens.isEmpty else { return result }

        let fontCache = FontVariants(base: font)
        let length = result.length
        for token in allTokens {
            let range = token.range
            guard range.length > 0, range.location >= 0, range.location + range.length <= length else {
                continue
            }
            if token.tokenID != 0 {
                result.addAttribute(.foregroundColor, value: Self.uiColor(forTokenID: token.tokenID), range: range)
            }
            if !token.fontStyle.isEmpty, let styledFont = fontCache.font(for: token.fontStyle) {
                result.addAttribute(.font, value: styledFont, range: range)
            }
        }
        return result
    }

    /// Highlights `source` once with full multi-line lexer state and returns one
    /// `NSAttributedString` per line (ideal for `T3ReviewDiffView` and line-numbered editors).
    func attributedLines(
        for source: String,
        language: String?,
        font: UIFont,
        baseColor: UIColor = T3Colors.uiTextPrimary,
        filePath: String? = nil
    ) -> [NSAttributedString] {
        let grouped = lineTokens(for: source, language: language, filePath: filePath)
        let fontCache = FontVariants(base: font)
        return grouped.map { line in
            let lineResult = NSMutableAttributedString()
            for token in line {
                var attributes: [NSAttributedString.Key: Any] = [
                    .font: fontCache.font(for: token.fontStyle) ?? font,
                    .foregroundColor: token.tokenID == 0 ? baseColor : Self.uiColor(forTokenID: token.tokenID),
                ]
                if token.fontStyle.isEmpty {
                    attributes[.font] = font
                }
                lineResult.append(NSAttributedString(string: token.text, attributes: attributes))
            }
            return lineResult
        }
    }

    /// Produces a SwiftUI `AttributedString` suitable for `Text(...)`.
    func swiftUIAttributedString(
        for source: String,
        language: String?,
        font: UIFont = UIFont.monospacedSystemFont(ofSize: UIFont.preferredFont(forTextStyle: .callout).pointSize, weight: .regular),
        baseColor: UIColor = T3Colors.uiTextPrimary,
        filePath: String? = nil
    ) -> AttributedString {
        let nsAttributed = attributedString(
            for: source,
            language: language,
            font: font,
            baseColor: baseColor,
            filePath: filePath
        )
        return AttributedString(nsAttributed)
    }

    // MARK: - Palette Access

    static func style(forTokenID tokenID: UInt32) -> (lightHex: UInt32, darkHex: UInt32, fontStyle: T3SyntaxFontStyle) {
        let index = Int(tokenID)
        if index >= 0 && index < paletteEntries.count {
            return paletteEntries[index]
        }
        return paletteEntries[0]
    }

    static func uiColor(forTokenID tokenID: UInt32) -> UIColor {
        let index = Int(tokenID)
        if index >= 0 && index < adaptiveUIColors.count {
            return adaptiveUIColors[index]
        }
        return adaptiveUIColors[0]
    }

    // MARK: - Private Lexer Bridge

    private func tokenizeRecords(source: String, languageID: UInt8) -> [UInt32]? {
        let utf8Bytes = Array(source.utf8)
        lock.lock()
        defer { lock.unlock() }

        var rawRecords: UnsafePointer<UInt32>?
        let count: Int64 = utf8Bytes.withUnsafeBufferPointer { buffer in
            t3_highlights_tokenize(buffer.baseAddress, buffer.count, languageID, &rawRecords)
        }
        guard count >= 0, let rawRecords else { return nil }
        let intCount = Int(count)
        guard intCount > 0 else { return [] }
        return Array(UnsafeBufferPointer(start: rawRecords, count: intCount))
    }

    private static func buildLineTokens(
        nsSource: NSString,
        totalUTF16: Int,
        records: [UInt32]
    ) -> [[T3SyntaxToken]] {
        var lineStarts: [Int] = [0]
        var index = 0
        while index + 1 < records.count {
            if records[index + 1] == lineEndTokenID {
                lineStarts.append(index + 2)
            }
            index += 2
        }

        var lines: [[T3SyntaxToken]] = []
        lines.reserveCapacity(lineStarts.count)

        for (lineIndex, first) in lineStarts.enumerated() {
            let next = lineIndex + 1 < lineStarts.count ? lineStarts[lineIndex + 1] : nil
            let lineStartUTF16: Int
            if first == 0 {
                lineStartUTF16 = 0
            } else {
                lineStartUTF16 = min(Int(records[first - 2]), totalUTF16)
            }
            let last = next.map { max(first, $0 - 2) } ?? records.count
            let lineEndUTF16: Int
            if last <= first {
                lineEndUTF16 = lineStartUTF16
            } else {
                lineEndUTF16 = min(Int(records[last - 2]), totalUTF16)
            }

            guard lineEndUTF16 > lineStartUTF16 else {
                lines.append([])
                continue
            }

            if lineEndUTF16 - lineStartUTF16 > maxHighlightedLineUTF16Length {
                let range = NSRange(location: lineStartUTF16, length: lineEndUTF16 - lineStartUTF16)
                let plain = style(forTokenID: 0)
                lines.append([
                    T3SyntaxToken(
                        range: range,
                        text: nsSource.substring(with: range),
                        tokenID: 0,
                        lineIndex: lineIndex,
                        lightHex: plain.lightHex,
                        darkHex: plain.darkHex,
                        fontStyle: plain.fontStyle
                    ),
                ])
                continue
            }

            var cursor = lineStartUTF16
            var line: [T3SyntaxToken] = []
            var at = first
            while at + 1 < last {
                let tokenEnd = min(Int(records[at]), totalUTF16)
                let tokenID = records[at + 1]
                at += 2
                guard tokenEnd > cursor else { continue }
                let range = NSRange(location: cursor, length: tokenEnd - cursor)
                let resolved = style(forTokenID: tokenID)
                line.append(
                    T3SyntaxToken(
                        range: range,
                        text: nsSource.substring(with: range),
                        tokenID: tokenID,
                        lineIndex: lineIndex,
                        lightHex: resolved.lightHex,
                        darkHex: resolved.darkHex,
                        fontStyle: resolved.fontStyle
                    )
                )
                cursor = tokenEnd
            }
            lines.append(line)
        }

        return lines
    }

    private static func plainLineTokens(for nsSource: NSString) -> [[T3SyntaxToken]] {
        let totalUTF16 = nsSource.length
        guard totalUTF16 > 0 else { return [] }
        let plain = style(forTokenID: 0)
        var lines: [[T3SyntaxToken]] = []
        var lineIndex = 0
        var lineStart = 0

        while lineStart <= totalUTF16 {
            let searchRange = NSRange(location: lineStart, length: totalUTF16 - lineStart)
            let newlineRange = nsSource.range(of: "\n", options: [], range: searchRange)
            let rawEnd = newlineRange.location == NSNotFound ? totalUTF16 : newlineRange.location
            let contentEnd: Int
            if rawEnd > lineStart && nsSource.character(at: rawEnd - 1) == 0x000D {
                contentEnd = rawEnd - 1
            } else {
                contentEnd = rawEnd
            }
            if contentEnd > lineStart {
                let range = NSRange(location: lineStart, length: contentEnd - lineStart)
                lines.append([
                    T3SyntaxToken(
                        range: range,
                        text: nsSource.substring(with: range),
                        tokenID: 0,
                        lineIndex: lineIndex,
                        lightHex: plain.lightHex,
                        darkHex: plain.darkHex,
                        fontStyle: plain.fontStyle
                    ),
                ])
            } else {
                lines.append([])
            }
            if newlineRange.location == NSNotFound {
                break
            }
            lineStart = newlineRange.location + 1
            lineIndex += 1
        }
        return lines
    }

    private static func normalizeLanguageHint(_ raw: String) -> String {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let spaceIndex = value.firstIndex(where: { $0.isWhitespace }) {
            value = String(value[..<spaceIndex])
        }
        if value.hasPrefix("language-") {
            value = String(value.dropFirst("language-".count))
        } else if value.hasPrefix("lang-") {
            value = String(value.dropFirst("lang-".count))
        }
        while value.hasPrefix(".") {
            value.removeFirst()
        }
        return value
    }

    private final class FontVariants {
        private let base: UIFont
        private lazy var italicFont: UIFont? = Self.derived(from: base, adding: .traitItalic)
        private lazy var boldFont: UIFont? = Self.derived(from: base, adding: .traitBold)
        private lazy var boldItalicFont: UIFont? = Self.derived(from: base, adding: [.traitBold, .traitItalic])

        init(base: UIFont) {
            self.base = base
        }

        func font(for style: T3SyntaxFontStyle) -> UIFont? {
            switch (style.contains(.bold), style.contains(.italic)) {
            case (false, false): nil
            case (false, true): italicFont
            case (true, false): boldFont
            case (true, true): boldItalicFont
            }
        }

        private static func derived(from base: UIFont, adding traits: UIFontDescriptor.SymbolicTraits) -> UIFont? {
            let combined = base.fontDescriptor.symbolicTraits.union(traits)
            guard let descriptor = base.fontDescriptor.withSymbolicTraits(combined) else { return nil }
            return UIFont(descriptor: descriptor, size: base.pointSize)
        }
    }

    // MARK: - @pierre/highlights 0.5.0 Tables

    private static let adaptiveUIColors: [UIColor] = paletteEntries.map { entry in
        let light = uiColor(rgb: entry.lightHex)
        let dark = uiColor(rgb: entry.darkHex)
        return UIColor { traits in
            traits.userInterfaceStyle == .dark ? dark : light
        }
    }

    private static func uiColor(rgb hex: UInt32) -> UIColor {
        UIColor(
            red: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255,
            alpha: 1
        )
    }

    /// 73-entry light/dark palette mirrored from `apps/mobile/src/lib/highlights.generated.ts`.
    private static let paletteEntries: [(lightHex: UInt32, darkHex: UInt32, fontStyle: T3SyntaxFontStyle)] = [
        (0x0A0A0A, 0xFAFAFA, []),
        (0x18A46C, 0x60D199, []),
        (0x18A46C, 0x60D199, []),
        (0x1CA1C7, 0x68CDF2, []),
        (0x737373, 0x737373, []),
        (0x737373, 0x737373, []),
        (0xD5A910, 0xFFD452, []),
        (0xD5A910, 0xFFD452, []),
        (0xA631BE, 0xD568EA, []),
        (0xD52C36, 0xFF2E3F, []),
        (0x18A46C, 0x07C480, []),
        (0x0A0A0A, 0xFAFAFA, []),
        (0x0A0A0A, 0xFAFAFA, .italic),
        (0x0A0A0A, 0xFAFAFA, .bold),
        (0x693ACF, 0x9D6AFB, []),
        (0x693ACF, 0x9D6AFB, []),
        (0x693ACF, 0x9D6AFB, []),
        (0xD32A61, 0xFF678D, []),
        (0xD32A61, 0xFF678D, []),
        (0xD32A61, 0xFF678D, []),
        (0xD32A61, 0xFF678D, []),
        (0x08C0EF, 0x08C0EF, []),
        (0xD5901C, 0xFFAB16, []),
        (0xD5901C, 0xFFAB16, []),
        (0x1CA1C7, 0x68CDF2, []),
        (0x08C0EF, 0x08C0EF, []),
        (0x8A8A8A, 0x636363, .italic),
        (0xD32A61, 0xFF678D, []),
        (0x009FFF, 0x009FFF, []),
        (0xD47628, 0xFFA359, []),
        (0xD47628, 0xFFA359, []),
        (0x636363, 0x636363, []),
        (0x636363, 0x636363, []),
        (0x636363, 0x636363, []),
        (0x636363, 0x636363, []),
        (0x636363, 0x636363, []),
        (0x636363, 0x636363, []),
        (0x636363, 0x636363, []),
        (0x636363, 0x636363, []),
        (0x636363, 0x636363, []),
        (0xD32A61, 0xFF678D, []),
        (0xD5512F, 0xFF855E, []),
        (0x18A46C, 0x60D199, []),
        (0x693ACF, 0x9D6AFB, []),
        (0x199F43, 0x5ECC71, []),
        (0x16A994, 0x61D5C0, []),
        (0x17A5AF, 0x64D1DB, []),
        (0x16A994, 0x61D5C0, []),
        (0xD5A910, 0xFFD452, []),
        (0xD5512F, 0xFF855E, []),
        (0xD5512F, 0xFF855E, []),
        (0xD5512F, 0xFF855E, []),
        (0x0A0A0A, 0xFAFAFA, []),
        (0x199F43, 0x5ECC71, []),
        (0xD5512F, 0xFF855E, .bold),
        (0xA631BE, 0xD568EA, []),
        (0xA631BE, 0xD568EA, []),
        (0xA631BE, 0xD568EA, []),
        (0xD47628, 0xFFA359, []),
        (0x636363, 0xA3A3A3, []),
        (0xD5901C, 0xFFAB16, []),
        (0xA631BE, 0xD568EA, []),
        (0x737373, 0x737373, []),
        (0xD32A61, 0xFF678D, []),
        (0x009FFF, 0x009FFF, []),
        (0xD32A61, 0xFF678D, []),
        (0x08C0EF, 0x08C0EF, []),
        (0xA631BE, 0xD568EA, []),
        (0xA631BE, 0xD568EA, []),
        (0xD47628, 0xFFA359, []),
        (0xD5A910, 0xFFD452, []),
        (0x0A0A0A, 0xFAFAFA, []),
        (0x0A0A0A, 0xFAFAFA, []),
    ]

    /// All 152 `@pierre/highlights 0.5.0` language IDs and aliases.
    private static let languageIDs: [String: UInt8] = [
        "plain": 0, "plaintext": 0, "text": 0, "txt": 0,
        "abap": 1,
        "ada": 2, "adb": 2, "ads": 2,
        "angular-html": 3,
        "apache": 4, "apacheconf": 4, "htaccess": 4,
        "apex": 5,
        "applescript": 6,
        "adoc": 7, "asciidoc": 7,
        "asm": 8, "assembly": 8, "mips": 8, "mipsasm": 8, "riscv": 8, "s": 8,
        "astro": 9,
        "awk": 10,
        "bash": 11, "sh": 11, "shell": 11, "shellscript": 11, "shellsession": 11, "zsh": 11,
        "bat": 12, "batch": 12, "batchfile": 12, "cmd": 12, "dos": 12,
        "bib": 13, "bibtex": 13,
        "bicep": 14,
        "blade": 15,
        "c": 16, "h": 16,
        "c3": 17,
        "clj": 18, "cljc": 18, "cljs": 18, "clojure": 18, "edn": 18,
        "cmake": 19,
        "cbl": 20, "cob": 20, "cobol": 20,
        "codeowners": 21,
        "codeql": 22, "ql": 22,
        "coffee": 23, "coffeescript": 23,
        "coq": 24, "rocq": 24,
        "c++": 25, "cc": 25, "cpp": 25, "cxx": 25, "hh": 25, "hpp": 25, "hxx": 25,
        "c#": 26, "cs": 26, "csharp": 26,
        "css": 27, "postcss": 27, "qss": 27,
        "csv": 28,
        "cu": 29, "cuda": 29, "cuh": 29,
        "cql": 30, "cypher": 30,
        "d": 31,
        "dart": 32,
        "dax": 33,
        "diff": 34, "git-commit": 34, "git-rebase": 34, "patch": 34,
        "containerfile": 35, "docker": 35, "dockerfile": 35,
        "dotenv": 36, "env": 36,
        "elixir": 37, "ex": 37, "exs": 37,
        "elm": 38,
        "erb": 39,
        "erl": 40, "erlang": 40, "hrl": 40,
        "fish": 41,
        "f03": 42, "f08": 42, "f90": 42, "f95": 42, "fortran": 42, "fortran-free-form": 42,
        "f": 43, "f77": 43, "for": 43, "fortran-fixed-form": 43,
        "f#": 44, "fs": 44, "fsharp": 44, "fsi": 44, "fsx": 44,
        "gdresource": 45, "godot-resource": 45, "tres": 45, "tscn": 45,
        "gd": 46, "gdscript": 46,
        "gdshader": 47, "gdshaderinc": 47, "godot-shader": 47,
        "cucumber": 48, "feature": 48, "gherkin": 48,
        "gleam": 49,
        "comp": 50, "frag": 50, "geom": 50, "glsl": 50, "vert": 50,
        "gnuplot": 51, "gp": 51,
        "go": 52, "golang": 52,
        "gql": 53, "graphql": 53,
        "groq": 54,
        "gradle": 55, "groovy": 55, "gsh": 55, "gvy": 55, "gy": 55, "nextflow": 55, "nextflow-groovy": 55, "nf": 55,
        "hack": 56,
        "haml": 57,
        "handlebars": 58, "hbs": 58, "mustache": 58,
        "haskell": 59, "hs": 59,
        "haxe": 60, "hx": 60,
        "hlsl": 61,
        "htm": 62, "html": 62, "html-derivative": 62,
        "http": 63,
        "desktop": 64, "ini": 64, "properties": 64, "systemd": 64,
        "java": 65,
        "j2": 66, "jinja": 66, "jinja2": 66,
        "cjs": 67, "javascript": 67, "js": 67, "mjs": 67,
        "json": 68, "jsonc": 68,
        "json5": 69,
        "jsonl": 70,
        "jsonnet": 71, "libsonnet": 71,
        "jsx": 72,
        "jl": 73, "julia": 73,
        "just": 74, "justfile": 74,
        "kdl": 75,
        "kotlin": 76, "kt": 76, "kts": 76,
        "latex": 77, "tex": 77,
        "lean": 78, "lean4": 78,
        "less": 79,
        "liquid": 80,
        "cl": 81, "el": 81, "elisp": 81, "emacs-lisp": 81, "lisp": 81, "lsp": 81, "racket": 81, "rkt": 81, "scheme": 81, "scm": 81,
        "llvm": 82,
        "log": 83,
        "lua": 84,
        "luau": 85,
        "make": 86, "makefile": 86, "mk": 86,
        "markdown": 87, "md": 87, "mdc": 87,
        "matlab": 88, "octave": 88,
        "mdx": 89,
        "mermaid": 90, "mmd": 90,
        "mbt": 91, "moonbit": 91,
        "nginx": 92,
        "nim": 93,
        "nix": 94,
        "m": 95, "mm": 95, "objc": 95, "objcpp": 95, "objective-c": 95, "objective-cpp": 95, "objectivec": 95,
        "ml": 96, "mli": 96, "ocaml": 96,
        "odin": 97,
        "openscad": 98, "scad": 98,
        "delphi": 99, "dpk": 99, "dpr": 99, "lpr": 99, "object-pascal": 99, "objectpascal": 99, "pas": 99, "pascal": 99, "pp": 99,
        "perl": 100, "pl": 100, "pm": 100,
        "php": 101,
        "plsql": 102,
        "po": 103, "pot": 103, "potx": 103,
        "powerquery": 104, "pq": 104,
        "powershell": 105, "ps": 105, "ps1": 105, "psd1": 105, "psm1": 105, "pwsh": 105,
        "prisma": 106,
        "prolog": 107,
        "promql": 108,
        "proto": 109, "protobuf": 109,
        "jade": 110, "pug": 110,
        "puppet": 111,
        "py": 112, "python": 112,
        "qml": 113,
        "r": 114, "rscript": 114,
        "cshtml": 115, "razor": 115,
        "reg": 116,
        "rosmsg": 117,
        "restructuredtext": 118, "rst": 118,
        "rb": 119, "ruby": 119,
        "rs": 120, "rust": 120,
        "sas": 121,
        "sass": 122,
        "sbt": 123, "sc": 123, "scala": 123,
        "scss": 124,
        "shader": 125, "shaderlab": 125,
        "sol": 126, "solidity": 126,
        "sparql": 127,
        "sql": 128,
        "stata": 129,
        "styl": 130, "stylus": 130,
        "svelte": 131,
        "swift": 132,
        "tcl": 133,
        "hcl": 134, "terraform": 134, "tf": 134, "tfvars": 134,
        "toml": 135,
        "angular-ts": 136, "cts": 136, "lit": 136, "mts": 136, "ts": 136, "ts-tags": 136, "typescript": 136,
        "tsrx": 137,
        "tsv": 138,
        "tsx": 139,
        "ttl": 140, "turtle": 140,
        "twig": 141,
        "typ": 142, "typst": 142,
        "sv": 143, "svh": 143, "system-verilog": 143, "systemverilog": 143, "verilog": 143,
        "vhd": 144, "vhdl": 144,
        "vim": 145, "viml": 145, "vimscript": 145,
        "vue": 146, "vue-html": 146,
        "wasm": 147, "wat": 147,
        "wgsl": 148,
        "mathematica": 149, "wl": 149, "wolfram": 149,
        "svg": 150, "xml": 150, "xsd": 150, "xsl": 150, "xslt": 150,
        "yaml": 151, "yml": 151,
        "zig": 152, "zon": 152,
    ]

    private static let fileNameLanguageIDs: [String: UInt8] = [
        "dockerfile": 35,
        "containerfile": 35,
        "makefile": 86,
        "gnumakefile": 86,
        "cmakelists.txt": 19,
        "justfile": 74,
        "codeowners": 21,
        "gemfile": 119,
        "rakefile": 119,
        "podfile": 119,
        "fastfile": 119,
        "vagrantfile": 119,
        "brewfile": 119,
        "jenkinsfile": 55,
        ".htaccess": 4,
        ".bashrc": 11,
        ".bash_profile": 11,
        ".zshrc": 11,
        ".zprofile": 11,
        ".profile": 11,
        ".env": 36,
    ]

    private static let extraExtensionLanguageIDs: [String: UInt8] = [
        "plist": 150,
        "entitlements": 150,
        "storyboard": 150,
        "xib": 150,
        "xcstrings": 68,
        "xcconfig": 64,
        "cfg": 64,
        "conf": 64,
        "metal": 25,
        "inl": 25,
        "inc": 16,
        "podspec": 119,
        "gemspec": 119,
        "rake": 119,
        "lock": 151,
        "ndjson": 70,
        "geojson": 68,
        "webmanifest": 68,
        "xhtml": 62,
        "phtml": 101,
        "pyi": 112,
        "pyw": 112,
        "kts": 76,
    ]
}
