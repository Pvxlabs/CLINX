import Charts
import Foundation
import SwiftUI

// MARK: - Streaming Structured Visualization Block (```loop-viz)

/// Renders a fenced ` ```loop-viz ` JSON block directly inside the activity stream
/// using native Swift Charts (`line`/`equity`, `bar`/`compare`, `heatmap`/`grid`,
/// `scatter`, `kpi`).
///
/// Design contract:
/// - **Zero-blocking & streaming-safe**: incomplete or malformed JSON gracefully
///   renders as a quiet monospaced preview / code block while streaming, then
///   flips seamlessly to the interactive chart as soon as valid JSON arrives.
/// - **Inspectable**: always offers a one-click `JSON` toggle to inspect or copy
///   the raw specification.
struct LoopVizBlockView: View {
    let rawJSON: String
    let style: TypographyStyle

    @State private var showRawJSON = false
    @Environment(\.isWorkspacePaneDimmed) private var isPaneDimmed

    var body: some View {
        let parsed = LoopVizSpec.parse(rawJSON)
        VStack(alignment: .leading, spacing: 0) {
            if let spec = parsed {
                header(for: spec)
                Divider().overlay(DS.Palette.border.opacity(0.75))
                if showRawJSON {
                    rawCodeBody
                } else {
                    chartBody(for: spec)
                        .padding(.horizontal, 13)
                        .padding(.vertical, 11)
                }
            } else {
                streamingFallbackBody
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(DS.Palette.surfaceSecondary.opacity(isPaneDimmed ? 0.28 : 0.42))
        )
        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(DS.Palette.border.opacity(isPaneDimmed ? 0.45 : 0.9), lineWidth: 1)
        )
        .saturation(isPaneDimmed ? 0.35 : 1.0)
        .opacity(isPaneDimmed ? 0.48 : 1.0)
    }

    // MARK: - Header

