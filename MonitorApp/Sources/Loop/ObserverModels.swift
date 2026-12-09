import Foundation

// Canonical v1 wire models. Use JSONDecoder.keyDecodingStrategy = .convertFromSnakeCase.
// Open string states preserve forward compatibility; never decode unknown state as PASS.
// ISO-8601 timestamps stay Strings to preserve exact source precision and nullability.
public struct ObserverHealth: Codable, Sendable {
    public let schemaVersion: String
    public let status: String
    public let readOnly: Bool
    public let observedAt: String
    public let authorityLiveness: String
    public let authMode: String
    public let eventsTransport: String
    public var authority: String? = nil
    public var observationSource: String? = nil
}

public struct TaskPage: Codable, Sendable {
    public let schemaVersion: String
    public let observedAt: String
    public let items: [ObservedTask]
    public let nextOffset: Int?
    public let hasMore: Bool
}

private struct ReasoningEffortEnvelope: Decodable {
    let effort: String?
}

public struct ObservedTask: Codable, Identifiable, Sendable {
    public var id: String { taskRef }
    public let schemaVersion: String
    public let taskRef: String
    public let executionRef: String?
    public let project: String?
    public let title: String?
    public let host: String?
    public let state: String
    public let stage: String
    public let executionState: String
    public let executionStage: String
    public let model: ModelIdentity
    public let reasoning: String? // effort setting only; never reasoning content
    public let currentActivity: CurrentActivity
    public let blocker: Blocker?
    public let timestamps: TaskTimestamps
    public let elapsedSeconds: Int?
    public let codexRunning: Bool
    public let retryRequired: Bool
    public let mutationBoundary: MutationBoundary
    public let routing: Routing
    public let phases: [Phase]
    public let progressPercent: Double?
    public let progressBasis: String
    public let recentEvents: EventPage
    public let hostOperations: [HostOperation]
    public let hostOperationsHasMore: Bool
    public let finalResult: FinalResult?
    public let artifacts: [ArtifactMetadata]
    public let artifactsStatus: String
    public let menuState: String
    /// Original v2 identity for read-only native session content; never an execution ref.
    public var observationId: String? = nil
    public var nativeConversation: NativeConversation? = nil
    public var codexUri: String? = nil
    public var observationFreshness: String? = nil
    public var observationLivenessReason: String? = nil
    public var observationLivenessValidUntil: Double? = nil
    /// Unified-engine execution surface (`tmux`, `stdio`, or `external`). Optional so
    /// older v1 projections and synthetic snapshots keep decoding unchanged.
    public var executionMode: String? = nil
    /// Attach metadata is presentation-only; the client never controls the session.
    public var tmuxSession: String? = nil
    public var attachCommand: String? = nil
    public var attachNewCommand: String? = nil
    /// Managed long-running child jobs. Only `GET /v1/tasks/{ref}` projects
    /// `jobs`; list pages and older servers omit the key, which decodes as `[]`.
    public let jobs: [ManagedJob]

