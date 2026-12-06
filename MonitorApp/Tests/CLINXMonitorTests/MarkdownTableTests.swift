import CoreGraphics
import XCTest
@testable import CLINXMonitor

final class MarkdownTableTests: XCTestCase {
    func testShortNumericCellsKeepAReadableMinimum() {
        for value in ["7", "+$19.45", "99.9%", "−0.30 bp", "PASS"] {
            let width = MarkdownTableMetrics.estimatedWidth(for: value)
            XCTAssertGreaterThanOrEqual(width, MarkdownTableMetrics.minimumColumnWidth,
                "\(value) must never collapse into a vertical character column")
            XCTAssertLessThan(width, MarkdownTableMetrics.maximumColumnWidth,
                "Short values should not be padded to the description limit")
        }
    }

    func testLongDescriptionsWrapAtTheMaximumInsteadOfStretching() {
        let description = String(repeating: "sustained adverse selection ", count: 20)
        XCTAssertEqual(MarkdownTableMetrics.estimatedWidth(for: description),
                       MarkdownTableMetrics.maximumColumnWidth)
        XCTAssertEqual(MarkdownTableMetrics.estimatedWidth(for: ""),
                       MarkdownTableMetrics.minimumColumnWidth)
    }

    func testWidthsReactToFontSizeAndHeaderEmphasis() {
        let body = MarkdownTableMetrics.estimatedWidth(for: "Strategy", fontSize: 15)
        let larger = MarkdownTableMetrics.estimatedWidth(for: "Strategy", fontSize: 24)
        let header = MarkdownTableMetrics.estimatedWidth(for: "Strategy", fontSize: 15,
                                                         isHeader: true)
        XCTAssertGreaterThan(larger, body)
        XCTAssertGreaterThan(header, body)
    }

    func testFullWidthGlyphsReserveMoreRoomThanAscii() {
        let chinese = MarkdownTableMetrics.estimatedWidth(for: "回测收益与回撤")
        let ascii = MarkdownTableMetrics.estimatedWidth(for: "abcdefgh")
        XCTAssertGreaterThan(chinese, ascii)
    }

    func testCellPlainTextDropsMarkersAndUnescapesPipesWithoutBreakingACell() {
        XCTAssertEqual(MarkdownTableMetrics.plainText("**+$19.45**"), "+$19.45")
        XCTAssertEqual(MarkdownTableMetrics.plainText("`P95` ~~old~~"), "P95 old")
        // A pipe escaped inside inline code is one cell value, not a delimiter.
        XCTAssertEqual(MarkdownTableMetrics.plainText("`a \\| b`"), "a | b")
        // A half-written marker must not leave a stray `**` in the measurement.
        XCTAssertEqual(MarkdownTableMetrics.plainText("**+$19"), "+$19")
        XCTAssertEqual(MarkdownTableMetrics.plainText("  多行\n单元格  "), "多行 单元格")
    }

    func testTenColumnReportNeedsHorizontalScrolling() {
        let headers = ["策略", "标的", "窗口", "交易数", "胜率", "PnL",
                       "Sharpe", "回撤", "滑点", "费用", "净收益", "备注"]
        let widths = headers.map {
            MarkdownTableMetrics.estimatedWidth(for: $0, isHeader: true)
        }
        XCTAssertEqual(widths.count, headers.count)
        XCTAssertTrue(widths.allSatisfy {
            $0 >= MarkdownTableMetrics.minimumColumnWidth &&
            $0 <= MarkdownTableMetrics.maximumColumnWidth
        })
        XCTAssertGreaterThan(widths.reduce(0, +), ActivityMarkdownView.readingWidth,
            "A wide report must overflow the reading width and expose the horizontal scroll view")
    }
}
