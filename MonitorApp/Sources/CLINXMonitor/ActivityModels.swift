import Foundation
@preconcurrency import MarkdownUI

/// Presentation limits for Activity content. Every rule here exists to keep a
/// long transcript cheap to *display*: expensive Markdown is only prepared for
/// content that is actually visible, and oversized bodies stay plain text.
enum ActivityContentPolicy {
    /// Above this size a body is collapsed to a preview. Markdown is not parsed
    /// until the user explicitly expands it (and even then large bodies stay as
    /// plain, selectable text instead of a MarkdownUI tree).
    static let eagerMarkdownLimit = 4000
    /// A collapsed row shows a one-line preview of at most this many characters.
    static let previewCharacterLimit = 140
    /// Expanded bodies above this size are rendered as plain monospaced text.
    /// MarkdownUI parses 16 KB tool returns slowly enough to stall the main
    /// thread, so the full body is shown with native `Text` instead.
    static let plainTextRenderLimit = 8000
    /// Tool calls stay expanded while their parameters are this small.
    static let toolCallLineThreshold = 6
    static let toolCallByteThreshold = 300
    /// A fenced code block this long is treated as an oversized body.
    static let longCodeLineThreshold = 80
    /// A Markdown table row with more pipes than this is a wide table (10+ cols).
    static let wideTablePipeThreshold = 10

    /// True when the body should start collapsed to a preview instead of being
    /// handed to MarkdownUI. A long code block or wide table counts as oversized
    /// even below the byte threshold.
    static func requiresPreview(_ text: String) -> Bool {
        if text.utf8.count > eagerMarkdownLimit { return true }
        return hasOversizedStructure(text)
    }

    private static func hasOversizedStructure(_ text: String) -> Bool {
        var inFence = false
        var codeLines = 0
        for raw in text.replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("```") {
                if inFence {
                    if codeLines >= longCodeLineThreshold { return true }
                    codeLines = 0
                }
                inFence.toggle()
                continue
            }
            if inFence {
                codeLines += 1
                continue
            }
            if line.hasPrefix("|"),
               line.filter({ $0 == "|" }).count > wideTablePipeThreshold {
                return true
            }
        }
        return inFence && codeLines >= longCodeLineThreshold
    }
}

public struct ActivityMessage: Codable, Identifiable, Sendable, Equatable {
    public let id: String
    public let ordinal: Int64
    public let revision: Int64
    public let timestampMs: Int64?
    public let kind: String
    public let text: String
    public let truncated: Bool
    // Prepared once on ObserverClient's actor during decoding, not when a lazy row
    // enters the viewport. Keep derived presentation out of the wire payload.
    // Thinking blocks, large tool calls, tool returns and oversized bodies stay
    // `nil`: they are collapsed to a summary, so parsing their full body before
    // the user expands them is wasted work — and parsing it in `body` would
    // block the main thread.
    let formattedText: MarkdownContent?
    /// Entries that collapse to a one-line summary before the full body is
    /// rendered, so a large block cannot dominate the transcript by default.
    let toolOutput: ToolOutputSummary?

    enum CodingKeys: String, CodingKey {
        case id, ordinal, revision, timestampMs, kind, text, truncated
    }

    init(id: String, ordinal: Int64, revision: Int64, timestampMs: Int64?,
         kind: String, text: String, truncated: Bool) {
        self.id = id; self.ordinal = ordinal; self.revision = revision
        self.timestampMs = timestampMs; self.kind = kind; self.text = text
        self.truncated = truncated
        let summary = ToolOutputSummary.parse(text)
        toolOutput = summary
        // Never parse an oversized body eagerly: it is summarised above and its
        // expanded view uses plain text for large bodies.
        formattedText = summary == nil && text.utf8.count <= ActivityContentPolicy.eagerMarkdownLimit
            ? MarkdownContent(text) : nil
    }

    public init(from decoder: Decoder) throws {
        let value = try decoder.container(keyedBy: CodingKeys.self)
        self.init(id: try value.decode(String.self, forKey: .id),
                  ordinal: try value.decode(Int64.self, forKey: .ordinal),
                  revision: try value.decode(Int64.self, forKey: .revision),
                  timestampMs: try value.decodeIfPresent(Int64.self, forKey: .timestampMs),
                  kind: try value.decode(String.self, forKey: .kind),
                  text: try value.decode(String.self, forKey: .text),
                  truncated: try value.decode(Bool.self, forKey: .truncated))
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.revision == rhs.revision && lhs.ordinal == rhs.ordinal &&
        lhs.timestampMs == rhs.timestampMs && lhs.kind == rhs.kind &&
        lhs.text == rhs.text && lhs.truncated == rhs.truncated
    }

    var date: Date? { timestampMs.map { Date(timeIntervalSince1970: Double($0) / 1000) } }
}