    public init(
        schemaVersion: String,
        taskRef: String,
        executionRef: String?,
        project: String?,
        title: String?,
        host: String?,
        state: String,
        stage: String,
        executionState: String,
        executionStage: String,
        model: ModelIdentity,
        reasoning: String?,
        currentActivity: CurrentActivity,
        blocker: Blocker?,
        timestamps: TaskTimestamps,
        elapsedSeconds: Int?,
        codexRunning: Bool,
        retryRequired: Bool,
        mutationBoundary: MutationBoundary,
        routing: Routing,
        phases: [Phase],
        progressPercent: Double?,
        progressBasis: String,
        recentEvents: EventPage,
        hostOperations: [HostOperation],
        hostOperationsHasMore: Bool,
        finalResult: FinalResult?,
        artifacts: [ArtifactMetadata],
        artifactsStatus: String,
        menuState: String,
        observationId: String? = nil,
        nativeConversation: NativeConversation? = nil,
        codexUri: String? = nil,
        observationFreshness: String? = nil,
        observationLivenessReason: String? = nil,
        observationLivenessValidUntil: Double? = nil,
        executionMode: String? = nil,
        tmuxSession: String? = nil,
        attachCommand: String? = nil,
        attachNewCommand: String? = nil,
        jobs: [ManagedJob] = []
    ) {
        self.schemaVersion = schemaVersion
        self.taskRef = taskRef
        self.executionRef = executionRef
        self.project = project
        self.title = title
        self.host = host
        self.state = state
        self.stage = stage
        self.executionState = executionState
        self.executionStage = executionStage
        self.model = model
        self.reasoning = reasoning
        self.currentActivity = currentActivity
        self.blocker = blocker
        self.timestamps = timestamps
        self.elapsedSeconds = elapsedSeconds
        self.codexRunning = codexRunning
        self.retryRequired = retryRequired
        self.mutationBoundary = mutationBoundary
        self.routing = routing
        self.phases = phases
        self.progressPercent = progressPercent
        self.progressBasis = progressBasis
        self.recentEvents = recentEvents
        self.hostOperations = hostOperations
        self.hostOperationsHasMore = hostOperationsHasMore
        self.finalResult = finalResult
        self.artifacts = artifacts
        self.artifactsStatus = artifactsStatus
        self.menuState = menuState
        self.observationId = observationId
        self.nativeConversation = nativeConversation
        self.codexUri = codexUri
        self.observationFreshness = observationFreshness
        self.observationLivenessReason = observationLivenessReason
        self.observationLivenessValidUntil = observationLivenessValidUntil
        self.executionMode = executionMode
        self.tmuxSession = tmuxSession
        self.attachCommand = attachCommand
        self.attachNewCommand = attachNewCommand
        self.jobs = jobs
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, taskRef, executionRef, project, title, host, state, stage
        case executionState, executionStage, model, reasoning, currentActivity, blocker
        case timestamps, elapsedSeconds, codexRunning, retryRequired, mutationBoundary
        case routing, phases, progressPercent, progressBasis, recentEvents
        case hostOperations, hostOperationsHasMore, finalResult, artifacts, artifactsStatus
        case menuState, observationId, nativeConversation, codexUri, observationFreshness
        case observationLivenessReason, observationLivenessValidUntil
        case executionMode, tmuxSession, attachCommand, attachNewCommand, jobs
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try c.decode(String.self, forKey: .schemaVersion)
        taskRef = try c.decode(String.self, forKey: .taskRef)
        executionRef = try c.decodeIfPresent(String.self, forKey: .executionRef)
        project = try c.decodeIfPresent(String.self, forKey: .project)
        title = try c.decodeIfPresent(String.self, forKey: .title)
        host = try c.decodeIfPresent(String.self, forKey: .host)
        state = try c.decode(String.self, forKey: .state)
        stage = try c.decode(String.self, forKey: .stage)
        executionState = try c.decode(String.self, forKey: .executionState)
        executionStage = try c.decode(String.self, forKey: .executionStage)
        model = try c.decode(ModelIdentity.self, forKey: .model)
        if let str = try? c.decodeIfPresent(String.self, forKey: .reasoning) {
            reasoning = str
        } else if let obj = try? c.decodeIfPresent(ReasoningEffortEnvelope.self, forKey: .reasoning) {
            reasoning = obj.effort
        } else {
            reasoning = nil
        }
        currentActivity = try c.decode(CurrentActivity.self, forKey: .currentActivity)
        blocker = try c.decodeIfPresent(Blocker.self, forKey: .blocker)
        timestamps = try c.decode(TaskTimestamps.self, forKey: .timestamps)
        elapsedSeconds = try c.decodeIfPresent(Int.self, forKey: .elapsedSeconds)
        codexRunning = try c.decode(Bool.self, forKey: .codexRunning)
        retryRequired = try c.decode(Bool.self, forKey: .retryRequired)
        mutationBoundary = try c.decode(MutationBoundary.self, forKey: .mutationBoundary)
        routing = try c.decode(Routing.self, forKey: .routing)
        phases = try c.decode([Phase].self, forKey: .phases)
        progressPercent = try c.decodeIfPresent(Double.self, forKey: .progressPercent)
        progressBasis = try c.decode(String.self, forKey: .progressBasis)
        recentEvents = try c.decode(EventPage.self, forKey: .recentEvents)
        hostOperations = try c.decode([HostOperation].self, forKey: .hostOperations)
        hostOperationsHasMore = try c.decode(Bool.self, forKey: .hostOperationsHasMore)
        finalResult = try c.decodeIfPresent(FinalResult.self, forKey: .finalResult)
        artifacts = try c.decode([ArtifactMetadata].self, forKey: .artifacts)
        artifactsStatus = try c.decode(String.self, forKey: .artifactsStatus)
        menuState = try c.decode(String.self, forKey: .menuState)
        observationId = try c.decodeIfPresent(String.self, forKey: .observationId)
        nativeConversation = try c.decodeIfPresent(NativeConversation.self, forKey: .nativeConversation)
        codexUri = try c.decodeIfPresent(String.self, forKey: .codexUri)
        observationFreshness = try c.decodeIfPresent(String.self, forKey: .observationFreshness)
        observationLivenessReason = try c.decodeIfPresent(String.self, forKey: .observationLivenessReason)
        observationLivenessValidUntil = try c.decodeIfPresent(Double.self, forKey: .observationLivenessValidUntil)
        executionMode = try c.decodeIfPresent(String.self, forKey: .executionMode)
        tmuxSession = try c.decodeIfPresent(String.self, forKey: .tmuxSession)
        attachCommand = try c.decodeIfPresent(String.self, forKey: .attachCommand)
        attachNewCommand = try c.decodeIfPresent(String.self, forKey: .attachNewCommand)
        jobs = try c.decodeIfPresent([ManagedJob].self, forKey: .jobs) ?? []
    }
}