    private func header(for spec: LoopVizSpec) -> some View {
        HStack(spacing: 8) {
            Image(systemName: spec.kind.icon)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(DS.Palette.accent)

            VStack(alignment: .leading, spacing: 1) {
                Text(spec.title ?? spec.kind.defaultTitle)
                    .font(DS.Font.bodyEmphasis)
                    .foregroundStyle(DS.Palette.textPrimary)
                    .lineLimit(1)
                if let subtitle = spec.subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(DS.Font.micro)
                        .foregroundStyle(DS.Palette.textTertiary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 8)

            Text(spec.kind.badge)
                .font(DS.Font.mono(8.5, weight: .semibold))
                .foregroundStyle(DS.Palette.textTertiary)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(RoundedRectangle(cornerRadius: 4).fill(DS.Palette.surface))

            Button {
                withAnimation(.easeInOut(duration: 0.14)) {
                    showRawJSON.toggle()
                }
            } label: {
                Text(showRawJSON ? "图表" : "JSON")
                    .font(DS.Font.mono(8.5, weight: .medium))
                    .foregroundStyle(showRawJSON ? DS.Palette.accent : DS.Palette.textSecondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        RoundedRectangle(cornerRadius: 4)
                            .fill(showRawJSON ? DS.Palette.accent.opacity(0.12) : DS.Palette.surface)
                    )
            }
            .buttonStyle(.plain)
            .focusable(false)

            CopyButton(text: rawJSON, label: "Copy JSON")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(DS.Palette.surfaceSecondary.opacity(0.75))
    }

    // MARK: - Chart Dispatch

    @ViewBuilder
    private func chartBody(for spec: LoopVizSpec) -> some View {
        switch spec.kind {
        case .line:
            lineChart(spec)
        case .bar:
            barChart(spec)
        case .heatmap:
            heatmapView(spec)
        case .scatter:
            scatterChart(spec)
        case .kpi:
            kpiStrip(spec)
        }
    }

    // MARK: - Line / Equity Curve Chart

    private func lineChart(_ spec: LoopVizSpec) -> some View {
        let allPoints = spec.series.flatMap(\.points)
        let values = allPoints.map(\.y)
        let hasNegative = values.contains { $0 < 0 }
        let hasPositive = values.contains { $0 > 0 }
        let xTitle = spec.xLabel ?? "X"
        let yTitle = spec.yLabel ?? "Y"
        let singleSeries = spec.series.count == 1
        let finalValue = spec.series.first?.points.last?.y ?? 0
        let singleColor: Color = finalValue >= 0 ? DS.Palette.success : DS.Palette.error

        return VStack(alignment: .leading, spacing: 8) {
            Chart {
                if hasNegative && hasPositive {
                    RuleMark(y: .value("Zero", 0.0))
                        .foregroundStyle(DS.Palette.border)
                        .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 3]))
                }
                if let threshold = spec.threshold {
                    RuleMark(y: .value("Threshold", threshold))
                        .foregroundStyle(DS.Palette.warning.opacity(0.85))
                        .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 3]))
                        .annotation(position: .top, alignment: .trailing) {
                            if let label = spec.thresholdLabel {
                                Text(label)
                                    .font(DS.Font.mono(8.5))
                                    .foregroundStyle(DS.Palette.warning)
                            }
                        }
                }
                if singleSeries, let first = spec.series.first {
                    ForEach(first.points) { point in
                        AreaMark(
                            x: .value(xTitle, point.x),
                            yStart: .value("Base", 0.0),
                            yEnd: .value(yTitle, point.y)
                        )
                        .foregroundStyle(singleColor.opacity(0.14))
                        .interpolationMethod(.catmullRom)

                        LineMark(
                            x: .value(xTitle, point.x),
                            y: .value(yTitle, point.y)
                        )
                        .foregroundStyle(singleColor)
                        .lineStyle(StrokeStyle(lineWidth: 1.8))
                        .interpolationMethod(.catmullRom)
                    }
                } else {
                    ForEach(spec.series) { series in
                        ForEach(series.points) { point in
                            LineMark(
                                x: .value(xTitle, point.x),
                                y: .value(yTitle, point.y)
                            )
                            .foregroundStyle(by: .value("Series", series.name))
                            .lineStyle(StrokeStyle(lineWidth: 1.8))
                            .interpolationMethod(.catmullRom)
                        }
                    }
                }
                ForEach(spec.annotations) { note in
                    RuleMark(x: .value("Event", note.x))
                        .foregroundStyle(note.color.opacity(0.75))
                        .lineStyle(StrokeStyle(lineWidth: 1, dash: [2, 2]))
                        .annotation(position: .top, alignment: .leading) {
                            Text(note.label)
                                .font(DS.Font.mono(8, weight: .semibold))
                                .foregroundStyle(note.color)
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1.5)
                                .background(RoundedRectangle(cornerRadius: 3).fill(note.color.opacity(0.12)))
                        }
                }
            }
            .chartYAxis {
                AxisMarks(position: .leading) { _ in
                    AxisGridLine().foregroundStyle(DS.Palette.border.opacity(0.4))
                    AxisValueLabel().font(.system(size: 8.5, design: .monospaced)).foregroundStyle(DS.Palette.textTertiary)
                }
            }
            .chartXAxis {
                AxisMarks { _ in
                    AxisValueLabel().font(.system(size: 8.5, design: .monospaced)).foregroundStyle(DS.Palette.textTertiary)
                }
            }
            .frame(height: 185)

            if !spec.annotations.isEmpty {
                anomalyBadges(spec.annotations)
            }
        }
    }

    // MARK: - Bar / Multi-Arm Compare Chart

    private func barChart(_ spec: LoopVizSpec) -> some View {
        let singleSeries = spec.series.count == 1
        let xTitle = spec.xLabel ?? "Item"
        let yTitle = spec.yLabel ?? "Value"

        return VStack(alignment: .leading, spacing: 8) {
            Chart {
                if let threshold = spec.threshold {
                    RuleMark(y: .value("Gate", threshold))
                        .foregroundStyle(DS.Palette.warning.opacity(0.85))
                        .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 3]))
                        .annotation(position: .top, alignment: .trailing) {
                            if let label = spec.thresholdLabel {
                                Text(label)
                                    .font(DS.Font.mono(8.5))
                                    .foregroundStyle(DS.Palette.warning)
                            }
                        }
                }
                if singleSeries, let first = spec.series.first {
                    ForEach(first.points) { point in
                        BarMark(
                            x: .value(xTitle, point.x),
                            y: .value(yTitle, point.y)
                        )
                        .foregroundStyle(point.y >= 0 ? DS.Palette.success.opacity(0.82) : DS.Palette.error.opacity(0.82))
                        .cornerRadius(4)
                    }
                } else {
                    ForEach(spec.series) { series in
                        ForEach(series.points) { point in
                            BarMark(
                                x: .value(xTitle, point.x),
                                y: .value(yTitle, point.y)
                            )
                            .position(by: .value("Series", series.name))
                            .foregroundStyle(by: .value("Series", series.name))
                            .cornerRadius(3)
                        }
                    }
                }
            }
            .chartYAxis {
                AxisMarks(position: .leading) { _ in
                    AxisGridLine().foregroundStyle(DS.Palette.border.opacity(0.4))
                    AxisValueLabel().font(.system(size: 8.5, design: .monospaced)).foregroundStyle(DS.Palette.textTertiary)
                }
            }
            .chartXAxis {
                AxisMarks { _ in
                    AxisValueLabel().font(.system(size: 8.5, design: .monospaced)).foregroundStyle(DS.Palette.textSecondary)
                }
            }
            .frame(height: 185)
        }
    }

    // MARK: - Scatter Chart

    private func scatterChart(_ spec: LoopVizSpec) -> some View {
        let points = spec.scatterPoints
        let xTitle = spec.xLabel ?? "X"
        let yTitle = spec.yLabel ?? "Y"

        return Chart {
            if let threshold = spec.threshold {
                RuleMark(y: .value("Threshold", threshold))
                    .foregroundStyle(DS.Palette.warning.opacity(0.8))
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 3]))
            }
            ForEach(points) { pt in
                PointMark(
                    x: .value(xTitle, pt.x),
                    y: .value(yTitle, pt.y)
                )
                .foregroundStyle(pt.y >= 0 ? DS.Palette.success : DS.Palette.error)
                .symbolSize(55)
                .annotation(position: .top, spacing: 2) {
                    if let label = pt.label, !label.isEmpty {
                        Text(label)
                            .font(DS.Font.mono(8))
                            .foregroundStyle(DS.Palette.textSecondary)
                            .lineLimit(1)
                    }
                }
            }
        }
        .chartYAxis {
            AxisMarks(position: .leading) { _ in
                AxisGridLine().foregroundStyle(DS.Palette.border.opacity(0.4))
                AxisValueLabel().font(.system(size: 8.5, design: .monospaced)).foregroundStyle(DS.Palette.textTertiary)
            }
        }
        .chartXAxis {
            AxisMarks { _ in
                AxisGridLine().foregroundStyle(DS.Palette.border.opacity(0.3))
                AxisValueLabel().font(.system(size: 8.5, design: .monospaced)).foregroundStyle(DS.Palette.textTertiary)
            }
        }
        .frame(height: 190)
    }

    // MARK: - 2D Parameter Heatmap

    private func heatmapView(_ spec: LoopVizSpec) -> some View {
        let xs = spec.heatmapXs
        let ys = spec.heatmapYs
        let lookup = Dictionary(uniqueKeysWithValues: spec.heatmapCells.map { ("\($0.x)||\($0.y)", $0.value) })
        let maxAbs = max(1e-9, spec.heatmapCells.map { abs($0.value) }.max() ?? 1.0)

        return ScrollView(.horizontal, showsIndicators: true) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 3) {
                    Text(spec.yLabel ?? "")
                        .font(DS.Font.mono(8.5, weight: .semibold))
                        .foregroundStyle(DS.Palette.textTertiary)
                        .frame(width: 78, alignment: .leading)
                    ForEach(xs, id: \.self) { x in
                        Text(x)
                            .font(DS.Font.mono(8.5, weight: .semibold))
                            .foregroundStyle(DS.Palette.textSecondary)
                            .frame(width: 68, alignment: .center)
                            .lineLimit(1)
                    }
                }
                ForEach(ys, id: \.self) { y in
                    HStack(spacing: 3) {
                        Text(y)
                            .font(DS.Font.mono(8.5, weight: .medium))
                            .foregroundStyle(DS.Palette.textSecondary)
                            .frame(width: 78, alignment: .leading)
                            .lineLimit(1)
                        ForEach(xs, id: \.self) { x in
                            if let value = lookup["\(x)||\(y)"] {
                                let ratio = min(1.0, abs(value) / maxAbs)
                                let baseColor: Color = value >= 0 ? DS.Palette.success : DS.Palette.error
                                Text(Self.formatNum(value, unit: spec.unit))
                                    .font(DS.Font.mono(9, weight: .semibold))
                                    .monospacedDigit()
                                    .foregroundStyle(DS.Palette.textPrimary)
                                    .frame(width: 68, height: 28)
                                    .background(
                                        RoundedRectangle(cornerRadius: 4)
                                            .fill(baseColor.opacity(0.12 + 0.42 * ratio))
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 4)
                                            .strokeBorder(baseColor.opacity(0.28), lineWidth: 0.6)
                                    )
                            } else {
                                Text("—")
                                    .font(DS.Font.mono(8.5))
                                    .foregroundStyle(DS.Palette.textTertiary)
                                    .frame(width: 68, height: 28)
                                    .background(RoundedRectangle(cornerRadius: 4).fill(DS.Palette.surface.opacity(0.5)))
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: - KPI Cards Strip

    private func kpiStrip(_ spec: LoopVizSpec) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 132), spacing: 8)], alignment: .leading, spacing: 8) {
            ForEach(spec.kpis) { kpi in
                VStack(alignment: .leading, spacing: 3) {
                    Text(kpi.label)
                        .font(DS.Font.mono(8.5))
                        .foregroundStyle(DS.Palette.textTertiary)
                        .lineLimit(1)
                    Text(kpi.value)
                        .font(DS.Font.mono(13, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(kpi.accentColor)
                        .lineLimit(1)
                    if let delta = kpi.delta, !delta.isEmpty {
                        Text(delta)
                            .font(DS.Font.mono(8.5, weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(kpi.deltaColor)
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 9)
                .padding(.vertical, 7)
                .background(RoundedRectangle(cornerRadius: 6).fill(DS.Palette.surface))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(DS.Palette.border.opacity(0.8), lineWidth: 0.8))
            }
        }
    }

    // MARK: - Helpers

    private func anomalyBadges(_ notes: [LoopVizAnnotation]) -> some View {
        HStack(spacing: 6) {
            ForEach(notes.prefix(5)) { note in
                HStack(spacing: 3) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 8))
                    Text("\(note.x): \(note.label)")
                        .font(DS.Font.mono(8.5, weight: .medium))
                        .lineLimit(1)
                }
                .foregroundStyle(note.color)
                .padding(.horizontal, 6)
                .padding(.vertical, 2.5)
                .background(RoundedRectangle(cornerRadius: 4).fill(note.color.opacity(0.12)))
            }
            Spacer(minLength: 0)
        }
    }

    private var rawCodeBody: some View {
        SelectableInlineTextView(
            text: rawJSON,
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
    }

    private var streamingFallbackBody: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "chart.xyaxis.line")
                    .font(.system(size: 9.5))
                    .foregroundStyle(DS.Palette.textTertiary)
                Text("loop-viz")
                    .font(DS.Font.mono(9, weight: .semibold))
                    .foregroundStyle(DS.Palette.textTertiary)
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)
            rawCodeBody
        }
    }

    private static func formatNum(_ v: Double, unit: String?) -> String {
        let base = abs(v.truncatingRemainder(dividingBy: 1)) < 1e-6 && abs(v) < 1e9
            ? String(Int64(v.rounded()))
            : String(format: "%+.2f", v)
        if let unit, !unit.isEmpty { return "\(base)\(unit)" }
        return base
    }
}

