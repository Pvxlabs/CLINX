import AppKit
import SwiftUI

// MARK: - New Task Home View (Codex Desktop style)

struct NewTaskHomeView: View {
    @ObservedObject var store: MonitorStore
    @EnvironmentObject var dispatch: DispatchStore

    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 40)

            VStack(spacing: 14) {
                Image(systemName: "terminal")
                    .font(.system(size: 32, weight: .light))
                    .foregroundStyle(DS.Palette.textTertiary)
                Text("我们要构建什么？")
                    .interfaceFont(size: 24, weight: .semibold)
                    .foregroundStyle(DS.Palette.textPrimary)
            }
            .padding(.bottom, 32)

            Spacer(minLength: 24)

            TaskComposerCard(store: store, mode: .newTask)
                .frame(maxWidth: 680)
                .padding(.horizontal, 24)
                .padding(.bottom, 28)
                .frame(maxWidth: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(DS.Palette.surface)
        .task {
            await dispatch.probeSelectedTargetIfNeeded()
        }
    }
}

// MARK: - Follow-up Dock View (bottom of existing task)

struct TaskFollowUpDockView: View {
    @ObservedObject var store: MonitorStore
    let task: ObservedTask
    var threadIdentity: String? = nil

    var body: some View {
        let resolvedThreadID = threadIdentity ?? store.threadIdentity(for: task)
        Group {
            if task.isExternalSession {
                HStack(spacing: 10) {
                    Image(systemName: "eye")
                        .font(.system(size: 11))
                        .foregroundStyle(DS.Palette.textTertiary)
                    Text("外部终端会话（只读）— 请在终端或 tmux 中继续交互")
                        .font(DS.Font.meta)
                        .foregroundStyle(DS.Palette.textSecondary)
                    Spacer()
                    if task.tmuxAttachCommand != nil {
                        OpenTmuxButton(task: task)
                    }
                }
                .frame(maxWidth: ActivityMarkdownView.readingWidth)
                .padding(.horizontal, 32)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity)
                .background(DS.Palette.surface)
            } else {
                TaskComposerCard(store: store, mode: .followUp(task, threadIdentity: resolvedThreadID))
                    .frame(maxWidth: 740)
                    .padding(.horizontal, 32)
                    .padding(.top, 4)
                    .padding(.bottom, 14)
                    .frame(maxWidth: .infinity)
                    .background(DS.Palette.surface)
            }
        }
    }
}

// MARK: - Composer (Dual-layer for New Task, ChatGPT-style single-line expanding pill for Follow-up)

struct ComposerDraftRestore: Equatable {
    let id: UUID
    let text: String
    let attachments: [ComposerAttachment]

    init(id: UUID = UUID(), text: String, attachments: [ComposerAttachment] = []) {
        self.id = id
        self.text = text
        self.attachments = attachments
    }
}

struct TaskComposerCard: View {
    enum Mode {
        case newTask
        case followUp(ObservedTask, threadIdentity: String)
    }

    @ObservedObject var store: MonitorStore
    @EnvironmentObject var dispatch: DispatchStore
    @EnvironmentObject var supervisor: SupervisorStore
    let mode: Mode
    /// Reports the accepted task reference so the hosting workspace pane can switch to
    /// the newly created turn. Nil keeps the original in-place behaviour.
    var onTaskCreated: ((String) -> Void)? = nil
    /// Optional intercept for `.newTask` so the host pane can run an immediate 0ms in-place
    /// launch animation before `submitNewTaskReference` resolves.
    var onSubmitNewTask: ((String, [ComposerAttachment]) -> Void)? = nil
    /// Restores a draft if an intercepted launch fails.
    var restoredDraft: ComposerDraftRestore? = nil

    init(
        store: MonitorStore,
        mode: Mode,
        onTaskCreated: ((String) -> Void)? = nil,
        onSubmitNewTask: ((String, [ComposerAttachment]) -> Void)? = nil,
        restoredDraft: ComposerDraftRestore? = nil
    ) {
        _store = ObservedObject(wrappedValue: store)
        self.mode = mode
        self.onTaskCreated = onTaskCreated
        self.onSubmitNewTask = onSubmitNewTask
        self.restoredDraft = restoredDraft
    }

    @State private var text = ""
    @State private var attachments: [ComposerAttachment] = []
    @State private var editorHeight: CGFloat = 28
    @State private var isEditorFocused = false
    @State private var customPathOpen = false
    @State private var customPathInput = ""
    @State private var hostMenuHovering = false
    @State private var projectMenuHovering = false
    @State private var clearProjectHovering = false
    @State private var sendButtonHovering = false
    @State private var capsuleMenuHovering = false
    @State private var cruiseButtonHovering = false
    @State private var usageStripHovering = false
    @State private var usagePopoverOpen = false

    private var isFollowUpTurnBusy: Bool {
        guard case .followUp(let task, _) = mode else { return false }
        let terminalStates = ["COMPLETED", "FAILED", "CANCELLED", "STOPPED"]
        if task.timestamps.completedAt != nil ||
            terminalStates.contains(task.state) ||
            terminalStates.contains(task.executionState) {
            return false
        }
        return task.monitorStatus == .running ||
            ["QUEUED", "DISPATCHING", "RUNNING"].contains(task.state)
    }

    private var activeThreadKey: String {
        switch mode {
        case .newTask: return "newTask"
        case .followUp(_, let threadID): return threadID
        }
    }

    private var hasNonEmptyText: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var hasContentToSend: Bool {
        hasNonEmptyText || !attachments.isEmpty
    }

    private var canSend: Bool {
        hasContentToSend &&
        !dispatch.isSubmitting &&
        !isFollowUpTurnBusy
    }

    /// Circular send button lights up with theme accent color as soon as the
    /// user clicks into the conversation box or types any text.
    private var isSendHighlighted: Bool {
        canSend || isEditorFocused || hasContentToSend
    }

    private var activeFollowUpTask: ObservedTask? {
        guard case .followUp(let task, _) = mode else { return nil }
        return task
    }

    private var isFollowUpTurnStopped: Bool {
        guard !isFollowUpTurnBusy, let task = activeFollowUpTask else { return false }
        let stoppedStates = ["CANCELLED", "STOPPED"]
        return stoppedStates.contains(task.state.uppercased()) ||
            stoppedStates.contains(task.executionState.uppercased())
    }

    private var isCancellingActiveTask: Bool {
        guard let task = activeFollowUpTask else { return false }
        return dispatch.isCancelling(task.taskRef)
    }

    /// True only while the active agent turn is genuinely running & connected.
    /// Immediately stops if the observer disconnects, authority is non-LIVE, or the
    /// agent pauses for user input / completes / cancels.
    private var isAgentActivelyThinking: Bool {
        guard isFollowUpTurnBusy, let task = activeFollowUpTask else { return false }
        guard store.errorCategory == nil else { return false }
        if let liveness = store.health?.authorityLiveness, liveness.uppercased() != "LIVE" {
            return false
        }
        if task.stage == "WAITING_INPUT" || task.pendingQuestion != nil {
            return false
        }
        if isCancellingActiveTask {
            return false
        }
        return true
    }

