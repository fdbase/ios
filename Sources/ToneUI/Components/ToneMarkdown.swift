import Foundation
import SwiftUI
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// Column horizontal alignment inside a Markdown table block.
public enum ToneMarkdownColumnAlignment: String, Sendable, Equatable, Hashable {
    case leading
    case center
    case trailing
}

/// Individual list item inside a grouped Markdown list block.
public struct ToneMarkdownListItem: Identifiable, Sendable, Equatable, Hashable {
    public let id: String
    public let orderedIndex: Int?
    public let taskChecked: Bool?
    public let indentLevel: Int
    public let text: String

    public init(
        id: String,
        orderedIndex: Int? = nil,
        taskChecked: Bool? = nil,
        indentLevel: Int = 0,
        text: String
    ) {
        self.id = id
        self.orderedIndex = orderedIndex
        self.taskChecked = taskChecked
        self.indentLevel = indentLevel
        self.text = text
    }
}

/// Block-level AST node produced by `ToneMarkdownParser` / `StreamingMarkdownAccumulator`.
public enum ToneMarkdownBlockKind: Sendable, Equatable, Hashable {
    case heading(level: Int, text: String)
    case paragraph(text: String)
    case codeBlock(language: String?, code: String, isClosed: Bool)
    case table(headers: [String], alignments: [ToneMarkdownColumnAlignment], rows: [[String]])
    case blockquote(text: String)
    case list(items: [ToneMarkdownListItem])
    case thematicBreak
}

/// Stable `Equatable` Markdown block keyed by its invariant UTF-8 start offset in the document.
public struct ToneMarkdownBlock: Identifiable, Sendable, Equatable, Hashable {
    public let id: String
    public let startUTF8Offset: Int
    public let consumedUTF8Bytes: Int
    public let kind: ToneMarkdownBlockKind

    public init(
        id: String? = nil,
        startUTF8Offset: Int,
        consumedUTF8Bytes: Int,
        kind: ToneMarkdownBlockKind
    ) {
        self.id = id ?? "md_blk_\(startUTF8Offset)"
        self.startUTF8Offset = startUTF8Offset
        self.consumedUTF8Bytes = consumedUTF8Bytes
        self.kind = kind
    }
}

