import AppKit
import SwiftUI
import MarkdownUI

/// Editorial reading layout for assistant responses and session transcripts:
/// - **Prose segments** (headings, subheadings, paragraphs, lists, blockquotes) render via
///   AppKit TextKit 1 (`SelectableRichMarkdownView`) with clear visual contrast between
///   bright titles (`DS.Palette.textPrimary`) and softer lower-contrast body prose (`DS.Palette.textBody`).
/// - **Code & log blocks** render in a quiet rounded container with smaller monospaced font
///   and muted lighter color (`DS.Palette.codeLogText`), matching the calm `Thought` lines above.
/// - **Tables** render inside a framed rounded card (`ActivityTableCardView`) with distinct header
///   shading, crisp borders, and generous vertical spacing isolating the table from surrounding prose.
struct ActivityMarkdownView: View, Equatable {
    let text: String
    let prepared: MarkdownContent?
    let compact: Bool
    private var preferences = TypographyPreferences()

    init(text: String, prepared: MarkdownContent? = nil, compact: Bool = false) {
        self.text = text
        self.prepared = prepared
        self.compact = compact
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.text == rhs.text && lhs.compact == rhs.compact && lhs.preferences.style == rhs.preferences.style
    }

    var body: some View {
        let blocks = ActivityMarkdownBlockParser.cachedBlocks(for: text)
        VStack(alignment: .leading, spacing: compact ? 8 : 14) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                switch block {
                case .prose(let markdown):
                    SelectableRichMarkdownView(text: markdown, style: preferences.style, compact: compact)
                        .frame(maxWidth: .infinity, alignment: .leading)
                case .codeBlock(let language, let code):
                    if language?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "loop-viz" {
                        LoopVizBlockView(rawJSON: code, style: preferences.style)
                            .padding(.top, 2)
                            .padding(.bottom, 4)
                    } else {
                        ActivityCodeLogBlockView(code: code, style: preferences.style)
                    }
                case .table(let headers, let rows):
                    InteractiveMarkdownTableView(headers: headers, rows: rows, style: preferences.style)
                        .padding(.top, 2)
                        .padding(.bottom, 4)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    static let readingWidth: CGFloat = 800
}

// MARK: - Block-Level Editorial Views (Code/Log Box & Framed Table Card)

private struct ActivityCodeLogBlockView: View {
    let code: String
    let style: TypographyStyle
    @Environment(\.isWorkspacePaneDimmed) private var isPaneDimmed

    var body: some View {
        SelectableInlineTextView(
            text: code,
            style: style,
            monospaced: true,
            fontSizeOverride: max(10.5, style.monoSize - 2.0),
            colorOverride: DS.Palette.codeLogText,
            lineSpacingOverride: 3.5
        )
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 13)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(DS.Palette.surfaceSecondary.opacity(isPaneDimmed ? 0.30 : 0.55))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(DS.Palette.border.opacity(isPaneDimmed ? 0.45 : 0.85), lineWidth: 1)
        )
    }
}

private struct ActivityTableCardView: View {
    let headers: [String]
    let rows: [[String]]
    let style: TypographyStyle
    @Environment(\.isWorkspacePaneDimmed) private var isPaneDimmed

    private var columnCount: Int {
        max(1, max(headers.count, rows.map(\.count).max() ?? 0))
    }

    private var allRows: [[String]] {
        var matrix: [[String]] = []
        matrix.append((0..<columnCount).map { col in col < headers.count ? headers[col] : "" })
        for row in rows {
            matrix.append((0..<columnCount).map { col in col < row.count ? row[col] : "" })
        }
        return matrix
    }

    private func copyableTSV(matrix: [[String]]) -> String {
        matrix.map { $0.joined(separator: "\t") }.joined(separator: "\n")
    }

    private func copyableMarkdown(matrix: [[String]]) -> String {
        guard let first = matrix.first else { return "" }
        var lines: [String] = []
        lines.append("| " + first.joined(separator: " | ") + " |")
        lines.append("| " + first.map { _ in "---" }.joined(separator: " | ") + " |")
        for row in matrix.dropFirst() {
            lines.append("| " + row.joined(separator: " | ") + " |")
        }
        return lines.joined(separator: "\n")
    }

    var body: some View {
        let matrix = allRows
        let cellSize = max(11.5, style.bodySize - 1.5)
        let headerSize = max(11.0, style.bodySize - 2.0)

        ActivityAdaptiveTableContainer(columnCount: columnCount) {
            ActivityTableGridLayout(columnCount: columnCount, rowCount: matrix.count) {
                ForEach(0..<matrix.count, id: \.self) { rowIdx in
                    ForEach(0..<columnCount, id: \.self) { colIdx in
                        ActivityTableCellView(
                            rawText: matrix[rowIdx][colIdx],
                            style: style,
                            fontSize: rowIdx == 0 ? headerSize : cellSize,
                            isHeader: rowIdx == 0
                        )
                    }
                }
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(DS.Palette.surfaceSecondary.opacity(0.32))
        )
        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(DS.Palette.border, lineWidth: 1)
        )
        .contextMenu {
            Button("复制表格（TSV）") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(copyableTSV(matrix: matrix), forType: .string)
            }
            Button("复制表格（Markdown）") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(copyableMarkdown(matrix: matrix), forType: .string)
            }
        }
        .saturation(isPaneDimmed ? 0.35 : 1.0)
        .opacity(isPaneDimmed ? 0.48 : 1.0)
    }
}

/// Wraps ultra-wide tables in a horizontal scroll view while keeping normal 1–5 column tables
/// directly constrained to the card width with zero `GeometryReader` `@State` layout bounce.
struct ActivityAdaptiveTableContainer<Content: View>: View {
    let columnCount: Int
    @ViewBuilder var content: () -> Content

    private var minReadableWidth: CGFloat {
        CGFloat(columnCount) * 104
    }

