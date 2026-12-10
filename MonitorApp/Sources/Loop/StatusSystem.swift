import SwiftUI

// MARK: - The one status system
//
// Figma source of truth: "Design Principles" 04 (shape + label + color), the "Components"
// page (status system) and the "Developer Handoff" page (Status mapping — observer → UI)
// of `LOOP Monitor UI/UX Redesign`.
//
// One execution-state system is shared by row, pill, sidebar and inspector. Every state carries
// a unique glyph so state never depends on colour alone.

enum MonitorStatus: String, CaseIterable, Identifiable {
    case running, blocked, failed, completed, cancelled, unknown

    var id: String { rawValue }

    var label: String {
        switch self {
        case .running: return "Running"
        case .blocked: return "Blocked"
        case .failed: return "Failed"
        case .completed: return "Completed"
        case .cancelled: return "Cancelled"
        case .unknown: return "Unknown"
        }
    }

    var color: Color {
        switch self {
        case .running: return DS.Palette.running
        case .blocked: return DS.Palette.warning
        case .failed: return DS.Palette.error
        case .completed: return DS.Palette.success
        case .cancelled, .unknown: return DS.Palette.unknown
        }
    }

    /// Attention floats up: blocked and failed sort first. It is expressed by the status
    /// glyph, the stage chip and the trailing label — the row carries no coloured edge.
    var isAttention: Bool { self == .blocked || self == .failed }

    /// Finished and attention-needed executions can be hidden locally and restored later.
    var canArchiveLocally: Bool { isAttention || self == .completed || self == .cancelled }

    /// Glyph shape, matching the design's unique-shape-per-state rule.
    var glyph: StatusGlyph {
        switch self {
        case .running: return .spinner
        case .blocked: return .circleMinus
        case .failed: return .squareCross
        case .completed: return .circleCheck
        case .cancelled: return .slash
        case .unknown: return .dashedRing
        }
    }
}

enum StatusGlyph {
    case spinner, circleMinus, squareCross, circleCheck, slash, triangle, dashedRing
}

extension ManagedJobStatus {
    var color: Color {
        switch self {
        case .starting, .running: return DS.Palette.running
        case .completed: return DS.Palette.success
        case .failed: return DS.Palette.error
        case .cancelled, .unknown: return DS.Palette.unknown
        }
    }

    /// Same shape-per-state rule as `MonitorStatus`: status never relies on colour.
    var glyph: StatusGlyph {
        switch self {
        case .starting, .running: return .spinner
        case .completed: return .circleCheck
        case .failed: return .squareCross
        case .cancelled: return .slash
        case .unknown: return .dashedRing
        }
    }
}

// MARK: - Observer → UI status mapping

extension ObservedTask {
    var displayStage: String { stage }
    var nativeUpdateNotice: String? {
        guard observationId != nil else { return nil }
        if observationFreshness == "OFFLINE" { return "连接中断 · 显示上次状态" }
        if stage == "RUNNING" && (observationFreshness != "RECENT" ||
            Date().timeIntervalSince1970 >= (observationLivenessValidUntil ?? 0)) { return "更新延迟 · 显示上次状态" }
        return nil
    }
    var statusLabel: String {
        if waitsOnJobs { return jobActivitySummary ?? "Running jobs" }
        return observationId == nil ? monitorStatus.label : stage.capitalized
    }
    var hasCanonicalTerminalState: Bool {
        ["COMPLETED", "IN_REVIEW", "FAILED", "CANCELLED", "STOPPED"].contains(state)
    }
    /// A structured result only counts for the execution it was produced for.
    var exactResult: FinalResult? {
        guard let finalResult, finalResult.executionRef == executionRef else { return nil }
        return finalResult
    }

    /// A PASS is only surfaced for an execution that is genuinely completed: a structured
    /// PASS must never render as success on a task that is currently blocked or failed.
    var resultPassed: Bool { monitorStatus == .completed && exactResult?.status == "PASS" }

