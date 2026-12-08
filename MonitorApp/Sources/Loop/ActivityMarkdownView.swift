import AppKit
import SwiftUI
import MarkdownUI

/// One reading style for native session responses and exact execution feedback.
/// Uses an AppKit TextKit 1 `NSTextView` (with strongly retained `NSTextStorage`
/// and `NSLayoutManager`) for prose, lists, code blocks and standard tables
/// (<= 6 columns) so users can drag-select and copy across multiple lines,
/// paragraphs, bullets and cells continuously. Ultra-wide tables (7+ columns)
/// retain horizontal scrolling via `MarkdownUI`.
struct ActivityMarkdownView: View, Equatable {
    let text: String
    let prepared: MarkdownContent?
    private var preferences = TypographyPreferences()

    init(text: String, prepared: MarkdownContent? = nil) {
        self.text = text
        self.prepared = prepared
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.text == rhs.text && lhs.preferences.style == rhs.preferences.style
    }

    private var requiresHorizontalTableScroll: Bool {
        SelectableMarkdownRenderer.containsWideTable(text, maxColumns: 6)
    }

    var body: some View {
        Group {
            if requiresHorizontalTableScroll, let prepared {
                Markdown(prepared)
                    .markdownTheme(ActivityThemeCache.theme(for: preferences.style))
                    .markdownImageProvider(ActivityImagePlaceholder())
                    .markdownInlineImageProvider(ActivityImagePlaceholder())
                    .lineLimit(nil)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                SelectableRichMarkdownView(text: text, style: preferences.style)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    static let readingWidth: CGFloat = 800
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
                monospaced: monospaced
            )
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

// MARK: - AppKit TextKit 1 Views (Strongly Retaining NSTextStorage & NSLayoutManager)

/// Note: `NSTextView(frame:textContainer:)` does NOT retain `NSTextStorage` or
/// `NSLayoutManager` (`NSLayoutManager.textStorage` is unowned/weak in AppKit!).
/// Subclassing `NSTextView` to hold strong references prevents immediate
/// deallocation of the text storage.
class RetainedTextKit1TextView: NSTextView {
    let backingStorage: NSTextStorage
    let backingLayout: NSLayoutManager
    let backingContainer: NSTextContainer
    var renderSignature: String = ""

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

/// Non-scrolling `NSTextView` that forwards scroll-wheel events straight down
/// the responder chain to the outer SwiftUI `ScrollView` without creating an
/// `enclosingScrollView` responder loop, preserving smooth 120Hz trackpad/mouse momentum.
final class PassthroughSelectableTextView: RetainedTextKit1TextView {
    init(initialWidth: CGFloat = ActivityMarkdownView.readingWidth) {
        super.init(initialWidth: initialWidth, scrollable: false)
        wantsLayer = true
    }

    override func scrollWheel(with event: NSEvent) {
        nextResponder?.scrollWheel(with: event)
    }
}

/// Flipped container `NSView` that pins `PassthroughSelectableTextView` to the
/// exact bounds proposed by SwiftUI and caches deterministic TextKit 1 heights.
final class IntrinsicTextHostView: NSView {
    let textView: PassthroughSelectableTextView
    private var cachedMeasureSignature: String = ""
    private var cachedMeasuredWidth: CGFloat = -1
    private var cachedMeasuredSize: CGSize = .zero

    override var isFlipped: Bool { true }

    init(initialWidth: CGFloat = ActivityMarkdownView.readingWidth) {
        self.textView = PassthroughSelectableTextView(initialWidth: initialWidth)
        super.init(frame: NSRect(x: 0, y: 0, width: initialWidth, height: 22))
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        autoresizesSubviews = true
        textView.autoresizingMask = [.width, .height]
        textView.frame = bounds
        addSubview(textView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func invalidateMeasureCache() {
        cachedMeasuredWidth = -1
    }

    override func setFrameSize(_ newSize: NSSize) {
        let oldSize = frame.size
        super.setFrameSize(newSize)
        if abs(oldSize.width - newSize.width) > 0.5 || abs(oldSize.height - newSize.height) > 0.5 {
            syncTextViewFrame()
        }
    }

    override func layout() {
        super.layout()
        syncTextViewFrame()
    }

    private func syncTextViewFrame() {
        let width = max(40, bounds.width)
        if abs(textView.backingContainer.containerSize.width - width) > 0.5 {
            textView.backingContainer.containerSize = NSSize(
                width: width,
                height: CGFloat.greatestFiniteMagnitude
            )
        }
        if textView.frame != bounds {
            textView.frame = bounds
        }
    }

    func measure(proposedWidth: CGFloat?) -> CGSize {
        let width = round(max(40, proposedWidth ?? ActivityMarkdownView.readingWidth))
        let sig = textView.renderSignature
        if sig == cachedMeasureSignature && abs(width - cachedMeasuredWidth) < 0.5 {
            return cachedMeasuredSize
        }
        if abs(textView.backingContainer.containerSize.width - width) > 0.5 {
            textView.backingContainer.containerSize = NSSize(
                width: width,
                height: CGFloat.greatestFiniteMagnitude
            )
        }
        if abs(textView.frame.width - width) > 0.5 {
            textView.frame.size.width = width
        }
        textView.backingLayout.ensureLayout(for: textView.backingContainer)
        let used = textView.backingLayout.usedRect(for: textView.backingContainer)
        let size = CGSize(width: width, height: ceil(max(18, used.height + 4)))
        cachedMeasureSignature = sig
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
        let lineHeight = (monospaced ? style.monoSize : style.bodySize) + 7
        let estimated = CGFloat(lineCount) * lineHeight + 18
        return min(maxHeight, max(64, estimated))
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder

        let tv = RetainedTextKit1TextView(initialWidth: 480, scrollable: true)
        tv.isRichText = false
        scroll.documentView = tv
        apply(to: tv)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let tv = scroll.documentView as? RetainedTextKit1TextView else { return }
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
            ? NSFont.monospacedSystemFont(ofSize: style.monoSize, weight: .regular)
            : SelectableMarkdownRenderer.baseFont(for: style)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 3
        let attr = NSAttributedString(string: text, attributes: [
            .font: font,
            .foregroundColor: NSColor(DS.Palette.textSecondary),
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

    func makeNSView(context: Context) -> IntrinsicTextHostView {
        let host = IntrinsicTextHostView()
        apply(to: host)
        return host
    }

    func updateNSView(_ nsView: IntrinsicTextHostView, context: Context) {
        apply(to: nsView)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: IntrinsicTextHostView, context: Context) -> CGSize? {
        nsView.measure(proposedWidth: proposal.width)
    }

    private func apply(to host: IntrinsicTextHostView) {
        let tv = host.textView
        let sig = "plain|\(monospaced)|\(style.rawSignature)|\(text)"
        guard tv.renderSignature != sig else { return }
        let oldSelection = tv.selectedRange()
        tv.renderSignature = sig

        let font = monospaced
            ? NSFont.monospacedSystemFont(ofSize: style.monoSize, weight: .regular)
            : SelectableMarkdownRenderer.baseFont(for: style)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = max(2, style.paragraphSpacing * 0.45)
        let attributed = NSAttributedString(string: text, attributes: [
            .font: font,
            .foregroundColor: NSColor(DS.Palette.textPrimary),
            .paragraphStyle: paragraph,
        ])
        tv.backingStorage.setAttributedString(attributed)
        if oldSelection.length > 0,
           NSMaxRange(oldSelection) <= (tv.string as NSString).length {
            tv.setSelectedRange(oldSelection)
        }
        host.invalidateMeasureCache()
        host.invalidateIntrinsicContentSize()
        host.needsLayout = true
        tv.needsDisplay = true
    }
}

struct SelectableRichMarkdownView: NSViewRepresentable {
    let text: String
    let style: TypographyStyle

    func makeNSView(context: Context) -> IntrinsicTextHostView {
        let host = IntrinsicTextHostView()
        apply(to: host)
        return host
    }

    func updateNSView(_ nsView: IntrinsicTextHostView, context: Context) {
        apply(to: nsView)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: IntrinsicTextHostView, context: Context) -> CGSize? {
        nsView.measure(proposedWidth: proposal.width)
    }

    private func apply(to host: IntrinsicTextHostView) {
        let tv = host.textView
        let sig = "md|\(style.rawSignature)|\(text)"
        guard tv.renderSignature != sig else { return }
        let oldSelection = tv.selectedRange()
        tv.renderSignature = sig

        let attributed = SelectableMarkdownRenderer.render(text, style: style)
        tv.backingStorage.setAttributedString(attributed)
        if oldSelection.length > 0,
           NSMaxRange(oldSelection) <= (tv.string as NSString).length {
            tv.setSelectedRange(oldSelection)
        }
        host.invalidateMeasureCache()
        host.invalidateIntrinsicContentSize()
        host.needsLayout = true
        tv.needsDisplay = true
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

    static func render(_ markdown: String, style: TypographyStyle) -> NSAttributedString {
        let result = NSMutableAttributedString()
        let lines = markdown.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var idx = 0
        var needsBlockNewline = false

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

            // 1. Fenced code block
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
                pStyle.lineSpacing = 3
                pStyle.firstLineHeadIndent = 10
                pStyle.headIndent = 10
                pStyle.tailIndent = -10
                pStyle.paragraphSpacingBefore = 4
                pStyle.paragraphSpacing = 8
                let codeFont = NSFont.monospacedSystemFont(ofSize: style.monoSize, weight: .regular)
                let attr = NSAttributedString(string: codeText, attributes: [
                    .font: codeFont,
                    .foregroundColor: NSColor(DS.Palette.textPrimary),
                    .backgroundColor: NSColor(DS.Palette.surfaceSecondary),
                    .paragraphStyle: pStyle,
                ])
                result.append(attr)
                continue
            }

            // 2. Markdown table (<= 6 columns)
            if trimmed.hasPrefix("|"),
               idx + 1 < lines.count,
               isTableSeparatorRow(lines[idx + 1].trimmingCharacters(in: .whitespaces)) {
                var tableRows: [[String]] = [splitTableRow(trimmed)]
                idx += 2 // skip header and separator
                while idx < lines.count {
                    let rowTrimmed = lines[idx].trimmingCharacters(in: .whitespaces)
                    guard rowTrimmed.hasPrefix("|") else { break }
                    if !isTableSeparatorRow(rowTrimmed) {
                        tableRows.append(splitTableRow(rowTrimmed))
                    }
                    idx += 1
                }
                let colCount = max(1, tableRows.map(\.count).max() ?? 1)
                appendBlockSeparator()
                let table = NSTextTable()
                table.numberOfColumns = colCount
                table.collapsesBorders = true
                table.hidesEmptyCells = false
                table.layoutAlgorithm = .automaticLayoutAlgorithm

                let borderColor = NSColor(DS.Palette.border)
                for (rowIndex, cells) in tableRows.enumerated() {
                    let isHeader = rowIndex == 0
                    for colIndex in 0..<colCount {
                        let cellRaw = colIndex < cells.count ? cells[colIndex] : ""
                        let block = NSTextTableBlock(
                            table: table,
                            startingRow: rowIndex,
                            rowSpan: 1,
                            startingColumn: colIndex,
                            columnSpan: 1
                        )
                        block.setWidth(1.0, type: .absoluteValueType, for: .border, edge: .maxY)
                        block.setBorderColor(borderColor, for: .maxY)
                        block.setWidth(7.0, type: .absoluteValueType, for: .padding, edge: .minY)
                        block.setWidth(7.0, type: .absoluteValueType, for: .padding, edge: .maxY)
                        block.setWidth(10.0, type: .absoluteValueType, for: .padding, edge: .minX)
                        block.setWidth(10.0, type: .absoluteValueType, for: .padding, edge: .maxX)
                        if isHeader {
                            block.backgroundColor = NSColor(DS.Palette.surfaceSecondary).withAlphaComponent(0.55)
                        }

                        let pStyle = NSMutableParagraphStyle()
                        pStyle.textBlocks = [block]
                        pStyle.lineSpacing = 2

                        let cellAttr = formatInline(
                            cellRaw,
                            style: style,
                            fontSize: max(11.5, style.bodySize - 0.5),
                            baseWeight: isHeader ? .semibold : nil,
                            color: NSColor(DS.Palette.textPrimary),
                            paragraphStyle: pStyle
                        )
                        result.append(cellAttr)
                        result.append(NSAttributedString(string: "\n", attributes: [
                            .font: baseFont(for: style, size: max(11.5, style.bodySize - 0.5)),
                            .paragraphStyle: pStyle,
                        ]))
                    }
                }
                needsBlockNewline = false
                continue
            }

            // 3. Thematic break (`---` or `***`) — omit visual divider clutter
            if trimmed == "---" || trimmed == "***" || trimmed == "___" {
                idx += 1
                continue
            }

            // 4. Headings (`#` .. `####`)
            if let (level, headingText) = parseHeading(trimmed) {
                idx += 1
                appendBlockSeparator()
                let scale: CGFloat = switch level {
                case 1: 1.38
                case 2: 1.22
                case 3: 1.10
                default: 1.02
                }
                let pStyle = NSMutableParagraphStyle()
                pStyle.lineSpacing = 3
                pStyle.paragraphSpacingBefore = result.length == 0 ? 0 : 10
                pStyle.paragraphSpacing = 6
                let attr = formatInline(
                    headingText,
                    style: style,
                    fontSize: round(style.bodySize * scale),
                    baseWeight: .semibold,
                    color: NSColor(DS.Palette.textPrimary),
                    paragraphStyle: pStyle
                )
                result.append(attr)
                continue
            }

            // 5. Bullet or numbered list item
            if let (indent, marker, itemBody) = parseListItem(rawLine) {
                idx += 1
                appendBlockSeparator()
                let baseIndent = CGFloat(min(3, indent / 2)) * 16
                let hanging: CGFloat = marker.count > 2 ? 22 : 16
                let pStyle = NSMutableParagraphStyle()
                pStyle.firstLineHeadIndent = baseIndent + 2
                pStyle.headIndent = baseIndent + 2 + hanging
                pStyle.lineSpacing = max(2, style.paragraphSpacing * 0.45)
                pStyle.paragraphSpacing = 5

                let prefixAttr = NSAttributedString(string: marker, attributes: [
                    .font: baseFont(for: style),
                    .foregroundColor: NSColor(DS.Palette.textSecondary),
                    .paragraphStyle: pStyle,
                ])
                let bodyAttr = formatInline(
                    itemBody,
                    style: style,
                    fontSize: style.bodySize,
                    baseWeight: nil,
                    color: NSColor(DS.Palette.textPrimary),
                    paragraphStyle: pStyle
                )
                let combined = NSMutableAttributedString()
                combined.append(prefixAttr)
                combined.append(bodyAttr)
                result.append(combined)
                continue
            }

            // 6. Blockquote (`> `)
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
                pStyle.lineSpacing = max(2, style.paragraphSpacing * 0.45)
                pStyle.paragraphSpacing = 8
                let attr = formatInline(
                    quoteBody,
                    style: style,
                    fontSize: style.bodySize,
                    baseWeight: nil,
                    color: NSColor(DS.Palette.textSecondary),
                    paragraphStyle: pStyle
                )
                result.append(attr)
                continue
            }

            // 7. Regular paragraph (collect contiguous prose lines)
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
                    parseListItem(nextRaw) != nil {
                    break
                }
                paraLines.append(nextTrim)
                idx += 1
            }
            appendBlockSeparator()
            let pStyle = NSMutableParagraphStyle()
            pStyle.lineSpacing = max(2.5, style.paragraphSpacing * 0.55)
            pStyle.paragraphSpacing = 10
            let attr = formatInline(
                paraLines.joined(separator: "\n"),
                style: style,
                fontSize: style.bodySize,
                baseWeight: nil,
                color: NSColor(DS.Palette.textPrimary),
                paragraphStyle: pStyle
            )
            result.append(attr)
        }

        return result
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

    private static func parseListItem(_ raw: String) -> (indent: Int, marker: String, body: String)? {
        var spaces = 0
        for ch in raw {
            if ch == " " { spaces += 1 }
            else if ch == "\t" { spaces += 2 }
            else { break }
        }
        let stripped = raw.trimmingCharacters(in: .whitespaces)
        for bullet in ["- ", "* ", "+ "] {
            if stripped.hasPrefix(bullet) {
                return (spaces, "•  ", String(stripped.dropFirst(2)))
            }
        }
        var digits = ""
        for ch in stripped {
            if ch.isNumber { digits.append(ch) } else { break }
        }
        if !digits.isEmpty, digits.count <= 3 {
            let afterDigits = stripped.dropFirst(digits.count)
            if afterDigits.hasPrefix(". ") {
                return (spaces, "\(digits). ", String(afterDigits.dropFirst(2)))
            }
        }
        return nil
    }

    private static func isTableSeparatorRow(_ trimmed: String) -> Bool {
        guard trimmed.contains("|") && trimmed.contains("-") else { return false }
        let allowed = CharacterSet(charactersIn: "|-: ")
        return trimmed.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    private static func splitTableRow(_ trimmed: String) -> [String] {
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
        paragraphStyle: NSParagraphStyle
    ) -> NSAttributedString {
        let out = NSMutableAttributedString()
        let effectiveWeight: NSFont.Weight? = isBold ? .semibold : baseWeight
        var currentFont = baseFont(for: style, size: fontSize, weight: effectiveWeight)
        if isItalic {
            currentFont = NSFontManager.shared.convert(currentFont, toHaveTrait: .italicFontMask)
        }
        var codeFont = NSFont.monospacedSystemFont(
            ofSize: max(11, min(style.monoSize, fontSize - 0.5)),
            weight: isBold ? .semibold : .regular
        )
        if isItalic {
            codeFont = NSFontManager.shared.convert(codeFont, toHaveTrait: .italicFontMask)
        }

        let baseAttrs: [NSAttributedString.Key: Any] = [
            .font: currentFont,
            .foregroundColor: color,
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
                    out.append(NSAttributedString(string: codeContent, attributes: attrs))
                    i = text.index(after: close)
                    continue
                }
            }

            // 2. Bold **...** (recursively formats nested `code`, *italic*, and [links])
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

            // 4. Italic *...* (skips nested **bold** and `code`, recursively formats children)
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
                monospaced: monospaced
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
    @State private var prepared: MarkdownContent?

    init(text: String, monospaced: Bool = false) {
        self.text = text
        self.monospaced = monospaced
    }

    var body: some View {
        Group {
            if monospaced {
                ActivityPlainTextView(text: text, monospaced: true)
            } else {
                ActivityMarkdownView(text: text, prepared: prepared)
            }
        }
        .task(id: text) {
            guard !monospaced,
                  prepared == nil,
                  SelectableMarkdownRenderer.containsWideTable(text, maxColumns: 6),
                  text.utf8.count <= ActivityContentPolicy.assistantMarkdownLimit else { return }
            prepared = await ActivityMarkdownPreparer.shared.prepare(text)
        }
    }
}

private extension Theme {
    static func activity(_ style: TypographyStyle) -> Theme { Theme.gitHub
        .text {
            FontFamily(.system(style.family.design))
            FontSize(style.bodySize)
            FontWeight(style.weight.fontWeight)
            ForegroundColor(DS.Palette.textPrimary)
            BackgroundColor(nil)
        }
        .code {
            FontFamily(.system(.monospaced))
            FontSize(style.monoSize)
            BackgroundColor(nil)
        }
        .link { ForegroundColor(DS.Palette.accent) }
        .strong { FontWeight(style.weight == .semibold || style.weight == .bold ? .bold : .semibold) }
        .heading1 { configuration in
            configuration.label
                .markdownTextStyle { FontSize(style.bodySize * 22 / 15); FontWeight(style.weight.resolve(.semibold)) }
                .relativeLineSpacing(.em(0.2))
                .markdownMargin(top: 24, bottom: 12)
        }
        .heading2 { configuration in
            configuration.label
                .markdownTextStyle { FontSize(style.bodySize * 19 / 15); FontWeight(style.weight.resolve(.semibold)) }
                .relativeLineSpacing(.em(0.2))
                .markdownMargin(top: 22, bottom: 10)
        }
        .heading3 { configuration in
            configuration.label
                .markdownTextStyle { FontSize(style.bodySize * 16 / 15); FontWeight(style.weight.resolve(.semibold)) }
                .markdownMargin(top: 20, bottom: 8)
        }
        .paragraph { configuration in
            configuration.label
                .fixedSize(horizontal: false, vertical: true)
                .lineSpacing(style.paragraphSpacing)
                .markdownMargin(top: 0, bottom: 16)
        }
        .codeBlock { configuration in
            ScrollView(.horizontal) {
                configuration.label
                    .markdownTextStyle { FontFamily(.system(.monospaced)); FontSize(style.monoSize); FontWeight(.regular) }
                    .fixedSize(horizontal: false, vertical: true)
                    .relativeLineSpacing(.em(0.25))
                    .padding(16)
            }
            .background(DS.Palette.surfaceSecondary)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(DS.Palette.border))
            .markdownMargin(top: 0, bottom: 16)
        }
        .blockquote { configuration in
            configuration.label
                .markdownTextStyle { ForegroundColor(DS.Palette.textSecondary) }
                .padding(.leading, 16)
                .overlay(alignment: .leading) {
                    Rectangle().fill(DS.Palette.border).frame(width: 3)
                }
                .markdownMargin(top: 0, bottom: 16)
        }
        .table { configuration in
            ScrollView(.horizontal, showsIndicators: true) {
                configuration.label
                    .markdownTableBorderStyle(.init(.insideHorizontalBorders, color: DS.Palette.border))
                    .markdownTableBackgroundStyle(.clear)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .markdownMargin(top: 0, bottom: 20)
        }
        .tableCell { configuration in
            let width = MarkdownTableMetrics.estimatedWidth(
                for: configuration.content.renderPlainText(),
                fontSize: style.bodySize,
                isHeader: configuration.row == 0)
            configuration.label
                .markdownTextStyle {
                    if configuration.row == 0 { FontWeight(.semibold) }
                }
                .fixedSize(horizontal: false, vertical: true)
                .lineSpacing(style.paragraphSpacing)
                .padding(.vertical, 10)
                .padding(.horizontal, 12)
                .frame(minWidth: MarkdownTableMetrics.minimumColumnWidth,
                       idealWidth: width,
                       maxWidth: MarkdownTableMetrics.maximumColumnWidth,
                       alignment: .leading)
        }
        .thematicBreak {
            Rectangle().fill(DS.Palette.border).frame(height: 1)
                .markdownMargin(top: 20, bottom: 20)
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