    var body: some View {
        Group {
            switch mode {
            case .newTask:
                newTaskCard
            case .followUp(let task, let threadID):
                followUpPill(for: task, threadIdentity: threadID)
            }
        }
        .background {
            if isFollowUpTurnBusy && !isCancellingActiveTask {
                Button("") { cancelActiveTask() }
                    .keyboardShortcut(.cancelAction)
                    .frame(width: 0, height: 0)
                    .opacity(0)
                    .accessibilityHidden(true)
            }
        }
        .onChange(of: activeThreadKey) { _ in
            if dispatch.submitError != nil {
                dispatch.submitError = nil
            }
        }
        .onAppear {
            if let restoredDraft, text.isEmpty, attachments.isEmpty {
                text = restoredDraft.text
                attachments = restoredDraft.attachments
            }
        }
        .onChange(of: restoredDraft?.id) { _ in
            guard let restoredDraft else { return }
            text = restoredDraft.text
            attachments = restoredDraft.attachments
        }
        .nativeFloatingPopover(isPresented: $customPathOpen, preferredEdge: .maxY) {
            VStack(alignment: .leading, spacing: 10) {
                Text("输入远端项目路径")
                    .interfaceFont(size: 12.5, weight: .regular)
                    .foregroundStyle(DS.Palette.textPrimary)
                TextField("/work/dev/loop", text: $customPathInput)
                    .textFieldStyle(.roundedBorder)
                    .font(DS.Font.mono(11.5))
                    .frame(width: 280)
                    .onSubmit { applyCustomPath() }
                HStack {
                    Spacer()
                    Button("取消") { customPathOpen = false }
                    Button("确定") { applyCustomPath() }
                        .buttonStyle(.borderedProminent)
                        .disabled(customPathInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .padding(14)
        }
    }

    // MARK: ChatGPT-style ultra-clean single-line follow-up composer (grows upward with content)

    private func followUpPill(for task: ObservedTask, threadIdentity: String) -> some View {
        let isMultiline = editorHeight > 36

        return VStack(alignment: .leading, spacing: 6) {
            if let error = dispatch.submitError {
                Text(error)
                    .font(DS.Font.micro)
                    .foregroundStyle(DS.Palette.error)
                    .lineLimit(2)
                    .padding(.horizontal, 12)
            }

            VStack(alignment: .leading, spacing: 6) {
                if !attachments.isEmpty {
                    ComposerAttachmentStrip(attachments: $attachments)
                        .padding(.horizontal, 4)
                        .padding(.top, 2)
                }

                HStack(alignment: isMultiline ? .bottom : .center, spacing: 8) {
                    ComposerAttachButton(compact: true) {
                        appendPickedAttachments()
                    }
                    .padding(.bottom, isMultiline ? 2 : 0)

                    EnterToSendTextEditor(
                        text: $text,
                        dynamicHeight: $editorHeight,
                        isFocused: $isEditorFocused,
                        placeholder: "回复 \(task.providerDisplayName)…",
                        minHeight: 28,
                        maxHeight: 168,
                        verticalInset: 5,
                        onSubmit: { triggerSubmit() },
                        onEscape: {
                            if isFollowUpTurnBusy && !isCancellingActiveTask {
                                cancelActiveTask()
                            }
                        }
                    )
                    .frame(height: editorHeight)

                    ModelEffortSelectorButton(
                        dispatch: dispatch,
                        fixedProvider: normalizedProviderID(for: task),
                        taskContext: ComposerTaskModelContext(task: task, threadIdentity: threadIdentity),
                        compact: true,
                        isThinkingActive: isAgentActivelyThinking
                    )
                    .padding(.bottom, isMultiline ? 2 : 0)

                    sendButton
                        .padding(.bottom, isMultiline ? 1 : 0)
                }
            }
            .padding(.leading, 8)
            .padding(.trailing, 8)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .fill(DS.Palette.surface)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .strokeBorder(DS.Palette.border, lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.015), radius: 4, y: 1)
        }
    }

    // MARK: New Task full composer card

    private var newTaskCard: some View {
        VStack(spacing: 8) {
            cruiseProposalStrip

            VStack(spacing: 0) {
                contextStrip
                    .padding(.horizontal, 8)
                    .padding(.top, 4)
                    .padding(.bottom, 14)
                    .background(contextStripBackground)
                    .overlay {
                        PanelShape(radius: 14, corners: [.topLeft, .topRight])
                            .strokeBorder(DS.Palette.border.opacity(0.75), lineWidth: 1)
                    }
                    .padding(.horizontal, 10)
                    .padding(.bottom, -10)
                    .zIndex(0)

                VStack(alignment: .leading, spacing: 8) {
                    if !attachments.isEmpty {
                        ComposerAttachmentStrip(attachments: $attachments)
                    }

                    EnterToSendTextEditor(
                        text: $text,
                        dynamicHeight: $editorHeight,
                        isFocused: $isEditorFocused,
                        placeholder: "Start a Loop",
                        minHeight: 38,
                        maxHeight: 160,
                        verticalInset: 6,
                        onSubmit: { triggerSubmit() }
                    )
                    .frame(height: editorHeight)

                    HStack(spacing: 8) {
                        ComposerAttachButton(compact: false) {
                            appendPickedAttachments()
                        }

                        if let error = dispatch.submitError {
                            Text(error)
                                .font(DS.Font.micro)
                                .foregroundStyle(DS.Palette.error)
                                .lineLimit(2)
                                .fixedSize(horizontal: false, vertical: true)
                        }

                        Spacer(minLength: 8)
                        cruiseTriggerButton
                        capsuleSelector
                        cliSelector
                        sendButton
                    }
                }
                .padding(.horizontal, 14)
                .padding(.top, 12)
                .padding(.bottom, 10)
                .background(RoundedRectangle(cornerRadius: 16).fill(DS.Palette.surface))
                .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(DS.Palette.border, lineWidth: 1))
                .shadow(color: .black.opacity(0.022), radius: 5, y: 1.5)
                .zIndex(1)
            }
        }
        .task {
            await store.refreshCapsules()
            await store.refreshCruise()
        }
    }

    private var sendButton: some View {
        let runningMode = isFollowUpTurnBusy
        let stoppedMode = !runningMode && isFollowUpTurnStopped && !hasContentToSend
        let isActionMode = runningMode || stoppedMode
        let buttonDisabled: Bool = {
            if runningMode { return isCancellingActiveTask }
            if stoppedMode { return dispatch.isSubmitting }
            return !canSend
        }()

        let circleFill: Color = {
            if runningMode {
                // Running: muted lavender-purple matching newly-focused +Loop composer;
                // hovering deepens to vivid accent purple.
                return sendButtonHovering ? DS.Palette.accent : DS.Palette.accent.opacity(0.45)
            }
            if stoppedMode {
                // Stopped: vivid accent purple both normally and on hover.
                return DS.Palette.accent
            }
            if isSendHighlighted {
                return DS.Palette.accent.opacity(canSend ? (sendButtonHovering ? 0.92 : 1.0) : 0.85)
            }
            return sendButtonHovering ? DS.Palette.hover : DS.Palette.surfaceSecondary
        }()

        let helpText: String = {
            if runningMode { return "点击停止当前任务（或按 Esc 取消）" }
            if stoppedMode { return "点击恢复继续执行" }
            return "发送（Enter · Shift+Enter 换行）"
        }()

        return Button {
            if runningMode {
                cancelActiveTask()
            } else if stoppedMode {
                resumeStoppedTask()
            } else {
                triggerSubmit()
            }
        } label: {
            ZStack {
                Circle()
                    .fill(circleFill)
                    .frame(width: 28, height: 28)
                    .overlay(
                        Circle().strokeBorder(
                            !isActionMode && !isSendHighlighted && sendButtonHovering ? DS.Palette.border : Color.clear,
                            lineWidth: 1
                        )
                    )
                if dispatch.isSubmitting || isCancellingActiveTask {
                    ProgressView()
                        .controlSize(.small)
                        .scaleEffect(0.65)
                } else if runningMode {
                    Image(systemName: "stop.fill")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(Color.white.opacity(sendButtonHovering ? 1.0 : 0.78))
                } else if stoppedMode {
                    Image(systemName: sendButtonHovering ? "play.fill" : "stop.fill")
                        .font(.system(size: sendButtonHovering ? 10 : 9.5, weight: .semibold))
                        .foregroundStyle(Color.white)
                        .offset(x: sendButtonHovering ? 0.5 : 0)
                } else {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(
                            isSendHighlighted
                                ? Color.white
                                : (sendButtonHovering ? DS.Palette.textPrimary : DS.Palette.textTertiary)
                        )
                }
            }
            .animation(.easeOut(duration: 0.14), value: isSendHighlighted)
            .animation(.easeOut(duration: 0.14), value: canSend)
            .animation(.easeOut(duration: 0.14), value: runningMode)
            .animation(.easeOut(duration: 0.14), value: stoppedMode)
            .animation(.easeOut(duration: 0.14), value: sendButtonHovering)
        }
        .buttonStyle(.plain)
        .focusable(false)
        .onHover { sendButtonHovering = $0 }
        .disabled(buttonDisabled)
        .help(helpText)
    }

    private func cancelActiveTask() {
        guard let task = activeFollowUpTask, isFollowUpTurnBusy, !isCancellingActiveTask else { return }
        Task {
            _ = await dispatch.cancelTask(task, monitor: store)
        }
    }

    private func resumeStoppedTask() {
        guard case .followUp(let task, let threadID) = mode,
              isFollowUpTurnStopped,
              !dispatch.isSubmitting else { return }
        Task {
            if let created = await dispatch.submitFollowUpReference(
                task: task,
                threadIdentity: threadID,
                prompt: "继续执行",
                attachments: [],
                monitor: store
            ) {
                onTaskCreated?(created)
            }
        }
    }

    private var contextStrip: some View {
        HStack(spacing: 6) {
            Menu {
                Button {
                    dispatch.selectedTarget = .local
                    Task { await dispatch.probeSelectedTargetIfNeeded() }
                } label: {
                    Label("此计算机", systemImage: dispatch.selectedTarget == .local ? "checkmark" : "laptopcomputer")
                }

                Menu("SSH") {
                    if dispatch.hosts.isEmpty {
                        Text("尚未配置 SSH 主机")
                    } else {
                        ForEach(dispatch.hosts) { host in
                            Button {
                                dispatch.selectedTarget = .ssh(alias: host.alias)
                                Task { await dispatch.probeSelectedTargetIfNeeded() }
                            } label: {
                                let selected = dispatch.selectedTarget == .ssh(alias: host.alias)
                                let status = host.isReachable == true ? "● " : (host.isReachable == false ? "○ " : "")
                                Label("\(status)\(host.alias)", systemImage: selected ? "checkmark" : "network")
                            }
                        }
                    }
                    Divider()
                    Button {
                        openSSHManagement()
                    } label: {
                        Label("管理 SSH 主机…", systemImage: "gearshape")
                    }
                }

                Divider()
                Button {
                    openSSHManagement()
                } label: {
                    Label("配置 SSH 到 P620…", systemImage: "terminal")
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: dispatch.selectedTarget.isSSH ? "network" : "laptopcomputer")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(hostMenuHovering ? DS.Palette.textPrimary : DS.Palette.textSecondary)
                    Text(dispatch.selectedTarget.displayName)
                        .interfaceFont(size: 12.5, weight: .medium)
                        .foregroundStyle(DS.Palette.textPrimary)
                    if let host = dispatch.currentHostProfile, let reachable = host.isReachable {
                        Circle()
                            .fill(reachable ? DS.Palette.success : DS.Palette.error)
                            .frame(width: 6, height: 6)
                    }
                    Image(systemName: "chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(hostMenuHovering ? DS.Palette.textPrimary : DS.Palette.textTertiary)
                }
                .padding(.horizontal, 7)
                .frame(height: 22)
                .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(hostMenuHovering ? DS.Palette.hover : Color.clear)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(hostMenuHovering ? DS.Palette.border.opacity(0.8) : Color.clear, lineWidth: 1)
            )
            .onHover { hostMenuHovering = $0 }
            .help("选择目标运行主机")

            if dispatch.selectedProject.isEmpty {
                Menu {
                    workspaceOverrideMenuItems
                } label: {
                    Image(systemName: "folder")
                        .font(.system(size: 11.5, weight: .regular))
                        .foregroundStyle(projectMenuHovering ? DS.Palette.textPrimary : DS.Palette.textTertiary)
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(projectMenuHovering ? DS.Palette.hover : Color.clear)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(projectMenuHovering ? DS.Palette.border.opacity(0.8) : Color.clear, lineWidth: 1)
                )
                .onHover { projectMenuHovering = $0 }
                .help("工作区自动推断 · 点击可手动指定目录")
            } else {
                HStack(spacing: 2) {
                    Menu {
                        workspaceOverrideMenuItems
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "folder")
                                .font(.system(size: 11))
                                .foregroundStyle(DS.Palette.textSecondary)
                            Text(dispatch.selectedProjectDisplayName)
                                .interfaceFont(size: 12, weight: .medium)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .foregroundStyle(DS.Palette.textPrimary)
                        }
                        .padding(.leading, 7)
                        .padding(.trailing, 4)
                        .frame(height: 20)
                        .contentShape(Rectangle())
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help(dispatch.selectedProject)

                    Button {
                        dispatch.selectedProject = ""
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundStyle(clearProjectHovering ? DS.Palette.textPrimary : DS.Palette.textTertiary)
                            .frame(width: 18, height: 18)
                            .background(
                                Circle()
                                    .fill(clearProjectHovering ? Color.primary.opacity(0.10) : Color.clear)
                            )
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .focusable(false)
                    .padding(.trailing, 3)
                    .onHover { clearProjectHovering = $0 }
                    .help("清除目录覆盖，恢复自动推断")
                }
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(projectMenuHovering ? DS.Palette.hover : Color.primary.opacity(0.05))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(DS.Palette.border.opacity(0.8), lineWidth: 1)
                )
                .onHover { projectMenuHovering = $0 }
            }

            Button {
                usagePopoverOpen.toggle()
            } label: {
                HStack(spacing: 6) {
                    Spacer(minLength: 8)

                    if dispatch.probingLocal || dispatch.probingHostID != nil {
                        ProgressView()
                            .controlSize(.small)
                            .scaleEffect(0.65)
                    }

                    composerUsageValue
                }
                .padding(.trailing, 6)
                .frame(maxWidth: .infinity)
                .frame(height: 22)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusable(false)
            .onHover { usageStripHovering = $0 }
            .help(usageStripTooltip)
            .nativeFloatingPopover(isPresented: $usagePopoverOpen, preferredEdge: .maxY) {
                ComposerUsagePopoverView(supervisor: supervisor)
            }
        }
        .frame(height: 22)
    }

    private var contextStripBackground: some View {
        let summary = supervisor.featuredUsageSummary
        let fraction = summary.configured
            ? CGFloat(max(0, min(1, (summary.remainingPercent ?? 0) / 100.0)))
            : 0
        let tint = usageTint(configured: summary.configured, remainingPercent: summary.remainingPercent)
        let active = usageStripHovering || usagePopoverOpen

        return ZStack(alignment: .leading) {
            PanelShape(radius: 14, corners: [.topLeft, .topRight])
                .fill(DS.Palette.surfaceSecondary)

            if fraction > 0 {
                GeometryReader { geo in
                    let fillWidth = geo.size.width * fraction
                    ZStack(alignment: .trailing) {
                        LinearGradient(
                            colors: [
                                tint.opacity(active ? 0.10 : 0.06),
                                tint.opacity(active ? 0.20 : 0.13)
                            ],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                        if fraction < 0.995 {
                            Rectangle()
                                .fill(tint.opacity(active ? 0.34 : 0.22))
                                .frame(width: 1)
                        }
                    }
                    .frame(width: fillWidth, height: geo.size.height)
                    .animation(.easeOut(duration: 0.25), value: fraction)
                }
                .allowsHitTesting(false)
            }
        }
        .clipShape(PanelShape(radius: 14, corners: [.topLeft, .topRight]))
    }

    private var usageStripTooltip: String {
        let summary = supervisor.featuredUsageSummary
        if summary.configured {
            return "\(summary.plan.displayName) 剩余 \(summary.valueLabel) · 点击查看全部套餐用量"
        }
        return "点击查看全部套餐用量"
    }

    @ViewBuilder
    private var composerUsageValue: some View {
        let summary = supervisor.featuredUsageSummary
        let active = usageStripHovering || usagePopoverOpen
        if summary.configured {
            Text(summary.valueLabel)
                .font(DS.Font.mono(10.5))
                .monospacedDigit()
                .foregroundStyle(active ? DS.Palette.textPrimary : DS.Palette.textTertiary)
                .lineLimit(1)
        }
    }

    private func usageTint(configured: Bool, remainingPercent: Double?) -> Color {
        guard configured, let pct = remainingPercent else {
            return DS.Palette.textTertiary.opacity(0.35)
        }
        if pct <= 15 { return DS.Palette.error }
        if pct <= 35 { return DS.Palette.stale }
        return DS.Palette.success
    }

    @ViewBuilder
    private var workspaceOverrideMenuItems: some View {
        Button {
            dispatch.selectedProject = ""
        } label: {
            Label("自动推断（默认）", systemImage: dispatch.selectedProject.isEmpty ? "checkmark" : "sparkles")
        }
        Divider()
        if dispatch.currentProjectOptions.isEmpty {
            Text(dispatch.selectedTarget.isSSH ? "尚未扫描到远端项目" : "暂无最近项目")
        } else {
            ForEach(dispatch.currentProjectOptions, id: \.self) { path in
                Button {
                    dispatch.selectedProject = path
                } label: {
                    let name = (path as NSString).lastPathComponent
                    Label(name, systemImage: dispatch.selectedProject == path ? "checkmark" : "folder")
                }
            }
        }
        Divider()
        if dispatch.selectedTarget == .local {
            Button {
                dispatch.selectLocalFolder()
            } label: {
                Label("选择本地文件夹…", systemImage: "folder.badge.plus")
            }
            Button {
                Task { await dispatch.probeLocal() }
            } label: {
                Label("刷新本地项目与 CLI", systemImage: "arrow.clockwise")
            }
        } else {
            Button {
                customPathInput = dispatch.selectedProject.isEmpty
                    ? (dispatch.currentHostProfile?.workspaceRoot ?? "/work/dev/")
                    : dispatch.selectedProject
                customPathOpen = true
            } label: {
                Label("输入自定义远端路径…", systemImage: "pencil")
            }
            if let host = dispatch.currentHostProfile {
                Button {
                    Task { _ = await dispatch.probeHost(host) }
                } label: {
                    Label("刷新远端项目与 CLI", systemImage: "arrow.clockwise")
                }
            }
        }
    }

    private var capsuleSelector: some View {
        let selectedID = dispatch.selectedCapsuleID.trimmingCharacters(in: .whitespacesAndNewlines)
        let availableCapsules = store.capsules.isEmpty ? MemoryCapsule.builtinDefaults : store.capsules
        let builtinCapsules = availableCapsules.filter { $0.origin == .builtin }
        let dynamicCapsules = availableCapsules.filter { $0.origin != .builtin }

        let badge: (icon: String, label: String, help: String) = {
            if selectedID.isEmpty || selectedID.caseInsensitiveCompare("auto") == .orderedSame {
                return ("sparkles", "Auto", "记忆体胶囊：Auto（JEV 自动识别或按需孵化）")
            }
            if selectedID.caseInsensitiveCompare("none") == .orderedSame {
                return ("circle.slash", "无记忆体", "记忆体胶囊：无记忆体（裸奔模式）")
            }
            if let matched = availableCapsules.first(where: { $0.id == selectedID }) {
                return (matched.icon, matched.name, "记忆体胶囊：\(matched.name)")
            }
            return ("sparkles", selectedID, "记忆体胶囊：\(selectedID)")
        }()

        return Menu {
            Button {
                dispatch.selectedCapsuleID = "auto"
            } label: {
                let isSelected = selectedID.isEmpty || selectedID.caseInsensitiveCompare("auto") == .orderedSame
                Label("Auto", systemImage: isSelected ? "checkmark" : "sparkles")
            }

            Divider()

            ForEach(builtinCapsules) { cap in
                Button {
                    dispatch.selectedCapsuleID = cap.id
                } label: {
                    Label(cap.name, systemImage: selectedID == cap.id ? "checkmark" : cap.icon)
                }
            }

            if !dynamicCapsules.isEmpty {
                Divider()
                ForEach(dynamicCapsules) { cap in
                    Button {
                        dispatch.selectedCapsuleID = cap.id
                    } label: {
                        Label(cap.name, systemImage: selectedID == cap.id ? "checkmark" : cap.icon)
                    }
                }
            }

            Divider()

            Button {
                dispatch.selectedCapsuleID = "none"
            } label: {
                let isSelected = selectedID.caseInsensitiveCompare("none") == .orderedSame
                Label("无记忆体", systemImage: isSelected ? "checkmark" : "circle.slash")
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: badge.icon)
                    .font(.system(size: 11, weight: .regular))
                    .foregroundStyle(
                        selectedID.caseInsensitiveCompare("none") == .orderedSame
                            ? DS.Palette.textTertiary
                            : DS.Palette.textSecondary
                    )
                Text(badge.label)
                    .interfaceFont(size: 12, weight: .regular)
                    .foregroundStyle(
                        selectedID.caseInsensitiveCompare("none") == .orderedSame
                            ? DS.Palette.textSecondary
                            : DS.Palette.textPrimary
                    )
                    .lineLimit(1)
            }
            .padding(.horizontal, 10)
            .frame(height: 27)
            .contentShape(Capsule())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .background(
            Capsule()
                .fill(Color.primary.opacity(capsuleMenuHovering ? 0.08 : 0.04))
        )
        .overlay(
            Capsule()
                .strokeBorder(Color.primary.opacity(capsuleMenuHovering ? 0.14 : 0.07), lineWidth: 1)
        )
        .onHover { capsuleMenuHovering = $0 }
        .help(badge.help)
    }

    private var effectiveCruiseCapsule: MemoryCapsule? {
        let selectedID = dispatch.selectedCapsuleID.trimmingCharacters(in: .whitespacesAndNewlines)
        if selectedID.caseInsensitiveCompare("none") == .orderedSame {
            return nil
        }
        let availableCapsules = store.capsules.isEmpty ? MemoryCapsule.builtinDefaults : store.capsules
        if !selectedID.isEmpty && selectedID.caseInsensitiveCompare("auto") != .orderedSame {
            return availableCapsules.first(where: { $0.id == selectedID })
                ?? MemoryCapsule(id: selectedID, name: selectedID, icon: "sparkles", origin: .custom, description: "")
        }
        let projectPath = dispatch.selectedProject.trimmingCharacters(in: .whitespacesAndNewlines)
        if !projectPath.isEmpty {
            let repoName = (projectPath as NSString).lastPathComponent
            if let matched = availableCapsules.first(where: { cap in
                cap.repos.contains { $0.caseInsensitiveCompare(repoName) == .orderedSame }
            }) {
                return matched
            }
        }
        if let mostUsed = availableCapsules.max(by: { $0.useCount < $1.useCount }), mostUsed.useCount > 0 {
            return mostUsed
        }
        return availableCapsules.first
    }

    @ViewBuilder
    private var cruiseTriggerButton: some View {
        if let targetCapsule = effectiveCruiseCapsule {
            let isRunning = store.cruiseRunningCapsules.contains(targetCapsule.id)
            let lastRun = store.cruiseLastRuns[targetCapsule.id]
            let helpText: String = {
                if isRunning {
                    return "正在巡航：\(targetCapsule.name)…"
                }
                if let lastRun, !lastRun.summary.isEmpty {
                    return "手动巡航：\(targetCapsule.name)（\(lastRun.summary)）"
                }
                return "手动巡航：\(targetCapsule.name)"
            }()
            Button {
                Task { await store.triggerCruiseRun(capsuleID: targetCapsule.id) }
            } label: {
                Image(systemName: "safari")
                    .font(.system(size: 11.5, weight: .regular))
                    .foregroundStyle(isRunning ? DS.Palette.accent : (cruiseButtonHovering ? DS.Palette.textPrimary : DS.Palette.textSecondary))
                    .rotationEffect(.degrees(isRunning ? 360 : 0))
                    .animation(
                        isRunning
                            ? .linear(duration: 1.4).repeatForever(autoreverses: false)
                            : .default,
                        value: isRunning
                    )
                    .frame(width: 27, height: 27)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .focusable(false)
            .disabled(isRunning || store.cruiseService == nil)
            .background(
                Circle()
                    .fill(Color.primary.opacity(cruiseButtonHovering ? 0.08 : 0.04))
            )
            .overlay(
                Circle()
                    .strokeBorder(Color.primary.opacity(cruiseButtonHovering ? 0.14 : 0.07), lineWidth: 1)
            )
            .onHover { cruiseButtonHovering = $0 }
            .help(helpText)
        }
    }

    @ViewBuilder
    private var cruiseProposalStrip: some View {
        if let targetCapsule = effectiveCruiseCapsule {
            let pending = store.pendingCruiseProposals(for: targetCapsule.id)
            if !pending.isEmpty {
                VStack(spacing: 6) {
                    ForEach(pending) { proposal in
                        CruiseProposalCard(
                            proposal: proposal,
                            onAdopt: {
                                text = proposal.actionPrompt
                                isEditorFocused = true
                                Task {
                                    await store.decideCruiseProposal(id: proposal.id, decision: "adopt")
                                }
                            },
                            onDismiss: {
                                Task {
                                    await store.decideCruiseProposal(id: proposal.id, decision: "dismiss")
                                }
                            }
                        )
                    }
                }
            }
        }
    }

    private var cliSelector: some View {
        ModelEffortSelectorButton(
            dispatch: dispatch,
            fixedProvider: nil,
            compact: false
        )
    }

    private func normalizedProviderID(for task: ObservedTask) -> String {
        let raw = task.providerText.lowercased()
        return (raw.contains("agy") || raw.contains("gemini")) ? "agy" : "claude"
    }

    private func appendPickedAttachments() {
        let picked = ComposerAttachment.pickViaOpenPanel()
        guard !picked.isEmpty else { return }
        for item in picked where !attachments.contains(where: { $0.url == item.url }) {
            attachments.append(item)
        }
    }

    private func triggerSubmit() {
        let content = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (!content.isEmpty || !attachments.isEmpty), !dispatch.isSubmitting, !isFollowUpTurnBusy else { return }
        let draftText = text
        let draftAttachments = attachments
        text = ""
        attachments = []
        if case .newTask = mode, let onSubmitNewTask {
            onSubmitNewTask(content, draftAttachments)
            return
        }
        Task {
            let created: String?
            switch mode {
            case .newTask:
                created = await dispatch.submitNewTaskReference(
                    prompt: content,
                    attachments: draftAttachments,
                    monitor: store
                )
            case .followUp(let task, let threadID):
                created = await dispatch.submitFollowUpReference(
                    task: task,
                    threadIdentity: threadID,
                    prompt: content,
                    attachments: draftAttachments,
                    monitor: store
                )
            }
            if let created {
                onTaskCreated?(created)
            } else {
                text = draftText
                attachments = draftAttachments
            }
        }
    }

    private func applyCustomPath() {
        let trimmed = customPathInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        dispatch.selectedProject = trimmed
        dispatch.rememberProject(trimmed, for: dispatch.selectedTarget)
        customPathOpen = false
    }

    private func openSSHManagement() {
        SettingsOpener.open(section: .ssh)
    }
}

// MARK: - Pane composer (explicit per-pane target)

/// Bottom composer bound to exactly one pane's conversation.
///
/// The target is passed explicitly and the created reference is reported back; two split
/// panes never share `MonitorStore.selected`, so a follow-up sent on the right can never
/// leak into the left conversation.
struct PaneComposerView: View {
    @ObservedObject var store: MonitorStore
    @EnvironmentObject var dispatch: DispatchStore
    @Environment(\.isWorkspacePaneDimmed) private var isPaneDimmed

    let targetTask: ObservedTask?
    var onTaskCreated: (String) -> Void = { _ in }
    var onFocus: () -> Void = {}

    @State private var text = ""
    @State private var attachments: [ComposerAttachment] = []
    @State private var editorHeight: CGFloat = 28
    @State private var isEditorFocused = false
    @State private var sendButtonHovering = false

    init(store: MonitorStore,
         targetTask: ObservedTask?,
         onTaskCreated: @escaping (String) -> Void = { _ in },
         onFocus: @escaping () -> Void = {}) {
        _store = ObservedObject(wrappedValue: store)
        self.targetTask = targetTask
        self.onTaskCreated = onTaskCreated
        self.onFocus = onFocus
    }

    private var isFollowUpTurnBusy: Bool {
        guard let task = targetTask else { return false }
        let terminalStates = ["COMPLETED", "FAILED", "CANCELLED", "STOPPED"]
        if task.timestamps.completedAt != nil ||
            terminalStates.contains(task.state) ||
            terminalStates.contains(task.executionState) {
            return false
        }
        return task.monitorStatus == .running ||
            ["QUEUED", "DISPATCHING", "RUNNING"].contains(task.state)
    }

    private var placeholder: String {
        guard let task = targetTask else { return "输入新指令…" }
        return "回复 \(task.providerDisplayName)…"
    }

    private var hasNonEmptyText: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var hasContentToSend: Bool {
        hasNonEmptyText || !attachments.isEmpty
    }

    private var canSend: Bool {
        hasContentToSend && !dispatch.isSubmitting && !isFollowUpTurnBusy
    }

    private var isSendHighlighted: Bool {
        canSend || isEditorFocused || hasContentToSend
    }

    private var isFollowUpTurnStopped: Bool {
        guard !isFollowUpTurnBusy, let task = targetTask else { return false }
        let stoppedStates = ["CANCELLED", "STOPPED"]
        return stoppedStates.contains(task.state.uppercased()) ||
            stoppedStates.contains(task.executionState.uppercased())
    }

    private var isCancellingActiveTask: Bool {
        guard let task = targetTask else { return false }
        return dispatch.isCancelling(task.taskRef)
    }

    /// True only while the active agent turn is genuinely running & connected.
    /// Immediately stops if the observer disconnects, authority is non-LIVE, or the
    /// agent pauses for user input / completes / cancels.
    private var isAgentActivelyThinking: Bool {
        guard isFollowUpTurnBusy, let task = targetTask else { return false }
        guard store.errorCategory == nil else { return false }
        if let liveness = store.health?.authorityLiveness, liveness.uppercased() != "LIVE" {
            return false
        }
        if task.stage == "WAITING_INPUT" || task.pendingQuestion != nil {
            return false
        }
        if isCancellingActiveTask {
            return false
        }
        return true
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if let error = dispatch.submitError {
                Text(error)
                    .font(DS.Font.micro)
                    .foregroundStyle(DS.Palette.error)
                    .lineLimit(2)
                    .padding(.horizontal, 12)
            }

            if let task = targetTask, task.isExternalSession {
                externalNote(task)
                    .saturation(isPaneDimmed ? 0.35 : 1.0)
                    .opacity(isPaneDimmed ? 0.50 : 1.0)
            } else {
                composerRow
                    .saturation(isPaneDimmed ? 0.35 : 1.0)
                    .opacity(isPaneDimmed ? 0.58 : 1.0)
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 6)
        .padding(.bottom, 8)
        .background(Color.clear)
        .onChange(of: isEditorFocused) { focused in
            if focused { onFocus() }
        }
        .background {
            if isFollowUpTurnBusy && !isCancellingActiveTask {
                Button("") {
                    cancelActiveTask()
                }
                .keyboardShortcut(.cancelAction)
                .frame(width: 0, height: 0)
                .opacity(0)
                .accessibilityHidden(true)
            }
        }
    }

    private var followUpProviderID: String? {
        guard let task = targetTask else { return nil }
        let raw = task.providerText.lowercased()
        return (raw.contains("agy") || raw.contains("gemini")) ? "agy" : "claude"
    }

    private func appendPickedAttachments() {
        onFocus()
        let picked = ComposerAttachment.pickViaOpenPanel()
        guard !picked.isEmpty else { return }
        for item in picked where !attachments.contains(where: { $0.url == item.url }) {
            attachments.append(item)
        }
    }

    private var composerRow: some View {
        let isMultiline = editorHeight > 36
        return VStack(alignment: .leading, spacing: 6) {
            if !attachments.isEmpty {
                ComposerAttachmentStrip(attachments: $attachments)
                    .padding(.horizontal, 4)
                    .padding(.top, 2)
            }

            HStack(alignment: isMultiline ? .bottom : .center, spacing: 7) {
                ComposerAttachButton(compact: true) {
                    appendPickedAttachments()
                }
                .padding(.bottom, isMultiline ? 1 : 0)

                EnterToSendTextEditor(
                    text: $text,
                    dynamicHeight: $editorHeight,
                    isFocused: $isEditorFocused,
                    placeholder: placeholder,
                    minHeight: 28,
                    maxHeight: 140,
                    verticalInset: 5,
                    onSubmit: { submit() },
                    onEscape: {
                        if isFollowUpTurnBusy && !isCancellingActiveTask {
                            cancelActiveTask()
                        }
                    }
                )
                .frame(height: editorHeight)

                ModelEffortSelectorButton(
                    dispatch: dispatch,
                    fixedProvider: followUpProviderID,
                    taskContext: targetTask.map { ComposerTaskModelContext(task: $0, threadIdentity: store.threadIdentity(for: $0)) },
                    compact: true,
                    isThinkingActive: isAgentActivelyThinking
                )
                .padding(.bottom, isMultiline ? 1 : 0)

                sendButton
                    .padding(.bottom, isMultiline ? 0.5 : 0)
            }
        }
        .padding(.leading, 8)
        .padding(.trailing, 7)
        .padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous)
            .fill(DS.Palette.surfaceSecondary))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous)
            .strokeBorder(DS.Palette.border, lineWidth: 1))
    }

    private func externalNote(_ task: ObservedTask) -> some View {
        let hasLaunchCommand = TmuxSessionAccess.command(for: task) != nil
        let linkLabel = "打开 CMUX 进入 tmux 交互"

        return HStack(spacing: 6) {
            Spacer(minLength: 0)
            Image(systemName: "eye")
                .font(.system(size: 10.5))
                .foregroundStyle(DS.Palette.textTertiary)
            Text("外部终端会话（只读）—")
                .font(DS.Font.meta)
                .foregroundStyle(DS.Palette.textSecondary)
                .lineLimit(1)
            if hasLaunchCommand {
                Button {
                    TmuxSessionAccess.open(task)
                } label: {
                    Text(linkLabel)
                        .font(DS.Font.meta)
                        .foregroundStyle(DS.Palette.accent)
                        .underline()
                }
                .buttonStyle(.plain)
                .focusable(false)
                .onHover { inside in
                    if inside { NSCursor.pointingHand.push() } else { NSCursor.pop() }
                }
                .help(TmuxSessionAccess.command(for: task) ?? linkLabel)
            } else {
                Text("请在终端或 tmux 中继续交互")
                    .font(DS.Font.meta)
                    .foregroundStyle(DS.Palette.textSecondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .frame(height: 34)
        .background(RoundedRectangle(cornerRadius: 17).fill(DS.Palette.surfaceSecondary))
        .overlay(RoundedRectangle(cornerRadius: 17).strokeBorder(DS.Palette.border, lineWidth: 1))
    }

    private var sendButton: some View {
        let runningMode = isFollowUpTurnBusy
        let stoppedMode = !runningMode && isFollowUpTurnStopped && !hasContentToSend
        let buttonDisabled: Bool = {
            if runningMode { return isCancellingActiveTask }
            if stoppedMode { return dispatch.isSubmitting }
            return !canSend
        }()

        let circleFill: Color = {
            if runningMode {
                return sendButtonHovering ? DS.Palette.accent : DS.Palette.accent.opacity(0.45)
            }
            if stoppedMode {
                return DS.Palette.accent
            }
            if isSendHighlighted {
                return DS.Palette.accent.opacity(canSend ? (sendButtonHovering ? 0.92 : 1.0) : 0.88)
            }
            return DS.Palette.surface
        }()

        let helpText: String = {
            if runningMode { return "点击停止当前任务（或按 Esc 取消）" }
            if stoppedMode { return "点击恢复继续执行" }
            return "发送（Enter · Shift+Enter 换行）"
        }()

        return Button {
            if runningMode {
                cancelActiveTask()
            } else if stoppedMode {
                resumeStoppedTask()
            } else {
                submit()
            }
        } label: {
            ZStack {
                Circle()
                    .fill(circleFill)
                    .frame(width: 26, height: 26)
                if dispatch.isSubmitting || isCancellingActiveTask {
                    ProgressView()
                        .controlSize(.small)
                        .scaleEffect(0.6)
                } else if runningMode {
                    Image(systemName: "stop.fill")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(Color.white.opacity(sendButtonHovering ? 1.0 : 0.78))
                } else if stoppedMode {
                    Image(systemName: sendButtonHovering ? "play.fill" : "stop.fill")
                        .font(.system(size: sendButtonHovering ? 9.5 : 9, weight: .semibold))
                        .foregroundStyle(Color.white)
                        .offset(x: sendButtonHovering ? 0.5 : 0)
                } else {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(isSendHighlighted ? Color.white : DS.Palette.textTertiary)
                }
            }
            .animation(.easeOut(duration: 0.14), value: isSendHighlighted)
            .animation(.easeOut(duration: 0.14), value: canSend)
            .animation(.easeOut(duration: 0.14), value: runningMode)
            .animation(.easeOut(duration: 0.14), value: stoppedMode)
            .animation(.easeOut(duration: 0.14), value: sendButtonHovering)
        }
        .buttonStyle(.plain)
        .focusable(false)
        .onHover { sendButtonHovering = $0 }
        .disabled(buttonDisabled)
        .help(helpText)
    }

    private func cancelActiveTask() {
        guard let task = targetTask, isFollowUpTurnBusy, !isCancellingActiveTask else { return }
        Task {
            _ = await dispatch.cancelTask(task, monitor: store)
        }
    }

    private func resumeStoppedTask() {
        guard let task = targetTask,
              isFollowUpTurnStopped,
              !dispatch.isSubmitting else { return }
        Task {
            if let created = await dispatch.submitFollowUpReference(
                task: task,
                threadIdentity: store.threadIdentity(for: task),
                prompt: "继续执行",
                attachments: [],
                monitor: store
            ) {
                onTaskCreated(created)
            }
        }
    }

    private func submit() {
        let content = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (!content.isEmpty || !attachments.isEmpty), canSend else { return }
        let draftText = text
        let draftAttachments = attachments
        let task = targetTask
        text = ""
        attachments = []
        Task {
            let created: String?
            if let task {
                created = await dispatch.submitFollowUpReference(
                    task: task,
                    threadIdentity: store.threadIdentity(for: task),
                    prompt: content,
                    attachments: draftAttachments,
                    monitor: store
                )
            } else {
                created = await dispatch.submitNewTaskReference(
                    prompt: content,
                    attachments: draftAttachments,
                    monitor: store
                )
            }
            if let created {
                onTaskCreated(created)
            } else {
                text = draftText
                attachments = draftAttachments
            }
        }
    }
}

// MARK: - Enter-to-send NSTextView (IME-safe)

struct EnterToSendTextEditor: NSViewRepresentable {
    @Binding var text: String
    @Binding var dynamicHeight: CGFloat
    @Binding var isFocused: Bool
    let placeholder: String
    var minHeight: CGFloat = 28
    var maxHeight: CGFloat = 160
    var verticalInset: CGFloat = 5
    let onSubmit: () -> Void
    var onEscape: (() -> Void)? = nil

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.wantsLayer = true
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = false
        scrollView.alphaValue = context.environment.isWorkspacePaneDimmed ? 0.55 : 1.0

        let textView = ComposerNSTextView()
        textView.delegate = context.coordinator
        textView.onEnterSubmit = { context.coordinator.parent.onSubmit() }
        textView.onEscapePressed = { context.coordinator.parent.onEscape?() }
        textView.onFocusChanged = { focused in
            DispatchQueue.main.async {
                if context.coordinator.parent.isFocused != focused {
                    context.coordinator.parent.isFocused = focused
                }
            }
        }
        textView.placeholderString = placeholder
        textView.font = NSFont.systemFont(ofSize: 13.5)
        textView.textColor = NSColor.labelColor
        textView.drawsBackground = false
        textView.isRichText = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.textContainerInset = NSSize(width: 2, height: verticalInset)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.string = text

        scrollView.documentView = textView
        context.coordinator.textView = textView
        DispatchQueue.main.async { context.coordinator.recalculateHeight() }
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.parent = self
        let targetAlpha: CGFloat = context.environment.isWorkspacePaneDimmed ? 0.55 : 1.0
        if abs(scrollView.alphaValue - targetAlpha) > 0.01 {
            scrollView.alphaValue = targetAlpha
        }
        guard let textView = scrollView.documentView as? ComposerNSTextView else { return }
        if textView.placeholderString != placeholder {
            textView.placeholderString = placeholder
            textView.needsDisplay = true
        }
        if abs(textView.textContainerInset.height - verticalInset) > 0.5 {
            textView.textContainerInset = NSSize(width: 2, height: verticalInset)
        }
        if textView.string != text && !textView.hasMarkedText() {
            textView.string = text
            textView.needsDisplay = true
            DispatchQueue.main.async { context.coordinator.recalculateHeight() }
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: EnterToSendTextEditor
        weak var textView: ComposerNSTextView?

        init(_ parent: EnterToSendTextEditor) { self.parent = parent }

        func textDidChange(_ notification: Notification) {
            guard let tv = textView else { return }
            parent.text = tv.string
            tv.needsDisplay = true
            recalculateHeight()
        }

        func recalculateHeight() {
            guard let tv = textView,
                  let layoutManager = tv.layoutManager,
                  let container = tv.textContainer else { return }
            layoutManager.ensureLayout(for: container)
            let used = ceil(layoutManager.usedRect(for: container).height + tv.textContainerInset.height * 2)
            let clamped = min(max(used, parent.minHeight), parent.maxHeight)
            if abs(parent.dynamicHeight - clamped) > 0.5 {
                parent.dynamicHeight = clamped
            }
        }
    }
}

final class ComposerNSTextView: NSTextView {
    var placeholderString: String = ""
    var onEnterSubmit: (() -> Void)?
    var onEscapePressed: (() -> Void)?
    var onFocusChanged: ((Bool) -> Void)?

    override func becomeFirstResponder() -> Bool {
        let became = super.becomeFirstResponder()
        if became { onFocusChanged?(true) }
        return became
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned { onFocusChanged?(false) }
        return resigned
    }

    override func keyDown(with event: NSEvent) {
        let isReturn = event.keyCode == 36 || event.keyCode == 76
        let shift = event.modifierFlags.contains(.shift)
        if isReturn && !shift && !hasMarkedText() {
            onEnterSubmit?()
            return
        }
        if event.keyCode == 53 && !hasMarkedText(), let onEscapePressed {
            onEscapePressed()
            return
        }
        super.keyDown(with: event)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        if string.isEmpty && !hasMarkedText() && !placeholderString.isEmpty {
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font ?? NSFont.systemFont(ofSize: 13.5),
                .foregroundColor: NSColor.placeholderTextColor,
            ]
            let point = NSPoint(x: textContainerInset.width + 5, y: textContainerInset.height)
            (placeholderString as NSString).draw(at: point, withAttributes: attrs)
        }
    }
}

// MARK: - Codex Desktop-style Translucent Model & Reasoning Effort Selector

struct ComposerTaskModelContext {
    let task: ObservedTask
    let threadIdentity: String
}

struct ModelEffortSelectorButton: View {
    @ObservedObject var dispatch: DispatchStore
    /// When non-nil (e.g. inside an existing `agy` or `claude` conversation),
    /// pins the popover to that provider so follow-up turns configure it directly.
    let fixedProvider: String?
    /// When non-nil, binds the selector to the viewed task's actual model & effort
    /// (with optional per-thread overrides) instead of the global new-task default.
    var taskContext: ComposerTaskModelContext? = nil
    var compact: Bool = false
    var isThinkingActive: Bool = false

    @State private var hovering = false
    @State private var popoverOpen = false

    private var providerID: String {
        (fixedProvider ?? dispatch.selectedCLI).lowercased()
    }

    var body: some View {
        let isAuto = taskContext == nil && providerID == "auto"
        let preset: CLIModelPreset = taskContext.map {
            dispatch.effectiveModelPreset(for: $0.task, threadIdentity: $0.threadIdentity)
        } ?? dispatch.activeModelPreset(for: providerID)
        let effort: ReasoningEffortLevel? = taskContext.map {
            dispatch.effectiveEffort(for: $0.task, threadIdentity: $0.threadIdentity)
        } ?? (preset.supportsEffort ? dispatch.selectedEffort(for: providerID) : nil)
        let modelLabel = isAuto ? "Auto" : (compact ? preset.compactBadge : preset.shortBadge)
        let secondaryLabel: String? = isAuto ? "JEV" : (preset.supportsEffort ? effort?.displayName : nil)
        let helpText: String = {
            if taskContext != nil {
                let suffix = effort.map { " · \($0.displayName)" } ?? ""
                return "当前会话模型：\(preset.label)\(suffix) · 点击可切换下轮模型与强度"
            }
            return "选择模型与推理强度"
        }()
        let active = hovering || popoverOpen

        Button {
            popoverOpen.toggle()
        } label: {
            HStack(spacing: 5) {
                Text(modelLabel)
                    .interfaceFont(size: compact ? 11.5 : 12, weight: .regular)
                    .foregroundStyle(DS.Palette.textPrimary)
                    .lineLimit(1)
                if let secondaryLabel {
                    Text(secondaryLabel)
                        .interfaceFont(size: compact ? 11.5 : 12, weight: .regular)
                        .foregroundStyle(DS.Palette.textSecondary)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, compact ? 9 : 11)
            .frame(height: compact ? 25 : 27)
            .background(
                Capsule()
                    .fill(
                        isThinkingActive
                            ? DS.Palette.accent.opacity(active ? 0.11 : 0.065)
                            : Color.primary.opacity(active ? 0.08 : 0.04)
                    )
            )
            .overlay(
                ZStack {
                    Capsule()
                        .strokeBorder(Color.primary.opacity(active ? 0.14 : 0.07), lineWidth: 1)
                    if isThinkingActive {
                        SwiftUI.TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !isThinkingActive)) { timeline in
                            let angle = (timeline.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 2.2) / 2.2) * 360.0
                            Capsule()
                                .strokeBorder(
                                    AngularGradient(
                                        gradient: Gradient(stops: [
                                            .init(color: Color.clear, location: 0.0),
                                            .init(color: DS.Palette.accent.opacity(0.18), location: 0.52),
                                            .init(color: DS.Palette.accent.opacity(0.92), location: 0.88),
                                            .init(color: Color.white.opacity(0.75), location: 0.96),
                                            .init(color: Color.clear, location: 1.0),
                                        ]),
                                        center: .center,
                                        angle: .degrees(angle)
                                    ),
                                    lineWidth: 1.5
                                )
                        }
                        .allowsHitTesting(false)
                        .transition(.opacity)
                    }
                }
                .animation(.easeOut(duration: 0.18), value: isThinkingActive)
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .fixedSize()
        .onHover { hovering = $0 }
        .help(isThinkingActive ? "\(helpText) · 运行正常（思考中）" : helpText)
        .nativeFloatingPopover(isPresented: $popoverOpen, preferredEdge: .maxY) {
            CodexModelEffortPopoverView(
                dispatch: dispatch,
                fixedProvider: fixedProvider,
                taskContext: taskContext
            )
        }
    }
}

private struct CodexModelEffortPopoverView: View {
    enum Page {
        case overview
        case modelPicker
    }

    @ObservedObject var dispatch: DispatchStore
    let fixedProvider: String?
    var taskContext: ComposerTaskModelContext? = nil

    @State private var page: Page = .overview
    @State private var resetHovering = false
    @State private var modelLinkHovering = false
    @State private var backHovering = false
    @State private var probeHovering = false

    private var providerID: String {
        (fixedProvider ?? dispatch.selectedCLI).lowercased()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            switch page {
            case .overview:
                overviewPage
            case .modelPicker:
                modelPickerPage
            }
        }
        .frame(width: 268)
    }

    // MARK: Overview Page (Codex Desktop frosted layout)

    private var overviewPage: some View {
        let isAuto = taskContext == nil && providerID == "auto"
        let preset: CLIModelPreset = taskContext.map {
            dispatch.effectiveModelPreset(for: $0.task, threadIdentity: $0.threadIdentity)
        } ?? dispatch.activeModelPreset(for: providerID)
        let effort: ReasoningEffortLevel? = taskContext.map {
            dispatch.effectiveEffort(for: $0.task, threadIdentity: $0.threadIdentity)
        } ?? (preset.supportsEffort ? dispatch.selectedEffort(for: providerID) : nil)
        let canReset: Bool = taskContext.map {
            dispatch.hasThreadOverride(for: $0.threadIdentity)
        } ?? dispatch.hasNonDefaultModelOrEffort(for: providerID)
        let modelTitle = preset.isCLIDefault
            ? "\(CLIProviderOption.displayName(for: providerID)) 默认"
            : preset.label

        return VStack(spacing: 12) {
            if fixedProvider == nil {
                HStack(spacing: 3) {
                    ForEach(dispatch.currentCLIOptionsWithAuto) { option in
                        CodexCLIProviderSegment(
                            option: option,
                            selected: dispatch.selectedCLI.lowercased() == option.id.lowercased()
                        ) {
                            dispatch.selectedCLI = option.id
                        }
                    }
                }
                .padding(3)
                .background(
                    RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                        .fill(Color.primary.opacity(0.055))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
                )
            }

            if isAuto {
                autoTierMatrix
            } else {

            VStack(spacing: 2) {
                ZStack {
                    Text(preset.supportsEffort ? (effort?.displayName ?? "默认强度") : "多智能体编排")
                        .interfaceFont(size: 14, weight: .regular)
                        .foregroundStyle(preset.supportsEffort ? DS.Palette.accent : DS.Palette.textSecondary)

                    HStack {
                        Spacer()
                        Button {
                            if let ctx = taskContext {
                                dispatch.resetThreadOverride(for: ctx.threadIdentity)
                            } else {
                                dispatch.resetModelAndEffort(for: providerID)
                            }
                        } label: {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 11.5, weight: .regular))
                                .foregroundStyle(
                                    resetHovering
                                        ? DS.Palette.textPrimary
                                        : (canReset ? DS.Palette.textSecondary : DS.Palette.textTertiary.opacity(0.75))
                                )
                                .frame(width: 24, height: 24)
                                .background(
                                    Circle()
                                        .fill(resetHovering ? Color.primary.opacity(0.08) : Color.clear)
                                )
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .focusable(false)
                        .onHover { resetHovering = $0 }
                        .help(taskContext != nil ? "恢复为当前会话原模型" : "恢复默认模型与强度")
                    }
                }

                Button {
                    page = .modelPicker
                } label: {
                    HStack(spacing: 4) {
                        Text(modelTitle)
                            .interfaceFont(size: 12.5, weight: .regular)
                            .lineLimit(1)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9.5, weight: .regular))
                            .opacity(0.75)
                    }
                    .foregroundStyle(modelLinkHovering ? DS.Palette.textPrimary : DS.Palette.textSecondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(
                        Capsule()
                            .fill(modelLinkHovering ? Color.primary.opacity(0.07) : Color.clear)
                    )
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .focusable(false)
                .onHover { modelLinkHovering = $0 }
            }

            if preset.supportsEffort {
                CodexEffortCapsuleSlider(
                    levels: preset.supportedEfforts,
                    selection: Binding(
                        get: {
                            if let ctx = taskContext {
                                return dispatch.effectiveEffort(for: ctx.task, threadIdentity: ctx.threadIdentity) ?? .high
                            }
                            return dispatch.selectedEffort(for: providerID)
                        },
                        set: {
                            if let ctx = taskContext {
                                dispatch.setThreadEffort($0, for: ctx.task, threadIdentity: ctx.threadIdentity)
                            } else {
                                dispatch.setSelectedEffort($0, for: providerID)
                            }
                        }
                    )
                )
                .padding(.top, 2)
            } else {
                Text("固定编排策略，无需单独指定强度")
                    .interfaceFont(size: 11, weight: .regular)
                    .foregroundStyle(DS.Palette.textTertiary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 4)
            }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 13)
    }

    private var autoTierMatrix: some View {
        let tiers: [(code: String, model: String)] = [
            ("L0", "DeepSeek Flash"),
            ("L1", "4 Hydrogen"),
            ("L2", "4 Neon"),
            ("L3", "4 Carbon"),
        ]
        return VStack(spacing: 5) {
            ForEach(tiers, id: \.code) { item in
                HStack(spacing: 8) {
                    Text(item.code)
                        .font(DS.Font.mono(10.5))
                        .foregroundStyle(DS.Palette.textTertiary)
                        .frame(width: 22, alignment: .leading)
                    Text(item.model)
                        .interfaceFont(size: 12, weight: .regular)
                        .foregroundStyle(DS.Palette.textPrimary)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 8)
                .frame(height: 24)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.primary.opacity(0.035))
                )
            }
        }
    }

    // MARK: Model Picker Page

    private var modelPickerPage: some View {
        let presets = CLIModelPreset.allPresets(for: providerID)
        let currentID: String = taskContext.map {
            dispatch.effectiveSelectedModelID(for: $0.task, threadIdentity: $0.threadIdentity)
        } ?? dispatch.selectedModelID(for: providerID)
        let groups = groupedPresets(presets)

        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Button {
                    page = .overview
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 10, weight: .regular))
                        Text(CLIProviderOption.displayName(for: providerID))
                            .interfaceFont(size: 12, weight: .regular)
                    }
                    .foregroundStyle(backHovering ? DS.Palette.textPrimary : DS.Palette.textSecondary)
                    .padding(.horizontal, 8)
                    .frame(height: 24)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(backHovering ? Color.primary.opacity(0.08) : Color.clear)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .focusable(false)
                .onHover { backHovering = $0 }

                Spacer()

                Button {
                    Task {
                        if let host = dispatch.currentHostProfile {
                            _ = await dispatch.probeHost(host)
                        } else {
                            await dispatch.probeLocal()
                        }
                    }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 10.5, weight: .regular))
                        .foregroundStyle(probeHovering ? DS.Palette.textPrimary : DS.Palette.textTertiary)
                        .frame(width: 24, height: 24)
                        .background(
                            Circle()
                                .fill(probeHovering ? Color.primary.opacity(0.08) : Color.clear)
                        )
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .focusable(false)
                .onHover { probeHovering = $0 }
                .help("刷新目标主机 CLI 状态")
            }
            .padding(.horizontal, 8)
            .padding(.top, 9)
            .padding(.bottom, 2)

            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(groups.enumerated()), id: \.offset) { index, groupItems in
                        if index > 0 {
                            Rectangle()
                                .fill(Color.primary.opacity(0.08))
                                .frame(height: 1)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                        }
                        VStack(spacing: 1) {
                            ForEach(groupItems) { item in
                                CodexModelOptionRow(
                                    preset: item,
                                    selected: currentID == item.id
                                ) {
                                    if let ctx = taskContext {
                                        dispatch.setThreadModelID(item.id, for: ctx.task, threadIdentity: ctx.threadIdentity)
                                    } else {
                                        dispatch.setSelectedModelID(item.id, for: providerID)
                                    }
                                    page = .overview
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 10)
            }
            .frame(maxHeight: 300)
        }
    }

    private func groupedPresets(_ presets: [CLIModelPreset]) -> [[CLIModelPreset]] {
        var buckets: [Int: [CLIModelPreset]] = [:]
        var order: [Int] = []
        for item in presets {
            if buckets[item.group] == nil {
                order.append(item.group)
            }
            buckets[item.group, default: []].append(item)
        }
        return order.compactMap { buckets[$0] }
    }
}