/// Pure-Swift CommonMark/GFM block parser supporting fenced code blocks (` ``` ` / `~~~`),
/// pipe tables, task/ordered/unordered lists, blockquotes, headings, and thematic breaks.
public enum ToneMarkdownParser: Sendable {
    public static func parse(_ text: String, baseUTF8Offset: Int = 0) -> [ToneMarkdownBlock] {
        guard !text.isEmpty else { return [] }
        let lines = splitLinesPreservingByteLengths(text)
        var blocks: [ToneMarkdownBlock] = []
        var idx = 0

        while idx < lines.count {
            let line = lines[idx]
            let trimmed = line.content.trimmingCharacters(in: .whitespaces)

            // Skip leading blank lines
            if trimmed.isEmpty {
                idx += 1
                continue
            }

            let blockStart = baseUTF8Offset + line.startByte

            // 1. Fenced code block: ``` or ~~~ (3+ matching fence chars)
            if let fence = parseOpeningFence(line.content) {
                let startIdx = idx
                idx += 1
                var codeLines: [String] = []
                var isClosed = false
                while idx < lines.count {
                    if isClosingFence(lines[idx].content, char: fence.char, minCount: fence.count) {
                        isClosed = true
                        idx += 1
                        break
                    }
                    codeLines.append(lines[idx].content)
                    idx += 1
                }
                while idx < lines.count && lines[idx].content.trimmingCharacters(in: .whitespaces).isEmpty {
                    idx += 1
                }
                let endByte = idx < lines.count ? lines[idx].startByte : text.utf8.count
                blocks.append(
                    ToneMarkdownBlock(
                        startUTF8Offset: blockStart,
                        consumedUTF8Bytes: endByte - lines[startIdx].startByte,
                        kind: .codeBlock(
                            language: fence.language,
                            code: codeLines.joined(separator: "\n"),
                            isClosed: isClosed
                        )
                    )
                )
                continue
            }

            // 2. ATX Heading (# .. ######)
            if let (level, headingText) = parseATXHeading(trimmed) {
                let startIdx = idx
                idx += 1
                while idx < lines.count && lines[idx].content.trimmingCharacters(in: .whitespaces).isEmpty {
                    idx += 1
                }
                let endByte = idx < lines.count ? lines[idx].startByte : text.utf8.count
                blocks.append(
                    ToneMarkdownBlock(
                        startUTF8Offset: blockStart,
                        consumedUTF8Bytes: endByte - lines[startIdx].startByte,
                        kind: .heading(level: level, text: headingText)
                    )
                )
                continue
            }

            // 3. Thematic break (---, ***, ___)
            if isThematicBreak(trimmed) {
                let startIdx = idx
                idx += 1
                while idx < lines.count && lines[idx].content.trimmingCharacters(in: .whitespaces).isEmpty {
                    idx += 1
                }
                let endByte = idx < lines.count ? lines[idx].startByte : text.utf8.count
                blocks.append(
                    ToneMarkdownBlock(
                        startUTF8Offset: blockStart,
                        consumedUTF8Bytes: endByte - lines[startIdx].startByte,
                        kind: .thematicBreak
                    )
                )
                continue
            }

            // 4. GFM Pipe Table (header row followed by | --- | separator row)
            if idx + 1 < lines.count,
               isPotentialTableRow(trimmed),
               let alignments = parseTableAlignmentRow(lines[idx + 1].content.trimmingCharacters(in: .whitespaces)) {
                let startIdx = idx
                let headers = splitTableCells(trimmed, targetCount: nil)
                let colCount = max(headers.count, alignments.count)
                let normalizedHeaders = padOrTrimCells(headers, count: colCount)
                let normalizedAlignments = padAlignments(alignments, count: colCount)
                idx += 2
                var rows: [[String]] = []
                while idx < lines.count {
                    let rowTrimmed = lines[idx].content.trimmingCharacters(in: .whitespaces)
                    if rowTrimmed.isEmpty || !isPotentialTableRow(rowTrimmed) || parseOpeningFence(lines[idx].content) != nil {
                        break
                    }
                    rows.append(padOrTrimCells(splitTableCells(rowTrimmed, targetCount: colCount), count: colCount))
                    idx += 1
                }
                while idx < lines.count && lines[idx].content.trimmingCharacters(in: .whitespaces).isEmpty {
                    idx += 1
                }
                let endByte = idx < lines.count ? lines[idx].startByte : text.utf8.count
                blocks.append(
                    ToneMarkdownBlock(
                        startUTF8Offset: blockStart,
                        consumedUTF8Bytes: endByte - lines[startIdx].startByte,
                        kind: .table(
                            headers: normalizedHeaders,
                            alignments: normalizedAlignments,
                            rows: rows
                        )
                    )
                )
                continue
            }

            // 5. Blockquote (> ...)
            if trimmed.hasPrefix(">") {
                let startIdx = idx
                var quoteLines: [String] = []
                while idx < lines.count {
                    let qt = lines[idx].content.trimmingCharacters(in: .whitespaces)
                    guard qt.hasPrefix(">") else { break }
                    var stripped = String(qt.dropFirst())
                    if stripped.hasPrefix(" ") {
                        stripped.removeFirst()
                    }
                    quoteLines.append(stripped)
                    idx += 1
                }
                while idx < lines.count && lines[idx].content.trimmingCharacters(in: .whitespaces).isEmpty {
                    idx += 1
                }
                let endByte = idx < lines.count ? lines[idx].startByte : text.utf8.count
                blocks.append(
                    ToneMarkdownBlock(
                        startUTF8Offset: blockStart,
                        consumedUTF8Bytes: endByte - lines[startIdx].startByte,
                        kind: .blockquote(text: quoteLines.joined(separator: "\n"))
                    )
                )
                continue
            }

            // 6. Lists (unordered -, *, +; ordered 1.; task - [x] / - [ ])
            if parseListItem(lines[idx].content, itemIDPrefix: "\(blockStart)") != nil {
                let startIdx = idx
                var items: [ToneMarkdownListItem] = []
                while idx < lines.count {
                    let itemOffset = baseUTF8Offset + lines[idx].startByte
                    if let parsedItem = parseListItem(lines[idx].content, itemIDPrefix: "li_\(itemOffset)") {
                        items.append(parsedItem)
                        idx += 1
                    } else {
                        break
                    }
                }
                while idx < lines.count && lines[idx].content.trimmingCharacters(in: .whitespaces).isEmpty {
                    idx += 1
                }
                let endByte = idx < lines.count ? lines[idx].startByte : text.utf8.count
                blocks.append(
                    ToneMarkdownBlock(
                        startUTF8Offset: blockStart,
                        consumedUTF8Bytes: endByte - lines[startIdx].startByte,
                        kind: .list(items: items)
                    )
                )
                continue
            }

            // 7. Paragraph (accumulates contiguous non-blank, non-block-interrupting lines)
            let startIdx = idx
            var paraLines: [String] = [line.content]
            idx += 1
            while idx < lines.count {
                let nextRaw = lines[idx].content
                let nextTrimmed = nextRaw.trimmingCharacters(in: .whitespaces)
                if nextTrimmed.isEmpty
                    || parseOpeningFence(nextRaw) != nil
                    || parseATXHeading(nextTrimmed) != nil
                    || isThematicBreak(nextTrimmed)
                    || nextTrimmed.hasPrefix(">")
                    || parseListItem(nextRaw, itemIDPrefix: "chk") != nil {
                    break
                }
                if idx + 1 < lines.count,
                   isPotentialTableRow(nextTrimmed),
                   parseTableAlignmentRow(lines[idx + 1].content.trimmingCharacters(in: .whitespaces)) != nil {
                    break
                }
                paraLines.append(nextRaw)
                idx += 1
            }
            while idx < lines.count && lines[idx].content.trimmingCharacters(in: .whitespaces).isEmpty {
                idx += 1
            }
            let endByte = idx < lines.count ? lines[idx].startByte : text.utf8.count
            blocks.append(
                ToneMarkdownBlock(
                    startUTF8Offset: blockStart,
                    consumedUTF8Bytes: endByte - lines[startIdx].startByte,
                    kind: .paragraph(text: paraLines.joined(separator: "\n"))
                )
            )
        }

        return blocks
    }