    var body: some View {
        Group {
            if columnCount > 5 {
                ScrollView(.horizontal, showsIndicators: true) {
                    content()
                        .frame(minWidth: minReadableWidth)
                }
            } else {
                content()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Zero-gesture cached SwiftUI table cell (eliminates dozens of per-cell tracking areas
/// and selection gesture recognizers during scroll).
private struct ActivityTableCellView: View {
    let rawText: String
    let style: TypographyStyle
    let fontSize: CGFloat
    let isHeader: Bool

    var body: some View {
        Text(
            SelectableMarkdownRenderer.cachedCellAttributedString(
                rawText,
                style: style,
                fontSize: fontSize,
                isHeader: isHeader
            )
        )
        .lineSpacing(isHeader ? 2.0 : 3.0)
        .multilineTextAlignment(.leading)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 14)
        .padding(.vertical, isHeader ? 9 : 9.5)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(isHeader ? DS.Palette.surfaceSecondary.opacity(0.92) : Color.clear)
        .overlay(alignment: .top) {
            if !isHeader {
                Rectangle()
                    .fill(DS.Palette.border.opacity(0.85))
                    .frame(height: 1)
            }
        }
    }
}

struct SelectableTableCellTextView: NSViewRepresentable {
    let rawText: String
    let style: TypographyStyle
    let fontSize: CGFloat
    let isHeader: Bool

    func makeNSView(context: Context) -> IntrinsicTextHostView {
        let host = IntrinsicTextHostView(initialWidth: 180)
        host.onActivatePane = context.environment.activateWorkspacePane.action
        apply(to: host)
        return host
    }

    func updateNSView(_ nsView: IntrinsicTextHostView, context: Context) {
        nsView.onActivatePane = context.environment.activateWorkspacePane.action
        apply(to: nsView)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: IntrinsicTextHostView, context: Context) -> CGSize? {
        if proposal.width == nil {
            let singleLine = MarkdownTableMetrics.estimatedWidth(
                for: rawText,
                fontSize: fontSize,
                isHeader: isHeader
            )
            let naturalTextWidth = max(44, singleLine - MarkdownTableMetrics.cellHorizontalPadding)
            return CGSize(width: naturalTextWidth, height: ceil(fontSize + 6))
        }
        return nsView.measure(proposedWidth: proposal.width)
    }

    private func apply(to host: IntrinsicTextHostView) {
        let sig = "cell|\(isHeader)|\(fontSize)|\(style.rawSignature)|\(rawText)"
        guard host.renderSignature != sig else { return }

        let pStyle = NSMutableParagraphStyle()
        pStyle.lineSpacing = isHeader ? 2.0 : 3.0
        let attributed = SelectableMarkdownRenderer.formatCellInline(
            rawText,
            style: style,
            fontSize: fontSize,
            isHeader: isHeader,
            paragraphStyle: pStyle
        )
        host.setAttributedText(attributed, signature: sig)
    }
}

/// Deterministic two-pass table grid layout with Layout cache:
/// 1. Resolves column widths that ALWAYS sum to the full proposed container width (zero right-side gap).
/// 2. Caches resolved column widths and row heights across `sizeThatFits` and `placeSubviews`.
struct ActivityTableGridLayout: Layout {
    let columnCount: Int
    let rowCount: Int

    struct Metrics {
        let columnWidths: [CGFloat]
        let rowHeights: [CGFloat]
        let totalWidth: CGFloat
        let totalHeight: CGFloat
    }

    struct Cache {
        var proposedWidth: CGFloat? = nil
        var subviewCount: Int = -1
        var metrics: Metrics? = nil
    }

    func makeCache(subviews: Subviews) -> Cache {
        Cache()
    }

    func updateCache(_ cache: inout Cache, subviews: Subviews) {
        cache = Cache()
    }

    private func resolvedMetrics(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> Metrics {
        let keyWidth = proposal.width.map { floor($0) }
        if let cached = cache.metrics,
           cache.subviewCount == subviews.count,
           cache.proposedWidth == keyWidth {
            return cached
        }
        let computed = computeMetrics(proposal: proposal, subviews: subviews)
        cache.proposedWidth = keyWidth
        cache.subviewCount = subviews.count
        cache.metrics = computed
        return computed
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        let metrics = resolvedMetrics(proposal: proposal, subviews: subviews, cache: &cache)
        return CGSize(width: metrics.totalWidth, height: metrics.totalHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        let effectiveProposal = ProposedViewSize(width: bounds.width, height: proposal.height)
        let metrics = resolvedMetrics(proposal: effectiveProposal, subviews: subviews, cache: &cache)
        guard subviews.count >= rowCount * columnCount else { return }

        var y = bounds.minY
        for row in 0..<rowCount {
            let rowHeight = metrics.rowHeights[row]
            var x = bounds.minX
            for col in 0..<columnCount {
                let colWidth = metrics.columnWidths[col]
                let index = row * columnCount + col
                subviews[index].place(
                    at: CGPoint(x: x, y: y),
                    anchor: .topLeading,
                    proposal: ProposedViewSize(width: colWidth, height: rowHeight)
                )
                x += colWidth
            }
            y += rowHeight
        }
    }

    private func computeMetrics(proposal: ProposedViewSize, subviews: Subviews) -> Metrics {
        guard columnCount > 0, rowCount > 0, subviews.count >= rowCount * columnCount else {
            return Metrics(columnWidths: [], rowHeights: [], totalWidth: 0, totalHeight: 0)
        }

        // 1. Measure natural single-line width per column (including horizontal cell padding).
        var naturalWidths = [CGFloat](repeating: 88, count: columnCount)
        for row in 0..<rowCount {
            for col in 0..<columnCount {
                let idx = row * columnCount + col
                let ideal = subviews[idx].sizeThatFits(.unspecified).width
                naturalWidths[col] = min(560, max(naturalWidths[col], ceil(ideal)))
            }
        }

        let naturalSum = naturalWidths.reduce(0, +)
        let targetWidth: CGFloat
        if let proposed = proposal.width, proposed.isFinite, proposed > 120 {
            targetWidth = floor(proposed)
        } else {
            targetWidth = max(320, naturalSum)
        }

        // 2. Solve column widths so `sum(columnWidths) == targetWidth` (or `>= targetWidth` if ultra-narrow).
        let minColWidth: CGFloat = min(88, floor(targetWidth / CGFloat(max(1, columnCount))))
        var columnWidths = naturalWidths

        if abs(naturalSum - targetWidth) <= 1 {
            columnWidths = naturalWidths
        } else if naturalSum < targetWidth {
            // Stretch proportionally so header fill & row dividers reach the right border seamlessly.
            let extra = targetWidth - naturalSum
            let weights = naturalWidths.map { max(1, $0) }
            let weightSum = weights.reduce(0, +)
            var allocated: CGFloat = 0
            for col in 0..<columnCount {
                if col == columnCount - 1 {
                    columnWidths[col] = max(minColWidth, targetWidth - allocated)
                } else {
                    let add = floor(extra * (weights[col] / weightSum))
                    columnWidths[col] = naturalWidths[col] + add
                    allocated += columnWidths[col]
                }
            }
        } else {
            // Compress wide prose columns while protecting compact key/command columns.
            let fairShare = targetWidth / CGFloat(columnCount)
            let compactCap = columnCount == 2 ? min(290, targetWidth * 0.44) : fairShare * 0.92
            var locked = [Bool](repeating: false, count: columnCount)
            var lockedSum: CGFloat = 0
            var flexNaturalSum: CGFloat = 0

            for col in 0..<columnCount {
                if naturalWidths[col] <= compactCap {
                    locked[col] = true
                    columnWidths[col] = max(minColWidth, naturalWidths[col])
                    lockedSum += columnWidths[col]
                } else {
                    flexNaturalSum += naturalWidths[col]
                }
            }

            let remaining = targetWidth - lockedSum
            let flexIndices = (0..<columnCount).filter { !locked[$0] }
            if flexIndices.isEmpty || remaining <= CGFloat(flexIndices.count) * minColWidth {
                var allocated: CGFloat = 0
                for col in 0..<columnCount {
                    if col == columnCount - 1 {
                        columnWidths[col] = max(minColWidth, targetWidth - allocated)
                    } else {
                        let w = max(minColWidth, floor(targetWidth * (naturalWidths[col] / max(1, naturalSum))))
                        columnWidths[col] = w
                        allocated += w
                    }
                }
            } else {
                var allocated = lockedSum
                for (offset, col) in flexIndices.enumerated() {
                    if offset == flexIndices.count - 1 {
                        columnWidths[col] = max(minColWidth, targetWidth - allocated)
                    } else {
                        let share = floor(remaining * (naturalWidths[col] / max(1, flexNaturalSum)))
                        let w = max(minColWidth, share)
                        columnWidths[col] = w
                        allocated += w
                    }
                }
            }
        }

        // 3. Measure exact wrapped height of every cell at its resolved column width.
        var rowHeights = [CGFloat](repeating: 34, count: rowCount)
        for row in 0..<rowCount {
            var tallest: CGFloat = row == 0 ? 34 : 36
            for col in 0..<columnCount {
                let idx = row * columnCount + col
                let measured = subviews[idx].sizeThatFits(
                    ProposedViewSize(width: columnWidths[col], height: nil)
                )
                tallest = max(tallest, ceil(measured.height))
            }
            rowHeights[row] = tallest
        }

        let totalWidth = columnWidths.reduce(0, +)
        let totalHeight = rowHeights.reduce(0, +)
        return Metrics(
            columnWidths: columnWidths,
            rowHeights: rowHeights,
            totalWidth: totalWidth,
            totalHeight: totalHeight
        )
    }
}

// MARK: - Top-Level Markdown Block Splitter

private enum ActivityMarkdownBlock: Equatable {
    case prose(String)
    case codeBlock(language: String?, code: String)
    case table(headers: [String], rows: [[String]])
}

private final class CachedMarkdownBlocks: NSObject {
    let blocks: [ActivityMarkdownBlock]
    init(_ blocks: [ActivityMarkdownBlock]) { self.blocks = blocks }
}

private enum ActivityMarkdownBlockParser {
    private static let blockCache: NSCache<NSString, CachedMarkdownBlocks> = {
        let cache = NSCache<NSString, CachedMarkdownBlocks>()
        cache.countLimit = 256
        return cache
    }()

    static func cachedBlocks(for raw: String) -> [ActivityMarkdownBlock] {
        let key = raw as NSString
        if let hit = blockCache.object(forKey: key) {
            return hit.blocks
        }
        let blocks = split(stripDuplicateResultTail(raw))
        blockCache.setObject(CachedMarkdownBlocks(blocks), forKey: key)
        return blocks
    }

    /// Removes duplicate `Result · COMPLETED` / `Result · PASS` tail sections when an historical
    /// transcript concatenated both the assistant reply and the identical final result summary.
    static func stripDuplicateResultTail(_ raw: String) -> String {
        let normalized = raw.replacingOccurrences(of: "\r\n", with: "\n")
        let lines = normalized.components(separatedBy: "\n")
        for idx in lines.indices {
            let plain = lines[idx]
                .replacingOccurrences(of: "**", with: "")
                .trimmingCharacters(in: .whitespaces)
            if isResultBannerLine(plain) {
                let before = lines[..<idx].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                let after = lines[(idx + 1)...].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                if before.isEmpty {
                    return after
                }
                if after.isEmpty {
                    return before
                }
                let normBefore = compact(before)
                let normAfter = compact(after)
                if normBefore == normAfter || normBefore.contains(normAfter) || normAfter.contains(normBefore) {
                    return normAfter.count > normBefore.count ? after : before
                }
            }
        }
        return raw
    }

    private static func isResultBannerLine(_ plain: String) -> Bool {
        let lower = plain.lowercased()
        return lower == "result · completed" ||
            lower == "result · pass" ||
            lower == "result · failed" ||
            lower == "result · cancelled" ||
            lower.hasPrefix("result · completed ") ||
            lower.hasPrefix("result · pass ")
    }

    private static func compact(_ text: String) -> String {
        text.components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    static func split(_ markdown: String) -> [ActivityMarkdownBlock] {
        let lines = markdown.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var blocks: [ActivityMarkdownBlock] = []
        var proseBuffer: [String] = []
        var idx = 0

        func flushProse() {
            while proseBuffer.first?.trimmingCharacters(in: .whitespaces).isEmpty == true {
                proseBuffer.removeFirst()
            }
            while proseBuffer.last?.trimmingCharacters(in: .whitespaces).isEmpty == true {
                proseBuffer.removeLast()
            }
            guard !proseBuffer.isEmpty else { return }
            blocks.append(.prose(proseBuffer.joined(separator: "\n")))
            proseBuffer.removeAll(keepingCapacity: true)
        }

        while idx < lines.count {
            let rawLine = lines[idx]
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)

            // 1. Fenced code / log block
            if trimmed.hasPrefix("```") {
                flushProse()
                let lang = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                idx += 1
                var codeLines: [String] = []
                while idx < lines.count {
                    let candidate = lines[idx]
                    if candidate.trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                        idx += 1
                        break
                    }
                    codeLines.append(candidate)
                    idx += 1
                }
                while codeLines.last?.trimmingCharacters(in: .whitespaces).isEmpty == true {
                    codeLines.removeLast()
                }
                if !codeLines.isEmpty {
                    blocks.append(.codeBlock(
                        language: lang.isEmpty ? nil : lang,
                        code: codeLines.joined(separator: "\n")
                    ))
                }
                continue
            }

            // 2. Markdown table
            if trimmed.hasPrefix("|"),
               idx + 1 < lines.count,
               SelectableMarkdownRenderer.isTableSeparatorRow(lines[idx + 1].trimmingCharacters(in: .whitespaces)) {
                flushProse()
                let headers = SelectableMarkdownRenderer.splitTableRow(trimmed)
                idx += 2
                var dataRows: [[String]] = []
                while idx < lines.count {
                    let rowTrimmed = lines[idx].trimmingCharacters(in: .whitespaces)
                    guard rowTrimmed.hasPrefix("|") else { break }
                    if !SelectableMarkdownRenderer.isTableSeparatorRow(rowTrimmed) {
                        dataRows.append(SelectableMarkdownRenderer.splitTableRow(rowTrimmed))
                    }
                    idx += 1
                }
                blocks.append(.table(headers: headers, rows: dataRows))
                continue
            }

            // 3. 4-space indented code/log block (when preceded by blank line or start of doc, not a list continuation)
            let prevTrimmed = proseBuffer.last?.trimmingCharacters(in: .whitespaces) ?? ""
            if (rawLine.hasPrefix("    ") || rawLine.hasPrefix("\t")),
               !trimmed.isEmpty,
               prevTrimmed.isEmpty,
               SelectableMarkdownRenderer.parseListItem(rawLine) == nil {
                flushProse()
                var indentedLines: [String] = []
                while idx < lines.count {
                    let candidate = lines[idx]
                    let candTrim = candidate.trimmingCharacters(in: .whitespaces)
                    if candTrim.isEmpty {
                        // Keep internal blank lines only if more indented lines follow immediately
                        if idx + 1 < lines.count,
                           (lines[idx + 1].hasPrefix("    ") || lines[idx + 1].hasPrefix("\t")),
                           !lines[idx + 1].trimmingCharacters(in: .whitespaces).isEmpty {
                            indentedLines.append("")
                            idx += 1
                            continue
                        }
                        break
                    }
                    guard candidate.hasPrefix("    ") || candidate.hasPrefix("\t") else { break }
                    if candidate.hasPrefix("    ") {
                        indentedLines.append(String(candidate.dropFirst(4)))
                    } else {
                        indentedLines.append(String(candidate.dropFirst(1)))
                    }
                    idx += 1
                }
                if !indentedLines.isEmpty {
                    blocks.append(.codeBlock(language: nil, code: indentedLines.joined(separator: "\n")))
                }
                continue
            }

            // 4. Split long prose sections at headings or paragraph breaks so individual
            //    backing CALayers stay compact (~250–600pt) for instant GPU compositing.
            if trimmed.hasPrefix("#"), proseBuffer.count >= 10 {
                flushProse()
            } else if trimmed.isEmpty, proseBuffer.count >= 28 {
                flushProse()
                idx += 1
                continue
            }

            proseBuffer.append(rawLine)
            idx += 1
        }

        flushProse()
        return blocks
    }
}

@MainActor
private enum ActivityThemeCache {
    private static var cachedStyle: TypographyStyle?
    private static var cachedTheme: Theme = .gitHub

    static func theme(for style: TypographyStyle) -> Theme {
        if cachedStyle == style { return cachedTheme }
        let built = Theme.activity(style)
        cachedStyle = style
        cachedTheme = built
        return built
    }
}

actor ActivityMarkdownPreparer {
    static let shared = ActivityMarkdownPreparer()
    func prepare(_ text: String) -> MarkdownContent { MarkdownContent(text) }
}

/// Renders multi-line selectable plain text backed by AppKit `NSTextView`.
/// Large bodies are capped to a scrollable viewport so oversized outputs stay bounded.
struct ActivityPlainTextView: View {
    let text: String
    var monospaced = false
    private var preferences = TypographyPreferences()

    init(text: String, monospaced: Bool = false) {
        self.text = text
        self.monospaced = monospaced
    }

    var body: some View {
        if text.utf8.count > ActivityContentPolicy.plainTextRenderLimit {
            SelectableScrollTextView(
                text: text,
                style: preferences.style,
                monospaced: monospaced,
                maxHeight: 320
            )
            .background(RoundedRectangle(cornerRadius: 6).fill(DS.Palette.surfaceSecondary))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(DS.Palette.border))
        } else {
            SelectableInlineTextView(
                text: text,
                style: preferences.style,
                monospaced: monospaced,
                fontSizeOverride: monospaced ? max(10.5, preferences.style.monoSize - 1.5) : nil,
                colorOverride: monospaced ? DS.Palette.codeLogText : DS.Palette.textBody
            )
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

// MARK: - AppKit TextKit 1 Views (Static GPU-Cached Layer + On-Demand Interactive NSTextView)

/// Note: `NSTextView(frame:textContainer:)` does NOT retain `NSTextStorage` or
/// `NSLayoutManager` (`NSLayoutManager.textStorage` is unowned/weak in AppKit!).
/// Subclassing `NSTextView` to hold strong references prevents immediate
/// deallocation of the text storage.
class RetainedTextKit1TextView: NSTextView {
    let backingStorage: NSTextStorage
    let backingLayout: NSLayoutManager
    let backingContainer: NSTextContainer
    var renderSignature: String = ""
    var onActivatePane: (() -> Void)?
    var onResignWithoutSelection: (() -> Void)?

    override func mouseDown(with event: NSEvent) {
        onActivatePane?()
        super.mouseDown(with: event)
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned && selectedRange().length == 0 {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.selectedRange().length == 0 else { return }
                self.onResignWithoutSelection?()
            }
        }
        return resigned
    }

    init(initialWidth: CGFloat, scrollable: Bool) {
        let width = max(80, initialWidth)
        let storage = NSTextStorage()
        let layout = NSLayoutManager()
        storage.addLayoutManager(layout)
        let container = NSTextContainer(containerSize: NSSize(
            width: width,
            height: CGFloat.greatestFiniteMagnitude
        ))
        container.widthTracksTextView = true
        container.lineFragmentPadding = 0
        layout.addTextContainer(container)

        self.backingStorage = storage
        self.backingLayout = layout
        self.backingContainer = container
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: 22), textContainer: container)

        isEditable = false
        isSelectable = true
        isRichText = true
        importsGraphics = false
        drawsBackground = false
        allowsUndo = false
        isContinuousSpellCheckingEnabled = false
        isGrammarCheckingEnabled = false
        isAutomaticLinkDetectionEnabled = false
        isAutomaticDataDetectionEnabled = false
        isVerticallyResizable = scrollable
        isHorizontallyResizable = false
        if scrollable {
            autoresizingMask = [.width]
            textContainerInset = NSSize(width: 10, height: 8)
        } else {
            textContainerInset = .zero
        }
        linkTextAttributes = [
            .foregroundColor: NSColor(DS.Palette.accent),
            .cursor: NSCursor.pointingHand,
        ]
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

/// Non-scrolling `NSTextView` mounted ONLY on the single block the user is actively
/// selecting or clicking, eliminating 120Hz `enclosingScrollView` bounds-change storms
/// and `NSTrackingArea` hit-tests across off-selection blocks during window scrolling.
final class PassthroughSelectableTextView: RetainedTextKit1TextView {
    init(initialWidth: CGFloat = ActivityMarkdownView.readingWidth) {
        super.init(initialWidth: initialWidth, scrollable: false)
        wantsLayer = true
    }

    override func scrollWheel(with event: NSEvent) {
        nextResponder?.scrollWheel(with: event)
    }
}

/// Flipped static TextKit 1 `NSView` backed by a cached GPU `CALayer` (`onSetNeedsDisplay`).
///
/// While idle or scrolling, zero `NSTextView` subviews exist (zero `NSClipView` bounds
/// observers, zero `_NSTextViewBackingLayer` dynamic tile rasterizations, zero tracking areas).
/// On `mouseDown` / `rightMouseDown`, promotes seamlessly to a live `PassthroughSelectableTextView`
/// with identical TextKit 1 metrics (0.0pt layout shift) for native drag selection, Cmd+C, and links.
final class IntrinsicTextHostView: NSView {
    private static weak var currentActiveHost: IntrinsicTextHostView?

    let backingStorage: NSTextStorage
    let backingLayout: NSLayoutManager
    let backingContainer: NSTextContainer
    var renderSignature: String = ""
    var onActivatePane: (() -> Void)?

    private var activeTextView: PassthroughSelectableTextView?
    private var cachedMeasureSignature: String = ""
    private var cachedMeasuredWidth: CGFloat = -1
    private var cachedMeasuredSize: CGSize = .zero

    override var isFlipped: Bool { true }

    init(initialWidth: CGFloat = 520) {
        let width = max(80, initialWidth)
        let storage = NSTextStorage()
        let layout = NSLayoutManager()
        storage.addLayoutManager(layout)
        let container = NSTextContainer(containerSize: NSSize(
            width: width,
            height: CGFloat.greatestFiniteMagnitude
        ))
        container.widthTracksTextView = false
        container.lineFragmentPadding = 0
        layout.addTextContainer(container)

        self.backingStorage = storage
        self.backingLayout = layout
        self.backingContainer = container
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: 22))

        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        autoresizesSubviews = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setAttributedText(_ attributed: NSAttributedString, signature: String) {
        guard renderSignature != signature else { return }
        renderSignature = signature
        backingStorage.setAttributedString(attributed)
        if let tv = activeTextView {
            let oldSelection = tv.selectedRange()
            tv.renderSignature = signature
            tv.backingStorage.setAttributedString(attributed)
            if oldSelection.length > 0,
               NSMaxRange(oldSelection) <= (tv.string as NSString).length {
                tv.setSelectedRange(oldSelection)
            }
            tv.needsDisplay = true
        }
        invalidateMeasureCache()
        needsLayout = true
        needsDisplay = true
    }

    func invalidateMeasureCache() {
        cachedMeasuredWidth = -1
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .iBeam)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            demoteInteractiveTextView()
        }
    }

    override func setFrameSize(_ newSize: NSSize) {
        let oldSize = frame.size
        super.setFrameSize(newSize)
        let widthChanged = abs(oldSize.width - newSize.width) > 0.5
        let heightChanged = abs(oldSize.height - newSize.height) > 0.5
        if widthChanged || heightChanged {
            syncContainerAndActiveTextView()
            if widthChanged || activeTextView == nil {
                needsDisplay = true
            }
        }
    }

    override func layout() {
        super.layout()
        syncContainerAndActiveTextView()
    }

    private func syncContainerAndActiveTextView() {
        let width = max(40, bounds.width)
        if abs(backingContainer.containerSize.width - width) > 0.5 {
            backingContainer.containerSize = NSSize(
                width: width,
                height: CGFloat.greatestFiniteMagnitude
            )
        }
        if let tv = activeTextView {
            if abs(tv.backingContainer.containerSize.width - width) > 0.5 {
                tv.backingContainer.containerSize = NSSize(
                    width: width,
                    height: CGFloat.greatestFiniteMagnitude
                )
            }
            if tv.frame != bounds {
                tv.frame = bounds
            }
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard activeTextView == nil, backingStorage.length > 0 else { return }
        let width = max(40, bounds.width)
        if abs(backingContainer.containerSize.width - width) > 0.5 {
            backingContainer.containerSize = NSSize(
                width: width,
                height: CGFloat.greatestFiniteMagnitude
            )
        }
        let glyphRange = backingLayout.glyphRange(for: backingContainer)
        guard glyphRange.length > 0 else { return }
        backingLayout.drawBackground(forGlyphRange: glyphRange, at: .zero)
        backingLayout.drawGlyphs(forGlyphRange: glyphRange, at: .zero)
    }

    override func mouseDown(with event: NSEvent) {
        onActivatePane?()
        if Self.currentActiveHost !== self {
            Self.currentActiveHost?.demoteInteractiveTextView()
        }
        let tv = ensureInteractiveTextView()
        window?.makeFirstResponder(tv)
        tv.mouseDown(with: event)
        if tv.selectedRange().length == 0 {
            demoteInteractiveTextView()
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        onActivatePane?()
        if Self.currentActiveHost !== self {
            Self.currentActiveHost?.demoteInteractiveTextView()
        }
        let tv = ensureInteractiveTextView()
        window?.makeFirstResponder(tv)
        tv.rightMouseDown(with: event)
    }

    private func ensureInteractiveTextView() -> PassthroughSelectableTextView {
        if let existing = activeTextView {
            existing.onActivatePane = onActivatePane
            return existing
        }
        let width = max(40, bounds.width)
        let tv = PassthroughSelectableTextView(initialWidth: width)
        tv.autoresizingMask = [.width, .height]
        tv.frame = bounds
        tv.backingContainer.containerSize = NSSize(width: width, height: .greatestFiniteMagnitude)
        tv.renderSignature = renderSignature
        tv.backingStorage.setAttributedString(backingStorage)
        tv.backingLayout.ensureLayout(for: tv.backingContainer)
        tv.onActivatePane = onActivatePane
        tv.onResignWithoutSelection = { [weak self] in
            self?.demoteInteractiveTextView()
        }
        activeTextView = tv
        Self.currentActiveHost = self
        addSubview(tv)
        needsDisplay = true
        return tv
    }

    func demoteInteractiveTextView() {
        guard let tv = activeTextView else { return }
        activeTextView = nil
        if Self.currentActiveHost === self {
            Self.currentActiveHost = nil
        }
        tv.removeFromSuperview()
        needsDisplay = true
    }

    func measure(proposedWidth: CGFloat?) -> CGSize {
        let fallbackWidth = bounds.width > 60 ? bounds.width : 520
        let resolvedProposal = (proposedWidth?.isFinite == true) ? proposedWidth : nil
        let width = round(max(40, resolvedProposal ?? fallbackWidth))
        if renderSignature == cachedMeasureSignature && abs(width - cachedMeasuredWidth) < 0.5 {
            return cachedMeasuredSize
        }
        if abs(backingContainer.containerSize.width - width) > 0.5 {
            backingContainer.containerSize = NSSize(
                width: width,
                height: CGFloat.greatestFiniteMagnitude
            )
        }
        backingLayout.ensureLayout(for: backingContainer)
        let used = backingLayout.usedRect(for: backingContainer)
        let size = CGSize(width: width, height: ceil(max(18, used.height + 4)))
        cachedMeasureSignature = renderSignature
        cachedMeasuredWidth = width
        cachedMeasuredSize = size
        return size
    }
}

/// Bounded scrollable log view used by expanded Execution Summary details (~1/4 viewport height).
/// Supports continuous multi-line drag selection and Cmd+C across all execution steps.
struct SelectableScrollTextView: NSViewRepresentable {
    let text: String
    let style: TypographyStyle
    var monospaced: Bool = true
    let maxHeight: CGFloat

    private var desiredHeight: CGFloat {
        let lineCount = max(1, text.reduce(into: 1) { count, ch in if ch == "\n" { count += 1 } })
        let lineHeight = (monospaced ? max(10.5, style.monoSize - 1.5) : style.bodySize) + 7
        let estimated = CGFloat(lineCount) * lineHeight + 18
        return min(maxHeight, max(64, estimated))
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.wantsLayer = true
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder

        let tv = RetainedTextKit1TextView(initialWidth: 480, scrollable: true)
        tv.isRichText = false
        tv.onActivatePane = context.environment.activateWorkspacePane.action
        scroll.documentView = tv
        scroll.alphaValue = context.environment.isWorkspacePaneDimmed ? 0.46 : 1.0
        apply(to: tv)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let targetAlpha: CGFloat = context.environment.isWorkspacePaneDimmed ? 0.46 : 1.0
        if abs(scroll.alphaValue - targetAlpha) > 0.01 {
            scroll.alphaValue = targetAlpha
        }
        guard let tv = scroll.documentView as? RetainedTextKit1TextView else { return }
        tv.onActivatePane = context.environment.activateWorkspacePane.action
        apply(to: tv)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSScrollView, context: Context) -> CGSize? {
        let width = max(120, proposal.width ?? ActivityMarkdownView.readingWidth)
        return CGSize(width: width, height: desiredHeight)
    }

    private func apply(to tv: RetainedTextKit1TextView) {
        let sig = "scroll|\(monospaced)|\(style.rawSignature)|\(text)"
        guard tv.renderSignature != sig else { return }
        let previousSelection = tv.selectedRange()
        tv.renderSignature = sig

        let font = monospaced
            ? NSFont.monospacedSystemFont(ofSize: max(10.5, style.monoSize - 1.5), weight: .regular)
            : SelectableMarkdownRenderer.baseFont(for: style)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 3
        let attr = NSAttributedString(string: text, attributes: [
            .font: font,
            .foregroundColor: NSColor(DS.Palette.codeLogText),
            .paragraphStyle: paragraph,
        ])
        tv.backingStorage.setAttributedString(attr)
        if previousSelection.length > 0,
           NSMaxRange(previousSelection) <= (tv.string as NSString).length {
            tv.setSelectedRange(previousSelection)
        }
        tv.needsDisplay = true
    }
}

struct SelectableInlineTextView: NSViewRepresentable {
    let text: String
    let style: TypographyStyle
    var monospaced: Bool = false
    var fontSizeOverride: CGFloat? = nil
    var colorOverride: Color? = nil
    var lineSpacingOverride: CGFloat? = nil

    func makeNSView(context: Context) -> IntrinsicTextHostView {
        let host = IntrinsicTextHostView()
        host.alphaValue = context.environment.isWorkspacePaneDimmed ? 0.46 : 1.0
        host.onActivatePane = context.environment.activateWorkspacePane.action
        apply(to: host)
        return host
    }

    func updateNSView(_ nsView: IntrinsicTextHostView, context: Context) {
        let targetAlpha: CGFloat = context.environment.isWorkspacePaneDimmed ? 0.46 : 1.0
        if abs(nsView.alphaValue - targetAlpha) > 0.01 {
            nsView.alphaValue = targetAlpha
        }
        nsView.onActivatePane = context.environment.activateWorkspacePane.action
        apply(to: nsView)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: IntrinsicTextHostView, context: Context) -> CGSize? {
        nsView.measure(proposedWidth: proposal.width)
    }

    private func apply(to host: IntrinsicTextHostView) {
        let resolvedSize = fontSizeOverride ?? (monospaced ? style.monoSize : style.bodySize)
        let hasColorOverride = colorOverride != nil
        let sig = "plain|\(monospaced)|\(resolvedSize)|\(hasColorOverride)|\(style.rawSignature)|\(text)"
        guard host.renderSignature != sig else { return }
        let attributed = SelectableMarkdownRenderer.cachedPlainAttributedString(
            text,
            style: style,
            monospaced: monospaced,
            resolvedSize: resolvedSize,
            colorOverride: colorOverride,
            lineSpacingOverride: lineSpacingOverride,
            cacheKey: sig
        )
        host.setAttributedText(attributed, signature: sig)
    }
}

struct SelectableRichMarkdownView: NSViewRepresentable {
    let text: String
    let style: TypographyStyle
    var compact: Bool = false

    func makeNSView(context: Context) -> IntrinsicTextHostView {
        let host = IntrinsicTextHostView()
        host.alphaValue = context.environment.isWorkspacePaneDimmed ? 0.46 : 1.0
        host.onActivatePane = context.environment.activateWorkspacePane.action
        apply(to: host)
        return host
    }

    func updateNSView(_ nsView: IntrinsicTextHostView, context: Context) {
        let targetAlpha: CGFloat = context.environment.isWorkspacePaneDimmed ? 0.46 : 1.0
        if abs(nsView.alphaValue - targetAlpha) > 0.01 {
            nsView.alphaValue = targetAlpha
        }
        nsView.onActivatePane = context.environment.activateWorkspacePane.action
        apply(to: nsView)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: IntrinsicTextHostView, context: Context) -> CGSize? {
        nsView.measure(proposedWidth: proposal.width)
    }

    private func apply(to host: IntrinsicTextHostView) {
        let sig = "md3|\(compact ? "c" : "n")|\(style.rawSignature)|\(text)"
        guard host.renderSignature != sig else { return }
        let attributed = SelectableMarkdownRenderer.render(text, style: style, compact: compact)
        host.setAttributedText(attributed, signature: sig)
    }
}

private extension TypographyStyle {
    var rawSignature: String {
        "\(family.rawValue):\(weight.rawValue):\(bodySize):\(monoSize):\(paragraphSpacing)"
    }
}

// MARK: - Rich Markdown -> NSAttributedString Renderer

enum SelectableMarkdownRenderer {
    static func baseFont(for style: TypographyStyle, size: CGFloat? = nil, weight: NSFont.Weight? = nil) -> NSFont {
        let pointSize = size ?? style.bodySize
        let resolvedWeight = weight ?? nsWeight(style.weight.fontWeight)
        switch style.family.design {
        case .serif:
            let base = NSFont.systemFont(ofSize: pointSize, weight: resolvedWeight)
            if let desc = base.fontDescriptor.withDesign(.serif),
               let font = NSFont(descriptor: desc, size: pointSize) {
                return font
            }
            return base
        case .monospaced:
            return NSFont.monospacedSystemFont(ofSize: pointSize, weight: resolvedWeight)
        case .rounded:
            let base = NSFont.systemFont(ofSize: pointSize, weight: resolvedWeight)
            if let desc = base.fontDescriptor.withDesign(.rounded),
               let font = NSFont(descriptor: desc, size: pointSize) {
                return font
            }
            return base
        default:
            return NSFont.systemFont(ofSize: pointSize, weight: resolvedWeight)
        }
    }

    private static func nsWeight(_ swiftWeight: Font.Weight) -> NSFont.Weight {
        switch swiftWeight {
        case .light: return .light
        case .medium: return .medium
        case .semibold: return .semibold
        case .bold: return .bold
        default: return .regular
        }
    }

    static func containsWideTable(_ text: String, maxColumns: Int) -> Bool {
        var inFence = false
        for raw in text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n") {
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") {
                inFence.toggle()
                continue
            }
            if !inFence, trimmed.hasPrefix("|") {
                let cells = splitTableRow(trimmed)
                if cells.count > maxColumns { return true }
            }
        }
        return false
    }

    private final class BoxedSwiftAttributedString: NSObject {
        let value: AttributedString
        init(_ value: AttributedString) { self.value = value }
    }

    private static let renderCache: NSCache<NSString, NSAttributedString> = {
        let cache = NSCache<NSString, NSAttributedString>()
        cache.countLimit = 512
        return cache
    }()

    private static let plainCache: NSCache<NSString, NSAttributedString> = {
        let cache = NSCache<NSString, NSAttributedString>()
        cache.countLimit = 512
        return cache
    }()

    private static let cellCache: NSCache<NSString, BoxedSwiftAttributedString> = {
        let cache = NSCache<NSString, BoxedSwiftAttributedString>()
        cache.countLimit = 1536
        return cache
    }()

    static func cachedPlainAttributedString(
        _ text: String,
        style: TypographyStyle,
        monospaced: Bool,
        resolvedSize: CGFloat,
        colorOverride: Color?,
        lineSpacingOverride: CGFloat?,
        cacheKey: String
    ) -> NSAttributedString {
        let key = cacheKey as NSString
        if let hit = plainCache.object(forKey: key) {
            return hit
        }
        let font = monospaced
            ? NSFont.monospacedSystemFont(ofSize: resolvedSize, weight: .regular)
            : baseFont(for: style, size: resolvedSize)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = lineSpacingOverride ?? max(3, style.paragraphSpacing * 0.65)
        let targetColor = colorOverride ?? DS.Palette.textPrimary
        let attributed = NSAttributedString(string: text, attributes: [
            .font: font,
            .foregroundColor: NSColor(targetColor),
            .paragraphStyle: paragraph,
        ])
        plainCache.setObject(attributed, forKey: key)
        return attributed
    }

    static func cachedCellAttributedString(
        _ text: String,
        style: TypographyStyle,
        fontSize: CGFloat,
        isHeader: Bool
    ) -> AttributedString {
        let key = "cell|\(isHeader)|\(fontSize)|\(style.rawSignature)|\(text)" as NSString
        if let hit = cellCache.object(forKey: key) {
            return hit.value
        }
        let pStyle = NSMutableParagraphStyle()
        pStyle.lineSpacing = isHeader ? 2.0 : 3.0
        let nsAttr = formatCellInline(
            text,
            style: style,
            fontSize: fontSize,
            isHeader: isHeader,
            paragraphStyle: pStyle
        )
        let converted = (try? AttributedString(nsAttr, including: \.appKit)) ?? AttributedString(text)
        cellCache.setObject(BoxedSwiftAttributedString(converted), forKey: key)
        return converted
    }

    static func formatCellInline(
        _ text: String,
        style: TypographyStyle,
        fontSize: CGFloat,
        isHeader: Bool,
        paragraphStyle: NSParagraphStyle
    ) -> NSAttributedString {
        formatInline(
            text,
            style: style,
            fontSize: fontSize,
            baseWeight: isHeader ? .semibold : nil,
            color: NSColor(isHeader ? DS.Palette.textSecondary : DS.Palette.textBody),
            boldColor: NSColor(isHeader ? DS.Palette.textPrimary : DS.Palette.textBodyStrong),
            paragraphStyle: paragraphStyle
        )
    }

    static func render(_ markdown: String, style: TypographyStyle, compact: Bool = false) -> NSAttributedString {
        let cacheKey = "\(compact ? "c" : "n")|\(style.rawSignature)|\(markdown)" as NSString
        if let cached = renderCache.object(forKey: cacheKey) {
            return cached
        }
        let built = renderUncached(markdown, style: style, compact: compact)
        renderCache.setObject(built, forKey: cacheKey)
        return built
    }

    private static func renderUncached(_ markdown: String, style: TypographyStyle, compact: Bool) -> NSAttributedString {
        let result = NSMutableAttributedString()
        let lines = markdown.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var idx = 0
        var needsBlockNewline = false

        let headingColor = NSColor(DS.Palette.textPrimary)
        let bodyColor = NSColor(DS.Palette.textBody)
        let bodyBoldColor = NSColor(DS.Palette.textBodyStrong)

        func appendBlockSeparator() {
            if needsBlockNewline && result.length > 0 {
                if !result.string.hasSuffix("\n") {
                    result.append(NSAttributedString(string: "\n"))
                }
            }
            needsBlockNewline = true
        }

        while idx < lines.count {
            let rawLine = lines[idx]
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)

            if trimmed.isEmpty {
                idx += 1
                continue
            }

            // 1. Fallback fenced code block (when `render` is called directly)
            if trimmed.hasPrefix("```") {
                idx += 1
                var codeLines: [String] = []
                while idx < lines.count {
                    let candidate = lines[idx]
                    if candidate.trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                        idx += 1
                        break
                    }
                    codeLines.append(candidate)
                    idx += 1
                }
                appendBlockSeparator()
                let codeText = codeLines.joined(separator: "\n")
                let pStyle = NSMutableParagraphStyle()
                pStyle.lineSpacing = compact ? 3.0 : 3.5
                pStyle.firstLineHeadIndent = 10
                pStyle.headIndent = 10
                pStyle.tailIndent = -10
                pStyle.paragraphSpacingBefore = compact ? 4 : 6
                pStyle.paragraphSpacing = compact ? 6 : 10
                let codeFont = NSFont.monospacedSystemFont(ofSize: max(10.5, style.monoSize - 2.0), weight: .regular)
                let attr = NSAttributedString(string: codeText, attributes: [
                    .font: codeFont,
                    .foregroundColor: NSColor(DS.Palette.codeLogText),
                    .paragraphStyle: pStyle,
                ])
                result.append(attr)
                continue
            }

            // 2. Thematic break (`---` or `***`) — omit visual divider clutter
            if trimmed == "---" || trimmed == "***" || trimmed == "___" {
                idx += 1
                continue
            }

            // 3. Headings (`#` .. `####`) — prominent editorial scale & high-contrast `textPrimary`
            if let (level, headingText) = parseHeading(trimmed) {
                idx += 1
                appendBlockSeparator()
                let scale: CGFloat = if compact {
                    switch level {
                    case 1: 1.24
                    case 2: 1.15
                    case 3: 1.08
                    default: 1.04
                    }
                } else {
                    switch level {
                    case 1: 1.56
                    case 2: 1.40
                    case 3: 1.25
                    default: 1.16
                    }
                }
                let weight: NSFont.Weight = level <= 2 ? .bold : .semibold
                let pStyle = NSMutableParagraphStyle()
                pStyle.lineSpacing = compact ? 3 : 4
                let beforeSpace: CGFloat = if compact {
                    level == 1 ? 12 : (level == 2 ? 10 : 8)
                } else {
                    level == 1 ? 24 : (level == 2 ? 22 : 18)
                }
                pStyle.paragraphSpacingBefore = result.length == 0 ? 0 : beforeSpace
                pStyle.paragraphSpacing = compact ? (level <= 2 ? 5 : 4) : (level <= 2 ? 10 : 8)
                let attr = formatInline(
                    headingText,
                    style: style,
                    fontSize: round(style.bodySize * scale),
                    baseWeight: weight,
                    color: headingColor,
                    boldColor: headingColor,
                    paragraphStyle: pStyle
                )
                result.append(attr)
                continue
            }

            // 3b. Top-level numbered bold section heading (`1. **已清理（共回收约 6.1G）**`) followed by sub-bullets or block
            if let (indent, marker, itemBody) = parseListItem(rawLine),
               indent == 0,
               marker != "•",
               let boldHeading = parseStandaloneBoldHeading(itemBody),
               isFollowedBySubSectionContent(lines: lines, after: idx) {
                idx += 1
                appendBlockSeparator()
                let pStyle = NSMutableParagraphStyle()
                pStyle.lineSpacing = compact ? 3 : 4
                pStyle.paragraphSpacingBefore = result.length == 0 ? 0 : (compact ? 10 : 18)
                pStyle.paragraphSpacing = compact ? 4 : 8
                let attr = formatInline(
                    "\(marker) \(boldHeading)",
                    style: style,
                    fontSize: round(style.bodySize * (compact ? 1.08 : 1.20)),
                    baseWeight: .semibold,
                    color: headingColor,
                    boldColor: headingColor,
                    paragraphStyle: pStyle
                )
                result.append(attr)
                continue
            }

            // 4. Bullet or numbered list item — Codex Desktop exact tab-stop left alignment
            if let (indent, marker, itemBody) = parseListItem(rawLine) {
                idx += 1
                var mergedBody = itemBody
                // Coalesce hard-wrapped continuation lines belonging to this list item
                while idx < lines.count {
                    let nextRaw = lines[idx]
                    let nextTrim = nextRaw.trimmingCharacters(in: .whitespaces)
                    if nextTrim.isEmpty ||
                        nextTrim.hasPrefix("```") ||
                        nextTrim.hasPrefix("#") ||
                        nextTrim.hasPrefix(">") ||
                        nextTrim.hasPrefix("|") ||
                        nextTrim == "---" || nextTrim == "***" ||
                        parseStandaloneBoldHeading(nextTrim) != nil ||
                        parseListItem(nextRaw) != nil {
                        break
                    }
                    let leadingSpaces = nextRaw.prefix(while: { $0 == " " || $0 == "\t" }).count
                    guard leadingSpaces >= 2 else { break }
                    mergedBody += " " + nextTrim
                    idx += 1
                }

                appendBlockSeparator()
                let isBullet = (marker == "•")
                let baseIndent = CGFloat(min(3, indent / 2)) * 18
                let markerStart = baseIndent + (isBullet ? 8 : 6)
                let markerFont = baseFont(for: style)
                let markerWidth = ceil((marker as NSString).size(withAttributes: [.font: markerFont]).width)
                let gutter: CGFloat = isBullet
                    ? max(14, round(style.bodySize * 0.95))
                    : max(18, markerWidth + 6)
                let textStart = markerStart + gutter

                let pStyle = NSMutableParagraphStyle()
                pStyle.firstLineHeadIndent = markerStart
                pStyle.headIndent = textStart
                pStyle.tabStops = [NSTextTab(textAlignment: .left, location: textStart, options: [:])]
                pStyle.lineSpacing = compact ? max(3.5, style.paragraphSpacing * 0.75) : max(4.5, style.paragraphSpacing + 0.8)
                pStyle.paragraphSpacing = compact ? 4 : 7

                let prefixAttr = NSAttributedString(string: "\(marker)\t", attributes: [
                    .font: markerFont,
                    .foregroundColor: NSColor(DS.Palette.textTertiary),
                    .paragraphStyle: pStyle,
                ])
                let bodyAttr = formatInline(
                    mergedBody,
                    style: style,
                    fontSize: style.bodySize,
                    baseWeight: nil,
                    color: bodyColor,
                    boldColor: bodyBoldColor,
                    paragraphStyle: pStyle
                )
                let combined = NSMutableAttributedString()
                combined.append(prefixAttr)
                combined.append(bodyAttr)
                result.append(combined)
                continue
            }

            // 5. Blockquote (`> `)
            if trimmed.hasPrefix(">") {
                idx += 1
                var quoteBody = String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces)
                while idx < lines.count {
                    let nextTrim = lines[idx].trimmingCharacters(in: .whitespaces)
                    guard nextTrim.hasPrefix(">") else { break }
                    let piece = String(nextTrim.dropFirst()).trimmingCharacters(in: .whitespaces)
                    quoteBody += "\n" + piece
                    idx += 1
                }
                appendBlockSeparator()
                let pStyle = NSMutableParagraphStyle()
                pStyle.firstLineHeadIndent = 12
                pStyle.headIndent = 12
                pStyle.lineSpacing = max(3.5, style.paragraphSpacing)
                pStyle.paragraphSpacing = compact ? 6 : 10
                let attr = formatInline(
                    quoteBody,
                    style: style,
                    fontSize: max(12, style.bodySize - 0.5),
                    baseWeight: nil,
                    color: NSColor(DS.Palette.textSecondary),
                    boldColor: bodyBoldColor,
                    paragraphStyle: pStyle
                )
                result.append(attr)
                continue
            }

            // 6. Standalone bold section subheading (e.g. `**根因**`, `**1. 已清理（共回收约 6.1G）**`)
            if let standaloneTitle = parseStandaloneBoldHeading(trimmed),
               (idx + 1 >= lines.count || lines[idx + 1].trimmingCharacters(in: .whitespaces).isEmpty || parseListItem(lines[idx + 1]) != nil || lines[idx + 1].trimmingCharacters(in: .whitespaces).hasPrefix("|") || lines[idx + 1].trimmingCharacters(in: .whitespaces).hasPrefix("```")) {
                idx += 1
                appendBlockSeparator()
                let pStyle = NSMutableParagraphStyle()
                pStyle.lineSpacing = compact ? 3 : 4
                pStyle.paragraphSpacingBefore = result.length == 0 ? 0 : (compact ? 10 : 18)
                pStyle.paragraphSpacing = compact ? 4 : 7
                let attr = formatInline(
                    standaloneTitle,
                    style: style,
                    fontSize: round(style.bodySize * (compact ? 1.08 : 1.18)),
                    baseWeight: .semibold,
                    color: headingColor,
                    boldColor: headingColor,
                    paragraphStyle: pStyle
                )
                result.append(attr)
                continue
            }

            // 7. Regular paragraph (collect contiguous prose lines) — softer `textBody`
            var paraLines: [String] = [trimmed]
            idx += 1
            while idx < lines.count {
                let nextRaw = lines[idx]
                let nextTrim = nextRaw.trimmingCharacters(in: .whitespaces)
                if nextTrim.isEmpty ||
                    nextTrim.hasPrefix("```") ||
                    nextTrim.hasPrefix("#") ||
                    nextTrim.hasPrefix(">") ||
                    nextTrim.hasPrefix("|") ||
                    nextTrim == "---" || nextTrim == "***" ||
                    parseStandaloneBoldHeading(nextTrim) != nil ||
                    parseListItem(nextRaw) != nil {
                    break
                }
                paraLines.append(nextTrim)
                idx += 1
            }
            appendBlockSeparator()
            let pStyle = NSMutableParagraphStyle()
            pStyle.lineSpacing = compact ? max(3.5, style.paragraphSpacing * 0.80) : max(4.5, style.paragraphSpacing + 1.0)
            pStyle.paragraphSpacing = compact ? 6 : 11
            let attr = formatInline(
                paraLines.joined(separator: "\n"),
                style: style,
                fontSize: style.bodySize,
                baseWeight: nil,
                color: bodyColor,
                boldColor: bodyBoldColor,
                paragraphStyle: pStyle
            )
            result.append(attr)
        }

        return result
    }