private struct CodexCLIProviderSegment: View {
    let option: CLIProviderOption
    let selected: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Circle()
                    .fill(option.available ? DS.Palette.success : DS.Palette.textTertiary.opacity(0.45))
                    .frame(width: 5, height: 5)
                Text(option.label)
                    .interfaceFont(size: 11.5, weight: .regular)
                    .foregroundStyle(
                        selected
                            ? DS.Palette.textPrimary
                            : (hovering ? DS.Palette.textPrimary : DS.Palette.textSecondary)
                    )
            }
            .frame(maxWidth: .infinity)
            .frame(height: 25)
            .background(
                RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                    .fill(
                        selected
                            ? Color.primary.opacity(0.11)
                            : (hovering ? Color.primary.opacity(0.06) : Color.clear)
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                    .strokeBorder(selected ? Color.primary.opacity(0.09) : Color.clear, lineWidth: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .onHover { hovering = $0 }
        .help(option.available ? option.label : "\(option.label)（当前主机未检测到）")
    }
}

private struct CodexModelOptionRow: View {
    let preset: CLIModelPreset
    let selected: Bool
    let action: () -> Void
    @State private var hovering = false

    private var effortHint: String {
        guard let first = preset.supportedEfforts.first,
              let last = preset.supportedEfforts.last else {
            return "编排"
        }
        if first == last { return first.displayName }
        return "\(first.displayName)–\(last.displayName)"
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Text(preset.label)
                    .interfaceFont(size: 12.5, weight: .regular)
                    .foregroundStyle(DS.Palette.textPrimary)
                    .lineLimit(1)
                Spacer(minLength: 6)
                if selected {
                    Image(systemName: "checkmark")
                        .font(.system(size: 10.5, weight: .regular))
                        .foregroundStyle(DS.Palette.accent)
                } else if hovering {
                    Text(effortHint)
                        .interfaceFont(size: 10.5, weight: .regular)
                        .foregroundStyle(DS.Palette.textTertiary)
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 29)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(
                        hovering
                            ? Color.primary.opacity(0.08)
                            : (selected ? Color.primary.opacity(0.05) : Color.clear)
                    )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .onHover { hovering = $0 }
    }
}

/// Codex Desktop-style thick translucent capsule slider with subtle internal step dots
/// and a crisp white circular thumb — zero duplicated label clutter underneath.
private struct CodexEffortCapsuleSlider: View {
    let levels: [ReasoningEffortLevel]
    @Binding var selection: ReasoningEffortLevel

    private var activeIndex: Int {
        levels.firstIndex(of: selection) ?? max(0, levels.count - 1)
    }

    var body: some View {
        GeometryReader { geo in
            let trackHeight: CGFloat = 24
            let thumbSize: CGFloat = 20
            let inset: CGFloat = trackHeight / 2
            let usableWidth = max(1, geo.size.width - inset * 2)
            let stepCount = CGFloat(max(1, levels.count - 1))
            let activeX = inset + usableWidth * (CGFloat(activeIndex) / stepCount)

            ZStack(alignment: .leading) {
                // Translucent glass capsule track
                Capsule()
                    .fill(Color.primary.opacity(0.08))
                    .frame(width: geo.size.width, height: trackHeight)
                    .overlay(
                        Capsule()
                            .strokeBorder(Color.primary.opacity(0.10), lineWidth: 1)
                    )

                // Filled accent progress segment
                Capsule()
                    .fill(DS.Palette.accent)
                    .frame(width: min(geo.size.width, max(trackHeight, activeX + thumbSize / 2)), height: trackHeight)

                // Internal step dots
                ForEach(Array(levels.enumerated()), id: \.element.id) { idx, _ in
                    if idx != activeIndex {
                        let dotX = inset + usableWidth * (CGFloat(idx) / stepCount)
                        let passed = idx < activeIndex
                        Circle()
                            .fill(passed ? Color.black.opacity(0.24) : Color.primary.opacity(0.28))
                            .frame(width: 4, height: 4)
                            .position(x: dotX, y: trackHeight / 2)
                    }
                }

                // Crisp circular thumb
                Circle()
                    .fill(Color.white)
                    .frame(width: thumbSize, height: thumbSize)
                    .shadow(color: .black.opacity(0.22), radius: 3, y: 1)
                    .position(x: activeX, y: trackHeight / 2)
            }
            .frame(width: geo.size.width, height: trackHeight)
            .contentShape(Capsule())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        guard !levels.isEmpty else { return }
                        let clamped = min(max(0, value.location.x - inset), usableWidth)
                        let rawIdx = Int(round((clamped / usableWidth) * stepCount))
                        let bounded = min(max(0, rawIdx), levels.count - 1)
                        let next = levels[bounded]
                        if selection != next {
                            selection = next
                        }
                    }
            )
        }
        .frame(height: 24)
    }
}