public struct NativeConversation: Codable, Sendable {
    public let nodeId: String
    public let provider: String
    public let threadId: String
}

public struct ModelIdentity: Codable, Sendable {
    public let logical: String?
    public let resolved: String?
}
public struct CurrentActivity: Codable, Sendable {
    public let kind: String
    public let label: String
    public let observedAt: String?
}
public struct Blocker: Codable, Sendable {
    public let code: String
    public let message: String
}
public struct TaskTimestamps: Codable, Sendable {
    public let createdAt: String?
    public let updatedAt: String?
    public let lastProgressAt: String?
    public let startedAt: String?
    public let completedAt: String?
    public let observedAt: String
}
public struct MutationBoundary: Codable, Sendable {
    public let observerReadOnly: Bool
    public let allowedActions: [String]
    public let executionOperationClasses: [String]?
    public let executionSurface: String?
    public let authorityStatus: String
}
public struct RouteComponent: Codable, Sendable {
    public let identifier: String?
    public let status: String
}
public struct Routing: Codable, Sendable {
    public let host: RouteComponent
    public let surface: RouteComponent
    public let provider: RouteComponent
    public let transport: RouteComponent
}
public struct Phase: Codable, Identifiable, Sendable {
    public var id: String { phaseRef }
    public let phaseRef: String
    public let title: String
    public let state: String
    public let completedUnits: Int?
    public let totalUnits: Int?
    public let unit: String?
    public let evidenceRef: String
    public let progressPercent: Double?
}
public struct EventPage: Codable, Sendable {
    public let schemaVersion: String? // present on endpoint, omitted on nested recent_events
    public let taskRef: String?
    public let observedAt: String?
    public let items: [ObserverEvent]
    public let nextCursor: String
    public let hasMore: Bool
    public let coverage: String
}
public struct ObserverEvent: Codable, Identifiable, Sendable {
    public var id: String { eventRef }
    public let cursor: String
    public let eventRef: String
    public let kind: String
    public let executionRef: String?
    public let occurredAt: String?
    public let recordedAt: String?
}
public struct HostOperation: Codable, Identifiable, Sendable, Equatable {
    public var id: String { hostExecutionRef }
    public let hostExecutionRef: String
    public let executionRef: String
    public let host: String
    public let surface: String
    public let operationClass: String
    public let capability: String
    public let operation: String
    public let startedAt: String?
    public let completedAt: String?
    public let durationMs: Int?
    public let exitCode: Int?
    public let resultState: String
    public let timedOut: Bool
}
public struct FinalResult: Codable, Sendable, Equatable {
    public let executionRef: String?
    public let status: String
    public let summary: String?
    public let validation: String?
    public let blockers: String?
    public let nextState: String?
    public let receivedAt: String?
    public let changedFiles: [String]? // v1 server always null; raw paths omitted
    public let textTruncated: Bool
    public let redaction: String

