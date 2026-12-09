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
    /// Optional parent task link for continuous multi-turn conversations.
    public var parentTaskId: String? = nil
    /// Structured interactive question emitted when `stage == "WAITING_INPUT"` (e.g. `AskUserQuestion`).
    public var pendingQuestion: PendingQuestion? = nil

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
        parentTaskId: String? = nil,
        pendingQuestion: PendingQuestion? = nil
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
        self.parentTaskId = parentTaskId
        self.pendingQuestion = pendingQuestion
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, taskRef, executionRef, project, title, host, state, stage
        case executionState, executionStage, model, reasoning, currentActivity, blocker
        case timestamps, elapsedSeconds, codexRunning, retryRequired, mutationBoundary
        case routing, phases, progressPercent, progressBasis, recentEvents
        case hostOperations, hostOperationsHasMore, finalResult, artifacts, artifactsStatus
        case menuState, observationId, nativeConversation, codexUri, observationFreshness
        case observationLivenessReason, observationLivenessValidUntil
        case executionMode, tmuxSession, attachCommand, attachNewCommand
        case parentTaskId, pendingQuestion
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
        parentTaskId = try? c.decodeIfPresent(String.self, forKey: .parentTaskId)
        pendingQuestion = try? c.decodeIfPresent(PendingQuestion.self, forKey: .pendingQuestion)
    }
}

public struct PendingQuestionOption: Codable, Sendable, Equatable, Identifiable {
    public var id: String { label }
    public let label: String
    public let description: String?

    public init(label: String, description: String? = nil) {
        self.label = label
        self.description = description
    }
}

public struct PendingQuestionItem: Codable, Sendable, Equatable, Identifiable {
    public var id: String { "\(header ?? "")::\(question)" }
    public let question: String
    public let header: String?
    public let options: [PendingQuestionOption]
    public let multiSelect: Bool

    public init(question: String, header: String? = nil, options: [PendingQuestionOption] = [], multiSelect: Bool = false) {
        self.question = question
        self.header = header
        self.options = options
        self.multiSelect = multiSelect
    }

    private enum CodingKeys: String, CodingKey {
        case question, header, options, multiSelect
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        question = try c.decodeIfPresent(String.self, forKey: .question) ?? ""
        header = try c.decodeIfPresent(String.self, forKey: .header)
        options = try c.decodeIfPresent([PendingQuestionOption].self, forKey: .options) ?? []
        multiSelect = try c.decodeIfPresent(Bool.self, forKey: .multiSelect) ?? false
    }
}

public struct PendingQuestion: Codable, Sendable, Equatable {
    public let toolUseId: String?
    public let question: String
    public let header: String?
    public let options: [PendingQuestionOption]
    public let multiSelect: Bool
    public let questions: [PendingQuestionItem]
    public let truncated: Bool

    public init(
        toolUseId: String? = nil,
        question: String,
        header: String? = nil,
        options: [PendingQuestionOption] = [],
        multiSelect: Bool = false,
        questions: [PendingQuestionItem] = [],
        truncated: Bool = false
    ) {
        self.toolUseId = toolUseId
        self.question = question
        self.header = header
        self.options = options
        self.multiSelect = multiSelect
        self.questions = questions
        self.truncated = truncated
    }

    private enum CodingKeys: String, CodingKey {
        case toolUseId, question, header, options, multiSelect, questions, truncated
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        toolUseId = try c.decodeIfPresent(String.self, forKey: .toolUseId)
        question = try c.decodeIfPresent(String.self, forKey: .question) ?? ""
        header = try c.decodeIfPresent(String.self, forKey: .header)
        options = try c.decodeIfPresent([PendingQuestionOption].self, forKey: .options) ?? []
        multiSelect = try c.decodeIfPresent(Bool.self, forKey: .multiSelect) ?? false
        questions = try c.decodeIfPresent([PendingQuestionItem].self, forKey: .questions) ?? []
        truncated = try c.decodeIfPresent(Bool.self, forKey: .truncated) ?? false
    }

    public var effectiveQuestions: [PendingQuestionItem] {
        if !questions.isEmpty { return questions }
        guard !question.isEmpty || !options.isEmpty else { return [] }
        return [PendingQuestionItem(question: question, header: header, options: options, multiSelect: multiSelect)]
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
