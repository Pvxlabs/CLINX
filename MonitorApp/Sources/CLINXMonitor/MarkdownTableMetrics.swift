import CoreGraphics
import Foundation

/// Readable column sizing for Markdown tables in Activity and result text.
///
/// MarkdownUI lays tables out as a content-sized `Grid`. Inside the transcript's
/// narrow reading width a 10-column report therefore compresses every cell until
/// digits and percentages wrap one character per line. The table style scrolls
/// horizontally and gives each cell an ideal width derived from its text, so a
/// short numeric column keeps its value on one line while a long description
/// wraps at a bounded width instead of stretching the table forever.
enum MarkdownTableMetrics {
    /// No cell may be narrower than this: short numbers, percentages and status
    /// words must never fall back to a one-character-per-line column.
    static let minimumColumnWidth: CGFloat = 80
    /// A long description wraps inside this bound rather than widening the
    /// table without limit.
    static let maximumColumnWidth: CGFloat = 260
    /// Two 12pt cell insets from the Activity table cell style.
    static let cellHorizontalPadding: CGFloat = 24
    /// Average advance of a proportional-font glyph, in em.
    static let asciiWidthRatio: CGFloat = 0.58

    /// Estimates the one-line width a cell needs before it has to wrap.
    ///
    /// Markdown emphasis markers never render, so they are removed first. This
    /// also keeps a half-written marker such as `**+$19` from inflating the
    /// estimate or leaking into the measured text. Full-width glyphs (CJK,
    /// full-width punctuation, emoji) count as one em; other glyphs use the
    /// proportional average.
    static func estimatedWidth(for raw: String, fontSize: CGFloat = 15,
                               isHeader: Bool = false) -> CGFloat {
        let text = plainText(raw)
        guard !text.isEmpty else { return minimumColumnWidth }
        var width: CGFloat = 0
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x09: // tab
                width += 4 * asciiWidthRatio
            case 0x0A, 0x0D: // newline
                continue
            default:
                width += displayUnits(of: scalar)
            }
        }
        let headerBias = isHeader ? fontSize * 0.5 : 0
        let measured = (width * fontSize + cellHorizontalPadding + headerBias).rounded(.up)
        return min(maximumColumnWidth, max(minimumColumnWidth, measured))
    }

    /// Plain text used for width estimation. Escaped pipes inside inline code
    /// stay one cell (`a \| b` → `a | b`); emphasis and code markers are
    /// dropped without trying to re-parse partial Markdown.
    static func plainText(_ raw: String) -> String {
        var value = raw
            .replacingOccurrences(of: "\\|", with: "|")
            .replacingOccurrences(of: "**", with: "")
            .replacingOccurrences(of: "__", with: "")
            .replacingOccurrences(of: "~~", with: "")
            .replacingOccurrences(of: "`", with: "")
        value = value.replacingOccurrences(of: "\r\n", with: " ")
        value = value.replacingOccurrences(of: "\n", with: " ")
        value = value.replacingOccurrences(of: "\r", with: " ")
        return value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func displayUnits(of scalar: Unicode.Scalar) -> CGFloat {
        switch scalar.value {
        case 0x1100...0x115F,   // Hangul Jamo
             0x2E80...0xA4CF,   // CJK radicals, ideographs, Yi
             0xAC00...0xD7A3,   // Hangul syllables
             0xF900...0xFAFF,   // CJK compatibility ideographs
             0xFE30...0xFE4F,   // CJK compatibility forms
             0xFF00...0xFF60,   // Full-width forms
             0xFFE0...0xFFE6,   // Full-width signs
             0x1F300...0x1FAFF: // Emoji and pictographs
            return 1
        default:
            return asciiWidthRatio
        }
    }
}