    // MARK: - Line & Token Helpers

    private struct LineSlice {
        let startByte: Int
        let byteLength: Int
        let content: String
    }

    private static func splitLinesPreservingByteLengths(_ text: String) -> [LineSlice] {
        var result: [LineSlice] = []
        var lineStart = text.startIndex
        var byteCursor = 0
        var idx = text.startIndex

        while idx < text.endIndex {
            if text[idx] == "\n" {
                var contentEnd = idx
                if contentEnd > lineStart && text[text.index(before: contentEnd)] == "\r" {
                    contentEnd = text.index(before: contentEnd)
                }
                let content = String(text[lineStart..<contentEnd])
                let nextIdx = text.index(after: idx)
                let sliceBytes = text[lineStart..<nextIdx].utf8.count
                result.append(LineSlice(startByte: byteCursor, byteLength: sliceBytes, content: content))
                byteCursor += sliceBytes
                lineStart = nextIdx
                idx = nextIdx
            } else {
                idx = text.index(after: idx)
            }
        }

        if lineStart < text.endIndex {
            var contentEnd = text.endIndex
            if contentEnd > lineStart && text[text.index(before: contentEnd)] == "\r" {
                contentEnd = text.index(before: contentEnd)
            }
            let content = String(text[lineStart..<contentEnd])
            let sliceBytes = text[lineStart..<text.endIndex].utf8.count
            result.append(LineSlice(startByte: byteCursor, byteLength: sliceBytes, content: content))
        }

        return result
    }

    private struct OpeningFence {
        let char: Character
        let count: Int
        let language: String?
    }