    /// Detects a short single-line section title written as `**根因**` or `**当前状态：已恢复**`.
    private static func parseStandaloneBoldHeading(_ trimmed: String) -> String? {
        guard trimmed.count <= 80,
              trimmed.hasPrefix("**"),
              trimmed.hasSuffix("**"),
              trimmed.count > 4 else { return nil }
        let inner = String(trimmed.dropFirst(2).dropLast(2)).trimmingCharacters(in: .whitespaces)
        guard !inner.isEmpty, !inner.contains("**") else { return nil }
        return inner
    }

    private static func parseHeading(_ trimmed: String) -> (Int, String)? {
        var hashes = 0
        for ch in trimmed {
            if ch == "#" { hashes += 1 } else { break }
        }
        guard (1...4).contains(hashes) else { return nil }
        let rest = trimmed.dropFirst(hashes)
        guard rest.first == " " else { return nil }
        return (hashes, rest.trimmingCharacters(in: .whitespaces))
    }

    private static func isFollowedBySubSectionContent(lines: [String], after index: Int) -> Bool {
        var probe = index + 1
        while probe < lines.count {
            let raw = lines[probe]
            let trim = raw.trimmingCharacters(in: .whitespaces)
            if trim.isEmpty {
                probe += 1
                continue
            }
            if let (_, nextMarker, _) = parseListItem(raw) {
                return nextMarker == "•"
            }
            return trim.hasPrefix("```") || trim.hasPrefix("|")
        }
        return false
    }

