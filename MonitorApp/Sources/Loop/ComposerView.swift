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

struct TaskComposerCard: View {
    enum Mode {
        case newTask
        case followUp(ObservedTask, threadIdentity: String)
    }

    @ObservedObject var store: MonitorStore
    @EnvironmentObject var dispatch: DispatchStore
    let mode: Mode
    /// Reports the accepted task reference so the hosting workspace pane can switch to
    /// the newly created turn. Nil keeps the original in-place behaviour.
    var onTaskCreated: ((String) -> Void)? = nil

    init(store: MonitorStore, mode: Mode, onTaskCreated: ((String) -> Void)? = nil) {
        _store = ObservedObject(wrappedValue: store)
        self.mode = mode
        self.onTaskCreated = onTaskCreated
    }

    @State private var text = ""
    @State private var editorHeight: CGFloat = 28
    @State private var isEditorFocused = false
    @State private var customPathOpen = false
    @State private var customPathInput = ""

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

    private var canSend: Bool {
        hasNonEmptyText &&
        !dispatch.isSubmitting &&
        !isFollowUpTurnBusy
    }

    /// Circular send button lights up with theme accent color as soon as the
    /// user clicks into the conversation box or types any text.
    private var isSendHighlighted: Bool {
        canSend || isEditorFocused || hasNonEmptyText
    }