    private static func parseOpeningFence(_ line: String) -> OpeningFence? {
        let trimmedLeading = line.drop(while: { $0 == " " && line.prefix(4).filter({ $0 == " " }).count <= 3 })
        guard let first = trimmedLeading.first, first == "`" || first == "~" else {
            return nil
        }
        var count = 0
        var cursor = trimmedLeading.startIndex
        while cursor < trimmedLeading.endIndex && trimmedLeading[cursor] == first {
            count += 1
            cursor = trimmedLeading.index(after: cursor)
        }
        guard count >= 3 else { return nil }
        let info = trimmedLeading[cursor...].trimmingCharacters(in: .whitespaces)
        if first == "`" && info.contains("`") {
            return nil
        }
        let lang = info.split(whereSeparator: \.isWhitespace).first.map(String.init)
        return OpeningFence(char: first, count: count, language: (lang?.isEmpty ?? true) ? nil : lang)
    }

    private static func isClosingFence(_ line: String, char: Character, minCount: Int) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.count >= minCount, trimmed.first == char else { return false }
        return trimmed.allSatisfy { $0 == char }
    }

    private static func parseATXHeading(_ trimmed: String) -> (Int, String)? {
        guard trimmed.hasPrefix("#") else { return nil }
        var level = 0
        var idx = trimmed.startIndex
        while idx < trimmed.endIndex && trimmed[idx] == "#" && level < 7 {
            level += 1
            idx = trimmed.index(after: idx)
        }
        guard (1...6).contains(level) else { return nil }
        if idx == trimmed.endIndex {
            return (level, "")
        }
        guard trimmed[idx].isWhitespace else { return nil }
        let text = trimmed[idx...].trimmingCharacters(in: .whitespaces)
        return (level, text)
    }

    private static func isThematicBreak(_ trimmed: String) -> Bool {
        let compact = trimmed.filter { !$0.isWhitespace }
        guard compact.count >= 3, let ch = compact.first, ch == "-" || ch == "*" || ch == "_" else {
            return false
        }
        return compact.allSatisfy { $0 == ch }
    }

    private static func isPotentialTableRow(_ trimmed: String) -> Bool {
        trimmed.contains("|") && trimmed != "|"
    }

    private static func parseTableAlignmentRow(_ trimmed: String) -> [ToneMarkdownColumnAlignment]? {
        guard trimmed.contains("|"), trimmed.contains("-") else { return nil }
        let rawCells = splitTableCells(trimmed, targetCount: nil)
        guard !rawCells.isEmpty else { return nil }
        var alignments: [ToneMarkdownColumnAlignment] = []
        for cell in rawCells {
            let s = cell.trimmingCharacters(in: .whitespaces)
            guard !s.isEmpty else { return nil }
            let startsColon = s.hasPrefix(":")
            let endsColon = s.hasSuffix(":")
            let core = s.trimmingCharacters(in: CharacterSet(charactersIn: ":"))
            guard core.count >= 3, core.allSatisfy({ $0 == "-" }) else {
                return nil
            }
            if startsColon && endsColon {
                alignments.append(.center)
            } else if endsColon {
                alignments.append(.trailing)
            } else {
                alignments.append(.leading)
            }
        }
        return alignments
    }

    private static func splitTableCells(_ trimmed: String, targetCount: Int?) -> [String] {
        var working = trimmed
        if working.hasPrefix("|") {
            working.removeFirst()
        }
        if working.hasSuffix("|") && !working.hasSuffix(#"\|"#) {
            working.removeLast()
        }
        var cells: [String] = []
        var current = ""
        var escaped = false
        for ch in working {
            if escaped {
                current.append(ch)
                escaped = false
            } else if ch == "\\" {
                escaped = true
            } else if ch == "|" {
                cells.append(current.trimmingCharacters(in: .whitespaces))
                current = ""
            } else {
                current.append(ch)
            }
        }
        cells.append(current.trimmingCharacters(in: .whitespaces))
        if let targetCount, cells.count < targetCount {
            cells.append(contentsOf: Array(repeating: "", count: targetCount - cells.count))
        }
        return cells
    }

    private static func padOrTrimCells(_ cells: [String], count: Int) -> [String] {
        if cells.count == count { return cells }
        if cells.count > count { return Array(cells.prefix(count)) }
        return cells + Array(repeating: "", count: count - cells.count)
    }

    private static func padAlignments(_ alignments: [ToneMarkdownColumnAlignment], count: Int) -> [ToneMarkdownColumnAlignment] {
        if alignments.count == count { return alignments }
        if alignments.count > count { return Array(alignments.prefix(count)) }
        return alignments + Array(repeating: .leading, count: count - alignments.count)
    }

    private static func parseListItem(_ rawLine: String, itemIDPrefix: String) -> ToneMarkdownListItem? {
        var leadingSpaces = 0
        var idx = rawLine.startIndex
        while idx < rawLine.endIndex {
            if rawLine[idx] == " " {
                leadingSpaces += 1
            } else if rawLine[idx] == "\t" {
                leadingSpaces += 2
            } else {
                break
            }
            idx = rawLine.index(after: idx)
        }
        let indentLevel = min(leadingSpaces / 2, 4)
        let rest = rawLine[idx...]
        guard !rest.isEmpty else { return nil }

        // Unordered or task list: -, *, + followed by whitespace
        if let first = rest.first, (first == "-" || first == "*" || first == "+") {
            let afterBullet = rest.dropFirst()
            guard let space = afterBullet.first, space.isWhitespace else { return nil }
            let body = afterBullet.drop(while: \.isWhitespace)
            if body.hasPrefix("[ ] ") || body == "[ ]" {
                let taskBody = String(body.dropFirst(min(4, body.count)))
                return ToneMarkdownListItem(
                    id: itemIDPrefix,
                    orderedIndex: nil,
                    taskChecked: false,
                    indentLevel: indentLevel,
                    text: taskBody
                )
            }
            if body.hasPrefix("[x] ") || body.hasPrefix("[X] ") || body == "[x]" || body == "[X]" {
                let taskBody = String(body.dropFirst(min(4, body.count)))
                return ToneMarkdownListItem(
                    id: itemIDPrefix,
                    orderedIndex: nil,
                    taskChecked: true,
                    indentLevel: indentLevel,
                    text: taskBody
                )
            }
            return ToneMarkdownListItem(
                id: itemIDPrefix,
                orderedIndex: nil,
                taskChecked: nil,
                indentLevel: indentLevel,
                text: String(body)
            )
        }

        // Ordered list: 1. or 1) followed by whitespace
        var digits = ""
        var dIdx = rest.startIndex
        while dIdx < rest.endIndex, rest[dIdx].isNumber, digits.count < 6 {
            digits.append(rest[dIdx])
            dIdx = rest.index(after: dIdx)
        }
        if !digits.isEmpty,
           dIdx < rest.endIndex,
           (rest[dIdx] == "." || rest[dIdx] == ")"),
           let num = Int(digits) {
            let afterSep = rest[rest.index(after: dIdx)...]
            guard let space = afterSep.first, space.isWhitespace else { return nil }
            let body = String(afterSep.drop(while: \.isWhitespace))
            return ToneMarkdownListItem(
                id: itemIDPrefix,
                orderedIndex: num,
                taskChecked: nil,
                indentLevel: indentLevel,
                text: body
            )
        }

        return nil
    }
}