    static func parseListItem(_ raw: String) -> (indent: Int, marker: String, body: String)? {
        var spaces = 0
        for ch in raw {
            if ch == " " { spaces += 1 }
            else if ch == "\t" { spaces += 2 }
            else { break }
        }
        let stripped = raw.trimmingCharacters(in: .whitespaces)
        for bullet in ["- ", "* ", "+ "] {
            if stripped.hasPrefix(bullet) {
                return (spaces, "•", String(stripped.dropFirst(2)).trimmingCharacters(in: .whitespaces))
            }
        }
        var digits = ""
        for ch in stripped {
            if ch.isNumber { digits.append(ch) } else { break }
        }
        if !digits.isEmpty, digits.count <= 3 {
            let afterDigits = stripped.dropFirst(digits.count)
            if afterDigits.hasPrefix(". ") {
                return (spaces, "\(digits).", String(afterDigits.dropFirst(2)).trimmingCharacters(in: .whitespaces))
            }
        }
        return nil
    }

    static func isTableSeparatorRow(_ trimmed: String) -> Bool {
        guard trimmed.contains("|") && trimmed.contains("-") else { return false }
        let allowed = CharacterSet(charactersIn: "|-: ")
        return trimmed.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    static func splitTableRow(_ trimmed: String) -> [String] {
        var working = trimmed
        if working.hasPrefix("|") { working.removeFirst() }
        if working.hasSuffix("|") { working.removeLast() }
        return working.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
    }

    private static func findClosingDoubleAsterisk(in text: String, from start: String.Index) -> Range<String.Index>? {
        var idx = start
        while idx < text.endIndex {
            if text[idx] == "`" {
                let afterTick = text.index(after: idx)
                if afterTick < text.endIndex, let closeTick = text[afterTick...].firstIndex(of: "`") {
                    idx = text.index(after: closeTick)
                    continue
                }
            }
            if text[idx...].hasPrefix("**") {
                return idx..<text.index(idx, offsetBy: 2)
            }
            idx = text.index(after: idx)
        }
        return nil
    }

    private static func findClosingSingleAsterisk(in text: String, from start: String.Index) -> String.Index? {
        var idx = start
        while idx < text.endIndex {
            if text[idx] == "`" {
                let afterTick = text.index(after: idx)
                if afterTick < text.endIndex, let closeTick = text[afterTick...].firstIndex(of: "`") {
                    idx = text.index(after: closeTick)
                    continue
                }
            }
            if text[idx...].hasPrefix("**") {
                let afterOpen = text.index(idx, offsetBy: 2)
                if afterOpen < text.endIndex,
                   let closeBold = findClosingDoubleAsterisk(in: text, from: afterOpen) {
                    idx = closeBold.upperBound
                } else {
                    idx = afterOpen
                }
                continue
            }
            if text[idx] == "*" {
                return idx
            }
            idx = text.index(after: idx)
        }
        return nil
    }

    private static func formatInline(
        _ text: String,
        style: TypographyStyle,
        fontSize: CGFloat,
        baseWeight: NSFont.Weight?,
        isBold: Bool = false,
        isItalic: Bool = false,
        color: NSColor,
        boldColor: NSColor? = nil,
        paragraphStyle: NSParagraphStyle
    ) -> NSAttributedString {
        let out = NSMutableAttributedString()
        let effectiveWeight: NSFont.Weight? = isBold ? .semibold : baseWeight
        let effectiveColor = isBold ? (boldColor ?? color) : color
        var currentFont = baseFont(for: style, size: fontSize, weight: effectiveWeight)
        if isItalic {
            currentFont = NSFontManager.shared.convert(currentFont, toHaveTrait: .italicFontMask)
        }
        var codeFont = NSFont.monospacedSystemFont(
            ofSize: max(10.5, min(style.monoSize - 0.5, fontSize - 1.0)),
            weight: isBold ? .medium : .regular
        )
        if isItalic {
            codeFont = NSFontManager.shared.convert(codeFont, toHaveTrait: .italicFontMask)
        }

        let baseAttrs: [NSAttributedString.Key: Any] = [
            .font: currentFont,
            .foregroundColor: effectiveColor,
            .paragraphStyle: paragraphStyle,
        ]

        var i = text.startIndex
        var buffer = ""

        func flushBuffer() {
            guard !buffer.isEmpty else { return }
            out.append(NSAttributedString(string: buffer, attributes: baseAttrs))
            buffer.removeAll(keepingCapacity: true)
        }

        while i < text.endIndex {
            // 1. Inline code `...`
            if text[i] == "`" {
                let next = text.index(after: i)
                if next < text.endIndex, let close = text[next...].firstIndex(of: "`") {
                    flushBuffer()
                    let codeContent = String(text[next..<close])
                    var attrs = baseAttrs
                    attrs[.font] = codeFont
                    attrs[.foregroundColor] = boldColor ?? effectiveColor
                    out.append(NSAttributedString(string: codeContent, attributes: attrs))
                    i = text.index(after: close)
                    continue
                }
            }

            // 2. Bold **...**
            if text[i...].hasPrefix("**") {
                let start = text.index(i, offsetBy: 2)
                if start < text.endIndex,
                   let closeRange = findClosingDoubleAsterisk(in: text, from: start) {
                    flushBuffer()
                    let boldContent = String(text[start..<closeRange.lowerBound])
                    out.append(formatInline(
                        boldContent,
                        style: style,
                        fontSize: fontSize,
                        baseWeight: baseWeight,
                        isBold: true,
                        isItalic: isItalic,
                        color: color,
                        boldColor: boldColor,
                        paragraphStyle: paragraphStyle
                    ))
                    i = closeRange.upperBound
                    continue
                }
            }

            // 3. Link [label](url)
            if text[i] == "[" {
                let labelStart = text.index(after: i)
                if labelStart < text.endIndex,
                   let closeBracket = text[labelStart...].firstIndex(of: "]") {
                    let afterBracket = text.index(after: closeBracket)
                    if afterBracket < text.endIndex, text[afterBracket] == "(" {
                        let urlStart = text.index(after: afterBracket)
                        if urlStart < text.endIndex,
                           let closeParen = text[urlStart...].firstIndex(of: ")") {
                            flushBuffer()
                            let label = String(text[labelStart..<closeBracket])
                            let rawURL = String(text[urlStart..<closeParen])
                            let linkAttr = NSMutableAttributedString(attributedString: formatInline(
                                label,
                                style: style,
                                fontSize: fontSize,
                                baseWeight: baseWeight,
                                isBold: isBold,
                                isItalic: isItalic,
                                color: NSColor(DS.Palette.accent),
                                boldColor: NSColor(DS.Palette.accent),
                                paragraphStyle: paragraphStyle
                            ))
                            if let url = URL(string: rawURL), linkAttr.length > 0 {
                                linkAttr.addAttribute(.link, value: url, range: NSRange(location: 0, length: linkAttr.length))
                            }
                            out.append(linkAttr)
                            i = text.index(after: closeParen)
                            continue
                        }
                    }
                }
            }

            // 4. Italic *...*
            if text[i] == "*", !text[i...].hasPrefix("**") {
                let start = text.index(after: i)
                if start < text.endIndex,
                   text[start] != " ",
                   let close = findClosingSingleAsterisk(in: text, from: start) {
                    flushBuffer()
                    let italicContent = String(text[start..<close])
                    out.append(formatInline(
                        italicContent,
                        style: style,
                        fontSize: fontSize,
                        baseWeight: baseWeight,
                        isBold: isBold,
                        isItalic: true,
                        color: color,
                        boldColor: boldColor,
                        paragraphStyle: paragraphStyle
                    ))
                    i = text.index(after: close)
                    continue
                }
            }

            buffer.append(text[i])
            i = text.index(after: i)
        }

        flushBuffer()
        return out
    }
}

/// Shared body renderer for Activity transcripts and observed session history.
struct ActivityTextBody: View {
    let text: String
    var prepared: MarkdownContent?
    var monospaced: Bool
    @State private var expanded = false

