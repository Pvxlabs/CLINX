import Charts
import Foundation
import SwiftUI

// MARK: - Managed jobs panel (Horizontal master bar + expandable parallel visualizer)

/// Live view of a task's managed long-running jobs (`stage == "WAITING_JOBS"` or terminal history).
///
/// Default presentation is a compact horizontal progress bar with aggregated resources, ETA,
/// and live-ticking summary metrics. Clicking the bar expands the parallel execution visualizer
/// (by worker/core, symbol, or plan arm), live statistics grid, and auxiliary details.
struct ManagedJobsPanelView<TrailingControls: View>: View {
    let jobs: [ManagedJob]
    /// All conversation turns belonging to the current task page, used to compute
    /// cumulative task runtime across follow-up turns.
    let turns: [ObservedTask]
    /// Upper bound on the expanded drawer body height; defaults to `maxExpandedListHeight`
    /// and can be tightened dynamically by the hosting pane height.
    let maxExpandedHeight: CGFloat
    /// Optional host-side cancellation (`loop-job cancel --job <ref>`). `nil` hides
    /// the Stop control; the view stays a pure reader when no action is wired.
    var onCancel: (@MainActor (ManagedJob) async -> String?)?
    private let hasTrailingControls: Bool
    private let trailingControls: TrailingControls

    static var barHeight: CGFloat { 32 }
    static var cornerRadius: CGFloat { DS.Glass.cornerRadius }
    static var maxExpandedListHeight: CGFloat { 360 }

    @State private var expanded = false
    @State private var showSupersededRetries = false
    @State private var expandedContentHeight: CGFloat = 0
    @State private var cancelTarget: ManagedJob?
    @State private var cancelling: Set<String> = []
    @State private var cancelError: String?

    init(
        jobs: [ManagedJob],
        turns: [ObservedTask] = [],
        maxExpandedHeight: CGFloat = ManagedJobsPanelView<EmptyView>.maxExpandedListHeight,
        onCancel: (@MainActor (ManagedJob) async -> String?)? = nil,
        @ViewBuilder trailingControls: () -> TrailingControls
    ) {
        self.jobs = jobs
        self.turns = turns
        self.maxExpandedHeight = max(140, maxExpandedHeight)
        self.onCancel = onCancel
        self.hasTrailingControls = TrailingControls.self != EmptyView.self
        self.trailingControls = trailingControls()
    }

    /// Cumulative wall-clock running time across all turns on the current task page.
    /// Finished turns contribute their recorded duration; any active turn continues
    /// ticking live and accumulates as the agent resumes work.
    static func cumulativeTaskElapsedSeconds(turns: [ObservedTask], jobs: [ManagedJob] = [], now: Date = Date()) -> Int? {
        if !turns.isEmpty {
            var total = 0
            var hasAny = false
            for turn in turns {
                let stateUpper = turn.state.uppercased()
                let isTurnActive = stateUpper == "RUNNING"
                    || stateUpper == "QUEUED"
                    || turn.codexRunning
                    || turn.jobs.contains(where: \.isActive)
                if isTurnActive {
                    let startDate = turn.timestamps.startedAt.flatMap(TimestampParser.date(from:))
                        ?? turn.timestamps.createdAt.flatMap(TimestampParser.date(from:))
                    let liveElapsed = startDate.map { max(0, Int(now.timeIntervalSince($0).rounded())) }
                    let recorded = max(0, turn.elapsedSeconds ?? 0)
                    let value = max(recorded, liveElapsed ?? 0)
                    if liveElapsed != nil || turn.elapsedSeconds != nil {
                        total += value
                        hasAny = true
                    }
                } else if let recorded = turn.elapsedSeconds, recorded >= 0 {
                    total += recorded
                    hasAny = true
                } else if let start = (turn.timestamps.startedAt ?? turn.timestamps.createdAt).flatMap(TimestampParser.date(from:)),
                          let end = (turn.timestamps.completedAt ?? turn.timestamps.updatedAt).flatMap(TimestampParser.date(from:)) {
                    total += max(0, Int(end.timeIntervalSince(start).rounded()))
                    hasAny = true
                }
            }
            if hasAny { return total }
        }
        let jobSum = jobs.compactMap(\.elapsedSeconds).reduce(0, +)
        return jobSum > 0 ? jobSum : nil
    }

    private var isTaskActive: Bool {
        if !activeJobs.isEmpty { return true }
        return turns.contains { turn in
            let s = turn.state.uppercased()
            return s == "RUNNING" || s == "QUEUED" || turn.codexRunning
        }
    }

    /// Computes a bounded expanded body height from the hosting pane height.
    static func clampedExpandedHeight(forPaneHeight paneHeight: CGFloat) -> CGFloat {
        guard paneHeight > 0 else { return maxExpandedListHeight }
        return min(maxExpandedListHeight, max(160, floor(paneHeight * 0.48)))
    }

    /// Resolves the actual expanded job list height so short lists fit tightly
    /// without dead vertical space while long lists cap at `maxHeight` and scroll.
    static func resolvedExpandedHeight(
        contentHeight: CGFloat,
        jobCount: Int,
        maxHeight: CGFloat
    ) -> CGFloat {
        let cap = max(44, maxHeight)
        if contentHeight > 0 {
            return min(ceil(contentHeight), cap)
        }
        let rows = max(1, jobCount)
        let estimated = CGFloat(rows) * 34 + CGFloat(max(0, rows - 1)) * 6
        return min(estimated, cap)
    }