/// Incremental `O(1)/token` Markdown block accumulator for 120Hz SSE streaming.
///
/// Closed upstream blocks are permanently frozen in `frozenBlocks` with invariant `id`s;
/// each `append(_:)` only re-parses the trailing unclosed `tailBuffer` (`O(|activeBlock|)`).
public struct StreamingMarkdownAccumulator: Sendable, Equatable {
    public private(set) var rawText: String = ""
    public private(set) var frozenBlocks: [ToneMarkdownBlock] = []
    public private(set) var activeTailBlocks: [ToneMarkdownBlock] = []
    public private(set) var lastReparsedUTF8Bytes: Int = 0

    private var tailBuffer: String = ""
    private var tailBaseUTF8Offset: Int = 0

    public var blocks: [ToneMarkdownBlock] {
        frozenBlocks + activeTailBlocks
    }

    public init(initialText: String = "") {
        if !initialText.isEmpty {
            append(initialText)
        }
    }

    public mutating func reset(to text: String = "") {
        rawText = ""
        frozenBlocks = []
        activeTailBlocks = []
        tailBuffer = ""
        tailBaseUTF8Offset = 0
        lastReparsedUTF8Bytes = 0
        if !text.isEmpty {
            append(text)
        }
    }

    public mutating func append(_ delta: String) {
        guard !delta.isEmpty else { return }
        rawText.append(delta)
        tailBuffer.append(delta)
        lastReparsedUTF8Bytes = tailBuffer.utf8.count

        let parsedTail = ToneMarkdownParser.parse(tailBuffer, baseUTF8Offset: tailBaseUTF8Offset)

        // Keep at least the trailing 2 blocks in `tailBuffer` so multi-line transitions
        // (e.g., a single line becoming a GFM table header once `| --- |` arrives on the
        // next line) never freeze prematurely, while all earlier blocks freeze permanently!
        if parsedTail.count > 2 {
            let freezeCount = parsedTail.count - 2
            var bytesToDrop = 0
            var canFreezeCount = 0
            for candidate in parsedTail.prefix(freezeCount) {
                if case let .codeBlock(_, _, isClosed) = candidate.kind, !isClosed {
                    break
                }
                guard candidate.consumedUTF8Bytes > 0 else { break }
                frozenBlocks.append(candidate)
                bytesToDrop += candidate.consumedUTF8Bytes
                canFreezeCount += 1
            }

            if canFreezeCount > 0 && bytesToDrop <= tailBuffer.utf8.count {
                let utf8View = tailBuffer.utf8
                let newStart = utf8View.index(utf8View.startIndex, offsetBy: bytesToDrop)
                tailBuffer = String(tailBuffer[newStart...])
                tailBaseUTF8Offset += bytesToDrop
                activeTailBlocks = Array(parsedTail.dropFirst(canFreezeCount))
                return
            }
        }

        activeTailBlocks = parsedTail
    }
}

