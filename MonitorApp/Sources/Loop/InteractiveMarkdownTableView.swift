import AppKit
import Charts
import SwiftUI

// MARK: - Quant-Aware Table Data Model

enum TableSortDirection: Equatable {
    case ascending
    case descending

    var toggled: TableSortDirection {
        self == .ascending ? .descending : .ascending
    }
}

struct TableSortState: Equatable {
    let column: Int
    let direction: TableSortDirection
}

enum TableStatusKind: Equatable {
    case positive
    case negative
    case warning
    case active

    var foreground: Color {
        switch self {
        case .positive: return DS.Palette.success
        case .negative: return DS.Palette.error
        case .warning: return DS.Palette.warning
        case .active: return DS.Palette.running
        }
    }

    var background: Color {
        foreground.opacity(0.13)
    }

    var border: Color {
        foreground.opacity(0.28)
    }
}

struct ParsedTableCell: Equatable {
    let raw: String
    let plain: String
    let numericValue: Double?
    let isExplicitlySigned: Bool
    let statusKind: TableStatusKind?

    static func parse(_ raw: String) -> ParsedTableCell {
        let plain = MarkdownTableMetrics.plainText(raw)
        let (num, signed) = parseNumeric(plain)
        let status = num == nil ? parseStatus(plain) : nil
        return ParsedTableCell(
            raw: raw,
            plain: plain,
            numericValue: num,
            isExplicitlySigned: signed,
            statusKind: status
        )
    }

    /// Parses quantitative formatted numbers such as `+0.42 bp`, `-1.25%`, `+$1,234.50`,
    /// `-$420`, `18,420`, `2.5x`, `12.4k`, `1.8M`, `145ms`, `11.4c`, while rejecting
    /// identifiers, timestamps, dates, versions, and ratios (`3/3`, `v1.1.4`, `2026-12-09`).
    private static func parseNumeric(_ text: String) -> (Double?, Bool) {
        var s = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty, s.count <= 32 else { return (nil, false) }

        // Reject common non-scalar tokens immediately
        if s.contains("/") || s.contains(":") || s.contains("_") || s.contains("—") || s.contains("–") {
            return (nil, false)
        }
        // Reject ISO dates like 2026-12-09 or ranges like 10-20
        let dashCount = s.filter { $0 == "-" }.count
        if dashCount > 1 { return (nil, false) }

        // Normalize unicode minus & leading/trailing parens? Keep simple & unambiguous.
        s = s.replacingOccurrences(of: "−", with: "-")

        var isExplicitlySigned = false
        var sign: Double = 1.0

        func consumeSign() {
            if s.hasPrefix("+") {
                isExplicitlySigned = true
                s.removeFirst()
                s = s.trimmingCharacters(in: .whitespaces)
            } else if s.hasPrefix("-") {
                isExplicitlySigned = true
                sign = -1.0
                s.removeFirst()
                s = s.trimmingCharacters(in: .whitespaces)
            }
        }

        func consumeCurrencyPrefix() {
            let prefixes = ["US$", "USD", "USDT", "$", "¥", "€", "£"]
            for p in prefixes where s.hasPrefix(p) {
                s.removeFirst(p.count)
                s = s.trimmingCharacters(in: .whitespaces)
                break
            }
        }

        consumeSign()
        consumeCurrencyPrefix()
        if !isExplicitlySigned {
            consumeSign()
        }

        guard !s.isEmpty else { return (nil, false) }

        // Strip known unit suffixes (multi-char first so `bp` isn't eaten by `b`)
        let lower = s.lowercased()
        let multiSuffixes = [
            " usdt", " usd", " bps", " bp", " ms", " gib", " mib", " gb", " mb", " kb",
            "usdt", "usd", "bps", "bp", "ms", "gib", "mib", "gb", "mb", "kb"
        ]
        var multiplier: Double = 1.0
        var strippedUnit = false

        for suffix in multiSuffixes {
            if lower.hasSuffix(suffix) {
                s = String(s.dropLast(suffix.count)).trimmingCharacters(in: .whitespaces)
                strippedUnit = true
                break
            }
        }

        if !strippedUnit {
            if s.hasSuffix("%") || s.hasSuffix("x") || s.hasSuffix("X") || s.hasSuffix("s") || s.hasSuffix("c") {
                s.removeLast()
                s = s.trimmingCharacters(in: .whitespaces)
            } else if s.hasSuffix("k") || s.hasSuffix("K") {
                s.removeLast()
                multiplier = 1_000
            } else if s.hasSuffix("m") || s.hasSuffix("M") {
                s.removeLast()
                multiplier = 1_000_000
            } else if s.hasSuffix("b") || s.hasSuffix("B") {
                s.removeLast()
                multiplier = 1_000_000_000
            }
        }

        let cleaned = s.replacingOccurrences(of: ",", with: "")
            .trimmingCharacters(in: .whitespaces)
        guard !cleaned.isEmpty else { return (nil, false) }

        // Ensure every remaining character is a digit or at most one decimal point
        var dotCount = 0
        var hasDigit = false
        for ch in cleaned {
            if ch.isNumber {
                hasDigit = true
            } else if ch == "." {
                dotCount += 1
                if dotCount > 1 { return (nil, false) }
            } else {
                return (nil, false)
            }
        }
        guard hasDigit, let rawVal = Double(cleaned), rawVal.isFinite else {
            return (nil, false)
        }
        return (rawVal * sign * multiplier, isExplicitlySigned)
    }