    private static func normalizedRetryKey(_ job: ManagedJob) -> String {
        job.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// Earlier failed/cancelled attempts that have already been superseded by a newer retry
    /// of the exact same job name within the task/thread.
    private var supersededRetryIDs: Set<String> {
        var latestIndexByKey: [String: Int] = [:]
        for (idx, job) in jobs.enumerated() {
            let key = Self.normalizedRetryKey(job)
            if !key.isEmpty { latestIndexByKey[key] = idx }
        }
        var hidden: Set<String> = []
        for (idx, job) in jobs.enumerated() {
            guard job.status == .failed || job.status == .cancelled else { continue }
            let key = Self.normalizedRetryKey(job)
            if let latest = latestIndexByKey[key], latest > idx {
                hidden.insert(job.jobRef)
            }
        }
        return hidden
    }

    /// Active & latest canonical jobs (excluding superseded failed retries), sorted with running jobs first.
    private var displayJobs: [ManagedJob] {
        let hidden = supersededRetryIDs
        let filtered = jobs.filter { !hidden.contains($0.jobRef) }
        let active = filtered.filter(\.isActive)
        let inactive = filtered.filter { !$0.isActive }
        return active + inactive
    }

    private var supersededJobs: [ManagedJob] {
        let hidden = supersededRetryIDs
        return jobs.filter { hidden.contains($0.jobRef) }
    }

    private var activeJobs: [ManagedJob] { displayJobs.filter(\.isActive) }
    private var completedJobs: [ManagedJob] { displayJobs.filter { $0.status == .completed } }
    private var failedJobs: [ManagedJob] { displayJobs.filter { $0.status == .failed } }
    private var primaryJob: ManagedJob? { activeJobs.first ?? displayJobs.first }

    /// Overall progress fraction across canonical jobs (weighted by job count or single job fraction).
    private var overallFraction: Double? {
        if displayJobs.count == 1 { return displayJobs[0].progressFraction }
        guard !displayJobs.isEmpty else { return nil }
        let total = displayJobs.reduce(0.0) { acc, job in
            if job.status == .completed { return acc + 1.0 }
            return acc + (job.progressFraction ?? 0.0)
        }
        return min(1.0, max(0.0, total / Double(displayJobs.count)))
    }

    private var overallProgressLabel: String {
        if displayJobs.count == 1, let job = displayJobs.first {
            if let text = job.progressText { return text }
            return job.isActive ? "Running…" : job.status.label
        }
        let done = completedJobs.count
        var parts = ["\(done)/\(displayJobs.count) jobs"]
        if !activeJobs.isEmpty { parts.append("\(activeJobs.count) running") }
        if !failedJobs.isEmpty { parts.append("\(failedJobs.count) failed") }
        if let f = overallFraction { parts.append("\(Int((f * 100).rounded()))%") }
        return parts.joined(separator: " · ")
    }

    private var compactProgressLabel: String {
        if displayJobs.count == 1, let job = displayJobs.first {
            if let f = overallFraction { return "\(Int((f * 100).rounded()))%" }
            if let text = job.progressText { return text }
            return job.isActive ? "Running" : job.status.label
        }
        let done = completedJobs.count
        if let f = overallFraction {
            return "\(done)/\(displayJobs.count) · \(Int((f * 100).rounded()))%"
        }
        return "\(done)/\(displayJobs.count)"
    }

    private var totalCpuText: String? {
        let sum = activeJobs.compactMap(\.cpuPct).reduce(0, +)
        guard sum > 0 else { return nil }
        return sum >= 100 ? String(format: "%.1fc", sum / 100.0) : String(format: "%.0f%%", sum)
    }

    private var totalRssText: String? {
        let sum = activeJobs.compactMap(\.rssBytes).reduce(0, +)
        guard sum > 0 else { return nil }
        return ManagedJob.formatBytes(sum)
    }

    private var aggregateEtaText: String? {
        guard !activeJobs.isEmpty else { return nil }
        let etas = activeJobs.compactMap(\.effectiveEtaSeconds)
        guard let maxEta = etas.max() else { return nil }
        return "ETA \(ManagedJob.formatElapsed(maxEta))"
    }

    private var aggregateElapsedText: String? {
        let maxElapsed = displayJobs.compactMap(\.elapsedSeconds).max()
        return maxElapsed.map(ManagedJob.formatElapsed)
    }

    /// Top 4 live-updating metrics surfaced inside the expanded drawer header.
    private var stripMetrics: [ManagedJobDisplayRow] {
        guard let job = primaryJob else { return [] }
        let rows = job.metricRows
        guard !rows.isEmpty else { return [] }
        let priority = ["fills", "net_usd", "net_bp", "maker_pct", "sharpe", "pnl_usd", "win_rate"]
        let prioritized = priority.compactMap { key in
            rows.first { $0.key.lowercased() == key }
        }
        let remainder = rows.filter { row in
            !prioritized.contains(where: { $0.key == row.key })
        }
        return Array((prioritized + remainder).prefix(4))
    }

    private var masterTitle: String {
        if displayJobs.count == 1, let job = displayJobs.first { return job.name }
        if !activeJobs.isEmpty { return "\(activeJobs.count) running · \(displayJobs.count) jobs" }
        if !failedJobs.isEmpty { return "\(failedJobs.count) failed · \(displayJobs.count) jobs" }
        return "\(displayJobs.count) jobs completed"
    }

    private var masterStatus: ManagedJobStatus {
        if !activeJobs.isEmpty { return .running }
        if !failedJobs.isEmpty { return .failed }
        if let first = displayJobs.first { return first.status }
        return .unknown
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            masterBar

            if expanded {
                VStack(alignment: .leading, spacing: 8) {
                    Divider()
                        .overlay(DS.Palette.divider.opacity(0.85))

                    if displayJobs.count > 1 {
                        expandedSummaryRow
                    }

                    expandedJobsContainer

                    if let cancelError {
                        cancelErrorRow(cancelError)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 10)
                .transition(.asymmetric(
                    insertion: .opacity.combined(with: .move(edge: .top)),
                    removal: .opacity
                ))
            } else if let cancelError {
                cancelErrorRow(cancelError)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 8)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .loopGlassSurface(cornerRadius: Self.cornerRadius, elevated: expanded)
        .alert("Stop job?",
               isPresented: Binding(get: { cancelTarget != nil },
                                    set: { if !$0 { cancelTarget = nil } }),
               presenting: cancelTarget) { job in
            Button("Stop Job", role: .destructive) { stop(job) }
            Button("Cancel", role: .cancel) { cancelTarget = nil }
        } message: { job in
            Text("Send SIGTERM/SIGKILL to “\(job.name)” (\(job.jobRef)) on the task host? "
                 + "The agent resumes once the job is cancelled.")
        }
    }

    private func cancelErrorRow(_ message: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 10))
            Text(message)
                .font(DS.Font.meta)
                .lineLimit(2)
            Spacer(minLength: 0)
            Button {
                self.cancelError = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .semibold))
            }
            .buttonStyle(.plain)
            .focusable(false)
            .help("Dismiss")
        }
        .foregroundStyle(DS.Palette.error)
    }

    private var expandedSummaryRow: some View {
        HStack(spacing: 8) {
            SegmentedProgressTrack(
                fraction: overallFraction,
                isActive: !activeJobs.isEmpty,
                isFailed: !failedJobs.isEmpty && activeJobs.isEmpty,
                lanes: primaryJob?.progressLanes ?? []
            )
            .frame(height: 5)

            Text(overallProgressLabel)
                .font(DS.Font.mono(9.5, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(DS.Palette.textSecondary)
                .lineLimit(1)
        }
        .padding(.horizontal, 2)
    }

    private var resolvedExpandedListHeight: CGFloat {
        Self.resolvedExpandedHeight(
            contentHeight: expandedContentHeight,
            jobCount: displayJobs.count,
            maxHeight: maxExpandedHeight
        )
    }

    private var expandedNeedsScroll: Bool {
        expandedContentHeight > maxExpandedHeight + 1
    }

    @ViewBuilder
    private var expandedJobsContainer: some View {
        // Measure the intrinsic job list height and size the scroll container to match
        // tightly (zero top/bottom dead space), capping at `maxExpandedHeight` so long
        // lists scroll without taking over the pane.
        ScrollView(.vertical, showsIndicators: expandedNeedsScroll) {
            VStack(alignment: .leading, spacing: 6) {
                expandedJobsRows
            }
            .padding(.trailing, expandedNeedsScroll ? 4 : 0)
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .onGeometryChange(for: CGFloat.self) { proxy in
                ceil(proxy.size.height)
            } action: { newHeight in
                if newHeight > 0, abs(expandedContentHeight - newHeight) > 0.5 {
                    expandedContentHeight = newHeight
                }
            }
        }
        .scrollDisabled(!expandedNeedsScroll)
        .frame(height: resolvedExpandedListHeight, alignment: .top)
        .onChange(of: expanded) { _, isExpanded in
            if !isExpanded { expandedContentHeight = 0 }
        }
    }

    @ViewBuilder
    private var expandedJobsRows: some View {
        ForEach(displayJobs) { job in
            ManagedJobDetailCardView(
                job: job,
                isCancelling: cancelling.contains(job.jobRef),
                onStop: (onCancel != nil && job.isActive) ? { cancelTarget = job } : nil
            )
        }

        if !supersededJobs.isEmpty {
            Button {
                withAnimation(.easeInOut(duration: 0.14)) {
                    showSupersededRetries.toggle()
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 8, weight: .semibold))
                        .rotationEffect(.degrees(showSupersededRetries ? 90 : 0))
                    Text("历史重试记录 (\(supersededJobs.count))")
                        .font(DS.Font.micro)
                }
                .foregroundStyle(DS.Palette.textTertiary)
            }
            .buttonStyle(.plain)
            .focusable(false)
            .padding(.top, 2)

            if showSupersededRetries {
                ForEach(supersededJobs) { job in
                    ManagedJobDetailCardView(
                        job: job,
                        isCancelling: false,
                        onStop: nil
                    )
                    .opacity(0.72)
                }
            }
        }
    }

    // MARK: - Single-Line Glass Master Bar (32pt, flush with floating control buttons)

    private var masterBar: some View {
        HStack(spacing: 0) {
            Button {
                withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
                    expanded.toggle()
                }
            } label: {
                ViewThatFits(in: .horizontal) {
                    masterBarContent(showTelemetry: true, showFullTelemetry: true)
                    masterBarContent(showTelemetry: true, showFullTelemetry: false)
                    masterBarContent(showTelemetry: false, showFullTelemetry: false)
                }
                .padding(.leading, 11)
                .padding(.trailing, hasTrailingControls ? 8 : 11)
                .frame(maxWidth: .infinity, minHeight: Self.barHeight, maxHeight: Self.barHeight, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusable(false)
            .help(expanded ? "收起长任务进度" : "点击展开长任务进度")

            if onCancel != nil, displayJobs.count == 1, let job = activeJobs.first {
                stopButton(job: job, action: { cancelTarget = job })
                    .padding(.trailing, hasTrailingControls ? 6 : 8)
            }

            if hasTrailingControls {
                Rectangle()
                    .fill(Color.primary.opacity(0.14))
                    .frame(width: 1, height: 16)

                HStack(spacing: 2) {
                    trailingControls
                }
                .padding(.leading, 4)
                .padding(.trailing, 3)
            }
        }
        .frame(height: Self.barHeight)
    }

    private func masterBarContent(showTelemetry: Bool, showFullTelemetry: Bool) -> some View {
        HStack(spacing: 7) {
            if masterStatus.isActive {
                LayerSpinner(color: DS.Palette.running)
                    .frame(width: 11, height: 11)
            } else {
                StatusGlyphView(glyph: masterStatus.glyph, color: masterStatus.color, size: 10)
            }

            if displayJobs.contains(where: \.isExperiment) {
                Text("EXP")
                    .font(DS.Font.mono(8.5, weight: .bold))
                    .tracking(0.5)
                    .foregroundStyle(DS.Palette.accent)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(RoundedRectangle(cornerRadius: 4).fill(DS.Palette.accent.opacity(0.14)))
                    .fixedSize()
            }

            Text(masterTitle)
                .interfaceFont(size: 12, weight: .medium)
                .foregroundStyle(DS.Palette.textPrimary)
                .lineLimit(1)
                .truncationMode(.tail)
                .layoutPriority(2)

            if showTelemetry {
                if showFullTelemetry, let workers = primaryJob?.workersText, masterStatus.isActive {
                    pillBadge(workers, icon: "square.grid.2x2")
                }
                if let cpu = totalCpuText {
                    pillBadge(cpu, icon: "cpu")
                }
                if let rss = totalRssText {
                    pillBadge(rss, icon: "memorychip")
                }
                if showFullTelemetry, let rate = primaryJob?.rateText, masterStatus.isActive {
                    pillBadge(rate, icon: "gauge.with.dots.needle.67percent")
                }
                if let eta = aggregateEtaText {
                    pillBadge(eta, icon: "hourglass", accent: DS.Palette.running)
                }
            }

            Spacer(minLength: 4)

            if showFullTelemetry, let gate = primaryJob?.advisoryGate {
                advisoryGatePill(gate)
            }
            if showTelemetry, let anomalies = primaryJob?.anomalies, !anomalies.isEmpty {
                pillBadge("\(anomalies.count)", icon: "exclamationmark.triangle.fill", accent: DS.Palette.warning)
            }

            if displayJobs.count == 1, let job = primaryJob, job.isTerminal, let exit = job.exitCode {
                Text("exit \(exit)")
                    .font(DS.Font.mono(9.5, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(exit == 0 ? DS.Palette.success : DS.Palette.error)
                    .fixedSize()
            }

            cumulativeElapsedLabel

            Image(systemName: "chevron.down")
                .font(.system(size: 8.5, weight: .semibold))
                .foregroundStyle(DS.Palette.textSecondary)
                .rotationEffect(.degrees(expanded ? 180 : 0))
        }
    }

    @ViewBuilder
    private var cumulativeElapsedLabel: some View {
        if isTaskActive {
            SwiftUI.TimelineView(.periodic(from: .now, by: 1)) { context in
                if let seconds = Self.cumulativeTaskElapsedSeconds(turns: turns, jobs: displayJobs, now: context.date) {
                    elapsedReadout(seconds)
                }
            }
        } else if let seconds = Self.cumulativeTaskElapsedSeconds(turns: turns, jobs: displayJobs) {
            elapsedReadout(seconds)
        }
    }

    private func elapsedReadout(_ seconds: Int) -> some View {
        HStack(spacing: 3.5) {
            Image(systemName: "clock")
                .font(.system(size: 8.5))
            Text(ManagedJob.formatElapsed(seconds))
                .font(DS.Font.mono(9.5, weight: .medium))
                .monospacedDigit()
        }
        .foregroundStyle(DS.Palette.textSecondary)
        .fixedSize()
        .help("当前任务累计运行时间")
    }

    private func pillBadge(_ text: String, icon: String, accent: Color? = nil) -> some View {
        HStack(spacing: 3) {
            Image(systemName: icon)
                .font(.system(size: 8))
            Text(text)
                .font(DS.Font.mono(9))
                .monospacedDigit()
        }
        .foregroundStyle(accent ?? DS.Palette.textSecondary)
        .padding(.horizontal, 5)
        .padding(.vertical, 2)
        .background(Capsule()
            .fill((accent ?? Color.primary).opacity(accent != nil ? 0.14 : 0.06)))
        .fixedSize()
    }

    private func stopButton(job: ManagedJob, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 3) {
                Image(systemName: "stop.circle")
                    .font(.system(size: 9.5))
                Text("Stop")
                    .font(DS.Font.mono(9, weight: .medium))
            }
            .foregroundStyle(DS.Palette.error)
            .padding(.horizontal, 6)
            .frame(height: 20)
            .background(Capsule()
                .fill(DS.Palette.error.opacity(0.12)))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .disabled(cancelling.contains(job.jobRef))
        .opacity(cancelling.contains(job.jobRef) ? 0.55 : 1)
        .help("Run loop-job cancel --job \(job.jobRef)")
    }

    private func stop(_ job: ManagedJob) {
        guard let onCancel else { return }
        cancelError = nil
        cancelling.insert(job.jobRef)
        Task { @MainActor in
            let message = await onCancel(job)
            cancelling.remove(job.jobRef)
            cancelError = message
        }
    }
}

extension ManagedJobsPanelView where TrailingControls == EmptyView {
    init(
        jobs: [ManagedJob],
        turns: [ObservedTask] = [],
        maxExpandedHeight: CGFloat = ManagedJobsPanelView<EmptyView>.maxExpandedListHeight,
        onCancel: (@MainActor (ManagedJob) async -> String?)? = nil
    ) {
        self.init(jobs: jobs, turns: turns, maxExpandedHeight: maxExpandedHeight, onCancel: onCancel) {
            EmptyView()
        }
    }
}

// MARK: - Segmented horizontal progress track

private struct SegmentedProgressTrack: View {
    let fraction: Double?
    let isActive: Bool
    let isFailed: Bool
    let lanes: [ManagedJobLane]

    var body: some View {
        GeometryReader { geometry in
            let width = max(0, geometry.size.width)
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(DS.Palette.surface)
                    .overlay(Capsule().strokeBorder(DS.Palette.border.opacity(0.7), lineWidth: 0.5))

                if let fraction {
                    let fillColor: Color = isFailed
                        ? DS.Palette.error
                        : (fraction >= 1.0 && !isActive ? DS.Palette.success : DS.Palette.running)
                    Capsule()
                        .fill(fillColor)
                        .frame(width: max(fraction > 0 ? 4 : 0, width * min(1, max(0, fraction))))
                        .animation(.easeOut(duration: 0.25), value: fraction)
                } else if isActive {
                    // Indeterminate active bar segment
                    Capsule()
                        .fill(DS.Palette.running.opacity(0.45))
                        .frame(width: width * 0.28)
                }
            }
        }
    }
}