    /// A queued/starting/waiting task is live work, never a historical failure.
    /// The stage is checked too because the read projection can carry a stale
    /// `state` with the truthful lifecycle in `stage`.
    private var claimsRunning: Bool {
        if stage == "IDLE" { return false }
        let liveStates = ["RUNNING", "QUEUED", "STARTING", "CLAIMED", "DISPATCHING",
                          "TURN_STARTED", "CODEX_RUNNING", "FINALIZING",
                          "WAITING_JOBS", "WAITING_INPUT",
                          "CANCEL_REQUESTED", "CANCELLATION_PENDING"]
        let liveStages = ["QUEUED", "STARTING", "WAITING_JOBS", "WAITING_INPUT"]
        return liveStates.contains(state) || liveStages.contains(stage) || codexRunning
    }

    /// At least one managed job whose process is still alive. Sidecar MCP/LSP
    /// rows are already excluded by the engine, so this is real business work.
    private var hasActiveJobs: Bool {
        jobs.contains(where: \.isActive)
    }

    /// Live jobs are authoritative unless the operator explicitly cancelled the
    /// task. This is what stops a stale `COMPLETED`/`FAILED` snapshot from
    /// painting a green check or red cross next to "1 running · 12.0c".
    private var hasAuthoritativeActiveJobs: Bool {
        guard hasActiveJobs else { return false }
        return !["CANCELLED", "STOPPED", "CANCEL_REQUESTED", "CANCELLATION_PENDING"].contains(state)
    }

    /// True while this snapshot still represents live work: a non-terminal
    /// canonical state, a live stage, or at least one active managed job.
    /// Multi-turn threads use it to pick a representative that is still running.
    var isLiveTurn: Bool {
        if hasActiveJobs { return true }
        if stage == "IDLE" { return false }
        if ["COMPLETED", "IN_REVIEW", "FAILED", "CANCELLED", "STOPPED"].contains(state) {
            return false
        }
        let liveStates = ["RUNNING", "QUEUED", "STARTING", "CLAIMED", "DISPATCHING",
                          "TURN_STARTED", "FINALIZING", "WAITING_JOBS", "WAITING_INPUT"]
        let liveStages = ["RUNNING", "QUEUED", "STARTING", "WAITING_JOBS", "WAITING_INPUT"]
        return liveStates.contains(state) || liveStages.contains(stage)
    }

    private var hasHostFailure: Bool {
        hostOperations.contains { op in
            if let code = op.exitCode, code != 0 { return true }
            let result = op.resultState.uppercased()
            return result.contains("FAIL") || result.contains("ERROR")
        }
    }

