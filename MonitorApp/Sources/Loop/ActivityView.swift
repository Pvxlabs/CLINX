import AppKit
import Combine
import SwiftUI
@preconcurrency import MarkdownUI

struct ActivityView: View, Equatable {
    let turns: [ObservedTask]
    let threadIdentity: String
    let service: (any ActivityServing)?

    init(turns: [ObservedTask], threadIdentity: String, service: (any ActivityServing)?) {
        let resolvedTurns = turns.isEmpty ? [] : turns
        self.turns = resolvedTurns
        self.threadIdentity = threadIdentity
        self.service = service
    }

    /// Backwards-compatible single-task initializer for tests and standalone views.
    init(task: ObservedTask, service: (any ActivityServing)?) {
        self.init(turns: [task], threadIdentity: "task:\(task.taskRef)", service: service)
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        guard lhs.threadIdentity == rhs.threadIdentity,
              lhs.turns.count == rhs.turns.count else { return false }
        for (l, r) in zip(lhs.turns, rhs.turns) {
            let same = l.taskRef == r.taskRef &&
                l.executionRef == r.executionRef &&
                l.hostOperations == r.hostOperations &&
                l.hostOperationsHasMore == r.hostOperationsHasMore &&
                l.exactResult == r.exactResult &&
                l.monitorStatus.rawValue == r.monitorStatus.rawValue &&
                l.state == r.state &&
                l.executionState == r.executionState &&
                l.codexRunning == r.codexRunning &&
                l.timestamps.completedAt == r.timestamps.completedAt &&
                l.providerDisplayName == r.providerDisplayName &&
                l.executionMode == r.executionMode
            if !same { return false }
        }
        return true
    }

    var body: some View {
        ActivityContentView(turns: turns, threadIdentity: threadIdentity, service: service)
    }
}

/// Coordinates per-turn `ActivityStore` instances inside one continuous multi-turn conversation.
/// Completed historical turns fetch once and stop polling; only active turns poll live.
@MainActor
private final class ThreadActivityCoordinator: ObservableObject {
    @Published private(set) var updateTick: Int = 0

    private var stores: [String: ActivityStore] = [:]
    private var runTasks: [String: Task<Void, Never>] = [:]
    private var cancellables: [String: AnyCancellable] = [:]

    private static func storeKey(for turn: ObservedTask) -> String? {
        guard let exec = turn.executionRef?.trimmingCharacters(in: .whitespacesAndNewlines),
              !exec.isEmpty else { return nil }
        return "\(turn.taskRef)::\(exec)"
    }

    func store(for turn: ObservedTask) -> ActivityStore? {
        guard let key = Self.storeKey(for: turn) else { return nil }
        return stores[key]
    }

    func sync(turns: [ObservedTask], service: (any ActivityServing)?) {
        var activeKeys: Set<String> = []
        for turn in turns {
            let terminal = ActivityContentView.isTerminal(turn)
            guard let key = Self.storeKey(for: turn),
                  let exec = turn.executionRef else { continue }
            activeKeys.insert(key)

            if let existing = stores[key] {
                existing.updateTerminal(terminal)
            } else {
                let feed = ActivityStore(
                    taskRef: turn.taskRef,
                    executionRef: exec,
                    service: service,
                    terminal: terminal
                )
                stores[key] = feed
                cancellables[key] = feed.objectWillChange
                    .receive(on: RunLoop.main)
                    .sink { [weak self] _ in
                        self?.updateTick &+= 1
                    }
                runTasks[key] = Task { [weak feed] in
                    await feed?.run()
                }
            }
        }

        // Clean up stores for turns no longer in this thread
        let removedKeys = Set(stores.keys).subtracting(activeKeys)
        for key in removedKeys {
            runTasks[key]?.cancel()
            runTasks.removeValue(forKey: key)
            cancellables.removeValue(forKey: key)
            stores[key]?.stop()
            stores.removeValue(forKey: key)
        }
    }

    func stopAll() {
        for (_, task) in runTasks { task.cancel() }
        runTasks.removeAll()
        cancellables.removeAll()
        for (_, store) in stores { store.stop() }
    }
}

/// Converts the high-frequency AppKit live-scroll stream into the two states the UI needs.
/// `nil` means the notification was a duplicate and must not invalidate SwiftUI state.
struct ActivityScrollTransition {
    private(set) var last: Bool? = nil

    mutating func update(_ atBottom: Bool) -> Bool? {
        guard last != atBottom else { return nil }
        last = atBottom
        return atBottom
    }
}

private struct RenderedTurnSection: Identifiable {
    let id: String
    let turn: ObservedTask
    let feed: ActivityStore?
    let transcript: ChatTranscriptSnapshot
    let isRunning: Bool
    let notice: String?
}

private struct ActivityContentView: View {
    let turns: [ObservedTask]
    let threadIdentity: String
    let service: (any ActivityServing)?

    @StateObject private var coordinator = ThreadActivityCoordinator()
    @ObservedObject private var turnMetaStore = ConversationTurnStore.shared

    @State private var following = true
    @State private var newActivity = false
    @State private var loadingEarlier = false
    @State private var scrollScheduled = false
    @State private var bottomScrollSignal = 0
    /// Held at the thread level (outside `LazyVStack`) so expanding a raw log,
    /// unfolded middle actions, or completed plan checklist never resets on live stream ticks.
    @State private var expandedGroupIDs: Set<String> = []
    @State private var unfoldedGroupIDs: Set<String> = []
    @State private var expandedThoughtIDs: Set<String> = []
    @State private var expandedPlanTurnIDs: Set<String> = []
    @State private var cachedSections: [RenderedTurnSection] = []
    @State private var cachedBuildKey: String = ""

    static func isTerminal(_ task: ObservedTask) -> Bool {
        let terminalStates = ["COMPLETED", "FAILED", "CANCELLED", "STOPPED"]
        if task.timestamps.completedAt != nil || terminalStates.contains(task.state) ||
            terminalStates.contains(task.executionState) {
            return true
        }
        guard let resultStatus = task.exactResult?.status else { return false }
        guard ["completed", "failed", "cancelled"].contains(task.monitorStatus.rawValue) else { return false }
        return ["PASS", "FAILED", "CANCELLED"].contains(resultStatus)
    }