// MARK: - Expanded detail card (Parallel lanes + live stats + auxiliary details)

private struct ManagedJobDetailCardView: View {
    let job: ManagedJob
    let isCancelling: Bool
    let onStop: (() -> Void)?

    @State private var selectedGroup: String?
    @State private var showComparisonTable = false
    @State private var sortMetricKey: String?
    @State private var sortAscending = false
    @State private var paramsOpen = false
    @State private var logOpen = false

    private var status: ManagedJobStatus { job.status }
    private var groups: [String] { job.laneGroups }
    private var activeGroup: String? {
        if let selectedGroup, groups.contains(selectedGroup) { return selectedGroup }
        return groups.first
    }

    private var lanesInActiveGroup: [ManagedJobLane] {
        guard let activeGroup else { return [] }
        return job.progressLanes.filter { $0.group == activeGroup }
    }

    private var comparisonMetricKeys: [String] {
        var seen = Set<String>()
        var ordered: [String] = []
        let preferred = ["net_bp", "boot_p05", "net_usd", "fills", "inflight_pct", "maker_pct", "sharpe", "max_dd"]
        let allKeys = Set(lanesInActiveGroup.flatMap { $0.metrics.map(\.key) })
        for pref in preferred {
            if let match = allKeys.first(where: { $0.lowercased() == pref }), seen.insert(match).inserted {
                ordered.append(match)
            }
        }
        for key in allKeys.sorted() where seen.insert(key).inserted {
            ordered.append(key)
        }
        return Array(ordered.prefix(6))
    }