    public init(
        executionRef: String?,
        status: String,
        summary: String?,
        validation: String?,
        blockers: String?,
        nextState: String?,
        receivedAt: String?,
        changedFiles: [String]?,
        textTruncated: Bool,
        redaction: String
    ) {
        self.executionRef = executionRef
        self.status = status
        self.summary = summary
        self.validation = validation
        self.blockers = blockers
        self.nextState = nextState
        self.receivedAt = receivedAt
        self.changedFiles = changedFiles
        self.textTruncated = textTruncated
        self.redaction = redaction
    }
}
public struct ArtifactMetadata: Codable, Identifiable, Sendable {
    public var id: String { artifactRef }
    public let artifactRef: String
    public let displayName: String
    public let mediaType: String
    public let byteSize: Int
    public let sha256: String
    public let createdAt: String
    public let executionRef: String
    public let classification: String
    // No file path, file URL, signed download URL or arbitrary open action.
}
public struct ObserverError: Codable, Sendable {
    public let schemaVersion: String
    public let error: String
}

/// Server-side archive entry. The archive is a presentation preference owned by
/// the Observer; it never mutates task or execution state.
public struct RemoteArchiveEntry: Codable, Identifiable, Sendable, Equatable {
    public var id: String { taskRef }
    public let taskRef: String
    public let executionRef: String?
    public let title: String
    public let archivedAt: String

    public init(taskRef: String, executionRef: String?, title: String, archivedAt: String) {
        self.taskRef = taskRef
        self.executionRef = executionRef
        self.title = title
        self.archivedAt = archivedAt
    }
}

/// `GET|POST /v1/archives` envelope.
public struct ArchiveListPage: Codable, Sendable {
    public let schemaVersion: String
    public let items: [RemoteArchiveEntry]

    public init(schemaVersion: String, items: [RemoteArchiveEntry]) {
        self.schemaVersion = schemaVersion
        self.items = items
    }
}

/// `POST /v1/archives` request body.
struct ArchiveWriteRequest: Encodable, Sendable {
    let items: [RemoteArchiveEntry]
}

/// `GET /v1/app/latest` — the server-published app release manifest.
/// `build` is the monotonic `CFBundleVersion` used by the client updater.
public struct AppReleaseInfo: Codable, Sendable, Equatable {
    public let schemaVersion: String
    public let version: String
    public let build: Int64
    public let commit: String
    public let sha256: String
    public let sizeBytes: Int64
    public let publishedAt: String
    public let notes: String?

    public init(schemaVersion: String, version: String, build: Int64, commit: String,
                sha256: String, sizeBytes: Int64, publishedAt: String, notes: String?) {
        self.schemaVersion = schemaVersion
        self.version = version
        self.build = build
        self.commit = commit
        self.sha256 = sha256
        self.sizeBytes = sizeBytes
        self.publishedAt = publishedAt
        self.notes = notes
    }
}

// MARK: - Managed long-running jobs (stage == "WAITING_JOBS")