    private static func parseStatus(_ plain: String) -> TableStatusKind? {
        let trimmed = plain.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 18 else { return nil }
        let upper = trimmed.uppercased()

        let positiveTokens: Set<String> = [
            "PASS", "PASSED", "GO", "OK", "COMPLETED", "SUCCESS", "ALIVE", "WIN", "YES", "通过", "达标", "正常"
        ]
        if positiveTokens.contains(upper) { return .positive }

        let negativeTokens: Set<String> = [
            "FAIL", "FAILED", "NO-GO", "NO_GO", "NOGO", "REJECT", "REJECTED",
            "ERROR", "DEAD", "LOSS", "NO", "未通过", "淘汰", "失败", "异常"
        ]
        if negativeTokens.contains(upper) { return .negative }

        let warningTokens: Set<String> = [
            "MARGINAL", "WARN", "WARNING", "HOLD", "PENDING", "PARTIAL", "STALE", "待定", "边缘", "警告"
        ]
        if warningTokens.contains(upper) { return .warning }

        let activeTokens: Set<String> = [
            "RUNNING", "QUEUED", "LIVE", "ACTIVE", "运行中", "排队中"
        ]
        if activeTokens.contains(upper) { return .active }

        return nil
    }
}

struct TableColumnProfile: Equatable {
    let index: Int
    let title: String
    let isNumeric: Bool
    let isSemanticSigned: Bool
    let showDataBar: Bool
    let minVal: Double
    let maxVal: Double
    let maxAbs: Double
}

struct InteractiveTableModel: Equatable {
    let headers: [String]
    let rows: [[ParsedTableCell]]
    let columnCount: Int
    let columns: [TableColumnProfile]
    let chartableColumns: [Int]
    let labelColumnIndex: Int
    let defaultChartColumn: Int?