    private var sortedComparisonLanes: [ManagedJobLane] {
        guard let key = sortMetricKey else { return lanesInActiveGroup }
        return lanesInActiveGroup.sorted { lhs, rhs in
            let lVal = numericValue(for: key, in: lhs)
            let rVal = numericValue(for: key, in: rhs)
            switch (lVal, rVal) {
            case let (a?, b?):
                return sortAscending ? (a < b) : (a > b)
            case (_?, nil):
                return true
            case (nil, _?):
                return false
            case (nil, nil):
                return lhs.label < rhs.label
            }
        }
    }

    private func numericValue(for key: String, in lane: ManagedJobLane) -> Double? {
        guard let raw = lane.metrics.first(where: { $0.key == key })?.value else { return nil }
        let cleaned = raw
            .replacingOccurrences(of: "bp", with: "")
            .replacingOccurrences(of: "%", with: "")
            .replacingOccurrences(of: "$", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return Double(cleaned)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            header

            if job.isExperiment {
                if job.fingerprint != nil || !job.baselineDeltas.isEmpty {
                    fingerprintAndBaselineStrip
                }

                let kpis = job.scalarMetricRows
                if !kpis.isEmpty {
                    liveMetricGrid(kpis)
                }

                if !job.equityCurve.isEmpty || !job.anomalies.isEmpty {
                    equityAndAnomaliesSection
                }

                if !groups.isEmpty {
                    parallelSection
                }

                if !job.expectedArtifacts.isEmpty {
                    artifacts
                }

                if !job.logTail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    disclosure("Log Tail", isOpen: $logOpen) {
                        logTail
                    }
                }
            } else if job.isActive && !groups.isEmpty {
                parallelSection
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(DS.Palette.surface.opacity(0.82)))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
            .strokeBorder(
                job.isExperiment ? DS.Palette.accent.opacity(0.32) : DS.Palette.border.opacity(0.75),
                lineWidth: 0.8
            ))
    }

    // MARK: Fingerprint + Baseline delta strip

    private var fingerprintAndBaselineStrip: some View {
        VStack(alignment: .leading, spacing: 5) {
            if let fp = job.fingerprint {
                HStack(spacing: 6) {
                    if let sha = fp.shortSha {
                        HStack(spacing: 3) {
                            Image(systemName: "arrow.triangle.branch")
                                .font(.system(size: 8))
                            Text(fp.branch.map { "\($0)@\(sha)" } ?? sha)
                                .font(DS.Font.mono(8.5, weight: .medium))
                        }
                        .foregroundStyle(fp.dirty ? DS.Palette.warning : DS.Palette.textSecondary)
                        .padding(.horizontal, 5.5)
                        .padding(.vertical, 2)
                        .background(RoundedRectangle(cornerRadius: 4).fill(DS.Palette.surfaceSecondary))
                    }
                    if let tag = fp.tag {
                        Text("#\(tag)")
                            .font(DS.Font.mono(8.5, weight: .semibold))
                            .foregroundStyle(DS.Palette.running)
                            .padding(.horizontal, 5.5)
                            .padding(.vertical, 2)
                            .background(RoundedRectangle(cornerRadius: 4).fill(DS.Palette.running.opacity(0.10)))
                    }
                    if let hyp = fp.hypothesis {
                        Text(hyp)
                            .font(DS.Font.meta)
                            .foregroundStyle(DS.Palette.textSecondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .help(hyp)
                    }
                    Spacer(minLength: 0)
                }
            }

            if !job.baselineDeltas.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        Text("VS BASELINE")
                            .font(DS.Font.mono(8, weight: .semibold))
                            .tracking(0.6)
                            .foregroundStyle(DS.Palette.textTertiary)
                        ForEach(job.baselineDeltas) { item in
                            let color = item.isImprovement ? DS.Palette.success : DS.Palette.error
                            HStack(spacing: 3) {
                                Text(item.metric)
                                    .font(DS.Font.mono(8))
                                    .foregroundStyle(DS.Palette.textTertiary)
                                Text(item.formattedDelta)
                                    .font(DS.Font.mono(8.5, weight: .semibold))
                                    .monospacedDigit()
                                    .foregroundStyle(color)
                            }
                            .padding(.horizontal, 5.5)
                            .padding(.vertical, 2)
                            .background(RoundedRectangle(cornerRadius: 4).fill(color.opacity(0.08)))
                        }
                    }
                }
            }
        }
    }

    // MARK: Mini equity sparkline + Process anomalies

    private var equityAndAnomaliesSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !job.equityCurve.isEmpty {
                let curve = job.equityCurve
                let lastVal = curve.last ?? 0
                let strokeColor = lastVal >= 0 ? DS.Palette.success : DS.Palette.error
                let anomalyIndices = Set(job.anomalies.compactMap(\.pointIndex))

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text("EQUITY CURVE")
                            .font(DS.Font.mono(8.5, weight: .semibold))
                            .tracking(0.8)
                            .foregroundStyle(DS.Palette.textTertiary)
                        if let minV = curve.min(), let maxV = curve.max() {
                            Text(String(format: "min %.2f · max %.2f · end %.2f", minV, maxV, lastVal))
                                .font(DS.Font.mono(8.5))
                                .monospacedDigit()
                                .foregroundStyle(DS.Palette.textSecondary)
                        }
                        Spacer(minLength: 0)
                    }

                    Chart {
                        RuleMark(y: .value("Zero", 0.0))
                            .foregroundStyle(DS.Palette.border)
                            .lineStyle(StrokeStyle(lineWidth: 0.7, dash: [3, 3]))

                        ForEach(Array(curve.enumerated()), id: \.offset) { idx, val in
                            AreaMark(
                                x: .value("Step", idx),
                                yStart: .value("Zero", 0.0),
                                yEnd: .value("Equity", val)
                            )
                            .foregroundStyle(
                                LinearGradient(
                                    colors: [strokeColor.opacity(0.22), strokeColor.opacity(0.02)],
                                    startPoint: .top,
                                    endPoint: .bottom
                                )
                            )

                            LineMark(
                                x: .value("Step", idx),
                                y: .value("Equity", val)
                            )
                            .foregroundStyle(strokeColor)
                            .lineStyle(StrokeStyle(lineWidth: 1.5))

                            if anomalyIndices.contains(idx) {
                                PointMark(
                                    x: .value("Step", idx),
                                    y: .value("Equity", val)
                                )
                                .foregroundStyle(DS.Palette.warning)
                                .symbolSize(34)
                            }
                        }
                    }
                    .chartXAxis(.hidden)
                    .chartYAxis {
                        AxisMarks(position: .trailing, values: .automatic(desiredCount: 3)) {
                            AxisValueLabel()
                                .font(.system(size: 8, design: .monospaced))
                                .foregroundStyle(DS.Palette.textTertiary)
                        }
                    }
                    .frame(height: 62)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
                    .background(RoundedRectangle(cornerRadius: 5).fill(DS.Palette.surfaceSecondary.opacity(0.65)))
                }
            }

            if !job.anomalies.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 4) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 8.5))
                            .foregroundStyle(DS.Palette.warning)
                        Text("PROCESS ANOMALIES (\(job.anomalies.count))")
                            .font(DS.Font.mono(8.5, weight: .semibold))
                            .tracking(0.6)
                            .foregroundStyle(DS.Palette.warning)
                        Spacer(minLength: 0)
                    }
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(job.anomalies) { item in
                                let isError = item.severity.lowercased() == "error" || item.severity.lowercased() == "critical"
                                let tint = isError ? DS.Palette.error : DS.Palette.warning
                                HStack(spacing: 4) {
                                    Circle().fill(tint).frame(width: 5, height: 5)
                                    Text(item.label)
                                        .font(DS.Font.mono(8.5, weight: .medium))
                                        .foregroundStyle(DS.Palette.textPrimary)
                                    if let detail = item.detail, !detail.isEmpty {
                                        Text(detail)
                                            .font(DS.Font.mono(8))
                                            .foregroundStyle(DS.Palette.textTertiary)
                                    }
                                }
                                .padding(.horizontal, 6)
                                .padding(.vertical, 3)
                                .background(RoundedRectangle(cornerRadius: 4).fill(tint.opacity(0.10)))
                                .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(tint.opacity(0.30), lineWidth: 0.7))
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 7) {
            StatusGlyphView(glyph: status.glyph, color: status.color, size: 9)
            if job.isExperiment {
                Text("EXP")
                    .font(DS.Font.mono(8.5, weight: .bold))
                    .tracking(0.5)
                    .foregroundStyle(DS.Palette.accent)
                    .padding(.horizontal, 4.5)
                    .padding(.vertical, 1.5)
                    .background(RoundedRectangle(cornerRadius: 3.5).fill(DS.Palette.accent.opacity(0.14)))
            }
            Text(status.label)
                .font(DS.Font.mono(9, weight: .semibold))
                .tracking(0.6)
                .foregroundStyle(status.color)
            Text(job.name)
                .font(DS.Font.bodyEmphasis)
                .foregroundStyle(DS.Palette.textPrimary)
                .lineLimit(1)
            if job.isExperiment, let gate = job.advisoryGate {
                advisoryGatePill(gate)
            }
            Spacer(minLength: 8)
            HStack(spacing: 8) {
                if let elapsed = job.elapsedText {
                    metaText(elapsed, icon: "clock")
                }
                if let eta = job.etaText {
                    metaText(eta, icon: "hourglass")
                }
                if status.isActive, let cpu = job.cpuText {
                    metaText(cpu, icon: "cpu")
                }
                if status.isActive, let rss = job.rssText {
                    metaText(rss, icon: "memorychip")
                }
                if status.isTerminal, let exit = job.exitCode {
                    Text("exit \(exit)")
                        .font(DS.Font.mono(9.5, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(exit == 0 ? DS.Palette.success : DS.Palette.error)
                }
                if let onStop {
                    Button(action: onStop) {
                        HStack(spacing: 3) {
                            Image(systemName: "stop.circle").font(.system(size: 9.5))
                            Text("Stop").font(DS.Font.mono(9, weight: .medium))
                        }
                        .foregroundStyle(DS.Palette.error)
                        .padding(.horizontal, 6)
                        .frame(height: 19)
                        .background(RoundedRectangle(cornerRadius: 4).fill(DS.Palette.error.opacity(0.10)))
                    }
                    .buttonStyle(.plain)
                    .focusable(false)
                    .disabled(isCancelling)
                    .opacity(isCancelling ? 0.55 : 1)
                }
            }
        }
    }

    private func metaText(_ text: String, icon: String) -> some View {
        HStack(spacing: 3) {
            Image(systemName: icon).font(.system(size: 8.5))
            Text(text).font(DS.Font.mono(9.5)).monospacedDigit()
        }
        .foregroundStyle(DS.Palette.textTertiary)
    }

    // MARK: Parallel lanes visualizer + Multi-arm comparison table

    private var parallelSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("PARALLEL EXECUTION")
                    .font(DS.Font.mono(8.5, weight: .semibold))
                    .tracking(0.8)
                    .foregroundStyle(DS.Palette.textTertiary)

                let lanes = lanesInActiveGroup
                let runningCount = lanes.filter(\.state.isRunning).count
                let queuedCount = lanes.filter(\.state.isQueued).count
                let doneCount = lanes.filter(\.state.isDone).count
                let pipelineSummary: String = queuedCount > 0
                    ? "\(runningCount) running · \(queuedCount) queued · \(doneCount)/\(lanes.count) done"
                    : "\(runningCount) running · \(doneCount)/\(lanes.count) done"
                Text(pipelineSummary)
                    .font(DS.Font.mono(8.5))
                    .monospacedDigit()
                    .foregroundStyle(DS.Palette.textTertiary)

                Spacer(minLength: 4)

                if !comparisonMetricKeys.isEmpty && lanes.count >= 2 {
                    Button {
                        showComparisonTable.toggle()
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: showComparisonTable ? "list.bullet" : "tablecells")
                                .font(.system(size: 8))
                            Text(showComparisonTable ? "泳道视图" : "多臂对比表")
                                .font(DS.Font.mono(8.5, weight: .medium))
                        }
                        .foregroundStyle(showComparisonTable ? DS.Palette.running : DS.Palette.textSecondary)
                        .padding(.horizontal, 6.5)
                        .padding(.vertical, 2.5)
                        .background(RoundedRectangle(cornerRadius: 4)
                            .fill(showComparisonTable ? DS.Palette.running.opacity(0.10) : DS.Palette.surfaceSecondary))
                        .overlay(RoundedRectangle(cornerRadius: 4)
                            .strokeBorder(showComparisonTable ? DS.Palette.running.opacity(0.35) : DS.Palette.border, lineWidth: 0.7))
                    }
                    .buttonStyle(.plain)
                    .focusable(false)
                }

                if groups.count > 1 {
                    HStack(spacing: 3) {
                        ForEach(groups, id: \.self) { group in
                            let selected = group == activeGroup
                            Button {
                                selectedGroup = group
                            } label: {
                                Text(groupDisplayName(group))
                                    .font(DS.Font.mono(8.5, weight: selected ? .semibold : .regular))
                                    .foregroundStyle(selected ? DS.Palette.textPrimary : DS.Palette.textTertiary)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2.5)
                                    .background(RoundedRectangle(cornerRadius: 4)
                                        .fill(selected ? DS.Palette.surfaceSecondary : Color.clear))
                                    .overlay(RoundedRectangle(cornerRadius: 4)
                                        .strokeBorder(selected ? DS.Palette.border : Color.clear, lineWidth: 0.8))
                            }
                            .buttonStyle(.plain)
                            .focusable(false)
                        }
                    }
                }
            }

            if showComparisonTable && !comparisonMetricKeys.isEmpty {
                multiArmComparisonTable
            } else if activeGroup == "worker" {
                workerGrid(lanesInActiveGroup)
            } else {
                laneRows(lanesInActiveGroup)
            }
        }
    }

    /// Sortable multi-arm comparison table with automatic per-arm advisory gate badges.
    private var multiArmComparisonTable: some View {
        let keys = comparisonMetricKeys
        return ScrollView(.horizontal, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 8) {
                    Text("ARM / LANE")
                        .font(DS.Font.mono(8, weight: .semibold))
                        .foregroundStyle(DS.Palette.textTertiary)
                        .frame(width: 112, alignment: .leading)

                    Text("STATE")
                        .font(DS.Font.mono(8, weight: .semibold))
                        .foregroundStyle(DS.Palette.textTertiary)
                        .frame(width: 58, alignment: .leading)

                    ForEach(keys, id: \.self) { key in
                        Button {
                            if sortMetricKey == key {
                                sortAscending.toggle()
                            } else {
                                sortMetricKey = key
                                sortAscending = false
                            }
                        } label: {
                            HStack(spacing: 2) {
                                Text(key)
                                    .font(DS.Font.mono(8, weight: .semibold))
                                    .lineLimit(1)
                                if sortMetricKey == key {
                                    Image(systemName: sortAscending ? "chevron.up" : "chevron.down")
                                        .font(.system(size: 7, weight: .bold))
                                }
                            }
                            .foregroundStyle(sortMetricKey == key ? DS.Palette.running : DS.Palette.textTertiary)
                            .frame(width: 78, alignment: .trailing)
                        }
                        .buttonStyle(.plain)
                        .focusable(false)
                    }

                    Text("GATE")
                        .font(DS.Font.mono(8, weight: .semibold))
                        .foregroundStyle(DS.Palette.textTertiary)
                        .frame(width: 72, alignment: .trailing)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(DS.Palette.surfaceSecondary.opacity(0.9))

                Divider().overlay(DS.Palette.divider)

                ForEach(sortedComparisonLanes) { lane in
                    let lookup = Dictionary(uniqueKeysWithValues: lane.metrics.map { ($0.key, $0) })
                    HStack(spacing: 8) {
                        HStack(spacing: 5) {
                            Circle().fill(laneColor(lane.state)).frame(width: 5.5, height: 5.5)
                            Text(lane.label)
                                .font(DS.Font.mono(9, weight: .semibold))
                                .foregroundStyle(DS.Palette.textPrimary)
                                .lineLimit(1)
                        }
                        .frame(width: 112, alignment: .leading)

                        Text(lane.progressText ?? lane.state.label)
                            .font(DS.Font.mono(8.5))
                            .monospacedDigit()
                            .foregroundStyle(laneColor(lane.state))
                            .lineLimit(1)
                            .frame(width: 58, alignment: .leading)

                        ForEach(keys, id: \.self) { key in
                            if let row = lookup[key] {
                                Text(row.value)
                                    .font(DS.Font.mono(9, weight: .medium))
                                    .monospacedDigit()
                                    .foregroundStyle(metricAccent(for: row))
                                    .lineLimit(1)
                                    .frame(width: 78, alignment: .trailing)
                            } else {
                                Text("—")
                                    .font(DS.Font.mono(9))
                                    .foregroundStyle(DS.Palette.textTertiary)
                                    .frame(width: 78, alignment: .trailing)
                            }
                        }

                        Group {
                            if let gate = lane.advisoryGate {
                                advisoryGatePill(gate)
                            } else {
                                Text("—")
                                    .font(DS.Font.mono(8.5))
                                    .foregroundStyle(DS.Palette.textTertiary)
                            }
                        }
                        .frame(width: 72, alignment: .trailing)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(lane.state.isRunning ? DS.Palette.running.opacity(0.05) : Color.clear)

                    Divider().overlay(DS.Palette.divider.opacity(0.5))
                }
            }
            .background(RoundedRectangle(cornerRadius: 6).fill(DS.Palette.surfaceSecondary.opacity(0.45)))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(DS.Palette.border.opacity(0.8), lineWidth: 0.8))
        }
    }

    private func groupDisplayName(_ group: String) -> String {
        switch group {
        case "worker": return "按核心"
        case "symbol": return "按标的"
        case "arm": return "按配置臂"
        case "plan": return "按计划"
        case "stage": return "按阶段"
        default: return group.uppercased()
        }
    }

    /// Compact multi-column worker/core occupancy grid.
    private func workerGrid(_ lanes: [ManagedJobLane]) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 165), spacing: 6)],
                  alignment: .leading,
                  spacing: 6) {
            ForEach(lanes) { lane in
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(laneColor(lane.state))
                            .frame(width: 6, height: 6)
                        Text(lane.label)
                            .font(DS.Font.mono(9, weight: .semibold))
                            .foregroundStyle(DS.Palette.textPrimary)
                            .lineLimit(1)
                        Spacer(minLength: 2)
                        if let elapsed = lane.elapsedText {
                            Text(elapsed)
                                .font(DS.Font.mono(8.5))
                                .monospacedDigit()
                                .foregroundStyle(DS.Palette.textTertiary)
                        }
                    }
                    Text(lane.current ?? lane.state.label)
                        .font(DS.Font.mono(9))
                        .foregroundStyle(DS.Palette.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if let fraction = lane.fraction {
                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                Capsule().fill(DS.Palette.surface)
                                Capsule()
                                    .fill(laneColor(lane.state))
                                    .frame(width: max(fraction > 0 ? 3 : 0, geo.size.width * fraction))
                            }
                        }
                        .frame(height: 3)
                    }
                    if !lane.metrics.isEmpty {
                        HStack(spacing: 6) {
                            ForEach(lane.metrics.prefix(2)) { row in
                                Text("\(row.key) \(row.value)")
                                    .font(DS.Font.mono(8))
                                    .monospacedDigit()
                                    .foregroundStyle(metricAccent(for: row))
                                    .lineLimit(1)
                            }
                        }
                    }
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 6)
                .background(RoundedRectangle(cornerRadius: 6)
                    .fill(DS.Palette.surfaceSecondary.opacity(lane.state.isRunning ? 0.95 : 0.55)))
                .overlay(RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(lane.state.isRunning ? DS.Palette.running.opacity(0.35) : DS.Palette.border.opacity(0.6), lineWidth: 0.8))
            }
        }
    }

    /// Horizontal row list for symbols / plan items / arms with inline bars & live metrics.
    private func laneRows(_ lanes: [ManagedJobLane]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(lanes) { lane in
                HStack(spacing: 8) {
                    Circle()
                        .fill(laneColor(lane.state))
                        .frame(width: 6, height: 6)
                    Text(lane.label)
                        .font(DS.Font.mono(9.5, weight: .semibold))
                        .foregroundStyle(lane.state.isQueued ? DS.Palette.textTertiary : DS.Palette.textPrimary)
                        .frame(minWidth: 72, alignment: .leading)
                        .lineLimit(1)

                    if let fraction = lane.fraction {
                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                Capsule().fill(DS.Palette.surfaceSecondary)
                                Capsule()
                                    .fill(laneColor(lane.state))
                                    .frame(width: max(fraction > 0 ? 3 : 0, geo.size.width * fraction))
                            }
                        }
                        .frame(width: 90, height: 4)
                    } else if lane.state.isQueued {
                        Text("QUEUED")
                            .font(DS.Font.mono(8, weight: .semibold))
                            .foregroundStyle(DS.Palette.textTertiary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1.5)
                            .background(RoundedRectangle(cornerRadius: 3).fill(DS.Palette.surface))
                    }

                    Text(lane.progressText ?? lane.current ?? lane.state.label)
                        .font(DS.Font.mono(9))
                        .monospacedDigit()
                        .foregroundStyle(DS.Palette.textSecondary)
                        .lineLimit(1)

                    Spacer(minLength: 4)

                    ForEach(lane.metrics.prefix(3)) { row in
                        HStack(spacing: 2.5) {
                            Text(row.key)
                                .font(DS.Font.mono(8))
                                .foregroundStyle(DS.Palette.textTertiary)
                            Text(row.value)
                                .font(DS.Font.mono(8.5, weight: .medium))
                                .monospacedDigit()
                                .foregroundStyle(metricAccent(for: row))
                        }
                    }

                    if let gate = lane.advisoryGate {
                        advisoryGatePill(gate)
                    }
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 4)
                .background(RoundedRectangle(cornerRadius: 5)
                    .fill(DS.Palette.surfaceSecondary.opacity(lane.state.isQueued ? 0.30 : 0.55)))
            }
        }
    }

    private func laneColor(_ state: ManagedJobLaneState) -> Color {
        switch state {
        case .running: return DS.Palette.running
        case .done: return DS.Palette.success
        case .failed: return DS.Palette.error
        case .cancelled: return DS.Palette.warning
        case .queued, .idle: return DS.Palette.textTertiary.opacity(0.55)
        }
    }

    // MARK: Live metrics grid

    private func liveMetricGrid(_ rows: [ManagedJobDisplayRow]) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 112), spacing: 6)],
                  alignment: .leading,
                  spacing: 6) {
            ForEach(rows) { row in
                VStack(alignment: .leading, spacing: 1) {
                    Text(row.key)
                        .font(DS.Font.mono(8.5))
                        .foregroundStyle(DS.Palette.textTertiary)
                        .lineLimit(1)
                    Text(row.value)
                        .font(DS.Font.mono(10.5, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(metricAccent(for: row))
                        .lineLimit(1)
                        .help(row.value)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 7)
                .padding(.vertical, 5)
                .background(RoundedRectangle(cornerRadius: 5).fill(DS.Palette.surfaceSecondary))
            }
        }
    }

    // MARK: Collapsible auxiliary sections

    private func disclosure<Content: View>(_ title: String,
                                           isOpen: Binding<Bool>,
                                           @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                isOpen.wrappedValue.toggle()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 8, weight: .semibold))
                        .rotationEffect(.degrees(isOpen.wrappedValue ? 90 : 0))
                    Text(title.uppercased())
                        .font(DS.Font.mono(9, weight: .semibold))
                        .tracking(0.6)
                    Spacer(minLength: 0)
                }
                .foregroundStyle(DS.Palette.textTertiary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusable(false)

            if isOpen.wrappedValue { content() }
        }
    }

    private func keyValueGrid(_ rows: [ManagedJobDisplayRow]) -> some View {
        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 3) {
            ForEach(rows) { row in
                GridRow(alignment: .firstTextBaseline) {
                    Text(row.key)
                        .font(DS.Font.mono(9.5))
                        .foregroundStyle(DS.Palette.textTertiary)
                        .lineLimit(1)
                        .frame(minWidth: 92, alignment: .leading)
                    Text(row.value)
                        .font(DS.Font.mono(9.5))
                        .foregroundStyle(DS.Palette.textSecondary)
                        .textSelection(.enabled)
                        .lineLimit(3)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(7)
        .background(RoundedRectangle(cornerRadius: 5).fill(DS.Palette.surfaceSecondary.opacity(0.7)))
    }

    private var artifacts: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("ARTIFACTS")
                .font(DS.Font.mono(8.5, weight: .semibold))
                .tracking(0.6)
                .foregroundStyle(DS.Palette.textTertiary)
            ForEach(job.expectedArtifacts) { artifact in
                HStack(spacing: 5) {
                    Image(systemName: artifact.ok ? "checkmark.circle.fill" : "circle.dashed")
                        .font(.system(size: 9))
                        .foregroundStyle(artifact.ok ? DS.Palette.success : DS.Palette.warning)
                    Text(artifact.displayName)
                        .font(DS.Font.mono(9.5))
                        .foregroundStyle(DS.Palette.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(artifact.path)
                    Spacer(minLength: 4)
                    if let bytes = artifact.bytesText {
                        Text(bytes)
                            .font(DS.Font.mono(9))
                            .monospacedDigit()
                            .foregroundStyle(DS.Palette.textTertiary)
                    } else {
                        Text(artifact.exists ? "empty" : "pending")
                            .font(DS.Font.mono(9))
                            .foregroundStyle(DS.Palette.textTertiary)
                    }
                }
            }
        }
    }

    private var logTail: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                if let path = job.logPath, !path.isEmpty {
                    Text(path)
                        .font(DS.Font.mono(9))
                        .foregroundStyle(DS.Palette.textTertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(path)
                    CopyButton(text: path, label: "Copy path")
                }
                Spacer(minLength: 0)
                CopyButton(text: job.logTail, label: "Copy log")
            }
            ScrollView(.vertical) {
                Text(job.logTail)
                    .font(DS.Font.mono(9.5))
                    .foregroundStyle(DS.Palette.codeLogText)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 150)
            .padding(6)
            .background(RoundedRectangle(cornerRadius: 4).fill(DS.Palette.surfaceSecondary))
            .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(DS.Palette.divider, lineWidth: 1))
        }
    }
}