/// Arbitrary JSON carried by `jobs[].params|progress|metrics`. The server projects
/// whatever the agent wrote; nothing here is interpreted as canonical task state.
public enum JSONValue: Codable, Sendable, Equatable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() { self = .null; return }
        if let value = try? container.decode(Bool.self) { self = .bool(value); return }
        if let value = try? container.decode(Double.self) { self = .number(value); return }
        if let value = try? container.decode(String.self) { self = .string(value); return }
        if let value = try? container.decode([JSONValue].self) { self = .array(value); return }
        if let value = try? container.decode([String: JSONValue].self) { self = .object(value); return }
        throw DecodingError.dataCorruptedError(in: container,
                                               debugDescription: "Unsupported JSON value")
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .number(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }
}

extension JSONValue {
    /// One-line display text for grids and badges. Collections render as compact JSON.
    public var displayText: String {
        switch self {
        case .null: return "—"
        case .bool(let value): return value ? "true" : "false"
        case .number(let value):
            if value.isFinite, value.rounded() == value, abs(value) < 1e15 {
                return String(Int64(value))
            }
            return String(value)
        case .string(let value): return value
        case .array, .object:
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            guard let data = try? encoder.encode(self),
                  let text = String(data: data, encoding: .utf8) else { return "…" }
            return text
        }
    }

    public var doubleValue: Double? {
        if case .number(let value) = self { return value }
        return nil
    }

    public var intValue: Int? {
        guard let value = doubleValue, value.isFinite, abs(value) < 1e15 else { return nil }
        return Int(value.rounded())
    }

    public var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }
}

/// `jobs[].state` — STARTING/RUNNING are active, the rest are terminal.
public enum ManagedJobStatus: String, Sendable, Equatable {
    case starting = "STARTING"
    case running = "RUNNING"
    case completed = "COMPLETED"
    case failed = "FAILED"
    case cancelled = "CANCELLED"
    case unknown = "UNKNOWN"

    public init(rawState: String?) {
        switch rawState?.uppercased() {
        case "STARTING": self = .starting
        case "RUNNING": self = .running
        case "COMPLETED": self = .completed
        case "FAILED": self = .failed
        case "CANCELLED": self = .cancelled
        default: self = .unknown
        }
    }

    public var isActive: Bool { self == .starting || self == .running }
    public var isTerminal: Bool { self == .completed || self == .failed || self == .cancelled }
    public var label: String { rawValue }
}

/// One sorted key/value row from `jobs[].params` or `jobs[].metrics`.
public struct ManagedJobDisplayRow: Sendable, Equatable, Identifiable {
    public var id: String { key }
    public let key: String
    public let value: String

    public init(key: String, value: String) {
        self.key = key
        self.value = value
    }
}

/// One verified entry of `expected_artifacts`.
public struct ManagedJobArtifact: Codable, Sendable, Equatable, Identifiable {
    public var id: String { path }
    public let path: String
    public let exists: Bool
    public let bytes: Int64?
    public let ok: Bool

    public init(path: String, exists: Bool, bytes: Int64?, ok: Bool) {
        self.path = path
        self.exists = exists
        self.bytes = bytes
        self.ok = ok
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        path = try container.decodeIfPresent(String.self, forKey: .path) ?? ""
        exists = try container.decodeIfPresent(Bool.self, forKey: .exists) ?? false
        bytes = try container.decodeIfPresent(Int64.self, forKey: .bytes)
        // `ok` is server-derived (exists && bytes > 0); recompute for older payloads.
        ok = try container.decodeIfPresent(Bool.self, forKey: .ok)
            ?? (exists && (bytes ?? 0) > 0)
    }

    public var displayName: String {
        let last = (path as NSString).lastPathComponent
        return last.isEmpty ? path : last
    }

    public var bytesText: String? { bytes.map(ManagedJob.formatBytes) }
}

/// Normalized state of one parallel lane (worker core, symbol, or plan arm)
/// reported inside `jobs[].progress.lanes`.
public enum ManagedJobLaneState: String, Sendable, Equatable {
    case running, queued, done, failed, cancelled, idle

    public init(raw: String?) {
        switch raw?.lowercased() {
        case "running", "active", "working", "starting": self = .running
        case "queued", "pending", "waiting": self = .queued
        case "done", "completed", "ok", "pass", "passed": self = .done
        case "failed", "error": self = .failed
        case "cancelled", "canceled": self = .cancelled
        default: self = .idle
        }
    }

