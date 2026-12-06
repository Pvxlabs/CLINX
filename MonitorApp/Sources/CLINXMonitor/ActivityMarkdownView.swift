import SwiftUI
import MarkdownUI

/// One reading style for native session responses and exact execution feedback.
/// Equatable keeps unchanged polling snapshots from re-parsing the transcript.
///
/// `MarkdownContent` must be prepared before it reaches `body`. Constructing it
/// here would parse the whole transcript synchronously on the main thread while
/// SwiftUI is already laying out a lazy row — the freeze this view guards against.
struct ActivityMarkdownView: View, Equatable {
    let text: String
    let prepared: MarkdownContent?
    private var preferences = TypographyPreferences()

    init(text: String, prepared: MarkdownContent? = nil) {
        self.text = text
        self.prepared = prepared
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        // Typography is part of the rendered result: without it an AppStorage
        // change would be skipped by `.equatable()` until the text changed.
        lhs.text == rhs.text && lhs.preferences.style == rhs.preferences.style
    }

    var body: some View {
        Group {
            if let prepared {
                Markdown(prepared)
                    .markdownTheme(ActivityThemeCache.theme(for: preferences.style))
                    .markdownImageProvider(ActivityImagePlaceholder())
                    .markdownInlineImageProvider(ActivityImagePlaceholder())
                    .lineLimit(nil)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                // Never build a Markdown tree inside body: fall back to cheap
                // selectable text until a background preparer supplies one.
                ActivityPlainTextView(text: text)
            }
        }
        // The complete Markdown block owns its height in lazy transcript rows.
        // Paragraphs can expand internally; the outer block must report that height.
        .fixedSize(horizontal: false, vertical: true)
    }

    static let readingWidth: CGFloat = 800
}

/// Theme construction allocates all block styles; every visible row shares the
/// same typography, so build it once per style instead of once per row.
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

/// Background Markdown preparation for content that was deliberately not
/// prepared at decode time (for example an exact-result summary).
actor ActivityMarkdownPreparer {
    static let shared = ActivityMarkdownPreparer()
    func prepare(_ text: String) -> MarkdownContent { MarkdownContent(text) }
}

/// Renders selectable text without MarkdownUI. Large bodies are capped to a
/// scrollable viewport so a 16 KB tool return cannot stretch the transcript.
struct ActivityPlainTextView: View {
    let text: String
    var monospaced = false
    private var preferences = TypographyPreferences()

    init(text: String, monospaced: Bool = false) {
        self.text = text
        self.monospaced = monospaced
    }

    private var resolvedFont: Font {
        let style = preferences.style
        return monospaced
            ? .system(size: style.monoSize, design: .monospaced)
            : .system(size: style.bodySize, design: style.family.design)
    }

    var body: some View {
        if text.utf8.count > ActivityContentPolicy.plainTextRenderLimit {
            ScrollView(.vertical) {
                Text(text)
                    .font(resolvedFont)
                    .lineSpacing(preferences.style.paragraphSpacing)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
            }
            .frame(maxHeight: 420)
            .background(RoundedRectangle(cornerRadius: 6).fill(DS.Palette.surfaceSecondary))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(DS.Palette.border))
        } else {
            Text(text)
                .font(resolvedFont)
                .lineSpacing(preferences.style.paragraphSpacing)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// Shared body renderer for Activity transcripts and observed session history.
/// Oversized content starts as a bounded preview; only an explicit expand
/// displays the full body, and a large expanded body stays plain text.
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
            // Expanded oversized bodies never reach MarkdownUI: a wide table or
            // 16 KB code block there can stall layout for seconds.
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
            Text(preview)
                .font(monospaced
                      ? .system(size: preferences.style.monoSize, design: .monospaced)
                      : .system(size: preferences.style.bodySize,
                                design: preferences.style.family.design))
                .lineSpacing(preferences.style.paragraphSpacing)
                .lineLimit(6)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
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
            if let prepared {
                ActivityMarkdownView(text: text, prepared: prepared)
            } else {
                ActivityPlainTextView(text: text, monospaced: monospaced)
            }
        }
        .task(id: text) {
            guard prepared == nil,
                  text.utf8.count <= ActivityContentPolicy.eagerMarkdownLimit else { return }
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
            BackgroundColor(DS.Palette.textSecondary.opacity(0.14))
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
                    // A horizontal ScrollView already proposes unbounded width,
                    // so the label keeps one line per source line. Only the
                    // vertical axis is pinned: horizontal fixed sizing here
                    // re-negotiates ideal widths on every layout pass.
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
            // Wide agent reports (10+ columns) must scroll instead of compressing
            // every cell into a vertical stack of single characters.
            ScrollView(.horizontal, showsIndicators: true) {
                configuration.label
                    .markdownTableBorderStyle(.init(.insideHorizontalBorders, color: DS.Palette.border))
                    .markdownTableBackgroundStyle(.clear)
                    .fixedSize(horizontal: false, vertical: true)
                    // A horizontal ScrollView proposes an unbounded width, so
                    // the Grid already resolves to the content-sized widths set
                    // on each cell. `.fixedSize(horizontal: true)` fought that
                    // negotiation and could keep the table in an endless
                    // ideal-size pass inside a LazyVStack row.
            }
            .markdownMargin(top: 0, bottom: 20)
        }
        .tableCell { configuration in
            // The cell text is available to the style, so the estimated ideal
            // width follows the actual header/value instead of a global column
            // count. The Grid still resolves each column to its widest cell.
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

// Feedback is text-only: parsing a transcript must not fetch embedded image URLs.
private struct ActivityImagePlaceholder: ImageProvider, InlineImageProvider {
    func makeImage(url: URL?) -> some View {
        Label("Image attachment", systemImage: "photo")
            .font(DS.Font.meta).foregroundStyle(DS.Palette.textSecondary)
    }
    func image(with url: URL, label: String) async throws -> Image {
        Image(systemName: "photo")
    }
}