    init(headers: [String], rawRows: [[String]]) {
        let colCount = max(1, max(headers.count, rawRows.map(\.count).max() ?? 0))
        let normHeaders = (0..<colCount).map { col in
            col < headers.count ? headers[col] : ""
        }
        let parsedRows: [[ParsedTableCell]] = rawRows.map { row in
            (0..<colCount).map { col in
                ParsedTableCell.parse(col < row.count ? row[col] : "")
            }
        }

        var profiles: [TableColumnProfile] = []
        profiles.reserveCapacity(colCount)

        for col in 0..<colCount {
            let title = MarkdownTableMetrics.plainText(normHeaders[col])
            let lowerTitle = title.lowercased()
            let cells = parsedRows.map { $0[col] }
            let nonEmpty = cells.filter { !$0.plain.isEmpty }
            let numericVals = cells.compactMap(\.numericValue)
            let isNumeric = !nonEmpty.isEmpty && !numericVals.isEmpty &&
                Double(numericVals.count) / Double(nonEmpty.count) >= 0.6

            let hasSignedOrNeg = cells.contains { $0.isExplicitlySigned || ($0.numericValue ?? 0) < 0 }
            let semanticHeaderMatch = Self.isSemanticSignedHeader(lowerTitle)
            let isSemanticSigned = isNumeric && (hasSignedOrNeg || semanticHeaderMatch)

            let minVal = numericVals.min() ?? 0
            let maxVal = numericVals.max() ?? 0
            let maxAbs = max(abs(minVal), abs(maxVal))

            let isIdentifierHeader = Self.isIdentifierColumnHeader(lowerTitle)
            let showDataBar = isNumeric && parsedRows.count >= 2 && maxAbs > 0 && !isIdentifierHeader

            profiles.append(TableColumnProfile(
                index: col,
                title: title,
                isNumeric: isNumeric,
                isSemanticSigned: isSemanticSigned,
                showDataBar: showDataBar,
                minVal: minVal,
                maxVal: maxVal,
                maxAbs: maxAbs
            ))
        }

        let chartable = profiles
            .filter { $0.isNumeric && !Self.isIdentifierColumnHeader($0.title.lowercased()) }
            .map(\.index)
        let labelCol = profiles.first(where: { !$0.isNumeric })?.index ?? 0
        let defaultChart = profiles.first(where: { $0.isSemanticSigned && chartable.contains($0.index) })?.index
            ?? chartable.first

        self.headers = normHeaders
        self.rows = parsedRows
        self.columnCount = colCount
        self.columns = profiles
        self.chartableColumns = parsedRows.count >= 2 ? chartable : []
        self.labelColumnIndex = labelCol
        self.defaultChartColumn = parsedRows.count >= 2 ? defaultChart : nil
    }

    func sortedRowIndices(by sort: TableSortState?) -> [Int] {
        let indices = Array(rows.indices)
        guard let sort, sort.column >= 0, sort.column < columnCount else { return indices }
        let col = sort.column
        let ascending = sort.direction == .ascending

        return indices.sorted { lhsIdx, rhsIdx in
            let a = rows[lhsIdx][col]
            let b = rows[rhsIdx][col]

            // Push empty cells to the bottom regardless of sort direction
            if a.plain.isEmpty != b.plain.isEmpty {
                return !a.plain.isEmpty
            }

            if let na = a.numericValue, let nb = b.numericValue {
                if na != nb {
                    return ascending ? (na < nb) : (na > nb)
                }
                return lhsIdx < rhsIdx
            }
            if (a.numericValue != nil) != (b.numericValue != nil) {
                return a.numericValue != nil
            }

            let cmp = a.plain.localizedStandardCompare(b.plain)
            if cmp != .orderedSame {
                return ascending ? (cmp == .orderedAscending) : (cmp == .orderedDescending)
            }
            return lhsIdx < rhsIdx
        }
    }

    func toCSV(rowOrder: [Int]) -> String {
        func escape(_ raw: String) -> String {
            let clean = MarkdownTableMetrics.plainText(raw)
            if clean.contains(",") || clean.contains("\"") || clean.contains("\n") {
                return "\"\(clean.replacingOccurrences(of: "\"", with: "\"\""))\""
            }
            return clean
        }

        var lines: [String] = []
        lines.append(headers.map(escape).joined(separator: ","))
        for idx in rowOrder where idx < rows.count {
            lines.append(rows[idx].map { escape($0.plain) }.joined(separator: ","))
        }
        return lines.joined(separator: "\n")
    }

    private static func isSemanticSignedHeader(_ lower: String) -> Bool {
        let keywords = [
            "pnl", "net", "bp", "bps", "return", "ret", "edge", "alpha", "sharpe",
            "sortino", "calmar", "ic", "delta", "diff", "change", "dd", "drawdown",
            "profit", "loss", "expectancy", "ev", "spread", "slip",
            "收益", "净值", "回撤", "夏普", "盈亏", "变动", "净利", "年化"
        ]
        return keywords.contains { lower.contains($0) }
    }

    private static func isIdentifierColumnHeader(_ lower: String) -> Bool {
        let exact: Set<String> = ["#", "id", "rank", "no", "no.", "pid", "port", "year", "序号", "排名", "年份"]
        return exact.contains(lower.trimmingCharacters(in: .whitespaces))
    }
}

