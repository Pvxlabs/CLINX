import AppKit
import SwiftUI

// MARK: - Workspace tab strip

/// Linear-style tab strip that lives in the window header, aligned with the canvas edge.
struct WorkspaceTabStrip: View {
    @ObservedObject var store: MonitorStore
    @ObservedObject var workspace: WorkspaceStore

    init(store: MonitorStore, workspace: WorkspaceStore) {
        _store = ObservedObject(wrappedValue: store)
        _workspace = ObservedObject(wrappedValue: workspace)
    }

    var body: some View {
        HStack(spacing: 4) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(workspace.tabs) { tab in
                        WorkspaceTabChip(
                            title: workspace.tabTitle(tab, store: store),
                            isActive: tab.id == workspace.activeTabID,
                            hasSplit: tab.hasSplit,
                            onSelect: { workspace.selectTab(tab.id) },
                            onClose: { workspace.closeTab(tab.id) }
                        )
                    }
                }
                .padding(.vertical, 4)
            }
            .frame(maxWidth: 520)

            Button {
                workspace.newTab()
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(DS.Palette.textSecondary)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusable(false)
            .keyboardShortcut("t", modifiers: .command)
            .help("新建标签页  ⌘T")
            .accessibilityLabel("新建标签页")
        }
        .captureGeometry("list")
    }
}

private struct WorkspaceTabChip: View {
    let title: String
    let isActive: Bool
    let hasSplit: Bool
    let onSelect: () -> Void
    let onClose: () -> Void

    @State private var hovering = false

    var body: some View {
        HStack(spacing: 5) {
            if hasSplit {
                Image(systemName: "rectangle.split.2x1")
                    .font(.system(size: 9))
                    .foregroundStyle(DS.Palette.textTertiary)
            }
            Text(title)
                .interfaceFont(size: 12, weight: isActive ? .medium : .regular)
                .foregroundStyle(isActive ? DS.Palette.textPrimary : DS.Palette.textSecondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: 160, alignment: .leading)
            if hovering {
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundStyle(DS.Palette.textTertiary)
                        .frame(width: 14, height: 14)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .focusable(false)
                .help("关闭标签页")
            }
        }
        .padding(.horizontal, 9)
        .frame(height: 26)
        .background(RoundedRectangle(cornerRadius: 7)
            .fill(isActive ? DS.Palette.surface
                           : DS.Palette.surface.opacity(hovering ? 0.5 : 0.22)))
        .overlay(RoundedRectangle(cornerRadius: 7)
            .strokeBorder(isActive ? DS.Palette.border : Color.clear, lineWidth: 1))
        .contentShape(Rectangle())
        .onTapGesture(perform: onSelect)
        .onHover { hovering = $0 }
        .help(title)
    }
}

// MARK: - Canvas

/// Floating rounded workspace card holding one or two independent panes.
struct WorkspaceCanvasView: View {
    @ObservedObject var store: MonitorStore
    @ObservedObject var workspace: WorkspaceStore
    @Environment(\.displayScale) private var displayScale

    init(store: MonitorStore, workspace: WorkspaceStore) {
        _store = ObservedObject(wrappedValue: store)
        _workspace = ObservedObject(wrappedValue: workspace)
    }

    private var tab: WorkspaceTab { workspace.activeTab }
    private var borderWidth: CGFloat { 1 / max(displayScale, 1) }