// MARK: - LoopViz JSON Parser

enum LoopVizKind: String {
    case line, bar, heatmap, scatter, kpi

    init(raw: String) {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "line", "equity", "curve", "area", "sparkline": self = .line
        case "bar", "bars", "compare", "column": self = .bar
        case "heatmap", "grid", "matrix": self = .heatmap
        case "scatter", "xy": self = .scatter
        case "kpi", "kpis", "cards", "metrics": self = .kpi
        default: self = .bar
        }
    }

    var icon: String {
        switch self {
        case .line: return "chart.xyaxis.line"
        case .bar: return "chart.bar.xaxis"
        case .heatmap: return "square.grid.3x3.fill"
        case .scatter: return "chart.dots.scatter"
        case .kpi: return "rectangle.grid.2x2"
        }
    }

    var badge: String { rawValue.uppercased() }

    var defaultTitle: String {
        switch self {
        case .line: return "Equity / Trend"
        case .bar: return "Comparison"
        case .heatmap: return "Parameter Grid"
        case .scatter: return "Scatter"
        case .kpi: return "Key Metrics"
        }
    }
}

struct LoopVizPoint: Identifiable {
    let id: String
    let x: String
    let y: Double
}

struct LoopVizSeries: Identifiable {
    let id: String
    let name: String
    let points: [LoopVizPoint]
}