// MARK: - Composer Attachments (macOS Native NSOpenPanel + Removable Preview Chips)

struct ComposerAttachButton: View {
    var compact: Bool = false
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        let size: CGFloat = compact ? 26 : 28
        Button(action: action) {
            Image(systemName: "plus")
                .font(.system(size: compact ? 12.5 : 13, weight: .regular))
                .foregroundStyle(hovering ? DS.Palette.textPrimary : DS.Palette.textSecondary)
                .frame(width: size, height: size)
                .background(
                    Circle()
                        .fill(Color.primary.opacity(hovering ? 0.085 : 0.035))
                )
                .overlay(
                    Circle()
                        .strokeBorder(Color.primary.opacity(hovering ? 0.14 : 0.07), lineWidth: 1)
                )
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .onHover { hovering = $0 }
        .help("添加文件或图片附件")
        .accessibilityLabel("添加附件")
    }
}

private struct ComposerAttachmentStrip: View {
    @Binding var attachments: [ComposerAttachment]

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(attachments) { item in
                    ComposerAttachmentChip(item: item) {
                        attachments.removeAll { $0.id == item.id }
                    }
                }
            }
            .padding(.vertical, 1)
        }
    }
}

private struct ComposerAttachmentChip: View {
    let item: ComposerAttachment
    let onRemove: () -> Void