/// Presentation summary for feedback that must stay collapsed by default. The
/// wire text is unchanged; only the default rendering switches from the full
/// body to this one-line card.
struct ToolOutputSummary: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case result, error, output, thinking, toolCall, longText

        var title: String {
            switch self {
            case .result: return "Tool result"
            case .error: return "Tool error"
            case .output: return "Tool output"
            case .thinking: return "Thinking"
            case .toolCall: return "Tool call"
            case .longText: return "Message"
            }
        }

        var isError: Bool { self == .error }

        /// Tool parameters and returns read better as monospaced text than as
        /// Markdown when expanded.
        var prefersMonospacedBody: Bool {
            self == .toolCall || self == .result || self == .error || self == .output
        }
    }

    /// A quoted block without an explicit tool header only collapses when it is
    /// large enough to crowd the transcript.
    static let collapsedLineThreshold = 8
    static let collapsedByteThreshold = 400

    let kind: Kind
    /// Header shown on the collapsed card. Tool calls keep their name.
    let title: String
    let preview: String
    let lineCount: Int
    let byteCount: Int

    var sizeText: String {
        let bytes = ByteCountFormatter.string(fromByteCount: Int64(byteCount), countStyle: .file)
        return "\(lineCount) line\(lineCount == 1 ? "" : "s") · \(bytes)"
    }

    static func parse(_ text: String) -> ToolOutputSummary? {
        let rows = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        guard let headerIndex = rows.firstIndex(where: {
            !$0.trimmingCharacters(in: .whitespaces).isEmpty
        }) else { return nil }
        let header = rows[headerIndex].trimmingCharacters(in: .whitespaces)

        if header.hasPrefix("**Thinking**") {
            var body = trailingBody(rows, from: headerIndex)
            let inline = String(header.dropFirst("**Thinking**".count))
                .trimmingCharacters(in: .whitespaces)
            if !inline.isEmpty { body.insert(inline, at: 0) }
            guard !body.isEmpty else { return nil }
            return summary(.thinking, title: Kind.thinking.title, body: body)
        }
        if header.hasPrefix("**Tool ·") {
            let body = trailingBody(rows, from: headerIndex)
            // Small tool calls stay readable inline; only large parameters are
            // worth collapsing. Both counts are cheap and measured on decode.
            guard !body.isEmpty else { return nil }
            let bodyText = body.joined(separator: "\n")
            guard body.count > ActivityContentPolicy.toolCallLineThreshold ||
                  bodyText.utf8.count > ActivityContentPolicy.toolCallByteThreshold
            else { return nil }
            let title = header.replacingOccurrences(of: "**", with: "")
                .trimmingCharacters(in: .whitespaces)
            return summary(.toolCall, title: title, body: body)
        }

        let kind: Kind
        if header.hasPrefix("**Tool error**") {
            kind = .error
        } else if header.hasPrefix("**Tool result**") {
            kind = .result
        } else if header.hasPrefix(">") {
            kind = .output
        } else {
            // Ordinary assistant text stays expanded until it becomes large
            // enough to stall layout (long body, huge code block, wide table).
            guard ActivityContentPolicy.requiresPreview(text) else { return nil }
            let body = rows
            return summary(.longText, title: Kind.longText.title, body: body)
        }

        let body = kind == .output
            ? Array(rows[headerIndex...])
            : trailingBody(rows, from: headerIndex)
        let bodyText = body.joined(separator: "\n")

        if kind == .output,
           body.count <= collapsedLineThreshold,
           bodyText.utf8.count <= collapsedByteThreshold {
            return nil
        }
        return summary(kind, title: kind.title, body: body)
    }

    private static func trailingBody(_ rows: [String], from headerIndex: Int) -> [String] {
        var body = Array(rows[(headerIndex + 1)...])
        while body.first?.trimmingCharacters(in: .whitespaces).isEmpty == true { body.removeFirst() }
        while body.last?.trimmingCharacters(in: .whitespaces).isEmpty == true { body.removeLast() }
        return body
    }

    private static func summary(_ kind: Kind, title: String, body: [String]) -> ToolOutputSummary {
        let bodyText = body.joined(separator: "\n")
        let preview = body.first(where: {
            !$0.trimmingCharacters(in: .whitespaces).isEmpty
        }).map { previewLine($0) } ?? "No output"
        return ToolOutputSummary(kind: kind, title: title, preview: preview,
                                 lineCount: max(body.count, 1),
                                 byteCount: bodyText.utf8.count)
    }

    private static func previewLine(_ raw: String) -> String {
        var value = raw.trimmingCharacters(in: .whitespaces)
        while value.hasPrefix(">") {
            value.removeFirst()
            value = value.trimmingCharacters(in: .whitespaces)
        }
        value = value.replacingOccurrences(of: "**", with: "")
        value = value.replacingOccurrences(of: "`", with: "")
        let limit = ActivityContentPolicy.previewCharacterLimit
        if value.count > limit { value = String(value.prefix(limit)) + "…" }
        return value
    }
}

public struct ActivityPage: Codable, Sendable {
    public let schemaVersion: String
    public let taskRef: String
    public let executionRef: String
    public let observedAt: String
    public let source: String
    public let availability: String
    public let reason: String?
    public let items: [ActivityMessage]
    public let nextCursor: String?
    public let olderCursor: String?
    public let hasMore: Bool
    /// Optional attach metadata the unified engine adds to the activity envelope.
    public var executionMode: String? = nil
    public var tmuxSession: String? = nil
}

/// Optional read capability: synthetic/status-only sources explicitly lack a native feed.
public protocol ActivityServing: Sendable {
    func activity(_ ref: String, execution: String, after: String?, before: String?) async throws -> ActivityPage
}