struct LoopVizScatterPoint: Identifiable {
    let id: String
    let x: Double
    let y: Double
    let label: String?
}

struct LoopVizHeatmapCell {
    let x: String
    let y: String
    let value: Double
}

struct LoopVizAnnotation: Identifiable {
    let id: String
    let x: String
    let label: String
    let severity: String

    var color: Color {
        switch severity.lowercased() {
        case "error", "critical", "fail": return DS.Palette.error
        case "warn", "warning", "marginal": return DS.Palette.warning
        default: return DS.Palette.accent
        }
    }
}

struct LoopVizKPI: Identifiable {
    let id: String
    let label: String
    let value: String
    let delta: String?
    let status: String?

    var accentColor: Color {
        if let status = status?.lowercased() {
            if status == "pass" || status == "ok" || status == "good" { return DS.Palette.success }
            if status == "fail" || status == "no_go" || status == "bad" { return DS.Palette.error }
            if status == "warn" || status == "marginal" { return DS.Palette.warning }
        }
        let t = value.trimmingCharacters(in: .whitespaces)
        if t.hasPrefix("+") { return DS.Palette.success }
        if t.hasPrefix("-") { return DS.Palette.error }
        return DS.Palette.textPrimary
    }

    var deltaColor: Color {
        guard let d = delta?.trimmingCharacters(in: .whitespaces) else { return DS.Palette.textTertiary }
        if d.hasPrefix("+") { return DS.Palette.success }
        if d.hasPrefix("-") { return DS.Palette.error }
        return DS.Palette.textSecondary
    }
}