// MARK: - Interactive Table + Swift Charts Card

struct InteractiveMarkdownTableView: View {
    let headers: [String]
    let rows: [[String]]
    let style: TypographyStyle

    @Environment(\.isWorkspacePaneDimmed) private var isPaneDimmed
    @State private var sortState: TableSortState? = nil
    @State private var viewMode: TableDisplayMode = .table
    @State private var selectedChartColumn: Int? = nil
    @State private var copiedCSV: Bool = false

    private enum TableDisplayMode: Hashable {
        case table
        case chart
    }

    var body: some View {
        let model = InteractiveTableModel(headers: headers, rawRows: rows)
        let activeSort = validSortState(for: model)
        let orderedIndices = model.sortedRowIndices(by: activeSort)
        let effectiveChartCol = resolveChartColumn(for: model)
        let canChart = !model.chartableColumns.isEmpty && effectiveChartCol != nil
        let effectiveMode: TableDisplayMode = (viewMode == .chart && canChart) ? .chart : .table

        VStack(alignment: .leading, spacing: 0) {
            if !model.rows.isEmpty {
                toolbar(
                    model: model,
                    activeSort: activeSort,
                    orderedIndices: orderedIndices,
                    canChart: canChart,
                    effectiveMode: effectiveMode,
                    effectiveChartCol: effectiveChartCol
                )
                Rectangle()
                    .fill(DS.Palette.border.opacity(0.75))
                    .frame(height: 1)
            }

            if effectiveMode == .chart, let chartCol = effectiveChartCol {
                InteractiveTableChartView(
                    model: model,
                    rowOrder: orderedIndices,
                    metricColumn: chartCol,
                    style: style
                )
            } else {
                tableGrid(
                    model: model,
                    activeSort: activeSort,
                    orderedIndices: orderedIndices
                )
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
        .saturation(isPaneDimmed ? 0.35 : 1.0)
        .opacity(isPaneDimmed ? 0.48 : 1.0)
    }

    // MARK: - Toolbar

    private func toolbar(
        model: InteractiveTableModel,
        activeSort: TableSortState?,
        orderedIndices: [Int],
        canChart: Bool,
        effectiveMode: TableDisplayMode,
        effectiveChartCol: Int?
    ) -> some View {
        HStack(spacing: 8) {
            Text("\(model.rows.count) 行 · \(model.columnCount) 列")
                .font(DS.Font.micro)
                .monospacedDigit()
                .foregroundStyle(DS.Palette.textTertiary)

            if let activeSort, activeSort.column < model.columns.count {
                let colTitle = model.columns[activeSort.column].title
                Button {
                    withAnimation(.easeInOut(duration: 0.14)) {
                        sortState = nil
                    }
                } label: {
                    HStack(spacing: 3) {
                        Text("\(colTitle) \(activeSort.direction == .ascending ? "↑" : "↓")")
                            .lineLimit(1)
                        Image(systemName: "xmark")
                            .font(.system(size: 8, weight: .semibold))
                    }
                    .font(DS.Font.micro)
                    .foregroundStyle(DS.Palette.accent)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(DS.Palette.accent.opacity(0.12)))
                }
                .buttonStyle(.plain)
                .help("恢复原始顺序")
            }

            Spacer(minLength: 6)

            if effectiveMode == .chart,
               model.chartableColumns.count > 1,
               let currentCol = effectiveChartCol {
                Menu {
                    ForEach(model.chartableColumns, id: \.self) { colIdx in
                        Button {
                            selectedChartColumn = colIdx
                        } label: {
                            let label = model.columns[colIdx].title.isEmpty
                                ? "列 \(colIdx + 1)"
                                : model.columns[colIdx].title
                            if colIdx == currentCol {
                                Label(label, systemImage: "checkmark")
                            } else {
                                Text(label)
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(model.columns[currentCol].title.isEmpty ? "指标" : model.columns[currentCol].title)
                            .lineLimit(1)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 8, weight: .semibold))
                    }
                    .font(DS.Font.micro)
                    .foregroundStyle(DS.Palette.textSecondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(DS.Palette.surface)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .strokeBorder(DS.Palette.border, lineWidth: 0.75)
                    )
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }

            if canChart {
                HStack(spacing: 2) {
                    modeButton(
                        title: "表格",
                        systemImage: "tablecells",
                        active: effectiveMode == .table
                    ) {
                        withAnimation(.easeInOut(duration: 0.14)) {
                            viewMode = .table
                        }
                    }
                    modeButton(
                        title: "图表",
                        systemImage: "chart.bar.xaxis",
                        active: effectiveMode == .chart
                    ) {
                        withAnimation(.easeInOut(duration: 0.14)) {
                            viewMode = .chart
                        }
                    }
                }
                .padding(2)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(DS.Palette.surface.opacity(0.75))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(DS.Palette.border.opacity(0.85), lineWidth: 0.75)
                )
            }

            Button {
                let csv = model.toCSV(rowOrder: orderedIndices)
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(csv, forType: .string)
                copiedCSV = true
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(1.5))
                    copiedCSV = false
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: copiedCSV ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 9.5, weight: .medium))
                    Text(copiedCSV ? "已复制" : "CSV")
                }
                .font(DS.Font.micro)
                .foregroundStyle(copiedCSV ? DS.Palette.success : DS.Palette.textSecondary)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(copiedCSV ? DS.Palette.success.opacity(0.12) : DS.Palette.surface.opacity(0.6))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .strokeBorder(
                            copiedCSV ? DS.Palette.success.opacity(0.35) : DS.Palette.border.opacity(0.8),
                            lineWidth: 0.75
                        )
                )
            }
            .buttonStyle(.plain)
            .help("复制为 CSV")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(DS.Palette.surfaceSecondary.opacity(0.6))
    }

    private func modeButton(
        title: String,
        systemImage: String,
        active: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 3.5) {
                Image(systemName: systemImage)
                    .font(.system(size: 9.5, weight: .medium))
                Text(title)
            }
            .font(DS.Font.micro)
            .foregroundStyle(active ? DS.Palette.textPrimary : DS.Palette.textSecondary)
            .padding(.horizontal, 7)
            .padding(.vertical, 2.5)
            .background(
                RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                    .fill(active ? DS.Palette.selection : Color.clear)
            )
        }
        .buttonStyle(.plain)
    }

    // MARK: - Table Grid

    private func tableGrid(
        model: InteractiveTableModel,
        activeSort: TableSortState?,
        orderedIndices: [Int]
    ) -> some View {
        let cellSize = max(11.5, style.bodySize - 1.5)
        let headerSize = max(11.0, style.bodySize - 2.0)
        let totalRows = 1 + orderedIndices.count

        return ActivityAdaptiveTableContainer(columnCount: model.columnCount) {
            ActivityTableGridLayout(columnCount: model.columnCount, rowCount: totalRows) {
                // Header row
                ForEach(0..<model.columnCount, id: \.self) { colIdx in
                    InteractiveTableHeaderCell(
                        title: model.columns[colIdx].title,
                        isNumeric: model.columns[colIdx].isNumeric,
                        sortDirection: activeSort?.column == colIdx ? activeSort?.direction : nil,
                        canSort: model.rows.count >= 2,
                        fontSize: headerSize
                    ) {
                        toggleSort(column: colIdx, isNumeric: model.columns[colIdx].isNumeric)
                    }
                }

                // Data rows
                ForEach(Array(orderedIndices.enumerated()), id: \.offset) { displayIdx, sourceRowIdx in
                    let row = model.rows[sourceRowIdx]
                    let isStriped = displayIdx % 2 == 1
                    ForEach(0..<model.columnCount, id: \.self) { colIdx in
                        InteractiveTableDataCell(
                            cell: row[colIdx],
                            column: model.columns[colIdx],
                            style: style,
                            fontSize: cellSize,
                            isStriped: isStriped
                        )
                    }
                }
            }
        }
    }

    // MARK: - Helpers

    private func validSortState(for model: InteractiveTableModel) -> TableSortState? {
        guard let sortState, sortState.column >= 0, sortState.column < model.columnCount else {
            return nil
        }
        return sortState
    }

    private func resolveChartColumn(for model: InteractiveTableModel) -> Int? {
        if let selectedChartColumn, model.chartableColumns.contains(selectedChartColumn) {
            return selectedChartColumn
        }
        return model.defaultChartColumn
    }

    private func toggleSort(column: Int, isNumeric: Bool) {
        withAnimation(.easeInOut(duration: 0.14)) {
            if let current = sortState, current.column == column {
                let firstDir: TableSortDirection = isNumeric ? .descending : .ascending
                if current.direction == firstDir {
                    sortState = TableSortState(column: column, direction: firstDir.toggled)
                } else {
                    sortState = nil
                }
            } else {
                // Numeric columns sort descending first (highest PnL / Sharpe / count at top)
                sortState = TableSortState(column: column, direction: isNumeric ? .descending : .ascending)
            }
        }
    }
}