    init(text: String, prepared: MarkdownContent? = nil, monospaced: Bool = false) {
        self.text = text
        self.prepared = prepared
        self.monospaced = monospaced
    }

    var body: some View {
        if ActivityContentPolicy.requiresPreview(text) {
            VStack(alignment: .leading, spacing: 8) {
                if expanded {
                    renderedBody(for: text)
                    Button("Show preview") { expanded = false }
                        .buttonStyle(.plain)
                        .font(DS.Font.micro)
                        .foregroundStyle(DS.Palette.accent)
                } else {
                    ActivityLongTextPreview(text: text, monospaced: monospaced) {
                        expanded = true
                    }
                }
            }
        } else {
            renderedBody(for: text)
        }
    }

    @ViewBuilder private func renderedBody(for text: String) -> some View {
        if text.utf8.count > ActivityContentPolicy.eagerMarkdownLimit {
            ActivityPlainTextView(text: text, monospaced: monospaced)
        } else if let prepared {
            ActivityMarkdownView(text: text, prepared: prepared)
        } else {
            DeferredActivityMarkdownView(text: text, monospaced: monospaced)
        }
    }
}

private struct ActivityLongTextPreview: View {
    let text: String
    var monospaced = false
    let expand: () -> Void
    private var preferences = TypographyPreferences()