struct LoopVizSpec {
    let kind: LoopVizKind
    let title: String?
    let subtitle: String?
    let xLabel: String?
    let yLabel: String?
    let unit: String?
    let threshold: Double?
    let thresholdLabel: String?
    let series: [LoopVizSeries]
    let scatterPoints: [LoopVizScatterPoint]
    let heatmapCells: [LoopVizHeatmapCell]
    let heatmapXs: [String]
    let heatmapYs: [String]
    let annotations: [LoopVizAnnotation]
    let kpis: [LoopVizKPI]

    static func parse(_ raw: String) -> LoopVizSpec? {
        guard let data = raw.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        let typeStr = (json["type"] as? String) ?? (json["kind"] as? String) ?? "bar"
        let kind = LoopVizKind(raw: typeStr)
        let title = json["title"] as? String
        let subtitle = json["subtitle"] as? String
        let xLabel = (json["x_label"] as? String) ?? (json["xLabel"] as? String)
        let yLabel = (json["y_label"] as? String) ?? (json["yLabel"] as? String)
        let unit = json["unit"] as? String
        let threshold = asDouble(json["threshold"])
        let thresholdLabel = (json["threshold_label"] as? String) ?? (json["thresholdLabel"] as? String)

        var annotations: [LoopVizAnnotation] = []
        if let rawNotes = json["annotations"] as? [[String: Any]] {
            for (idx, item) in rawNotes.enumerated() {
                let x = asString(item["x"]) ?? "\(idx)"
                let label = (item["label"] as? String) ?? (item["text"] as? String) ?? "Alert"
                let sev = (item["severity"] as? String) ?? "warn"
                annotations.append(LoopVizAnnotation(id: "n-\(idx)", x: x, label: label, severity: sev))
            }
        }

        // KPI mode
        if kind == .kpi {
            var kpis: [LoopVizKPI] = []
            if let items = (json["items"] as? [[String: Any]]) ?? (json["kpis"] as? [[String: Any]]) {
                for (idx, item) in items.enumerated() {
                    let label = (item["label"] as? String) ?? (item["name"] as? String) ?? "Metric"
                    let val = asString(item["value"]) ?? "—"
                    let delta = item["delta"] as? String
                    let status = item["status"] as? String
                    kpis.append(LoopVizKPI(id: "k-\(idx)", label: label, value: val, delta: delta, status: status))
                }
            }
            guard !kpis.isEmpty else { return nil }
            return LoopVizSpec(
                kind: kind, title: title, subtitle: subtitle, xLabel: xLabel, yLabel: yLabel,
                unit: unit, threshold: threshold, thresholdLabel: thresholdLabel,
                series: [], scatterPoints: [], heatmapCells: [], heatmapXs: [], heatmapYs: [],
                annotations: annotations, kpis: kpis
            )
        }

        // Heatmap mode
        if kind == .heatmap {
            var cells: [LoopVizHeatmapCell] = []
            var xs: [String] = []
            var ys: [String] = []
            if let rawCells = (json["cells"] as? [[String: Any]]) ?? (json["data"] as? [[String: Any]]) {
                for item in rawCells {
                    guard let x = asString(item["x"]),
                          let y = asString(item["y"]),
                          let v = asDouble(item["value"] ?? item["v"] ?? item["z"]) else { continue }
                    if !xs.contains(x) { xs.append(x) }
                    if !ys.contains(y) { ys.append(y) }
                    cells.append(LoopVizHeatmapCell(x: x, y: y, value: v))
                }
            }
            guard !cells.isEmpty else { return nil }
            return LoopVizSpec(
                kind: kind, title: title, subtitle: subtitle, xLabel: xLabel, yLabel: yLabel,
                unit: unit, threshold: threshold, thresholdLabel: thresholdLabel,
                series: [], scatterPoints: [], heatmapCells: cells, heatmapXs: xs, heatmapYs: ys,
                annotations: annotations, kpis: []
            )
        }

        // Scatter mode
        if kind == .scatter {
            var pts: [LoopVizScatterPoint] = []
            if let rawPts = (json["points"] as? [[String: Any]]) ?? (json["data"] as? [[String: Any]]) {
                for (idx, item) in rawPts.enumerated() {
                    guard let x = asDouble(item["x"]), let y = asDouble(item["y"]) else { continue }
                    pts.append(LoopVizScatterPoint(
                        id: "s-\(idx)", x: x, y: y,
                        label: (item["label"] as? String) ?? (item["name"] as? String)
                    ))
                }
            }
            guard !pts.isEmpty else { return nil }
            return LoopVizSpec(
                kind: kind, title: title, subtitle: subtitle, xLabel: xLabel, yLabel: yLabel,
                unit: unit, threshold: threshold, thresholdLabel: thresholdLabel,
                series: [], scatterPoints: pts, heatmapCells: [], heatmapXs: [], heatmapYs: [],
                annotations: annotations, kpis: []
            )
        }

        // Line / Bar series parsing (supports `series: [...]`, `data: [{x, y}]`, or `values: [Double]`)
        var parsedSeries: [LoopVizSeries] = []
        if let rawSeries = json["series"] as? [[String: Any]] {
            for (sIdx, item) in rawSeries.enumerated() {
                let name = (item["name"] as? String) ?? "Series \(sIdx + 1)"
                let pts = parsePoints(from: item["data"] ?? item["points"] ?? item["values"], prefix: "s\(sIdx)")
                if !pts.isEmpty {
                    parsedSeries.append(LoopVizSeries(id: "ser-\(sIdx)", name: name, points: pts))
                }
            }
        } else {
            let pts = parsePoints(from: json["data"] ?? json["points"] ?? json["values"], prefix: "s0")
            if !pts.isEmpty {
                parsedSeries.append(LoopVizSeries(id: "ser-0", name: yLabel ?? "Value", points: pts))
            }
        }
        guard !parsedSeries.isEmpty else { return nil }

        return LoopVizSpec(
            kind: kind, title: title, subtitle: subtitle, xLabel: xLabel, yLabel: yLabel,
            unit: unit, threshold: threshold, thresholdLabel: thresholdLabel,
            series: parsedSeries, scatterPoints: [], heatmapCells: [], heatmapXs: [], heatmapYs: [],
            annotations: annotations, kpis: []
        )
    }

