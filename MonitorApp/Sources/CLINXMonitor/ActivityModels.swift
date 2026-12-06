import Foundation
@preconcurrency import MarkdownUI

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
    // Tool returns stay `nil`: they are collapsed to a summary by default, so
    // parsing their full 16 KB body before the user expands them is wasted work.
    let formattedText: MarkdownContent?
    /// Tool-return entries collapse to a one-line summary before the full body is
    /// rendered, so a 16 KB tool result cannot dominate the transcript by default.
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
        formattedText = summary == nil ? MarkdownContent(text) : nil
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

/// Presentation summary for tool-return feedback. The wire text is unchanged; only
/// the default rendering switches from the full body to this one-line card.
struct ToolOutputSummary: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case result, error, output

        var title: String {
            switch self {
            case .result: return "Tool result"
            case .error: return "Tool error"
            case .output: return "Tool output"
            }
        }

        var isError: Bool { self == .error }
    }

    /// A quoted block without an explicit tool header only collapses when it is
    /// large enough to crowd the transcript.
    static let collapsedLineThreshold = 8
    static let collapsedByteThreshold = 400

    let kind: Kind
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

        let kind: Kind
        if header.hasPrefix("**Tool error**") {
            kind = .error
        } else if header.hasPrefix("**Tool result**") {
            kind = .result
        } else if header.hasPrefix("**Tool ·") || header.hasPrefix("**Thinking**") {
            // Tool calls and reasoning stay readable by default.
            return nil
        } else if header.hasPrefix(">") {
            kind = .output
        } else {
            return nil
        }

        var body = kind == .output
            ? Array(rows[headerIndex...])
            : Array(rows[(headerIndex + 1)...])
        while body.first?.trimmingCharacters(in: .whitespaces).isEmpty == true { body.removeFirst() }
        while body.last?.trimmingCharacters(in: .whitespaces).isEmpty == true { body.removeLast() }
        let bodyText = body.joined(separator: "\n")

        if kind == .output,
           body.count <= collapsedLineThreshold,
           bodyText.utf8.count <= collapsedByteThreshold {
            return nil
        }

        let preview = body.first(where: {
            !$0.trimmingCharacters(in: .whitespaces).isEmpty
        }).map { Self.previewLine($0) } ?? "No output"
        return ToolOutputSummary(kind: kind, preview: preview,
                                 lineCount: body.count, byteCount: bodyText.utf8.count)
    }

    private static func previewLine(_ raw: String) -> String {
        var value = raw.trimmingCharacters(in: .whitespaces)
        while value.hasPrefix(">") {
            value.removeFirst()
            value = value.trimmingCharacters(in: .whitespaces)
        }
        value = value.replacingOccurrences(of: "**", with: "")
        value = value.replacingOccurrences(of: "`", with: "")
        if value.count > 140 { value = String(value.prefix(140)) + "…" }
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