    /// Developer-handoff mapping. Never infers success, never conflates states, and keeps a
    /// historical PASS from overriding a current BLOCKED/FAILED.
    var monitorStatus: MonitorStatus {
        // Codex turn state is the primary status of a native row. Authority
        // delivery/lease/result state and collection freshness are independent.
        if observationId != nil {
            switch state {
            case "RUNNING": return .running
            case "COMPLETED": return .completed
            case "FAILED": return .failed
            case "CANCELLED", "INTERRUPTED": return .cancelled
            default: return .unknown
            }
        }
        // A live managed job outranks any stale canonical snapshot. While a
        // job is visibly running the sidebar must read Running — never a green
        // check left behind by an older terminal snapshot or the red cross of
        // a superseded attempt.
        if hasAuthoritativeActiveJobs { return .running }
        // An external session parked at an idle CLI prompt (`stage == "IDLE"`)
        // keeps wire `state == "RUNNING"` while the process lives, but is not
        // executing a turn and must never appear as Running in the sidebar.
        if stage == "IDLE" && state == "RUNNING" { return .completed }
        if [state, executionState].contains(where: {
            ["BLOCKED", "RECOVERY_REQUIRED", "TRANSPORT_UNCERTAIN"].contains($0)
        })
            || exactResult?.status == "BLOCKED" { return .blocked }
        // Authoritative live task state (`RUNNING`/`QUEUED`/`STARTING`/waiting,
        // or active managed jobs) must never be overridden by a stale
        // `executionState == "FAILED"` from an earlier restart or attempt.
        let queuedOrStarting = ["QUEUED", "STARTING", "CLAIMED", "DISPATCHING",
                                "TURN_STARTED", "FINALIZING", "WAITING_JOBS", "WAITING_INPUT"]
            .contains(state)
            || ["QUEUED", "STARTING", "WAITING_JOBS", "WAITING_INPUT"].contains(stage)
        let authoritativelyRunning = (state == "RUNNING" && stage != "FAILED")
            || queuedOrStarting
            || hasAuthoritativeActiveJobs
        if state == "FAILED"
            || (!authoritativelyRunning && (executionState == "FAILED" || exactResult?.status == "FAILED")) {
            return .failed
        }
        if retryRequired { return .blocked }
        // A canonical terminal state is authoritative even if a stale provider
        // liveness bit still says the native process is running.  The native
        // turn and managed execution are separate facts; never let the former
        // roll a completed/cancelled execution back to Running.
        if ["COMPLETED", "IN_REVIEW"].contains(state) { return .completed }
        if ["CANCELLED", "STOPPED"].contains(state) || exactResult?.status == "CANCELLED" { return .cancelled }
        if claimsRunning { return .running }
        if hasHostFailure { return .failed }
        return .unknown
    }

    /// Show the last reported execution state. Observer availability belongs to
    /// the runtime connection indicator and never changes a task into an alert.
    func status(freshness _: Freshness) -> MonitorStatus { monitorStatus }

}

// MARK: - Freshness / authority

/// CURRENT, STALE and LAST KNOWN are always labelled (design principle 05).
enum Freshness: String {
    case current, stale, lastKnown

    var label: String {
        switch self {
        case .current: return "CURRENT"
        case .stale: return "STALE"
        case .lastKnown: return "LAST KNOWN"
        }
    }

    var color: Color {
        switch self {
        case .current: return DS.Palette.success
        case .stale: return DS.Palette.stale
        case .lastKnown: return DS.Palette.error
        }
    }

    var shortLabel: String { self == .current ? "Live" : label }
}

/// Connection · Authority · Sync — the toolbar's single status cluster.
enum ConnectionState7: String {
    case connected, degraded, offline

    var label: String { rawValue.capitalized }
    var color: Color {
        switch self {
        case .connected: return DS.Palette.success
        case .degraded: return DS.Palette.stale
        case .offline: return DS.Palette.error
        }
    }
}

/// The merged runtime status: environment and connection in one read-only indicator.
///
/// Figma component `RuntimeStatus` ships four states in two themes; the environment
/// segment names the data source (`SYNTHETIC` for fixtures) and the connection segment
/// the Observer link. Authority and last-sync are no longer rendered — the finalized
/// indicator is deliberately one line of information with no controls.
enum RuntimeStatusState: String, CaseIterable, Identifiable {
    case live, stale, offline, synthetic

    var id: String { rawValue }

    /// Observer connection + synthetic mode → the four finalized states.
    static func resolve(synthetic: Bool, connection: ConnectionState7) -> RuntimeStatusState {
        if synthetic { return .synthetic }
        switch connection {
        case .connected: return .live
        case .degraded: return .stale
        case .offline: return .offline
        }
    }

    var environment: String {
        switch self {
        case .live, .stale, .offline: return "P620"
        case .synthetic: return "SYNTHETIC"
        }
    }

    var connection: String {
        switch self {
        case .live: return "Connected"
        case .stale: return "Stale"
        case .offline: return "Offline"
        case .synthetic: return "Local"
        }
    }