    var body: some View {
        GeometryReader { proxy in
            let widths = paneWidths(total: proxy.size.width)
            HStack(spacing: 0) {
                WorkspacePaneView(store: store,
                                  workspace: workspace,
                                  side: .left,
                                  pane: tab.left,
                                  isFocused: tab.focusedSide == .left,
                                  isSplit: tab.hasSplit)
                    .frame(width: widths.left)
                    .id(tab.left.id)

                if let right = tab.right {
                    SplitHandleView(fraction: $workspace.splitFraction,
                                    totalWidth: max(1, proxy.size.width - DS.Metric.splitHandleHitWidth))
                        .frame(width: DS.Metric.splitHandleHitWidth)

                    WorkspacePaneView(store: store,
                                      workspace: workspace,
                                      side: .right,
                                      pane: right,
                                      isFocused: tab.focusedSide == .right,
                                      isSplit: true)
                        .frame(width: widths.right)
                        .id(right.id)
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height, alignment: .leading)
        }
        .background(DS.Palette.surface)
        .clipShape(RoundedRectangle(cornerRadius: DS.Metric.workspaceCanvasRadius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: DS.Metric.workspaceCanvasRadius, style: .continuous)
            .strokeBorder(DS.Palette.border, lineWidth: borderWidth))
        .padding(.trailing, DS.Metric.workspaceCanvasInset)
        .padding(.bottom, DS.Metric.workspaceCanvasInset)
        .captureGeometry("inspector")
    }

    private func paneWidths(total: CGFloat) -> (left: CGFloat, right: CGFloat) {
        guard tab.right != nil else { return (max(0, total), 0) }
        let available = max(0, total - DS.Metric.splitHandleHitWidth)
        let fraction = min(DS.Metric.splitFractionMax,
                           max(DS.Metric.splitFractionMin, workspace.splitFraction))
        let left = available * fraction
        return (left, max(0, available - left))
    }
}

// MARK: - Split handle

struct SplitHandleView: View {
    @Binding var fraction: CGFloat
    let totalWidth: CGFloat

    @State private var dragStart: CGFloat?
    @State private var hovering = false

    var body: some View {
        ZStack {
            Rectangle()
                .fill(hovering ? DS.Palette.accent.opacity(0.45) : DS.Palette.divider)
                .frame(width: 1)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .onHover { inside in
            hovering = inside
            if inside { NSCursor.resizeLeftRight.set() } else { NSCursor.arrow.set() }
        }
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    let start = dragStart ?? fraction
                    if dragStart == nil { dragStart = start }
                    let delta = totalWidth > 0 ? value.translation.width / totalWidth : 0
                    fraction = min(DS.Metric.splitFractionMax,
                                   max(DS.Metric.splitFractionMin, start + delta))
                }
                .onEnded { _ in dragStart = nil }
        )
        .simultaneousGesture(TapGesture(count: 2).onEnded { _ in fraction = 0.5 })
        .accessibilityLabel("调整左右分屏比例")
        .help("拖拽调整比例 · 双击恢复 50:50")
    }
}

// MARK: - Pane

/// One independently-scrolling conversation pane. It resolves its own task from the
/// reader store, so two panes never share `MonitorStore.selected` or a single composer.
struct WorkspacePaneView: View {
    @ObservedObject var store: MonitorStore
    @ObservedObject var workspace: WorkspaceStore
    @ObservedObject private var turnMetaStore = ConversationTurnStore.shared

    let side: PaneSide
    let pane: WorkspacePane
    let isFocused: Bool
    let isSplit: Bool

    @State private var infoOpen = false
    @State private var originDraft = ""
    @State private var handoffFlash = false

    init(store: MonitorStore,
         workspace: WorkspaceStore,
         side: PaneSide,
         pane: WorkspacePane,
         isFocused: Bool,
         isSplit: Bool) {
        _store = ObservedObject(wrappedValue: store)
        _workspace = ObservedObject(wrappedValue: workspace)
        self.side = side
        self.pane = pane
        self.isFocused = isFocused
        self.isSplit = isSplit
    }

    private var resolvedTask: ObservedTask? {
        workspace.resolve(target: pane.target, store: store)
    }