    public var label: String { rawValue.uppercased() }
    public var isRunning: Bool { self == .running }
    public var isQueued: Bool { self == .queued }
    public var isDone: Bool { self == .done }
}

/// One parallel execution lane inside `progress.lanes` (e.g. a rayon worker
/// core, a symbol, or a backtest plan arm).
public struct ManagedJobLane: Sendable, Equatable, Identifiable {
    public let id: String
    public let group: String
    public let label: String
    public let state: ManagedJobLaneState
    public let current: String?
    public let done: Int?
    public let total: Int?
    public let fraction: Double?
    public let elapsedSeconds: Double?
    public let metrics: [ManagedJobDisplayRow]

    public var progressText: String? {
        var parts: [String] = []
        if let done, let total, total > 0 {
            parts.append("\(done)/\(total)")
        }
        if let fraction {
            parts.append("\(Int((fraction * 100).rounded()))%")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    public var elapsedText: String? {
        guard let elapsedSeconds, elapsedSeconds.isFinite, elapsedSeconds >= 0 else { return nil }
        if elapsedSeconds < 10 { return String(format: "%.1fs", elapsedSeconds) }
        return ManagedJob.formatElapsed(Int(elapsedSeconds.rounded()))
    }
}

/// A managed child job projected by `GET /v1/tasks/{ref}`.
public struct ManagedJob: Codable, Sendable, Equatable, Identifiable {
    public var id: String { jobRef }
    public let jobRef: String
    public let name: String
    public let command: String?
    public let cwd: String?
    public let state: String
    public let pid: Int?
    public let pgid: Int?
    public let exitCode: Int?
    public let cpuPct: Double?
    public let rssBytes: Int64?
    public let elapsedSeconds: Int?
    public let etaSeconds: Int?
    public let params: JSONValue?
    public let progress: JSONValue?
    public let metrics: JSONValue?
    public let expectedArtifacts: [ManagedJobArtifact]
    public let logPath: String?
    public let logTail: String
    public let startedAt: String?
    public let updatedAt: String?
    public let completedAt: String?

    private enum CodingKeys: String, CodingKey {
        case jobRef, name, command, cwd, state, pid, pgid, exitCode
        case cpuPct, rssBytes, elapsedSeconds, etaSeconds, params, progress, metrics
        case expectedArtifacts, logPath, logTail, startedAt, updatedAt, completedAt
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        jobRef = try container.decodeIfPresent(String.self, forKey: .jobRef) ?? ""
        name = try container.decodeIfPresent(String.self, forKey: .name) ?? "job"
        command = try container.decodeIfPresent(String.self, forKey: .command)
        cwd = try container.decodeIfPresent(String.self, forKey: .cwd)
        state = try container.decodeIfPresent(String.self, forKey: .state) ?? "UNKNOWN"
        pid = try container.decodeIfPresent(Int.self, forKey: .pid)
        pgid = try container.decodeIfPresent(Int.self, forKey: .pgid)
        exitCode = try container.decodeIfPresent(Int.self, forKey: .exitCode)
        cpuPct = try container.decodeIfPresent(Double.self, forKey: .cpuPct)
        rssBytes = try container.decodeIfPresent(Int64.self, forKey: .rssBytes)
        elapsedSeconds = try container.decodeIfPresent(Int.self, forKey: .elapsedSeconds)
        etaSeconds = try container.decodeIfPresent(Int.self, forKey: .etaSeconds)
        params = try container.decodeIfPresent(JSONValue.self, forKey: .params)
        progress = try container.decodeIfPresent(JSONValue.self, forKey: .progress)
        metrics = try container.decodeIfPresent(JSONValue.self, forKey: .metrics)
        expectedArtifacts = try container.decodeIfPresent([ManagedJobArtifact].self,
                                                          forKey: .expectedArtifacts) ?? []
        logPath = try container.decodeIfPresent(String.self, forKey: .logPath)
        logTail = try container.decodeIfPresent(String.self, forKey: .logTail) ?? ""
        startedAt = try container.decodeIfPresent(String.self, forKey: .startedAt)
        updatedAt = try container.decodeIfPresent(String.self, forKey: .updatedAt)
        completedAt = try container.decodeIfPresent(String.self, forKey: .completedAt)
    }
}

extension ManagedJob {
    public var status: ManagedJobStatus { ManagedJobStatus(rawState: state) }
    public var isActive: Bool { status.isActive }
    public var isTerminal: Bool { status.isTerminal }

    private var progressObject: [String: JSONValue]? {
        if case .object(let object)? = progress { return object }
        return nil
    }

    private func firstInt(_ keys: [String]) -> Int? {
        for key in keys {
            if let value = progressObject?[key]?.intValue { return value }
        }
        return nil
    }

    private func firstDouble(_ keys: [String]) -> Double? {
        for key in keys {
            if let value = progressObject?[key]?.doubleValue, value.isFinite { return value }
        }
        return nil
    }

    private func firstString(_ keys: [String]) -> String? {
        for key in keys {
            if let value = progressObject?[key]?.stringValue,
               !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return value }
        }
        return nil
    }

    /// Counter keys mirror `jobs::progress_counters` on the server.
    public var progressDone: Int? { firstInt(["done", "current", "completed", "step"]) }
    public var progressTotal: Int? { firstInt(["total", "steps"]) }

    /// `done/total` first, then `fraction` (0…1), then `pct`/`percent` (0…100).
    public var progressFraction: Double? {
        if let done = progressDone, let total = progressTotal, total > 0 {
            return min(1, max(0, Double(done) / Double(total)))
        }
        if let fraction = firstDouble(["fraction"]) {
            return min(1, max(0, fraction))
        }
        if let percent = firstDouble(["pct", "percent"]) {
            return min(1, max(0, percent / 100))
        }
        return nil
    }

    public var progressLabel: String? {
        firstString(["current", "label", "stage", "phase", "detail", "message"])
    }

    /// `1/3 · segA · 33%` when the job reported structured progress.
    public var progressText: String? {
        var parts: [String] = []
        if let done = progressDone, let total = progressTotal {
            parts.append("\(done)/\(total)")
        }
        if let label = progressLabel, label != name { parts.append(label) }
        if let fraction = progressFraction {
            parts.append("\(Int((fraction * 100).rounded()))%")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// Effective ETA in seconds: server `eta_seconds` > `progress.eta_seconds` > rate estimate.
    public var effectiveEtaSeconds: Int? {
        guard isActive else { return nil }
        if let etaSeconds, etaSeconds >= 0 { return etaSeconds }
        if let explicit = firstDouble(["eta_seconds", "etaSeconds"]), explicit >= 0 {
            return Int(explicit.rounded())
        }
        if let elapsedSeconds, elapsedSeconds >= 2,
           let fraction = progressFraction, fraction > 0.001, fraction < 0.999 {
            let remaining = Double(elapsedSeconds) * (1.0 - fraction) / fraction
            if remaining.isFinite && remaining >= 0 {
                return Int(remaining.rounded())
            }
        }
        return nil
    }

    public var etaText: String? {
        effectiveEtaSeconds.map { "ETA \(Self.formatElapsed($0))" }
    }

    public var rateText: String? {
        guard let rate = firstDouble(["rate_per_sec", "ratePerSec"]), rate > 0 else { return nil }
        let unit = firstString(["unit"]) ?? "it"
        if rate >= 1 {
            return String(format: "%.1f %@/s", rate, unit)
        }
        return String(format: "%.1f %@/m", rate * 60, unit)
    }

    public var activeWorkers: Int? { firstInt(["active_workers", "activeWorkers"]) }
    public var maxWorkers: Int? { firstInt(["max_workers", "maxWorkers", "threads"]) }

    public var workersText: String? {
        if let active = activeWorkers, let max = maxWorkers, max > 0 {
            return "\(active)/\(max) thr"
        }
        if let max = maxWorkers, max > 0 {
            return "\(max) thr"
        }
        return nil
    }

    /// Parsed parallel execution lanes from `progress.lanes`.
    public var progressLanes: [ManagedJobLane] {
        guard case .array(let items)? = progressObject?["lanes"] else { return [] }
        return items.enumerated().compactMap { index, item -> ManagedJobLane? in
            guard case .object(let obj) = item else { return nil }
            let id = obj["id"]?.stringValue ?? "lane-\(index)"
            let group = (obj["group"]?.stringValue ?? "plan").lowercased()
            let label = obj["label"]?.stringValue ?? id
            let state = ManagedJobLaneState(raw: obj["state"]?.stringValue)
            let current = obj["current"]?.stringValue
            let done = obj["done"]?.intValue
            let total = obj["total"]?.intValue
            let fraction: Double?
            if let done, let total, total > 0 {
                fraction = min(1, max(0, Double(done) / Double(total)))
            } else if let pct = obj["pct"]?.doubleValue ?? obj["percent"]?.doubleValue, pct.isFinite {
                fraction = min(1, max(0, pct / 100.0))
            } else {
                fraction = nil
            }
            let elapsed = obj["elapsed_s"]?.doubleValue ?? obj["elapsedSeconds"]?.doubleValue
            let laneMetrics = Self.rows(from: obj["metrics"])
            return ManagedJobLane(
                id: id,
                group: group,
                label: label,
                state: state,
                current: current,
                done: done,
                total: total,
                fraction: fraction,
                elapsedSeconds: elapsed,
                metrics: laneMetrics
            )
        }
    }

    /// Ordered distinct lane groups present in `progressLanes` (`worker`, `symbol`, `arm`, ...).
    public var laneGroups: [String] {
        var seen = Set<String>()
        var ordered: [String] = []
        let preferred = ["worker", "symbol", "arm", "plan", "stage"]
        let present = Set(progressLanes.map(\.group))
        for key in preferred where present.contains(key) {
            seen.insert(key)
            ordered.append(key)
        }
        for lane in progressLanes where seen.insert(lane.group).inserted {
            ordered.append(lane.group)
        }
        return ordered
    }

    public var cpuText: String? {
        guard let cpuPct, cpuPct.isFinite else { return nil }
        if cpuPct >= 100 {
            return String(format: "%.1fc", cpuPct / 100.0)
        }
        return String(format: "%.0f%%", cpuPct)
    }

    public var rssText: String? { rssBytes.map(ManagedJob.formatBytes) }
    public var elapsedText: String? { elapsedSeconds.map(ManagedJob.formatElapsed) }

    /// Stable, sorted display rows for the Parameters/Metrics grids.
    public var paramRows: [ManagedJobDisplayRow] { Self.rows(from: params) }
    public var metricRows: [ManagedJobDisplayRow] { Self.rows(from: metrics) }

    private static func rows(from value: JSONValue?) -> [ManagedJobDisplayRow] {
        guard case .object(let object)? = value else { return [] }
        return object.keys.sorted().map { key in
            ManagedJobDisplayRow(key: key, value: object[key]?.displayText ?? "—")
        }
    }

    public static func formatBytes(_ bytes: Int64) -> String {
        let value = Double(bytes)
        if bytes < 1024 { return "\(bytes) B" }
        if bytes < 1_048_576 { return String(format: "%.1f KB", value / 1024) }
        if bytes < 1_073_741_824 { return String(format: "%.1f MB", value / 1_048_576) }
        return String(format: "%.2f GB", value / 1_073_741_824)
    }

    public static func formatElapsed(_ seconds: Int) -> String {
        let total = max(0, seconds)
        if total < 60 { return "\(total)s" }
        let minutes = total / 60
        if minutes < 60 { return String(format: "%dm %02ds", minutes, total % 60) }
        return String(format: "%dh %02dm", minutes / 60, minutes % 60)
    }
}