    /// Status dot colour. Never the only signal: the connection word always names the state.
    var color: Color {
        switch self {
        case .live: return DS.Palette.success
        case .stale: return DS.Palette.stale
        case .offline: return DS.Palette.unknown
        case .synthetic: return DS.Palette.synthetic
        }
    }
}

@MainActor
extension MonitorStore {
    var runtimeEnvironment: String {
        syntheticScenario != nil ? "SYNTHETIC" : (linkedDeviceName ?? runtimeStatus.environment)
    }
    /// The docked indicator's state. Synthetic fixtures always read as synthetic — the
    /// fixture scenario, not the Observer link, is what the user must never mistake for live.
    var runtimeStatus: RuntimeStatusState {
        RuntimeStatusState.resolve(synthetic: syntheticScenario != nil, connection: connection7)
    }
}

enum AuthorityState: String {
    case live, stale, unknown

    var label: String { rawValue.uppercased() }
    var color: Color {
        switch self {
        case .live: return DS.Palette.textSecondary
        case .stale: return DS.Palette.stale
        case .unknown: return DS.Palette.unknown
        }
    }
}

// MARK: - Progress

/// User-facing progress. The legacy raw string (“Progress unknown (no persisted
/// denominator)”) never reaches the UI; the canonical reason lives in the tooltip.
enum ProgressPresentation: Equatable {
    case determinate(label: String, done: Int, total: Int)
    case indeterminate(label: String, done: Int?)
    case lifecycle(label: String)

    var fieldLabel: String {
        if case .lifecycle = self { return "Execution" }
        return "Progress"
    }

    static let unavailableReason = "No canonical progress denominator is available."
}

extension ObservedTask {
    var progressPresentation: ProgressPresentation {
        // A live denominator must belong to the phase that is actually running.
        if let current = phases.first(where: { $0.state != "COMPLETED" && ($0.totalUnits ?? 0) > 0 && $0.completedUnits != nil }),
           let done = current.completedUnits, let total = current.totalUnits, total > 0 {
            return .determinate(label: current.title, done: done, total: total)
        }
        // Finished units only describe the whole execution once the execution is complete;
        // a blocked or failed task must never read as 100%.
        if monitorStatus == .completed,
           let last = phases.last(where: { ($0.totalUnits ?? 0) > 0 && $0.completedUnits != nil }),
           let done = last.completedUnits, let total = last.totalUnits, total > 0 {
            return .determinate(label: last.title, done: done, total: total)
        }
        if let progressPercent, progressPercent.isFinite, (0...100).contains(progressPercent),
           progressBasis != "NO_PERSISTED_DENOMINATOR" {
            return .determinate(label: stage, done: Int(progressPercent.rounded()), total: 100)
        }
        let completedUnits = phases.compactMap(\.completedUnits).reduce(0, +)
        if !phases.isEmpty {
            return .indeterminate(label: stage, done: completedUnits > 0 ? completedUnits : nil)
        }
        // Native turns expose lifecycle facts, not a measurable work denominator.
        // Keep completion separate from the business outcome in the response.
        let label = monitorStatus == .completed ? "Turn completed" : monitorStatus.label
        return .lifecycle(label: label)
    }
}

// MARK: - Views (sidebar navigation)

enum MonitorView: String, CaseIterable, Identifiable {
    case active, blocked, failed, recent, completed

    var id: String { rawValue }

    var label: String {
        switch self {
        case .active: return "Active"
        case .blocked: return "Blocked"
        case .failed: return "Failed"
        case .recent: return "Recent"
        case .completed: return "Completed"
        }
    }

    var navigationTitle: String {
        switch self {
        case .recent: return "所有对话"
        case .active: return "运行中"
        case .blocked: return "需关注"
        case .failed: return "失败"
        case .completed: return "已完成"
        }
    }

    /// ⌘1 – ⌘5, per the Developer Handoff keyboard table.
    var shortcutIndex: Int {
        switch self {
        case .active: return 1
        case .blocked: return 2
        case .failed: return 3
        case .recent: return 4
        case .completed: return 5
        }
    }