private func advisoryGatePill(_ gate: ManagedJobAdvisoryGate) -> some View {
    let color: Color = {
        switch gate.status {
        case "PASS": return DS.Palette.success
        case "MARGINAL": return DS.Palette.warning
        default: return DS.Palette.error
        }
    }()
    return Text(gate.summary)
        .font(DS.Font.mono(8.5, weight: .semibold))
        .tracking(0.4)
        .foregroundStyle(color)
        .padding(.horizontal, 5.5)
        .padding(.vertical, 2)
        .background(RoundedRectangle(cornerRadius: 4).fill(color.opacity(0.14)))
        .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(color.opacity(0.35), lineWidth: 0.7))
}

private func metricAccent(for row: ManagedJobDisplayRow) -> Color {
    let key = row.key.lowercased()
    guard key.contains("pnl") || key.contains("net_bp") || key.contains("net_usd")
            || key.contains("return") || key.contains("sharpe") || key.contains("boot_p") else {
        return DS.Palette.textPrimary
    }
    let cleaned = row.value
        .replacingOccurrences(of: "bp", with: "")
        .replacingOccurrences(of: "$", with: "")
        .replacingOccurrences(of: "%", with: "")
        .trimmingCharacters(in: .whitespacesAndNewlines)
    if let number = Double(cleaned) {
        if number > 0 { return DS.Palette.success }
        if number < 0 { return DS.Palette.error }
    }
    return DS.Palette.textPrimary
}