    init(text: String, monospaced: Bool = false, expand: @escaping () -> Void) {
        self.text = text
        self.monospaced = monospaced
        self.expand = expand
    }

    private var preview: String {
        let clipped = String(text.prefix(600))
        return text.count > 600 ? clipped + "…" : clipped
    }

    private var sizeText: String {
        let bytes = ByteCountFormatter.string(fromByteCount: Int64(text.utf8.count),
                                              countStyle: .file)
        let lines = text.reduce(into: 1) { count, character in
            if character == "\n" { count += 1 }
        }
        return "\(lines) lines · \(bytes)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "text.alignleft")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(DS.Palette.textSecondary)
                Text("Long message").font(DS.Font.metaEmphasis)
                    .foregroundStyle(DS.Palette.textSecondary)
                Spacer(minLength: 8)
                Text(sizeText)
                    .font(DS.Font.micro).monospacedDigit()
                    .foregroundStyle(DS.Palette.textTertiary)
                    .fixedSize()
                Button(action: expand) {
                    Text("Show full")
                        .font(DS.Font.micro)
                        .foregroundStyle(DS.Palette.accent)
                }
                .buttonStyle(.plain)
            }
            SelectableInlineTextView(
                text: preview,
                style: preferences.style,
                monospaced: monospaced,
                fontSizeOverride: monospaced ? max(10.5, preferences.style.monoSize - 1.5) : nil,
                colorOverride: monospaced ? DS.Palette.codeLogText : DS.Palette.textBody
            )
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 6).fill(DS.Palette.surfaceSecondary))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(DS.Palette.border))
    }
}