    @State private var hovering = false
    @State private var removeHovering = false

    var body: some View {
        HStack(spacing: 6) {
            if item.isImage, let nsImage = NSImage(contentsOf: item.url) {
                Image(nsImage: nsImage)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 18, height: 18)
                    .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
            } else {
                Image(systemName: item.symbolName)
                    .font(.system(size: 11, weight: .regular))
                    .foregroundStyle(DS.Palette.accent)
            }

            Text(item.name)
                .interfaceFont(size: 11.5, weight: .regular)
                .foregroundStyle(DS.Palette.textPrimary)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 156)

            if let sizeLabel = item.sizeText {
                Text(sizeLabel)
                    .font(DS.Font.mono(9.5))
                    .foregroundStyle(DS.Palette.textTertiary)
            }

            Button(action: onRemove) {
                Image(systemName: "xmark")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(removeHovering ? DS.Palette.textPrimary : DS.Palette.textTertiary)
                    .frame(width: 15, height: 15)
                    .background(
                        Circle()
                            .fill(removeHovering ? Color.primary.opacity(0.10) : Color.clear)
                    )
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .focusable(false)
            .onHover { removeHovering = $0 }
            .help("移除附件")
        }
        .padding(.leading, item.isImage ? 5 : 8)
        .padding(.trailing, 6)
        .frame(height: 26)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(Color.primary.opacity(hovering ? 0.075 : 0.045))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(Color.primary.opacity(hovering ? 0.14 : 0.08), lineWidth: 1)
        )
        .onHover { hovering = $0 }
        .help(item.url.path)
    }
}