    private static func parsePoints(from raw: Any?, prefix: String) -> [LoopVizPoint] {
        if let nums = raw as? [Any] {
            var out: [LoopVizPoint] = []
            for (idx, el) in nums.enumerated() {
                if let v = asDouble(el) {
                    out.append(LoopVizPoint(id: "\(prefix)-\(idx)", x: "\(idx + 1)", y: v))
                } else if let obj = el as? [String: Any],
                          let v = asDouble(obj["y"] ?? obj["value"] ?? obj["v"]) {
                    let x = asString(obj["x"] ?? obj["label"] ?? obj["name"]) ?? "\(idx + 1)"
                    out.append(LoopVizPoint(id: "\(prefix)-\(idx)", x: x, y: v))
                }
            }
            return out
        }
        return []
    }

    private static func asDouble(_ raw: Any?) -> Double? {
        if let d = raw as? Double, d.isFinite { return d }
        if let i = raw as? Int { return Double(i) }
        if let n = raw as? NSNumber {
            let d = n.doubleValue
            return d.isFinite ? d : nil
        }
        if let s = raw as? String { return Double(s.trimmingCharacters(in: .whitespaces)) }
        return nil
    }

    private static func asString(_ raw: Any?) -> String? {
        if let s = raw as? String { return s }
        if let i = raw as? Int { return String(i) }
        if let d = raw as? Double {
            return abs(d.truncatingRemainder(dividingBy: 1)) < 1e-9 ? String(Int64(d.rounded())) : String(d)
        }
        return nil
    }
}