    var body: some View {
        Group {
            switch mode {
            case .newTask:
                newTaskCard
            case .followUp(let task, _):
                followUpPill(for: task)
            }
        }
        .onChange(of: activeThreadKey) { _ in
            if dispatch.submitError != nil {
                dispatch.submitError = nil
            }
        }
        .popover(isPresented: $customPathOpen, arrowEdge: .top) {
            VStack(alignment: .leading, spacing: 10) {
                Text("输入远端项目路径").font(DS.Font.bodyEmphasis)
                TextField("/work/dev/clinx", text: $customPathInput)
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

    private func followUpPill(for task: ObservedTask) -> some View {
        let isMultiline = editorHeight > 36

        return VStack(alignment: .leading, spacing: 6) {
            if let error = dispatch.submitError {
                Text(error)
                    .font(DS.Font.micro)
                    .foregroundStyle(DS.Palette.error)
                    .lineLimit(2)
                    .padding(.horizontal, 12)
            }

            HStack(alignment: isMultiline ? .bottom : .center, spacing: 10) {
                EnterToSendTextEditor(
                    text: $text,
                    dynamicHeight: $editorHeight,
                    isFocused: $isEditorFocused,
                    placeholder: "回复 \(task.providerDisplayName)…",
                    minHeight: 28,
                    maxHeight: 168,
                    verticalInset: 5,
                    onSubmit: { triggerSubmit() }
                )
                .frame(height: editorHeight)

                sendButton
                    .padding(.bottom, isMultiline ? 1 : 0)
            }
            .padding(.leading, 14)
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
        VStack(spacing: 0) {
            contextStrip
                .padding(.horizontal, 12)
                .padding(.top, 8)
                .padding(.bottom, 10)
                .background(
                    PanelShape(radius: 14, corners: [.topLeft, .topRight])
                        .fill(DS.Palette.surfaceSecondary)
                )
                .overlay {
                    PanelShape(radius: 14, corners: [.topLeft, .topRight])
                        .strokeBorder(DS.Palette.border.opacity(0.75), lineWidth: 1)
                }
                .padding(.horizontal, 10)
                .padding(.bottom, -10)
                .zIndex(0)

            VStack(alignment: .leading, spacing: 8) {
                EnterToSendTextEditor(
                    text: $text,
                    dynamicHeight: $editorHeight,
                    isFocused: $isEditorFocused,
                    placeholder: "随心输入",
                    minHeight: 38,
                    maxHeight: 160,
                    verticalInset: 6,
                    onSubmit: { triggerSubmit() }
                )
                .frame(height: editorHeight)

                HStack(spacing: 10) {
                    if let error = dispatch.submitError {
                        Text(error)
                            .font(DS.Font.micro)
                            .foregroundStyle(DS.Palette.error)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        Text("Enter 发送 · Shift+Enter 换行")
                            .font(DS.Font.micro)
                            .foregroundStyle(DS.Palette.textTertiary)
                    }

                    Spacer(minLength: 8)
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

    private var sendButton: some View {
        Button {
            triggerSubmit()
        } label: {
            ZStack {
                Circle()
                    .fill(isSendHighlighted ? DS.Palette.accent.opacity(canSend ? 1.0 : 0.88) : DS.Palette.surfaceSecondary)
                    .frame(width: 28, height: 28)
                if dispatch.isSubmitting {
                    ProgressView()
                        .controlSize(.small)
                        .scaleEffect(0.65)
                } else {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(isSendHighlighted ? Color.white : DS.Palette.textTertiary)
                }
            }
            .animation(.easeOut(duration: 0.14), value: isSendHighlighted)
            .animation(.easeOut(duration: 0.14), value: canSend)
        }
        .buttonStyle(.plain)
        .focusable(false)
        .disabled(!canSend)
        .help(isFollowUpTurnBusy ? "等待当前轮次回复完成后发送" : "发送（Enter · Shift+Enter 换行）")
    }

    private var contextStrip: some View {
        HStack(spacing: 14) {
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
                        .font(.system(size: 12, weight: .medium))
                    Text(dispatch.selectedTarget.displayName)
                        .interfaceFont(size: 12.5, weight: .medium)
                    if let host = dispatch.currentHostProfile, let reachable = host.isReachable {
                        Circle()
                            .fill(reachable ? DS.Palette.success : DS.Palette.error)
                            .frame(width: 6, height: 6)
                    }
                    Image(systemName: "chevron.down")
                        .font(.system(size: 9, weight: .medium))
                        .foregroundStyle(DS.Palette.textTertiary)
                }
                .foregroundStyle(DS.Palette.textPrimary)
                .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .fixedSize()

            Menu {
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
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "folder")
                        .font(.system(size: 12))
                    Text(dispatch.selectedProjectDisplayName)
                        .interfaceFont(size: 12.5)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 9, weight: .medium))
                        .foregroundStyle(DS.Palette.textTertiary)
                }
                .foregroundStyle(dispatch.selectedProject.isEmpty ? DS.Palette.textSecondary : DS.Palette.textPrimary)
                .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help(dispatch.selectedProject.isEmpty ? "选择工作项目目录" : dispatch.selectedProject)

            Spacer(minLength: 0)

            if dispatch.probingLocal || dispatch.probingHostID != nil {
                ProgressView()
                    .controlSize(.small)
                    .scaleEffect(0.65)
            }
        }
        .padding(.bottom, 6)
    }

    private var cliSelector: some View {
        Menu {
            ForEach(dispatch.currentCLIOptions) { option in
                Button {
                    dispatch.selectedCLI = option.id
                } label: {
                    let suffix = option.available ? "" : "（未检测到）"
                    Label("\(option.label)\(suffix)",
                          systemImage: dispatch.selectedCLI == option.id ? "checkmark" : "terminal")
                }
            }
            Divider()
            Button {
                Task {
                    if let host = dispatch.currentHostProfile {
                        _ = await dispatch.probeHost(host)
                    } else {
                        await dispatch.probeLocal()
                    }
                }
            } label: {
                Label("重新检测目标主机 CLI", systemImage: "arrow.clockwise")
            }
        } label: {
            HStack(spacing: 4) {
                Text(CLIProviderOption.displayName(for: dispatch.selectedCLI))
                    .interfaceFont(size: 12, weight: .medium)
                    .foregroundStyle(DS.Palette.textPrimary)
                Image(systemName: "chevron.down")
                    .font(.system(size: 8.5, weight: .medium))
                    .foregroundStyle(DS.Palette.textTertiary)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(RoundedRectangle(cornerRadius: 6).fill(DS.Palette.hover.opacity(0.6)))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("选择目标主机执行的 CLI")
    }

    private func triggerSubmit() {
        let content = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !content.isEmpty, !dispatch.isSubmitting, !isFollowUpTurnBusy else { return }
        let draft = text
        text = ""
        Task {
            let created: String?
            switch mode {
            case .newTask:
                created = await dispatch.submitNewTaskReference(prompt: content, monitor: store)
            case .followUp(let task, let threadID):
                created = await dispatch.submitFollowUpReference(
                    task: task,
                    threadIdentity: threadID,
                    prompt: content,
                    monitor: store
                )
            }
            if let created {
                onTaskCreated?(created)
            } else {
                text = draft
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
        UserDefaults.standard.set("SSH", forKey: "monitor.settingsTab")
        SettingsOpener.open()
        NotificationCenter.default.post(name: .clinxOpenSSHSettings, object: nil)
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

    let targetTask: ObservedTask?
    var onTaskCreated: (String) -> Void = { _ in }
    var onFocus: () -> Void = {}

    @State private var text = ""
    @State private var editorHeight: CGFloat = 28
    @State private var isEditorFocused = false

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

    private var canSend: Bool {
        hasNonEmptyText && !dispatch.isSubmitting && !isFollowUpTurnBusy
    }

    private var isSendHighlighted: Bool {
        canSend || isEditorFocused || hasNonEmptyText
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
            } else {
                composerRow
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 6)
        .padding(.bottom, 8)
        .background(DS.Palette.surface)
        .onChange(of: isEditorFocused) { focused in
            if focused { onFocus() }
        }
    }

    private var composerRow: some View {
        HStack(alignment: .center, spacing: 8) {
            EnterToSendTextEditor(
                text: $text,
                dynamicHeight: $editorHeight,
                isFocused: $isEditorFocused,
                placeholder: placeholder,
                minHeight: 28,
                maxHeight: 140,
                verticalInset: 5,
                onSubmit: { submit() }
            )
            .frame(height: editorHeight)

            sendButton
        }
        .padding(.leading, 12)
        .padding(.trailing, 7)
        .padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous)
            .fill(DS.Palette.surfaceSecondary))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous)
            .strokeBorder(DS.Palette.border, lineWidth: 1))
    }

    private func externalNote(_ task: ObservedTask) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "eye")
                .font(.system(size: 10))
                .foregroundStyle(DS.Palette.textTertiary)
            Text("外部终端会话（只读）— 请在终端或 tmux 中继续交互")
                .font(DS.Font.meta)
                .foregroundStyle(DS.Palette.textSecondary)
                .lineLimit(1)
            Spacer(minLength: 6)
            if task.tmuxAttachCommand != nil {
                OpenTmuxButton(task: task)
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 34)
        .background(RoundedRectangle(cornerRadius: 17).fill(DS.Palette.surfaceSecondary))
        .overlay(RoundedRectangle(cornerRadius: 17).strokeBorder(DS.Palette.border, lineWidth: 1))
    }

    private var sendButton: some View {
        Button {
            submit()
        } label: {
            ZStack {
                Circle()
                    .fill(isSendHighlighted
                          ? DS.Palette.accent.opacity(canSend ? 1.0 : 0.88)
                          : DS.Palette.surface)
                    .frame(width: 26, height: 26)
                if dispatch.isSubmitting {
                    ProgressView()
                        .controlSize(.small)
                        .scaleEffect(0.6)
                } else {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(isSendHighlighted ? Color.white : DS.Palette.textTertiary)
                }
            }
            .animation(.easeOut(duration: 0.14), value: isSendHighlighted)
            .animation(.easeOut(duration: 0.14), value: canSend)
        }
        .buttonStyle(.plain)
        .focusable(false)
        .disabled(!canSend)
        .help(isFollowUpTurnBusy ? "等待当前轮次回复完成后发送" : "发送（Enter · Shift+Enter 换行）")
    }

    private func submit() {
        let content = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !content.isEmpty, canSend else { return }
        let draft = text
        let task = targetTask
        text = ""
        Task {
            let created: String?
            if let task {
                created = await dispatch.submitFollowUpReference(
                    task: task,
                    threadIdentity: store.threadIdentity(for: task),
                    prompt: content,
                    monitor: store
                )
            } else {
                created = await dispatch.submitNewTaskReference(prompt: content, monitor: store)
            }
            if let created {
                onTaskCreated(created)
            } else {
                text = draft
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

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = false

        let textView = ComposerNSTextView()
        textView.delegate = context.coordinator
        textView.onEnterSubmit = { context.coordinator.parent.onSubmit() }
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