    /// The status a view's count carries when it needs attention. One shared rule for all
    /// five views — never a per-view special case — and only colour: the count is plain
    /// text, so attention can never widen it or push the digits off the alignment column.
    var countTint: MonitorStatus? {
        switch self {
        case .blocked: return .blocked
        case .failed: return .failed
        case .active, .recent, .completed: return nil
        }
    }

    func matches(_ status: MonitorStatus) -> Bool {
        switch self {
        case .active: return status == .running || status == .blocked
        case .blocked: return status == .blocked
        case .failed: return status == .failed
        case .recent: return true
        case .completed: return status == .completed || status == .cancelled
        }
    }
}

// MARK: - Timeline presentation

enum TimelineKind {
    case start, connect, dispatch, done, deliver, writeback, progress, error, warn, observe

    /// Glyph + colour per the design's EVENT_ICON table.
    var symbol: String {
        switch self {
        case .start: return "waveform.path.ecg"
        case .connect: return "powerplug"
        case .dispatch: return "display"
        case .done, .writeback: return "checkmark"
        case .deliver: return "shippingbox"
        case .progress: return "chevron.right"
        case .error: return "xmark"
        case .warn: return "clock"
        case .observe: return "circle.fill"
        }
    }

    var color: Color {
        switch self {
        case .start, .connect, .dispatch, .observe: return DS.Palette.textSecondary
        case .done, .deliver, .writeback: return DS.Palette.success
        case .progress: return DS.Palette.running
        case .error: return DS.Palette.error
        case .warn: return DS.Palette.warning
        }
    }
}

struct TimelineItem: Identifiable, Equatable {
    let id: String
    let time: String
    let kind: TimelineKind
    let title: String
    let meta: String?
    let mono: String?
    var occurredAt: Date? = nil
}

/// Observer event kinds → human timeline titles.
///
/// The Observer wire model deliberately carries no event payload, so a timeline row shows
/// the canonical event reference as mono metadata instead of free text (docs/LOOP_MONITOR.md
/// forbids exposing raw stdout/stderr/argv/reasoning).
enum EventPresentation {
    static func kind(for observerKind: String) -> TimelineKind {
        switch observerKind {
        case "V1SnapshotBaselineImported": return .start
        case "V1ExecutionClaimObserved", "V1UnattributedExecutionClaimObserved": return .dispatch
        case "V1HostExecutionStartedObserved": return .dispatch
        case "V1ExecutionProgressObserved": return .progress
        // Recording a fact is not a success: these two are neutral observations, so a
        // blocked or failed execution never ends on a green check it did not earn.
        case "V1HostEvidenceObserved": return .observe
        case "V1ExecutionResultPersistedObserved": return .writeback
        case "V1TerminalStateObserved": return .observe
        case "V1LeaseReleasedObserved", "V1UnattributedLeaseReleasedObserved": return .deliver
        default: return .progress
        }
    }

    static func title(for observerKind: String) -> String {
        switch observerKind {
        case "V1SnapshotBaselineImported": return "Execution baseline imported"
        case "V1ExecutionClaimObserved": return "Execution claimed"
        case "V1UnattributedExecutionClaimObserved": return "Execution claimed without attribution"
        case "V1HostExecutionStartedObserved": return "Host command dispatched"
        case "V1ExecutionProgressObserved": return "Progress recorded"
        case "V1HostEvidenceObserved": return "Host evidence recorded"
        case "V1ExecutionResultPersistedObserved": return "Result persisted"
        case "V1TerminalStateObserved": return "Terminal state observed"
        case "V1LeaseReleasedObserved": return "Lease released"
        case "V1UnattributedLeaseReleasedObserved": return "Lease released without attribution"
        default: return observerKind.replacingOccurrences(of: "_", with: " ").capitalized
        }
    }
}