// MARK: - Host-side cancellation

/// Runs the documented agent-side `loop-job cancel` on the task's host.
/// Returns a human-readable error, or `nil` on success.
enum ManagedJobCancellation {
    static func cancel(_ job: ManagedJob, on target: ExecutionTarget) async -> String? {
        let ref = job.jobRef.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !ref.isEmpty else { return "This job has no job reference." }
        let escaped = ref.replacingOccurrences(of: "'", with: "'\\''")
        let script = "PATH=\"$HOME/.local/bin:/usr/local/bin:/usr/bin:/bin:$PATH\"; "
            + "loop-job cancel --job '\(escaped)'"

        let executable: String
        let arguments: [String]
        switch target {
        case .local:
            executable = "/bin/sh"
            arguments = ["-lc", script]
        case .ssh(let alias):
            executable = "/usr/bin/ssh"
            arguments = ["-o", "BatchMode=yes", "-o", "ConnectTimeout=6", "-T", alias, script]
        }

        let output = await Task.detached(priority: .userInitiated) {
            DispatchClient.runProcess(executable: executable, arguments: arguments, stdinData: nil)
        }.value

        if output.status == 0 { return nil }
        let error = output.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        return error.isEmpty ? "loop-job cancel exited \(output.status)" : error
    }
}