/// Pure-native Tone UI Markdown renderer supporting pre-parsed streaming blocks,
/// fenced code blocks with 1-tap copy, horizontally scrollable GFM tables, and `LazyVStack` virtualization.
public struct ToneMarkdownView: View {
    @Environment(\.toneTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme

    private let blocks: [ToneMarkdownBlock]
    private let isLazy: Bool

    public init(blocks: [ToneMarkdownBlock], isLazy: Bool = false) {
        self.blocks = blocks
        self.isLazy = isLazy
    }

    public init(_ markdown: String, isLazy: Bool = false) {
        self.blocks = ToneMarkdownParser.parse(markdown)
        self.isLazy = isLazy
    }

    public var body: some View {
        Group {
            if isLazy {
                LazyVStack(alignment: .leading, spacing: ToneTokens.Spacing.space3) {
                    blockList
                }
            } else {
                VStack(alignment: .leading, spacing: ToneTokens.Spacing.space3) {
                    blockList
                }
            }
        }
        .tint(theme.colors.accentInk.color(for: colorScheme))
    }

    @ViewBuilder
    private var blockList: some View {
        ForEach(blocks) { block in
            EquatableView(content: ToneMarkdownSingleBlockView(block: block))
        }
    }
}

private struct ToneMarkdownSingleBlockView: View, Equatable {
    let block: ToneMarkdownBlock

    nonisolated static func == (lhs: ToneMarkdownSingleBlockView, rhs: ToneMarkdownSingleBlockView) -> Bool {
        lhs.block == rhs.block
    }