struct DeferredActivityMarkdownView: View {
    let text: String
    var monospaced: Bool

    init(text: String, monospaced: Bool = false) {
        self.text = text
        self.monospaced = monospaced
    }

    var body: some View {
        if monospaced {
            ActivityPlainTextView(text: text, monospaced: true)
        } else {
            ActivityMarkdownView(text: text, prepared: nil)
        }
    }
}

private extension Theme {
    static func activity(_ style: TypographyStyle) -> Theme { Theme.gitHub
        .text {
            FontFamily(.system(style.family.design))
            FontSize(style.bodySize)
            FontWeight(style.weight.fontWeight)
            ForegroundColor(DS.Palette.textBody)
            BackgroundColor(nil)
        }
        .code {
            FontFamily(.system(.monospaced))
            FontSize(max(11, style.monoSize - 1))
            ForegroundColor(DS.Palette.textBodyStrong)
            BackgroundColor(nil)
        }
        .link { ForegroundColor(DS.Palette.accent) }
        .strong {
            FontWeight(style.weight == .semibold || style.weight == .bold ? .bold : .semibold)
            ForegroundColor(DS.Palette.textBodyStrong)
        }
        .heading1 { configuration in
            configuration.label
                .markdownTextStyle {
                    FontSize(round(style.bodySize * 1.56))
                    FontWeight(style.weight.resolve(.bold))
                    ForegroundColor(DS.Palette.textPrimary)
                }
                .relativeLineSpacing(.em(0.2))
                .markdownMargin(top: 24, bottom: 10)
        }
        .heading2 { configuration in
            configuration.label
                .markdownTextStyle {
                    FontSize(round(style.bodySize * 1.40))
                    FontWeight(style.weight.resolve(.bold))
                    ForegroundColor(DS.Palette.textPrimary)
                }
                .relativeLineSpacing(.em(0.2))
                .markdownMargin(top: 22, bottom: 9)
        }
        .heading3 { configuration in
            configuration.label
                .markdownTextStyle {
                    FontSize(round(style.bodySize * 1.25))
                    FontWeight(style.weight.resolve(.semibold))
                    ForegroundColor(DS.Palette.textPrimary)
                }
                .markdownMargin(top: 18, bottom: 8)
        }
        .paragraph { configuration in
            configuration.label
                .fixedSize(horizontal: false, vertical: true)
                .lineSpacing(style.paragraphSpacing + 1)
                .markdownMargin(top: 0, bottom: 14)
        }
        .codeBlock { configuration in
            ScrollView(.horizontal) {
                configuration.label
                    .markdownTextStyle {
                        FontFamily(.system(.monospaced))
                        FontSize(max(10.5, style.monoSize - 2.0))
                        FontWeight(.regular)
                        ForegroundColor(DS.Palette.codeLogText)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .relativeLineSpacing(.em(0.28))
                    .padding(.horizontal, 13)
                    .padding(.vertical, 10)
            }
            .background(DS.Palette.surfaceSecondary.opacity(0.55))
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(DS.Palette.border.opacity(0.85)))
            .markdownMargin(top: 2, bottom: 16)
        }
        .blockquote { configuration in
            configuration.label
                .markdownTextStyle { ForegroundColor(DS.Palette.textSecondary) }
                .padding(.leading, 16)
                .overlay(alignment: .leading) {
                    Rectangle().fill(DS.Palette.border).frame(width: 3)
                }
                .markdownMargin(top: 0, bottom: 14)
        }
        .table { configuration in
            ScrollView(.horizontal, showsIndicators: true) {
                configuration.label
                    .markdownTableBorderStyle(.init(.insideHorizontalBorders, color: DS.Palette.border))
                    .markdownTableBackgroundStyle(.clear)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .background(DS.Palette.surfaceSecondary.opacity(0.32))
            .clipShape(RoundedRectangle(cornerRadius: 9))
            .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(DS.Palette.border))
            .markdownMargin(top: 4, bottom: 18)
        }
        .tableCell { configuration in
            let width = MarkdownTableMetrics.estimatedWidth(
                for: configuration.content.renderPlainText(),
                fontSize: style.bodySize,
                isHeader: configuration.row == 0)
            configuration.label
                .markdownTextStyle {
                    if configuration.row == 0 {
                        FontWeight(.semibold)
                        ForegroundColor(DS.Palette.textSecondary)
                    } else {
                        ForegroundColor(DS.Palette.textBody)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .lineSpacing(style.paragraphSpacing)
                .padding(.vertical, 9.5)
                .padding(.horizontal, 14)
                .frame(minWidth: MarkdownTableMetrics.minimumColumnWidth,
                       idealWidth: width,
                       maxWidth: MarkdownTableMetrics.maximumColumnWidth,
                       alignment: .leading)
        }
        .thematicBreak {
            Rectangle().fill(DS.Palette.border).frame(height: 1)
                .markdownMargin(top: 18, bottom: 18)
        }
    }
}

private struct ActivityImagePlaceholder: ImageProvider, InlineImageProvider {
    func makeImage(url: URL?) -> some View {
        Label("Image attachment", systemImage: "photo")
            .font(DS.Font.meta).foregroundStyle(DS.Palette.textSecondary)
    }
    func image(with url: URL, label: String) async throws -> Image {
        Image(systemName: "photo")
    }
}