    private var activePendingFollowUp: PendingFollowUp? {
        guard let pending = turnMetaStore.pendingFollowUp,
              pending.threadIdentity == threadIdentity else { return nil }
        if let assigned = pending.assignedTaskRef,
           turns.contains(where: { $0.taskRef == assigned }) {
            return nil
        }
        return pending
    }

    private var turnRefsKey: String {
        turns.map { "\($0.taskRef):\($0.executionRef ?? ""):\($0.monitorStatus.rawValue)" }
            .joined(separator: "|")
    }

    private var sectionsBuildKey: String {
        "\(turnRefsKey)|tick:\(coordinator.updateTick)|rev:\(turnMetaStore.revision)"
    }

    private func computeSections() -> [RenderedTurnSection] {
        turns.map { turn in
            let feed = coordinator.store(for: turn)
            let isRunning = !Self.isTerminal(turn)
            let knownPrompt = turnMetaStore.prompt(for: turn.taskRef)
            let transcript = ChatTranscriptBuilder.build(
                from: feed?.messages ?? [],
                knownUserPrompt: knownPrompt,
                defaultPromptDate: turn.startedDate
            )
            // Hide transient startup notice while a newly claimed execution is waiting for its first event
            let rawNotice = feed?.notice
            let filteredNotice: String? = {
                guard let rawNotice else { return nil }
                if isRunning && (
                    rawNotice.contains("No provider turn is linked") ||
                    rawNotice.contains("Waiting for this execution") ||
                    rawNotice.contains("No exact execution")
                ) {
                    return nil
                }
                return rawNotice
            }()
            return RenderedTurnSection(
                id: turn.taskRef,
                turn: turn,
                feed: feed,
                transcript: transcript,
                isRunning: isRunning,
                notice: filteredNotice
            )
        }
    }

    private func refreshSectionsIfNeeded() {
        let key = sectionsBuildKey
        guard key != cachedBuildKey else { return }
        let built = computeSections()
        var tx = Transaction()
        tx.disablesAnimations = true
        tx.animation = nil
        withTransaction(tx) {
            cachedBuildKey = key
            cachedSections = built
        }
    }

    private func liveSignature(for sections: [RenderedTurnSection]) -> String {
        let parts = sections.map { sec in
            let count = sec.transcript.entries.count
            let lastID = sec.transcript.entries.last?.id ?? ""
            let lastLen: Int = {
                guard let last = sec.transcript.entries.last else { return 0 }
                switch last {
                case .user(_, let t, _): return t.utf8.count
                case .executionGroup(let g): return g.steps.count
                case .assistant(_, let t, _, _, _, _): return t.utf8.count
                }
            }()
            let planKey = sec.transcript.latestPlan.map {
                "\($0.completedCount)/\($0.totalCount):\($0.activeStep?.id ?? -1)"
            } ?? "noplan"
            return "\(sec.id):\(sec.isRunning):\(count):\(lastID):\(lastLen):\(planKey):\(sec.transcript.liveActivityLabel):\(sec.turn.exactResult?.receivedAt ?? "")"
        }
        return parts.joined(separator: ";") + "|pending:\(activePendingFollowUp?.id ?? "none")"
    }

    var body: some View {
        let sections = cachedSections.isEmpty && !turns.isEmpty ? computeSections() : cachedSections
        let signature = liveSignature(for: sections)

        GeometryReader { viewport in
            let detailMaxHeight = max(130, min(250, floor(viewport.size.height * 0.25)))
            let paneWidth = max(220, viewport.size.width)
            scrollRegion(
                sections: sections,
                signature: signature,
                detailMaxHeight: detailMaxHeight,
                paneWidth: paneWidth
            )
        }
        .onAppear {
            coordinator.sync(turns: turns, service: service)
            turnMetaStore.backfillTurnsIfNeeded(turns)
            refreshSectionsIfNeeded()
        }
        .onChange(of: turnRefsKey) { _ in
            coordinator.sync(turns: turns, service: service)
            turnMetaStore.backfillTurnsIfNeeded(turns)
            refreshSectionsIfNeeded()
        }
        .onChange(of: sectionsBuildKey) { _ in
            refreshSectionsIfNeeded()
        }
        .onDisappear {
            coordinator.stopAll()
        }
    }