    var body: some View {
        ZStack(alignment: .top) {
            VStack(spacing: 0) {
                header
                Rectangle().fill(DS.Palette.divider).frame(height: 1)
                content
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

            if isFocused && isSplit {
                Rectangle()
                    .fill(DS.Palette.accent.opacity(0.6))
                    .frame(height: 2)
                    .allowsHitTesting(false)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(DS.Palette.surface)
        .contentShape(Rectangle())
        .simultaneousGesture(TapGesture().onEnded { _ in workspace.focus(side) })
    }

    // MARK: Header

    @ViewBuilder
    private var header: some View {
        if let latest = resolvedTask {
            taskHeader(latest)
        } else if pane.target.isNewChat {
            newChatHeader
        } else {
            pendingHeader
        }
    }

    private func taskHeader(_ latest: ObservedTask) -> some View {
        let turns = store.conversationTurns(for: latest)
        let root = turns.first ?? latest
        let threadID = store.threadIdentity(for: latest)

        return HStack(spacing: 8) {
            StatusIcon(status: latest.monitorStatus, size: 10)

            Text(root.titleText)
                .interfaceFont(size: 12.5, weight: .semibold)
                .foregroundStyle(DS.Palette.textPrimary)
                .lineLimit(1)
                .truncationMode(.tail)
                .layoutPriority(1)
                .help(root.titleText)

            Text("\(latest.hostText) · \(latest.workspaceName) · \(latest.providerDisplayName)")
                .font(DS.Font.mono(9.5))
                .foregroundStyle(DS.Palette.textTertiary)
                .lineLimit(1)
                .truncationMode(.middle)
                .help("\(latest.hostText) · \(latest.projectText) · \(latest.providerDisplayName)")

            if turns.count > 1 {
                Text("\(turns.count)轮")
                    .font(DS.Font.micro)
                    .foregroundStyle(DS.Palette.textTertiary)
                    .padding(.horizontal, 4)
                    .frame(height: 16)
                    .background(RoundedRectangle(cornerRadius: 3).fill(DS.Palette.surfaceSecondary))
                    .fixedSize()
            }

            Spacer(minLength: 6)

            if let originTitle = turnMetaStore.geminiOrigin(for: threadID) {
                geminiButton(latest: latest, root: root, threadID: threadID,
                             turnCount: turns.count, originTitle: originTitle)
            }

            if let attach = latest.tmuxAttachCommand {
                ToolbarIconButton(system: "doc.on.doc", size: 11, help: "复制 tmux 命令") {
                    copyToPasteboard(attach)
                }
                ToolbarIconButton(system: "terminal", size: 11, help: "在终端打开 tmux") {
                    TmuxSessionAccess.open(latest)
                }
            }

            ToolbarIconButton(system: "info.circle", size: 11, help: "任务详情", active: infoOpen) {
                originDraft = turnMetaStore.geminiOrigin(for: threadID) ?? ""
                infoOpen.toggle()
            }
            .popover(isPresented: $infoOpen, arrowEdge: .bottom) {
                paneInfoPopover(latest: latest, threadID: threadID)
            }

            splitControls
        }
        .padding(.horizontal, 12)
        .frame(height: DS.Metric.paneHeaderHeight)
    }

    private var newChatHeader: some View {
        HStack(spacing: 8) {
            Image(systemName: "square.and.pencil")
                .font(.system(size: 10.5))
                .foregroundStyle(DS.Palette.textSecondary)
            Text("New chat")
                .interfaceFont(size: 12.5, weight: .semibold)
                .foregroundStyle(DS.Palette.textPrimary)
            Text("选择项目并描述任务")
                .font(DS.Font.mono(9.5))
                .foregroundStyle(DS.Palette.textTertiary)
                .lineLimit(1)
            Spacer(minLength: 6)
            splitControls
        }
        .padding(.horizontal, 12)
        .frame(height: DS.Metric.paneHeaderHeight)
    }

    private var pendingHeader: some View {
        HStack(spacing: 8) {
            ProgressView()
                .controlSize(.mini)
                .scaleEffect(0.7)
                .frame(width: 14, height: 14)
            Text("加载中…")
                .interfaceFont(size: 12.5, weight: .semibold)
                .foregroundStyle(DS.Palette.textPrimary)
            Spacer(minLength: 6)
            splitControls
        }
        .padding(.horizontal, 12)
        .frame(height: DS.Metric.paneHeaderHeight)
    }

    @ViewBuilder
    private var splitControls: some View {
        if isSplit {
            ToolbarIconButton(system: "arrow.left.arrow.right", size: 11, help: "交换左右分屏") {
                workspace.swapPanes()
            }
            ToolbarIconButton(system: "xmark", size: 10, help: "关闭此分屏") {
                workspace.closeSplit(side: side)
            }
        } else {
            Button {
                withAnimation(.easeInOut(duration: 0.16)) {
                    workspace.openSplit()
                }
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "rectangle.split.2x1")
                        .font(.system(size: 9.5))
                    Text("分屏")
                        .font(DS.Font.micro)
                }
                .foregroundStyle(DS.Palette.textSecondary)
                .padding(.horizontal, 6)
                .frame(height: 20)
                .background(RoundedRectangle(cornerRadius: 5)
                    .strokeBorder(DS.Palette.border, lineWidth: 1))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusable(false)
            .help("左右分屏  ⌘D")
            .accessibilityLabel("左右分屏")
        }
    }

    private func geminiButton(latest: ObservedTask,
                              root: ObservedTask,
                              threadID: String,
                              turnCount: Int,
                              originTitle: String) -> some View {
        Button {
            GeminiDesktopBridge.handoff(rootTitle: root.titleText,
                                        latestTurn: latest,
                                        threadIdentity: threadID,
                                        turnCount: turnCount)
            handoffFlash = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
                handoffFlash = false
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: handoffFlash ? "checkmark" : "sparkles")
                    .font(.system(size: 9.5, weight: .medium))
                Text(handoffFlash ? "已复制" : "回 Gemini")
                    .font(DS.Font.micro)
            }
            .foregroundStyle(handoffFlash ? DS.Palette.success : DS.Palette.textPrimary)
            .padding(.horizontal, 7)
            .frame(height: 22)
            .background(RoundedRectangle(cornerRadius: 6).fill(DS.Palette.surfaceSecondary))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(DS.Palette.border, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .fixedSize()
        .help("回 Gemini · 源头：\(originTitle)")
        .accessibilityLabel("回 Gemini")
    }

    // MARK: Content

    @ViewBuilder
    private var content: some View {
        if pane.target.isNewChat {
            NewPaneChatView(
                store: store,
                workspace: workspace,
                onCreated: { ref in
                    workspace.openCreatedTask(ref, side: side, store: store)
                },
                onOpen: { thread in
                    workspace.open(task: thread.task, store: store, placement: .currentPane)
                }
            )
        } else if let latest = resolvedTask {
            conversation(latest)
        } else {
            pendingContent
        }
    }

    private func conversation(_ latest: ObservedTask) -> some View {
        let turns = store.conversationTurns(for: latest)
        let threadID = store.threadIdentity(for: latest)

        return VStack(spacing: 0) {
            if let blocker = latest.blocker {
                BlockerPanelView(task: latest, status: latest.monitorStatus, blocker: blocker)
                    .padding(.horizontal, 16)
                    .padding(.top, 10)
                    .padding(.bottom, 4)
            }

            if let id = latest.observationId {
                ObservationActivityView(observationID: id, service: store.observationService)
                    .id(store.activitySource + id)
            } else {
                ActivityView(turns: turns, threadIdentity: threadID, service: store.activityService)
                    .equatable()
                    .id(store.activitySource + "::" + threadID)
            }

            PaneComposerView(
                store: store,
                targetTask: latest,
                onTaskCreated: { ref in
                    workspace.openCreatedTask(ref, side: side, store: store)
                },
                onFocus: { workspace.focus(side) }
            )
            .id(latest.executionIdentity)
        }
    }

    private var pendingContent: some View {
        VStack(spacing: 10) {
            Spacer()
            ProgressView()
                .controlSize(.small)
            Text("任务已提交，等待 Observer 返回该会话…")
                .font(DS.Font.meta)
                .foregroundStyle(DS.Palette.textSecondary)
            Button("刷新") {
                Task { await store.refresh() }
            }
            .buttonStyle(.plain)
            .font(DS.Font.meta)
            .foregroundStyle(DS.Palette.accent)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: Info popover

    private func paneInfoPopover(latest: ObservedTask, threadID: String) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                SectionLabel(title: "OVERVIEW")
                Spacer(minLength: 8)
                if let attach = latest.tmuxAttachCommand {
                    CopyButton(text: attach, label: "Copy tmux")
                    OpenTmuxButton(task: latest)
                }
            }
            MetadataGrid(rows: latest.overviewRows)

            Divider().overlay(DS.Palette.divider)

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    SectionLabel(title: "GEMINI 源头对话")
                    Spacer(minLength: 8)
                    if turnMetaStore.geminiOrigin(for: threadID) != nil {
                        CopyButton(text: originDraft, label: "复制名称")
                    }
                }
                HStack(spacing: 8) {
                    TextField("输入源头 Gemini Desktop 对话名称…", text: $originDraft)
                        .textFieldStyle(.roundedBorder)
                        .font(DS.Font.meta)
                        .onSubmit {
                            turnMetaStore.setGeminiOrigin(originDraft, for: threadID)
                        }
                    Button("保存") {
                        turnMetaStore.setGeminiOrigin(originDraft, for: threadID)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }

            Divider().overlay(DS.Palette.divider)

            VStack(alignment: .leading, spacing: 6) {
                SectionLabel(title: "EVENTS", trailing: "\(latest.recentEvents.items.count)")
                if latest.recentEvents.items.isEmpty {
                    Text("暂无事件")
                        .font(DS.Font.meta)
                        .foregroundStyle(DS.Palette.textTertiary)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 3) {
                            ForEach(latest.recentEvents.items) { event in
                                HStack(alignment: .firstTextBaseline, spacing: 8) {
                                    Text(RelativeTime.clock(TimestampParser.date(from: event.occurredAt)))
                                        .font(DS.Font.mono(9.5))
                                        .monospacedDigit()
                                        .foregroundStyle(DS.Palette.textTertiary)
                                        .frame(width: 56, alignment: .leading)
                                    Text(EventPresentation.title(for: event.kind))
                                        .font(DS.Font.meta)
                                        .foregroundStyle(DS.Palette.textPrimary)
                                    Spacer(minLength: 4)
                                    Text(event.eventRef)
                                        .font(DS.Font.mono(8.5))
                                        .foregroundStyle(DS.Palette.textTertiary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }
                    .frame(maxHeight: 150)
                }
            }
        }
        .padding(16)
        .frame(width: 440)
        .fixedSize(horizontal: false, vertical: true)
        .background(DS.Palette.surface)
    }

    private func copyToPasteboard(_ value: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(value, forType: .string)
    }
}

// MARK: - New chat pane

private struct NewPaneChatView: View {
    @ObservedObject var store: MonitorStore
    @ObservedObject var workspace: WorkspaceStore
    let onCreated: (String) -> Void
    let onOpen: (WorkspaceSidebarThread) -> Void

    var body: some View {
        let recent = Array(WorkspaceStore.sortedByActivity(workspace.sidebarThreads(store: store)).prefix(8))

        return VStack(spacing: 16) {
            Spacer(minLength: 24)

            VStack(spacing: 12) {
                VStack(spacing: 5) {
                    Text("New chat")
                        .interfaceFont(size: 20, weight: .semibold)
                        .foregroundStyle(DS.Palette.textPrimary)
                    Text("选择主机、项目与 CLI，然后描述任务")
                        .font(DS.Font.meta)
                        .foregroundStyle(DS.Palette.textSecondary)
                }
                TaskComposerCard(store: store, mode: .newTask, onTaskCreated: onCreated)
                    .frame(maxWidth: 580)
            }
            .frame(maxWidth: 580)
            .padding(.horizontal, 24)
            .frame(maxWidth: .infinity)

            if !recent.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    Text("最近会话")
                        .font(DS.Font.sectionLabel)
                        .foregroundStyle(DS.Palette.textSecondary)
                        .padding(.horizontal, 8)
                        .padding(.bottom, 2)
                    ForEach(recent) { thread in
                        NewChatRecentRow(thread: thread) { onOpen(thread) }
                    }
                }
                .frame(maxWidth: 580)
                .padding(.horizontal, 24)
            }

            Spacer(minLength: 24)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct NewChatRecentRow: View {
    let thread: WorkspaceSidebarThread
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Circle()
                    .fill(thread.status.color)
                    .frame(width: 6, height: 6)
                Text(thread.title)
                    .interfaceFont(size: 12)
                    .foregroundStyle(DS.Palette.textPrimary)
                    .lineLimit(1)
                Spacer(minLength: 8)
                Text(WorkspaceRelativeTime.short(since: thread.lastActivity))
                    .font(DS.Font.mono(9.5))
                    .monospacedDigit()
                    .foregroundStyle(DS.Palette.textTertiary)
            }
            .padding(.horizontal, 10)
            .frame(height: 30)
            .background(RoundedRectangle(cornerRadius: 6)
                .fill(hovering ? DS.Palette.hover : Color.clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .onHover { hovering = $0 }
        .help(thread.title)
    }
}