// MARK: - Composer Bar All-Plans Usage Popover

private struct ComposerUsagePopoverView: View {
    @ObservedObject var supervisor: SupervisorStore
    @State private var refreshHovering = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Text("套餐用量")
                    .interfaceFont(size: 12.5, weight: .medium)
                    .foregroundStyle(DS.Palette.textPrimary)
                Spacer(minLength: 0)
                Button {
                    Task { await supervisor.refreshUsage(forceAgy: true) }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(refreshHovering ? DS.Palette.textPrimary : DS.Palette.textTertiary)
                        .frame(width: 22, height: 22)
                        .background(
                            Circle()
                                .fill(refreshHovering ? Color.primary.opacity(0.08) : Color.clear)
                        )
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .focusable(false)
                .disabled(supervisor.isRefreshing)
                .onHover { refreshHovering = $0 }
                .help("刷新全部套餐余量")
            }

            Rectangle()
                .fill(Color.primary.opacity(0.08))
                .frame(height: 1)

            VStack(alignment: .leading, spacing: 12) {
                ForEach(supervisor.allUsageSummaries) { summary in
                    planRow(summary)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(width: 288)
    }

    private func planRow(_ summary: SupervisorStore.PlanUsageSummary) -> some View {
        let pct = summary.remainingPercent ?? 0
        let tint: Color = {
            if !summary.configured || summary.remainingPercent == nil {
                return DS.Palette.textTertiary.opacity(0.35)
            }
            if pct <= 15 { return DS.Palette.error }
            if pct <= 35 { return DS.Palette.stale }
            return DS.Palette.success
        }()
        let isFeatured = supervisor.resolvedFeaturedUsagePlan == summary.plan

        return Button {
            supervisor.featuredUsagePlan = summary.plan
        } label: {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Text(summary.plan.displayName)
                        .interfaceFont(size: 12, weight: .medium)
                        .foregroundStyle(DS.Palette.textPrimary)
                    if isFeatured {
                        Text("横条显示")
                            .interfaceFont(size: 9.5, weight: .medium)
                            .foregroundStyle(DS.Palette.textTertiary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1.5)
                            .background(
                                Capsule()
                                    .fill(Color.primary.opacity(0.06))
                            )
                    }
                    Spacer(minLength: 4)
                    Text(summary.valueLabel)
                        .font(DS.Font.mono(11))
                        .monospacedDigit()
                        .foregroundStyle(summary.configured ? DS.Palette.textPrimary : DS.Palette.textTertiary)
                }

                UsageProgressTrack(remainingPercent: summary.remainingPercent ?? 0, tint: tint)
                    .frame(height: 4.5)

                if let detail = summary.detailLine {
                    Text(detail)
                        .font(DS.Font.mono(10))
                        .foregroundStyle(DS.Palette.textTertiary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .help("点击将 \(summary.plan.displayName) 固定到 + Loop 顶部横条")
    }
}

private struct CruiseProposalCard: View {
    let proposal: CruiseProposal
    let onAdopt: () -> Void
    let onDismiss: () -> Void

    @State private var adoptHovered = false
    @State private var dismissHovered = false

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(proposal.title)
                    .interfaceFont(size: 12, weight: .medium)
                    .foregroundStyle(DS.Palette.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Text(proposal.whyNow)
                    .font(DS.Font.meta)
                    .foregroundStyle(DS.Palette.textTertiary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            Spacer(minLength: 8)

            HStack(spacing: 6) {
                Button(action: onDismiss) {
                    Text("忽略")
                        .interfaceFont(size: 11, weight: .medium)
                        .foregroundStyle(dismissHovered ? DS.Palette.textPrimary : DS.Palette.textTertiary)
                        .padding(.horizontal, 8)
                        .frame(height: 24)
                        .background(
                            Capsule()
                                .fill(Color.primary.opacity(dismissHovered ? 0.06 : 0))
                        )
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .focusable(false)
                .onHover { dismissHovered = $0 }

                Button(action: onAdopt) {
                    Text("采纳")
                        .interfaceFont(size: 11, weight: .medium)
                        .foregroundStyle(DS.Palette.accent)
                        .padding(.horizontal, 10)
                        .frame(height: 24)
                        .background(
                            Capsule()
                                .fill(DS.Palette.accent.opacity(adoptHovered ? 0.16 : 0.10))
                        )
                        .overlay(
                            Capsule()
                                .strokeBorder(DS.Palette.accent.opacity(0.25), lineWidth: 1)
                        )
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .focusable(false)
                .onHover { adoptHovered = $0 }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(DS.Palette.surface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(DS.Palette.border, lineWidth: 1)
        )
    }
}