    private func scrollRegion(
        sections: [RenderedTurnSection],
        signature: String,
        detailMaxHeight: CGFloat,
        paneWidth: CGFloat
    ) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                transcriptStack(
                    sections: sections,
                    detailMaxHeight: detailMaxHeight,
                    paneWidth: paneWidth,
                    proxy: proxy
                )
            }
            .contextMenu {
                let fullText = copyableThreadText(sections: sections)
                if !fullText.isEmpty {
                    Button("复制全部对话") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(fullText, forType: .string)
                    }
                }
            }
            .overlay(alignment: .bottom) {
                jumpToBottomOverlay
            }
            .onChange(of: signature) { _ in
                guard !loadingEarlier else { return }
                followUpdates()
            }
            .onChange(of: activePendingFollowUp?.id) { pendingID in
                guard pendingID != nil else { return }
                // Always jump straight to bottom when the user sends a new message
                following = true
                newActivity = false
                requestBottomScroll(force: true)
            }
        }
    }

    private func transcriptStack(
        sections: [RenderedTurnSection],
        detailMaxHeight: CGFloat,
        paneWidth: CGFloat,
        proxy: ScrollViewProxy
    ) -> some View {
        let totalEntries = sections.reduce(0) { $0 + $1.transcript.entries.count }
        let useEagerStack = sections.count <= 12 && totalEntries <= 40
        let horizontalPadding: CGFloat = paneWidth < 640 ? 20 : 32
        let contentWidth = max(
            160,
            min(ActivityMarkdownView.readingWidth, floor(paneWidth - horizontalPadding * 2))
        )

        return Group {
            if useEagerStack {
                VStack(alignment: .leading, spacing: 22) {
                    transcriptStackChildren(
                        sections: sections,
                        detailMaxHeight: detailMaxHeight,
                        contentWidth: contentWidth,
                        proxy: proxy
                    )
                }
            } else {
                LazyVStack(alignment: .leading, spacing: 22) {
                    transcriptStackChildren(
                        sections: sections,
                        detailMaxHeight: detailMaxHeight,
                        contentWidth: contentWidth,
                        proxy: proxy
                    )
                }
            }
        }
        .frame(width: contentWidth, alignment: .leading)
        .padding(.horizontal, horizontalPadding)
        .padding(.top, 44)
        .padding(.bottom, 24)
        .frame(maxWidth: .infinity)
        .transaction { $0.animation = nil }
        .background(ActivityScrollObserver(bottomSignal: bottomScrollSignal) { atBottom in
            if following != atBottom { following = atBottom }
            if atBottom { newActivity = false }
        })
    }

    @ViewBuilder
    private func transcriptStackChildren(
        sections: [RenderedTurnSection],
        detailMaxHeight: CGFloat,
        contentWidth: CGFloat,
        proxy: ScrollViewProxy
    ) -> some View {
        ForEach(sections) { section in
            turnSectionView(
                section: section,
                detailMaxHeight: detailMaxHeight,
                contentWidth: contentWidth,
                proxy: proxy
            )
        }

        if let pending = activePendingFollowUp {
            VStack(alignment: .leading, spacing: 12) {
                UserMessageBubbleView(
                    text: pending.prompt,
                    date: pending.sentAt,
                    maxContainerWidth: contentWidth
                )
                HStack(spacing: 8) {
                    BrailleSpinnerView()
                    Text("正在发送追问并同步会话上下文…")
                        .font(DS.Font.meta)
                        .foregroundStyle(DS.Palette.textSecondary)
                }
                .padding(.leading, 4)
            }
            .id("pending:\(pending.id)")
        }

        Color.clear.frame(height: 1).id("thread-bottom-anchor")
    }

    @ViewBuilder
    private func turnSectionView(
        section: RenderedTurnSection,
        detailMaxHeight: CGFloat,
        contentWidth: CGFloat,
        proxy: ScrollViewProxy
    ) -> some View {
        let entries = section.transcript.entries
        let lastEntryID = entries.last?.id
        let lastGroupID: String? = entries.last(where: {
            if case .executionGroup = $0 { return true }
            return false
        })?.id

        VStack(alignment: .leading, spacing: 14) {
            if let notice = section.notice {
                Text(notice)
                    .font(DS.Font.meta)
                    .foregroundStyle(DS.Palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let feed = section.feed, feed.olderCursor != nil {
                loadEarlierButton(
                    feed: feed,
                    firstID: entries.first.map { "\(section.id)::\($0.id)" },
                    proxy: proxy
                )
            }

            ForEach(entries) { entry in
                let scopedID = "\(section.id)::\(entry.id)"
                entryView(
                    for: entry,
                    section: section,
                    isLastInTurn: entry.id == lastEntryID,
                    isLastExecutionGroup: entry.id == lastGroupID,
                    detailMaxHeight: detailMaxHeight,
                    contentWidth: contentWidth
                )
                .id(scopedID)
            }

            fallbackResultSummary(for: section)
            turnLivePlanAndStatus(for: section)

            if entries.isEmpty && section.notice == nil && !section.isRunning && section.turn.exactResult == nil {
                let placeholder = (section.feed?.loading == true) ? "正在加载对话记录…" : "暂无对话输出。"
                Text(placeholder)
                    .font(DS.Font.meta)
                    .foregroundStyle(DS.Palette.textTertiary)
            }
        }
        .frame(width: contentWidth, alignment: .leading)
    }

    private func loadEarlierButton(
        feed: ActivityStore,
        firstID: String?,
        proxy: ScrollViewProxy
    ) -> some View {
        Button("加载更早对话") {
            following = false
            loadingEarlier = true
            let anchor = firstID
            Task {
                await feed.refresh(older: true)
                if let anchor { proxy.scrollTo(anchor, anchor: .top) }
                DispatchQueue.main.async { loadingEarlier = false }
            }
        }
        .buttonStyle(.plain)
        .foregroundStyle(DS.Palette.accent)
        .disabled(feed.loading || feed.reachedLimit)
    }

    @ViewBuilder
    private func entryView(
        for entry: ChatTranscriptEntry,
        section: RenderedTurnSection,
        isLastInTurn: Bool,
        isLastExecutionGroup: Bool,
        detailMaxHeight: CGFloat,
        contentWidth: CGFloat
    ) -> some View {
        let turn = section.turn
        switch entry {
        case .user(_, let text, let date):
            UserMessageBubbleView(text: text, date: date, maxContainerWidth: contentWidth)
        case .executionGroup(let group):
            let expansionKey = "\(section.id)::\(group.id)"
            let completedTurnPlan: TaskPlanSnapshot? = {
                guard !section.isRunning, isLastExecutionGroup,
                      let rawPlan = section.transcript.latestPlan else { return nil }
                let passed = turn.resultPassed || turn.monitorStatus == .completed
                return rawPlan.resolved(turnCompletedCleanly: passed)
            }()
            ExecutionSummaryCardView(
                group: group,
                active: section.isRunning && isLastInTurn,
                completedPlan: completedTurnPlan,
                maxDetailHeight: detailMaxHeight,
                isExpanded: setMembershipBinding(in: $expandedGroupIDs, key: expansionKey),
                isUnfolded: setMembershipBinding(in: $unfoldedGroupIDs, key: expansionKey),
                isPlanExpanded: setMembershipBinding(in: $expandedPlanTurnIDs, key: section.id),
                expandedThoughtIDs: $expandedThoughtIDs,
                thoughtKeyPrefix: expansionKey
            )
        case .assistant(_, let text, let prepared, let date, _, let truncated):
            AssistantMessageView(
                text: text,
                prepared: prepared,
                providerName: turn.providerDisplayName,
                date: date,
                truncated: truncated,
                onSendToGemini: {
                    GeminiDesktopBridge.handoff(
                        rootTitle: turns.first?.titleText ?? turn.titleText,
                        latestTurn: turns.last ?? turn,
                        threadIdentity: threadIdentity,
                        turnCount: turns.count,
                        replyText: text
                    )
                }
            )
        }
    }

    private func setMembershipBinding(in set: Binding<Set<String>>, key: String) -> Binding<Bool> {
        Binding(
            get: { set.wrappedValue.contains(key) },
            set: { present in
                if present {
                    set.wrappedValue.insert(key)
                } else {
                    set.wrappedValue.remove(key)
                }
            }
        )
    }

    /// Unified `agy`-CLI-style live footer:
    /// `⣽  1/6 steps · Running command...`
    /// `  ⎿  ✓ 核查治理规范、磁盘容量与冷盘I/O状态`
    /// `     ● 清点XPL与BTC可用日期与7路流结构`
    /// `     ○ 展开XPL与BTC数据至/hot并转Parquet`
    @ViewBuilder
    private func turnLivePlanAndStatus(for section: RenderedTurnSection) -> some View {
        if section.isRunning {
            let entries = section.transcript.entries
            let hasAgentOutput = entries.contains {
                switch $0 {
                case .assistant, .executionGroup: return true
                case .user: return false
                }
            }
            let statusText: String = {
                // A WAITING_JOBS task is alive but no longer thinking: the agent
                // turn ended and child jobs own the remaining work.
                if let jobSummary = section.turn.jobActivitySummary {
                    return jobSummary
                }
                if !hasAgentOutput {
                    return section.transcript.liveThinking
                        ? "Thinking..."
                        : "Waiting for \(section.turn.providerDisplayName)..."
                }
                return section.transcript.liveActivityLabel
            }()
            LivePlanProgressView(
                plan: section.transcript.latestPlan,
                statusText: statusText
            )
            .padding(.leading, 2)
            .padding(.top, 2)
        }
    }

    @ViewBuilder
    private func fallbackResultSummary(for section: RenderedTurnSection) -> some View {
        let hasAssistant = section.transcript.entries.contains {
            if case .assistant = $0 { return true }
            return false
        }
        let hasExecutionFeed = (section.turn.executionRef?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false) && service != nil
        let awaitingInitialFeed = hasExecutionFeed && (section.feed == nil || section.feed?.hasCompletedInitialLoad == false)
        if !hasAssistant,
           !awaitingInitialFeed,
           let result = section.turn.exactResult,
           let summary = result.summary,
           !summary.isEmpty {
            AssistantMessageView(
                text: summary,
                prepared: nil,
                providerName: section.turn.providerDisplayName,
                date: section.turn.completedDate,
                truncated: false,
                onSendToGemini: {
                    GeminiDesktopBridge.handoff(
                        rootTitle: turns.first?.titleText ?? section.turn.titleText,
                        latestTurn: turns.last ?? section.turn,
                        threadIdentity: threadIdentity,
                        turnCount: turns.count,
                        replyText: summary
                    )
                }
            )
        }
    }

    @ViewBuilder
    private var jumpToBottomOverlay: some View {
        if !following {
            JumpToBottomCircleButton(hasNewActivity: newActivity) {
                following = true
                newActivity = false
                requestBottomScroll(force: true)
            }
            .padding(.bottom, 14)
        }
    }

    private func copyableThreadText(sections: [RenderedTurnSection]) -> String {
        var blocks: [String] = []
        for section in sections {
            let provider = section.turn.providerDisplayName
            var hasAssistant = false
            for entry in section.transcript.entries {
                switch entry {
                case .user(_, let text, _):
                    blocks.append("你:\n\(text)")
                case .executionGroup(let group):
                    blocks.append("[\(group.summaryLine)]")
                case .assistant(_, let text, _, _, _, _):
                    hasAssistant = true
                    blocks.append("\(provider):\n\(text)")
                }
            }
            if !hasAssistant, let summary = section.turn.exactResult?.summary, !summary.isEmpty {
                blocks.append("\(provider):\n\(summary)")
            }
        }
        if let pending = activePendingFollowUp {
            blocks.append("你:\n\(pending.prompt)")
        }
        return blocks.joined(separator: "\n\n")
    }

    private func followUpdates() {
        // Keep viewport steady while the user has expanded a raw execution detail log.
        guard expandedGroupIDs.isEmpty else {
            newActivity = true
            return
        }
        if following {
            requestBottomScroll(force: false)
        } else {
            newActivity = true
        }
    }

    private func requestBottomScroll(force: Bool) {
        guard !scrollScheduled else { return }
        scrollScheduled = true
        DispatchQueue.main.async {
            if following && (force || expandedGroupIDs.isEmpty) {
                bottomScrollSignal &+= 1
            }
            scrollScheduled = false
        }
    }
}

/// Self-contained terminal braille spinner (`⣽`). Isolated inside its own `SwiftUI.TimelineView`
/// so 90ms frame ticks never invalidate or re-layout the parent transcript tree.
private struct BrailleSpinnerView: View {
    private static let frames = ["⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏"]

    var body: some View {
        SwiftUI.TimelineView(.periodic(from: Date(), by: 0.09)) { context in
            let tick = Int(context.date.timeIntervalSinceReferenceDate / 0.09)
            let glyph = Self.frames[((tick % Self.frames.count) + Self.frames.count) % Self.frames.count]
            Text(glyph)
                .font(DS.Font.mono(12, weight: .semibold))
                .foregroundStyle(DS.Palette.accent)
                .frame(width: 14, alignment: .center)
        }
    }
}

/// Renders `agy` CLI's live task planning & step progress block:
/// `⣽  1/6 steps · Running command...`
/// `  ⎿  ✓ 核查治理规范、磁盘容量与冷盘I/O状态`
/// `     ● 清点XPL与BTC可用日期与7路流结构`
/// `     ○ 展开XPL与BTC数据至/hot并转Parquet`
private struct LivePlanProgressView: View {
    let plan: TaskPlanSnapshot?
    let statusText: String
    @Environment(\.isWorkspacePaneDimmed) private var isPaneDimmed

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 7) {
                BrailleSpinnerView()
                if let plan {
                    HStack(spacing: 6) {
                        Text(plan.progressFractionText)
                            .font(DS.Font.mono(11.5, weight: .medium))
                            .foregroundStyle(DS.Palette.textPrimary)
                        Text("·")
                            .font(DS.Font.body)
                            .foregroundStyle(DS.Palette.textTertiary)
                        Text(statusText)
                            .font(DS.Font.body)
                            .foregroundStyle(DS.Palette.textSecondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                } else {
                    Text(statusText)
                        .font(DS.Font.body)
                        .foregroundStyle(DS.Palette.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                Spacer(minLength: 0)
            }

            if let plan, !plan.steps.isEmpty {
                PlanChecklistTreeView(steps: plan.steps)
                    .padding(.leading, 8)
            }
        }
        .saturation(isPaneDimmed ? 0.30 : 1.0)
        .opacity(isPaneDimmed ? 0.48 : 1.0)
    }
}

private struct PlanChecklistTreeView: View {
    let steps: [PlanStepItem]

    var body: some View {
        HStack(alignment: .top, spacing: 7) {
            Text("⎿")
                .font(DS.Font.mono(11.5))
                .foregroundStyle(DS.Palette.textTertiary)
                .padding(.top, 1)

            VStack(alignment: .leading, spacing: 4) {
                ForEach(steps) { step in
                    HStack(alignment: .firstTextBaseline, spacing: 7) {
                        stepMarker(for: step.status)
                            .frame(width: 11, alignment: .center)
                        Text(step.title)
                            .font(step.status == .inProgress ? DS.Font.bodyEmphasis : DS.Font.body)
                            .foregroundStyle(stepTextColor(for: step.status))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func stepMarker(for status: PlanStepStatus) -> some View {
        switch status {
        case .completed:
            Text("✓")
                .font(DS.Font.mono(11, weight: .bold))
                .foregroundStyle(DS.Palette.success)
        case .inProgress:
            Text("●")
                .font(.system(size: 8.5, weight: .bold))
                .foregroundStyle(DS.Palette.warning)
        case .pending:
            Text("○")
                .font(.system(size: 9.5, weight: .regular))
                .foregroundStyle(DS.Palette.textTertiary)
        }
    }

    private func stepTextColor(for status: PlanStepStatus) -> Color {
        switch status {
        case .completed:
            return DS.Palette.textTertiary
        case .inProgress:
            return DS.Palette.textPrimary
        case .pending:
            return DS.Palette.textSecondary
        }
    }
}

/// Centered Codex Desktop-style translucent scroll-to-bottom circular button using official macOS Liquid Glass.
private struct JumpToBottomCircleButton: View {
    let hasNewActivity: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "arrow.down")
                .font(.system(size: 12.5, weight: .regular))
                .foregroundStyle(
                    hasNewActivity
                        ? DS.Palette.accent
                        : (hovering ? DS.Palette.textPrimary : DS.Palette.textSecondary)
                )
                .frame(width: 34, height: 34)
                .background(
                    Circle()
                        .fill(Color.primary.opacity(hovering ? 0.07 : 0))
                )
                .glassEffect(.regular.interactive(), in: .circle)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .onHover { hovering = $0 }
        .help(hasNewActivity ? "有新消息 · 回到底部" : "回到底部")
        .accessibilityLabel(hasNewActivity ? "有新消息，回到底部" : "回到底部")
    }
}

/// Gemini-Desktop-inspired left-aligned user prompt bubble.
/// Supports multi-line text drag selection, quick copy, and clean folding only for huge multi-page task specs.
private struct UserMessageBubbleView: View {
    let text: String
    let date: Date?
    let maxContainerWidth: CGFloat
    @State private var isExpanded = false
    @Environment(\.isWorkspacePaneDimmed) private var isPaneDimmed
    private var preferences = TypographyPreferences()

    private static let foldLineLimit = 18
    private static let foldCharLimit = 1200

    init(
        text: String,
        date: Date?,
        maxContainerWidth: CGFloat = ActivityMarkdownView.readingWidth
    ) {
        self.text = text
        self.date = date
        self.maxContainerWidth = maxContainerWidth
    }

    private var allLines: [String] {
        text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
    }

    private var shouldFoldByDefault: Bool {
        allLines.count > Self.foldLineLimit || text.count > Self.foldCharLimit
    }

    private var displayedText: String {
        guard shouldFoldByDefault && !isExpanded else { return text }
        let slicedLines = Array(allLines.prefix(10)).joined(separator: "\n")
        if slicedLines.count > 700 {
            return String(slicedLines.prefix(700)) + "…"
        }
        return slicedLines + "…"
    }

    private var bubbleContentWidth: CGFloat {
        let font = SelectableMarkdownRenderer.baseFont(for: preferences.style)
        let widestLine = displayedText.components(separatedBy: .newlines)
            .map { ceil(($0 as NSString).size(withAttributes: [.font: font]).width) }
            .max() ?? 40
        let trailingReserve: CGFloat = maxContainerWidth < 560 ? 14 : 44
        let maxAllowedInnerWidth = max(110, min(600, floor(maxContainerWidth - 28 - trailingReserve)))
        return min(maxAllowedInnerWidth, max(44, widestLine + 8))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text("你")
                    .font(DS.Font.metaEmphasis)
                    .foregroundStyle(isPaneDimmed ? DS.Palette.textSecondary : DS.Palette.accent)
                if let date {
                    Text(RelativeTime.clock(date))
                        .font(DS.Font.mono(10))
                        .foregroundStyle(DS.Palette.textTertiary)
                }
                Spacer(minLength: 8)
            }
            .opacity(isPaneDimmed ? 0.50 : 1.0)

            HStack(alignment: .top, spacing: 0) {
                VStack(alignment: .leading, spacing: 6) {
                    SelectableInlineTextView(
                        text: displayedText,
                        style: preferences.style,
                        monospaced: false
                    )
                    .frame(width: bubbleContentWidth, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)

                    if shouldFoldByDefault {
                        HStack(spacing: 10) {
                            Button(isExpanded ? "收起长指令" : "展开完整指令（共 \(allLines.count) 行）") {
                                isExpanded.toggle()
                            }
                            .buttonStyle(.plain)
                            .font(DS.Font.micro)
                            .foregroundStyle(DS.Palette.accent)

                            CopyButton(text: text, label: "复制提问")
                        }
                        .padding(.top, 2)
                        .saturation(isPaneDimmed ? 0.30 : 1.0)
                        .opacity(isPaneDimmed ? 0.48 : 1.0)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(
                    RoundedRectangle(cornerRadius: 14)
                        .fill(
                            isPaneDimmed
                                ? DS.Palette.textTertiary.opacity(0.08)
                                : DS.Palette.accent.opacity(0.12)
                        )
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 14)
                        .strokeBorder(
                            isPaneDimmed
                                ? DS.Palette.border.opacity(0.85)
                                : DS.Palette.accent.opacity(0.30),
                            lineWidth: 1
                        )
                )
                .contextMenu {
                    Button("复制提问") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(text, forType: .string)
                    }
                }

                Spacer(minLength: 0)
            }
        }
    }
}

/// `agy`-CLI-style structured execution timeline:
/// - `○ Thought for 19.8s (...)`
/// - `● Explored 1 file (AGENTS.md)`
/// - `● Ran 2 commands (df -hT / /work /hot ... · which orion-mkt-reco...)`
/// - `… 8 more actions (1 read, 7 commands) …`
/// With one-click raw output expansion (`展开日志` / `收起日志`) for selectable log inspection.
private struct ExecutionSummaryCardView: View {
    let group: ExecutionActivityGroup
    let active: Bool
    let completedPlan: TaskPlanSnapshot?
    let maxDetailHeight: CGFloat
    @Binding var isExpanded: Bool
    @Binding var isUnfolded: Bool
    @Binding var isPlanExpanded: Bool
    @Binding var expandedThoughtIDs: Set<String>
    let thoughtKeyPrefix: String
    @Environment(\.isWorkspacePaneDimmed) private var isPaneDimmed
    private var preferences = TypographyPreferences()

    init(
        group: ExecutionActivityGroup,
        active: Bool,
        completedPlan: TaskPlanSnapshot?,
        maxDetailHeight: CGFloat,
        isExpanded: Binding<Bool>,
        isUnfolded: Binding<Bool>,
        isPlanExpanded: Binding<Bool>,
        expandedThoughtIDs: Binding<Set<String>>,
        thoughtKeyPrefix: String
    ) {
        self.group = group
        self.active = active
        self.completedPlan = completedPlan
        self.maxDetailHeight = maxDetailHeight
        self._isExpanded = isExpanded
        self._isUnfolded = isUnfolded
        self._isPlanExpanded = isPlanExpanded
        self._expandedThoughtIDs = expandedThoughtIDs
        self.thoughtKeyPrefix = thoughtKeyPrefix
    }

    var body: some View {
        let folded = group.foldedFeed
        let visibleRows = isUnfolded ? folded.allRows : folded.headRows
        let lastRowID = folded.allRows.last?.id

        if !folded.allRows.isEmpty || completedPlan != nil || isExpanded {
            VStack(alignment: .leading, spacing: 5) {
                if !folded.allRows.isEmpty {
                    VStack(alignment: .leading, spacing: 5) {
                        ForEach(visibleRows) { row in
                            feedRowView(
                                row,
                                isActiveTail: active && row.id == lastRowID,
                                showTrailingToggle: row.id == lastRowID && (isUnfolded || folded.hiddenSummary == nil)
                            )
                        }

                        if !isUnfolded, let hiddenSummary = folded.hiddenSummary {
                            Button {
                                isUnfolded = true
                            } label: {
                                Text(hiddenSummary)
                                    .font(DS.Font.mono(11))
                                    .foregroundStyle(DS.Palette.textTertiary)
                                    .padding(.leading, 18)
                                    .padding(.vertical, 1)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .help("点击展开折叠的中间执行步骤")

                            ForEach(folded.tailRows) { row in
                                feedRowView(
                                    row,
                                    isActiveTail: active && row.id == lastRowID,
                                    showTrailingToggle: row.id == lastRowID
                                )
                            }
                        }
                    }
                    .saturation(isPaneDimmed ? 0.25 : 1.0)
                    .opacity(isPaneDimmed ? 0.46 : 1.0)
                }

                if let completedPlan, !completedPlan.steps.isEmpty {
                    VStack(alignment: .leading, spacing: 5) {
                        Button {
                            isPlanExpanded.toggle()
                        } label: {
                            HStack(spacing: 6) {
                                Text("✓")
                                    .font(DS.Font.mono(11, weight: .bold))
                                    .foregroundStyle(DS.Palette.success)
                                    .frame(width: 11, alignment: .center)
                                Text(completedPlan.progressFractionText)
                                    .font(DS.Font.mono(11, weight: .medium))
                                    .foregroundStyle(DS.Palette.textSecondary)
                                if let duration = group.durationText {
                                    Text("· \(duration)")
                                        .font(DS.Font.micro)
                                        .monospacedDigit()
                                        .foregroundStyle(DS.Palette.textTertiary)
                                }
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 8.5, weight: .semibold))
                                    .foregroundStyle(DS.Palette.textTertiary)
                                    .rotationEffect(.degrees(isPlanExpanded ? 90 : 0))
                                Spacer(minLength: 0)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        if isPlanExpanded {
                            PlanChecklistTreeView(steps: completedPlan.steps)
                                .padding(.leading, 6)
                        }
                    }
                    .padding(.top, folded.allRows.isEmpty ? 0 : 2)
                    .saturation(isPaneDimmed ? 0.25 : 1.0)
                    .opacity(isPaneDimmed ? 0.46 : 1.0)
                }

                if isExpanded {
                    let logText = group.formattedLogText
                    VStack(alignment: .leading, spacing: 0) {
                        HStack {
                            Text("\(group.steps.count) 项原始执行记录（可多行划词复制）")
                                .font(DS.Font.micro)
                                .foregroundStyle(DS.Palette.textTertiary)
                            Spacer(minLength: 8)
                            if isUnfolded && folded.hiddenSummary != nil {
                                Button("折叠步骤") {
                                    isUnfolded = false
                                }
                                .buttonStyle(.plain)
                                .font(DS.Font.micro)
                                .foregroundStyle(DS.Palette.textTertiary)
                                .padding(.trailing, 6)
                            }
                            CopyButton(text: logText, label: "复制日志")
                            Button("收起") {
                                isExpanded = false
                            }
                            .buttonStyle(.plain)
                            .font(DS.Font.micro)
                            .foregroundStyle(DS.Palette.accent)
                            .padding(.leading, 8)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(DS.Palette.surface.opacity(0.5))
                        .saturation(isPaneDimmed ? 0.25 : 1.0)
                        .opacity(isPaneDimmed ? 0.48 : 1.0)

                        SelectableScrollTextView(
                            text: logText,
                            style: preferences.style,
                            monospaced: true,
                            maxHeight: maxDetailHeight
                        )
                    }
                    .background(RoundedRectangle(cornerRadius: 8).fill(DS.Palette.surfaceSecondary.opacity(isPaneDimmed ? 0.40 : 0.75)))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(DS.Palette.border.opacity(isPaneDimmed ? 0.55 : 1.0), lineWidth: 1))
                    .padding(.top, 4)
                }
            }
            .padding(.leading, 2)
            .padding(.vertical, 2)
        }
    }

    @ViewBuilder
    private func feedRowView(
        _ row: ExecutionFeedRow,
        isActiveTail: Bool,
        showTrailingToggle: Bool
    ) -> some View {
        switch row {
        case .thought(let id, let durationText, let summary):
            let thoughtKey = "\(thoughtKeyPrefix)::th:\(id)"
            let thoughtExpanded = expandedThoughtIDs.contains(thoughtKey)
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Button {
                    if thoughtExpanded {
                        expandedThoughtIDs.remove(thoughtKey)
                    } else {
                        expandedThoughtIDs.insert(thoughtKey)
                    }
                } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 7) {
                        Text("○")
                            .font(.system(size: 10, weight: .regular))
                            .foregroundStyle(DS.Palette.textTertiary)
                            .frame(width: 11, alignment: .center)

                        let header = durationText.map { "Thought for \($0)" } ?? "Thought"
                        (
                            Text(header)
                                .font(.system(size: 12, weight: .medium))
                                .foregroundColor(DS.Palette.textSecondary)
                            + Text(summary.isEmpty ? "" : " (\(summary))")
                                .font(.system(size: 12))
                                .foregroundColor(DS.Palette.textTertiary)
                        )
                        .lineLimit(thoughtExpanded ? nil : 1)
                        .truncationMode(.tail)
                        .multilineTextAlignment(.leading)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("点击展开或收起思考摘要")

                Spacer(minLength: 6)

                if showTrailingToggle {
                    rawLogToggleButton
                }
            }

        case .action(_, let category, let verb, let countLabel, let detail, _):
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Button {
                    isExpanded.toggle()
                } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 7) {
                        Text("●")
                            .font(.system(size: 8.5, weight: .bold))
                            .foregroundStyle(dotColor(for: category, isActiveTail: isActiveTail))
                            .frame(width: 11, alignment: .center)

                        actionInlineText(
                            category: category,
                            verb: verb,
                            countLabel: countLabel,
                            detail: detail,
                            isActiveTail: isActiveTail
                        )
                        .lineLimit(1)
                        .truncationMode(.tail)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("点击查看原始命令与输出详情")

                Spacer(minLength: 6)

                if showTrailingToggle {
                    rawLogToggleButton
                }
            }
        }
    }

    private var rawLogToggleButton: some View {
        Button {
            isExpanded.toggle()
        } label: {
            HStack(spacing: 3) {
                if let duration = group.durationText, !active, completedPlan == nil {
                    Text("\(duration) ·")
                        .font(DS.Font.micro)
                        .monospacedDigit()
                        .foregroundStyle(DS.Palette.textTertiary)
                }
                Text(isExpanded ? "收起日志" : "详情")
                    .font(DS.Font.micro)
                    .foregroundStyle(DS.Palette.textTertiary)
                Image(systemName: "chevron.right")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(DS.Palette.textTertiary)
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
            }
            .fixedSize()
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .layoutPriority(1)
    }

    private func dotColor(for category: ExecutionActionCategory, isActiveTail: Bool) -> Color {
        if category == .error { return DS.Palette.error }
        if isActiveTail { return DS.Palette.warning }
        return DS.Palette.success
    }

    private func verbColor(for category: ExecutionActionCategory, isActiveTail: Bool) -> Color {
        if category == .error { return DS.Palette.error }
        if isActiveTail { return DS.Palette.warning }
        return DS.Palette.textPrimary
    }

    private func actionInlineText(
        category: ExecutionActionCategory,
        verb: String,
        countLabel: String?,
        detail: String?,
        isActiveTail: Bool
    ) -> Text {
        var combined = Text(verb)
            .font(.system(size: 12, weight: .medium))
            .foregroundColor(verbColor(for: category, isActiveTail: isActiveTail))

        if let countLabel, !countLabel.isEmpty {
            combined = combined
                + Text(" \(countLabel)")
                    .font(.system(size: 12))
                    .foregroundColor(DS.Palette.textPrimary)
        }
        if let detail, !detail.isEmpty {
            combined = combined
                + Text(" (\(detail))")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(DS.Palette.textTertiary)
        }
        return combined
    }
}

private struct AssistantMessageView: View {
    let text: String
    let prepared: MarkdownContent?
    let providerName: String
    let date: Date?
    let truncated: Bool
    let onSendToGemini: (() -> Void)?
    @State private var copiedFlash = false
    @State private var sentFlash = false
    @Environment(\.isWorkspacePaneDimmed) private var isPaneDimmed

    init(
        text: String,
        prepared: MarkdownContent?,
        providerName: String,
        date: Date?,
        truncated: Bool,
        onSendToGemini: (() -> Void)? = nil
    ) {
        self.text = text
        self.prepared = prepared
        self.providerName = providerName
        self.date = date
        self.truncated = truncated
        self.onSendToGemini = onSendToGemini
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text(providerName)
                    .font(DS.Font.metaEmphasis)
                    .foregroundStyle(DS.Palette.textSecondary)
                if let date {
                    Text(RelativeTime.clock(date))
                        .font(DS.Font.mono(10))
                        .foregroundStyle(DS.Palette.textTertiary)
                }
                Spacer(minLength: 8)
            }
            .opacity(isPaneDimmed ? 0.48 : 1.0)
            if let prepared {
                ActivityMarkdownView(text: text, prepared: prepared).equatable()
            } else {
                DeferredActivityMarkdownView(text: text, monospaced: false)
            }
            if truncated {
                Text("消息已截断至 16 KB")
                    .font(DS.Font.micro)
                    .foregroundStyle(DS.Palette.textTertiary)
                    .opacity(isPaneDimmed ? 0.48 : 1.0)
            }
            HStack(spacing: 4) {
                AssistantIconActionButton(
                    systemImage: copiedFlash ? "checkmark" : "doc.on.doc",
                    active: copiedFlash,
                    help: "复制回复"
                ) {
                    let pasteboard = NSPasteboard.general
                    pasteboard.clearContents()
                    pasteboard.setString(text, forType: .string)
                    copiedFlash = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
                        copiedFlash = false
                    }
                }

                if let onSendToGemini {
                    AssistantIconActionButton(
                        systemImage: sentFlash ? "checkmark" : "sparkles",
                        active: sentFlash,
                        help: "发给 Gemini"
                    ) {
                        onSendToGemini()
                        sentFlash = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
                            sentFlash = false
                        }
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.top, 2)
            .opacity(isPaneDimmed ? 0.42 : 1.0)
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct AssistantIconActionButton: View {
    let systemImage: String
    let active: Bool
    let help: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(
                    active
                        ? DS.Palette.success
                        : (hovering ? DS.Palette.textPrimary : DS.Palette.textTertiary)
                )
                .frame(width: 26, height: 26)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(hovering ? DS.Palette.hover : Color.clear)
                )
                .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .focusable(false)
        .onHover { hovering = $0 }
        .help(help)
        .accessibilityLabel(help)
    }
}

// MARK: - Copyable Formatting Helpers

private extension ExecutionActivityGroup {
    var formattedLogText: String {
        steps.map { step in
            let timePrefix = step.date.map { "[\(RelativeTime.clock($0))] " } ?? ""
            let cleanedBody = step.rawText
                .replacingOccurrences(of: "\r\n", with: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let lines = cleanedBody.components(separatedBy: "\n")
            if lines.count <= 1 {
                return "\(timePrefix)▸ \(step.title)"
            }
            let bodyWithoutHeader: String = {
                guard let first = lines.first else { return cleanedBody }
                let trimmedFirst = first.replacingOccurrences(of: "**", with: "").trimmingCharacters(in: .whitespaces)
                if trimmedFirst.lowercased().hasPrefix("tool result") ||
                    trimmedFirst.lowercased().hasPrefix("tool error") ||
                    trimmedFirst.lowercased().hasPrefix("tool ·") ||
                    trimmedFirst.lowercased().hasPrefix("thinking") ||
                    trimmedFirst.lowercased().hasPrefix("plan") {
                    return lines.dropFirst().joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                }
                return cleanedBody
            }()
            if bodyWithoutHeader.isEmpty {
                return "\(timePrefix)▸ \(step.title)"
            }
            let indented = bodyWithoutHeader
                .components(separatedBy: "\n")
                .map { "    \($0)" }
                .joined(separator: "\n")
            return "\(timePrefix)▸ \(step.title)\n\(indented)"
        }
        .joined(separator: "\n\n")
    }
}

/// Observe user scrolling without changing NSScrollView's delegate or handling input.
private struct ActivityScrollObserver: NSViewRepresentable {
    var bottomSignal: Int
    let changed: (Bool) -> Void

    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ nsView: Probe, context: Context) {
        nsView.changed = changed
        nsView.applyBottomSignal(bottomSignal)
    }
    static func dismantleNSView(_ nsView: Probe, coordinator: ()) { nsView.disconnect() }

    final class Probe: NSView {
        var changed: ((Bool) -> Void)?
        private var observer: NSObjectProtocol?
        private var transition = ActivityScrollTransition()
        private var lastBottomSignal: Int?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            disconnect()
            guard window != nil else { return }
            DispatchQueue.main.async { [weak self] in self?.connect() }
        }
        private func connect() {
            guard observer == nil, let scroll = enclosingScrollView else { return }
            observer = NotificationCenter.default.addObserver(forName: NSScrollView.didLiveScrollNotification,
                object: scroll, queue: .main) { [weak self, weak scroll] _ in
                    guard let self, let scroll, let document = scroll.documentView else { return }
                    let bottom = document.bounds.maxY - scroll.contentView.bounds.maxY < 40
                    if let value = self.transition.update(bottom) { self.changed?(value) }
                }
            if lastBottomSignal != nil { scrollToBottomImmediate() }
        }

        func applyBottomSignal(_ signal: Int) {
            guard lastBottomSignal != signal else { return }
            lastBottomSignal = signal
            DispatchQueue.main.async { [weak self] in self?.scrollToBottomImmediate() }
        }

        private func scrollToBottomImmediate() {
            guard let scroll = enclosingScrollView, let document = scroll.documentView else { return }
            NSAnimationContext.beginGrouping()
            NSAnimationContext.current.duration = 0
            NSAnimationContext.current.allowsImplicitAnimation = false
            document.layoutSubtreeIfNeeded()
            let clip = scroll.contentView
            let target = document.isFlipped
                ? max(0, document.bounds.maxY - clip.bounds.height) : 0
            if abs(clip.bounds.origin.y - target) > 0.5 {
                clip.setBoundsOrigin(NSPoint(x: clip.bounds.origin.x, y: target))
                scroll.reflectScrolledClipView(clip)
            }
            NSAnimationContext.endGrouping()
        }

        func disconnect() {
            if let observer { NotificationCenter.default.removeObserver(observer) }
            observer = nil
            transition = ActivityScrollTransition()
        }
        deinit { disconnect() }
    }
}