    @Environment(\.toneTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    var body: some View {
        switch block.kind {
        case let .heading(level, text):
            inlineMarkdownText(text)
                .toneFont(headingStyle(for: level), weight: .semibold)
                .foregroundStyle(theme.colors.ink.color(for: colorScheme))
                .padding(.top, level <= 2 ? ToneTokens.Spacing.space1 : 0)
                .accessibilityAddTraits(.isHeader)

        case let .paragraph(text):
            inlineMarkdownText(text)
                .toneFont(.base, weight: .regular)
                .foregroundStyle(theme.colors.ink.color(for: colorScheme))
                .textSelection(.enabled)

        case let .codeBlock(language, code, _):
            ToneMarkdownCodeBlockView(language: language, code: code)

        case let .table(headers, alignments, rows):
            ToneMarkdownTableView(headers: headers, alignments: alignments, rows: rows)

        case let .blockquote(text):
            HStack(alignment: .top, spacing: ToneTokens.Spacing.space3) {
                Capsule(style: .continuous)
                    .fill(theme.colors.borderStrong.color(for: colorScheme))
                    .frame(width: 3)
                    .accessibilityHidden(true)

                inlineMarkdownText(text)
                    .toneFont(.base, weight: .regular)
                    .foregroundStyle(theme.colors.inkSecondary.color(for: colorScheme))
                    .textSelection(.enabled)
            }
            .padding(.vertical, ToneTokens.Spacing.space1)
            .padding(.horizontal, ToneTokens.Spacing.space2)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(theme.colors.bgSubtle.color(for: colorScheme))
            .toneClipped(.sm)

        case let .list(items):
            VStack(alignment: .leading, spacing: ToneTokens.Spacing.space1_5) {
                ForEach(items) { item in
                    HStack(alignment: .firstTextBaseline, spacing: ToneTokens.Spacing.space2) {
                        listMarker(for: item)
                        inlineMarkdownText(item.text)
                            .toneFont(.base, weight: .regular)
                            .foregroundStyle(
                                item.taskChecked == true
                                    ? theme.colors.mutedInkColor(for: colorScheme, contrast: colorSchemeContrast)
                                    : theme.colors.ink.color(for: colorScheme)
                            )
                            .textSelection(.enabled)
                    }
                    .padding(.leading, CGFloat(item.indentLevel) * ToneTokens.Spacing.space4)
                }
            }

        case .thematicBreak:
            ToneDivider(subtle: false)
                .padding(.vertical, ToneTokens.Spacing.space1)
        }
    }

    private func headingStyle(for level: Int) -> ToneTextStyle {
        switch level {
        case 1:
            return .xl
        case 2:
            return .lg
        default:
            return .base
        }
    }

    @ViewBuilder
    private func listMarker(for item: ToneMarkdownListItem) -> some View {
        if let checked = item.taskChecked {
            Image(systemName: checked ? "checkmark.square.fill" : "square")
                .font(.system(size: ToneTokens.TouchTargets.iconSm, weight: .medium))
                .foregroundStyle(
                    checked
                        ? theme.colors.successInk.color(for: colorScheme)
                        : theme.colors.mutedInkColor(for: colorScheme, contrast: colorSchemeContrast)
                )
                .accessibilityLabel(checked ? "已完成" : "未完成")
        } else if let idx = item.orderedIndex {
            Text("\(idx).")
                .toneFont(.sm, weight: .medium, monospacedDigits: true)
                .foregroundStyle(theme.colors.mutedInkColor(for: colorScheme, contrast: colorSchemeContrast))
        } else {
            Text("•")
                .toneFont(.base, weight: .semibold)
                .foregroundStyle(theme.colors.mutedInkColor(for: colorScheme, contrast: colorSchemeContrast))
                .accessibilityHidden(true)
        }
    }

    private func inlineMarkdownText(_ raw: String) -> Text {
        if let attributed = try? AttributedString(
            markdown: raw,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) {
            return Text(attributed)
        }
        return Text(raw)
    }
}

private struct ToneMarkdownCodeBlockView: View {
    @Environment(\.toneTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    let language: String?
    let code: String

    @State private var didCopy: Bool = false
    @State private var resetTask: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: ToneTokens.Spacing.space2) {
                Text((language?.isEmpty == false ? language : nil) ?? "代码")
                    .toneFont(.xs, weight: .medium)
                    .foregroundStyle(theme.colors.mutedInkColor(for: colorScheme, contrast: colorSchemeContrast))

                Spacer(minLength: ToneTokens.Spacing.space2)

                Button {
                    copyCode(code)
                    didCopy = true
                    resetTask?.cancel()
                    resetTask = Task {
                        try? await Task.sleep(for: .seconds(2))
                        if !Task.isCancelled {
                            didCopy = false
                        }
                    }
                } label: {
                    HStack(spacing: ToneTokens.Spacing.space1) {
                        Image(systemName: didCopy ? "checkmark" : "doc.on.doc")
                            .font(.system(size: ToneTokens.TouchTargets.iconXs, weight: .medium))
                        Text(didCopy ? "已复制" : "复制")
                            .toneFont(.xs, weight: .medium)
                    }
                    .foregroundStyle(
                        didCopy
                            ? theme.colors.successInk.color(for: colorScheme)
                            : theme.colors.inkSecondary.color(for: colorScheme)
                    )
                    .padding(.horizontal, ToneTokens.Spacing.space2)
                    .frame(minWidth: ToneTokens.TouchTargets.iosMinPt, minHeight: ToneTokens.TouchTargets.iosMinPt)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(didCopy ? "代码已复制" : "复制代码")
            }
            .padding(.leading, ToneTokens.Spacing.space3)
            .padding(.trailing, ToneTokens.Spacing.space1)
            .background(theme.colors.bgSubtle.color(for: colorScheme))

            ToneDivider(subtle: true)

            ScrollView(.horizontal, showsIndicators: true) {
                Text(code.isEmpty ? " " : code)
                    .toneFont(.code, weight: .regular)
                    .foregroundStyle(theme.colors.ink.color(for: colorScheme))
                    .textSelection(.enabled)
                    .padding(ToneTokens.Spacing.space3)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .background(theme.colors.bgRecessed.color(for: colorScheme))
        .toneClipped(.md)
        .toneBorder(
            theme.colors.borderColor(subtle: false, for: colorScheme, contrast: colorSchemeContrast),
            radius: ToneTokens.Radii.md,
            lineWidth: 1.0
        )
        .onDisappear {
            resetTask?.cancel()
        }
    }

    private func copyCode(_ text: String) {
        #if canImport(UIKit)
        UIPasteboard.general.string = text
        #elseif canImport(AppKit)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #endif
    }
}

private struct ToneMarkdownTableView: View {
    @Environment(\.toneTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    let headers: [String]
    let alignments: [ToneMarkdownColumnAlignment]
    let rows: [[String]]

    var body: some View {
        ScrollView(.horizontal, showsIndicators: true) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 0) {
                    ForEach(Array(headers.enumerated()), id: \.offset) { colIdx, header in
                        Text(header)
                            .toneFont(.xs, weight: .semibold)
                            .foregroundStyle(theme.colors.inkSecondary.color(for: colorScheme))
                            .frame(minWidth: 108, alignment: frameAlignment(for: colIdx))
                            .padding(.horizontal, ToneTokens.Spacing.space3)
                            .padding(.vertical, ToneTokens.Spacing.space2)
                    }
                }
                .background(theme.colors.bgSubtle.color(for: colorScheme))

                ToneDivider(subtle: false)

                ForEach(Array(rows.enumerated()), id: \.offset) { rowIdx, row in
                    if rowIdx > 0 {
                        ToneDivider(subtle: true)
                    }
                    HStack(spacing: 0) {
                        ForEach(Array(row.enumerated()), id: \.offset) { colIdx, cell in
                            Text(cell)
                                .toneFont(.sm, weight: .regular, monospacedDigits: true)
                                .foregroundStyle(theme.colors.ink.color(for: colorScheme))
                                .frame(minWidth: 108, alignment: frameAlignment(for: colIdx))
                                .padding(.horizontal, ToneTokens.Spacing.space3)
                                .padding(.vertical, ToneTokens.Spacing.space2)
                        }
                    }
                }
            }
            .background(theme.colors.bgCard.color(for: colorScheme))
            .toneClipped(.md)
            .toneBorder(
                theme.colors.borderColor(subtle: false, for: colorScheme, contrast: colorSchemeContrast),
                radius: ToneTokens.Radii.md,
                lineWidth: 1.0
            )
        }
    }

    private func frameAlignment(for colIdx: Int) -> Alignment {
        guard colIdx < alignments.count else { return .leading }
        switch alignments[colIdx] {
        case .leading:
            return .leading
        case .center:
            return .center
        case .trailing:
            return .trailing
        }
    }
}