// MARK: - Sortable Header Cell

private struct InteractiveTableHeaderCell: View {
    let title: String
    let isNumeric: Bool
    let sortDirection: TableSortDirection?
    let canSort: Bool
    let fontSize: CGFloat
    let onTap: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button {
            if canSort { onTap() }
        } label: {
            HStack(spacing: 4) {
                if isNumeric {
                    Spacer(minLength: 0)
                }
                Text(title)
                    .font(.system(size: fontSize, weight: .semibold))
                    .foregroundStyle(sortDirection != nil ? DS.Palette.textPrimary : DS.Palette.textSecondary)
                    .lineLimit(2)
                    .multilineTextAlignment(isNumeric ? .trailing : .leading)

                if let sortDirection {
                    Image(systemName: sortDirection == .ascending ? "chevron.up" : "chevron.down")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(DS.Palette.accent)
                } else if canSort && isHovered {
                    Image(systemName: "arrow.up.arrow.down")
                        .font(.system(size: 8.5, weight: .medium))
                        .foregroundStyle(DS.Palette.textTertiary)
                }
                if !isNumeric {
                    Spacer(minLength: 0)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8.5)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: isNumeric ? .trailing : .leading)
            .background(
                isHovered && canSort
                    ? DS.Palette.hover.opacity(0.95)
                    : DS.Palette.surfaceSecondary.opacity(0.92)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            isHovered = hovering
        }
    }
}

// MARK: - Data Cell (Numeric Bar + Semantic Tint + Status Pill + TextKit Fallback)

private struct InteractiveTableDataCell: View {
    let cell: ParsedTableCell
    let column: TableColumnProfile
    let style: TypographyStyle
    let fontSize: CGFloat
    let isStriped: Bool

    var body: some View {
        cellContent
            .padding(.horizontal, 12)
            .padding(.vertical, 8.5)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: cellAlignment)
            .background {
                ZStack {
                    if isStriped {
                        DS.Palette.surfaceSecondary.opacity(0.28)
                    }
                    if let num = cell.numericValue, column.showDataBar, column.maxAbs > 0 {
                        let fraction = min(1.0, max(0.03, abs(num) / column.maxAbs))
                        TrailingDataBarLayout(fraction: fraction) {
                            RoundedRectangle(cornerRadius: 3, style: .continuous)
                                .fill(barColor(for: num))
                        }
                        .allowsHitTesting(false)
                    }
                }
            }
            .overlay(alignment: .top) {
                Rectangle()
                    .fill(DS.Palette.border.opacity(0.8))
                    .frame(height: 1)
            }
    }

    private var cellAlignment: Alignment {
        column.isNumeric ? .trailing : .topLeading
    }

    @ViewBuilder
    private var cellContent: some View {
        if let status = cell.statusKind {
            Text(cell.plain)
                .font(.system(size: max(10.5, fontSize - 1.0), weight: .semibold))
                .foregroundStyle(status.foreground)
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(Capsule().fill(status.background))
                .overlay(Capsule().strokeBorder(status.border, lineWidth: 0.75))
                .textSelection(.enabled)
        } else if let num = cell.numericValue, column.isNumeric {
            Text(cell.plain)
                .font(.system(size: fontSize, weight: cell.raw.contains("**") ? .semibold : .regular))
                .monospacedDigit()
                .foregroundStyle(numericTextColor(for: num))
                .multilineTextAlignment(.trailing)
                .textSelection(.enabled)
        } else {
            SelectableTableCellTextView(
                rawText: cell.raw,
                style: style,
                fontSize: fontSize,
                isHeader: false
            )
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func numericTextColor(for value: Double) -> Color {
        guard column.isSemanticSigned else {
            return cell.raw.contains("**") ? DS.Palette.textBodyStrong : DS.Palette.textBody
        }
        if value > 0 { return DS.Palette.success }
        if value < 0 { return DS.Palette.error }
        return DS.Palette.textSecondary
    }

    private func barColor(for value: Double) -> Color {
        if column.isSemanticSigned {
            if value > 0 { return DS.Palette.success.opacity(0.13) }
            if value < 0 { return DS.Palette.error.opacity(0.13) }
            return Color.clear
        }
        return DS.Palette.accent.opacity(0.10)
    }
}

// MARK: - Native Swift Charts Bar Chart View

private struct InteractiveTableChartView: View {
    let model: InteractiveTableModel
    let rowOrder: [Int]
    let metricColumn: Int
    let style: TypographyStyle

    private struct ChartPoint: Identifiable {
        let id: String
        let label: String
        let value: Double
        let formatted: String
    }

    private var points: [ChartPoint] {
        var result: [ChartPoint] = []
        var seenLabels: [String: Int] = [:]
        let cappedOrder = Array(rowOrder.prefix(24))

        for rowIdx in cappedOrder where rowIdx < model.rows.count {
            let row = model.rows[rowIdx]
            guard metricColumn < row.count, let val = row[metricColumn].numericValue else { continue }
            let rawLabel = model.labelColumnIndex < row.count ? row[model.labelColumnIndex].plain : "#\(rowIdx + 1)"
            let baseLabel = rawLabel.isEmpty ? "#\(rowIdx + 1)" : truncated(rawLabel, limit: 22)
            let count = (seenLabels[baseLabel] ?? 0) + 1
            seenLabels[baseLabel] = count
            let uniqueLabel = count == 1 ? baseLabel : "\(baseLabel) (\(count))"

            result.append(ChartPoint(
                id: "\(rowIdx)-\(uniqueLabel)",
                label: uniqueLabel,
                value: val,
                formatted: row[metricColumn].plain
            ))
        }
        return result
    }

    var body: some View {
        let data = points
        let colProfile = model.columns[metricColumn]
        let hasNegative = data.contains { $0.value < 0 }
        let hasPositive = data.contains { $0.value > 0 }
        let chartHeight = max(150, min(460, CGFloat(data.count) * 28 + 38))

        VStack(alignment: .leading, spacing: 10) {
            if data.isEmpty {
                Text("当前列没有可绘制的数值数据")
                    .font(DS.Font.meta)
                    .foregroundStyle(DS.Palette.textSecondary)
                    .padding(16)
            } else {
                Chart {
                    if hasNegative && hasPositive {
                        RuleMark(x: .value("Zero", 0))
                            .foregroundStyle(DS.Palette.border)
                            .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 3]))
                    }

                    ForEach(data) { item in
                        BarMark(
                            x: .value(colProfile.title.isEmpty ? "数值" : colProfile.title, item.value),
                            y: .value("项目", item.label)
                        )
                        .foregroundStyle(barFill(for: item.value, signed: colProfile.isSemanticSigned))
                        .cornerRadius(4)
                        .annotation(
                            position: item.value >= 0 ? .trailing : .leading,
                            alignment: .center,
                            spacing: 5
                        ) {
                            Text(item.formatted)
                                .font(.system(size: 10.5, weight: .medium))
                                .monospacedDigit()
                                .foregroundStyle(
                                    colProfile.isSemanticSigned
                                        ? (item.value > 0 ? DS.Palette.success : (item.value < 0 ? DS.Palette.error : DS.Palette.textSecondary))
                                        : DS.Palette.textSecondary
                                )
                        }
                    }
                }
                .chartXAxis {
                    AxisMarks(position: .bottom) { _ in
                        AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5))
                            .foregroundStyle(DS.Palette.border.opacity(0.65))
                        AxisValueLabel()
                            .font(.system(size: 10))
                            .foregroundStyle(DS.Palette.textTertiary)
                    }
                }
                .chartYAxis {
                    AxisMarks(position: .leading) { _ in
                        AxisValueLabel()
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(DS.Palette.textBody)
                    }
                }
                .frame(height: chartHeight)
                .padding(.horizontal, 14)
                .padding(.top, 12)

                summaryStrip(data: data, isCapped: rowOrder.count > 24, totalCount: rowOrder.count)
            }
        }
        .padding(.bottom, 10)
    }

    private func summaryStrip(data: [ChartPoint], isCapped: Bool, totalCount: Int) -> some View {
        let values = data.map(\.value)
        let minPoint = data.min(by: { $0.value < $1.value })
        let maxPoint = data.max(by: { $0.value < $1.value })
        let avg = values.reduce(0, +) / Double(max(1, values.count))

        return HStack(spacing: 14) {
            if let maxPoint {
                statChip(label: "最高", value: "\(maxPoint.label) · \(maxPoint.formatted)")
            }
            if let minPoint, data.count >= 2 {
                statChip(label: "最低", value: "\(minPoint.label) · \(minPoint.formatted)")
            }
            statChip(label: "均值", value: formatCompactNumber(avg))
            Spacer(minLength: 4)
            if isCapped {
                Text("显示前 24 / \(totalCount) 项")
                    .font(DS.Font.micro)
                    .foregroundStyle(DS.Palette.textTertiary)
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 2)
    }

    private func statChip(label: String, value: String) -> some View {
        HStack(spacing: 4) {
            Text(label)
                .font(DS.Font.micro)
                .foregroundStyle(DS.Palette.textTertiary)
            Text(value)
                .font(DS.Font.micro)
                .monospacedDigit()
                .foregroundStyle(DS.Palette.textSecondary)
                .lineLimit(1)
        }
    }

    private func barFill(for value: Double, signed: Bool) -> Color {
        if signed {
            if value > 0 { return DS.Palette.success.opacity(0.85) }
            if value < 0 { return DS.Palette.error.opacity(0.85) }
            return DS.Palette.textTertiary.opacity(0.5)
        }
        return DS.Palette.accent.opacity(0.82)
    }

    private func truncated(_ text: String, limit: Int) -> String {
        guard text.count > limit else { return text }
        return String(text.prefix(limit - 1)) + "…"
    }

    private func formatCompactNumber(_ value: Double) -> String {
        let absVal = abs(value)
        if absVal >= 1_000_000 {
            return String(format: "%.2fM", value / 1_000_000)
        }
        if absVal >= 10_000 {
            return String(format: "%.1fk", value / 1_000)
        }
        if absVal >= 100 {
            return String(format: "%.1f", value)
        }
        return String(format: "%.2f", value)
    }
}

/// Zero-`GeometryReader` value-type layout placing a trailing proportional data bar
/// inside a table cell without creating child geometry subgraphs.
private struct TrailingDataBarLayout: Layout {
    let fraction: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        CGSize(width: proposal.width ?? 0, height: proposal.height ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let bar = subviews.first else { return }
        let horizontalInset: CGFloat = 6
        let verticalInset: CGFloat = 4
        let availableWidth = max(0, bounds.width - horizontalInset * 2)
        let barWidth = min(availableWidth, max(3, floor(availableWidth * fraction)))
        let barHeight = max(0, bounds.height - verticalInset * 2)
        bar.place(
            at: CGPoint(x: bounds.maxX - horizontalInset - barWidth, y: bounds.minY + verticalInset),
            anchor: .topLeading,
            proposal: ProposedViewSize(width: barWidth, height: barHeight)
        )
    }
}
