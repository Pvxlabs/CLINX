import AppKit
import SwiftUI

/// Top-level single-canvas Shared Memory dashboard (Linear style).
///
/// Strict layout rules:
/// - Single canvas with zero internal third-column sidebar and zero redundant subtitles.
/// - Deterministic `VStack` inside `ScrollView` (never variable-height `LazyVStack`) per `794d20f`.
/// - Isolated `TimelineView` inside the mesh status capsule so relative timestamps tick without
///   forcing full list recomputation.
struct MemoryView: View {
    @ObservedObject var store: MonitorStore
    @ObservedObject var workspace: WorkspaceStore
    @EnvironmentObject private var dispatch: DispatchStore
    @ObservedObject private var memoryStore = MemoryStore.shared

    @State private var selectedScope: MemoryScope = .all
    @State private var bucketFilter: MemoryBucketFilter = .all
    @State private var last24hOnly = false
    @State private var nodeFilter: MemoryNodeFilter = .all
    @State private var searchText = ""
    @State private var showArchived = false
    @State private var showDeleted = false
    @State private var showPromptPreview = false

    @State private var draftProject: String = "global"
    @State private var draftBucket: MemoryBucket = .decisions
    @State private var draftText = ""
    @State private var customProjectName = ""
    @State private var isAddingCustomProject = false

    @State private var expandedEntryID: String?
    @State private var editingEntryID: String?
    @State private var editingDraft = ""
    @State private var copiedLabel: String?
    @State private var visibleLimit = 120

    @State private var meshPopoverPresented = false
    @State private var meshAnchorHover = false
    @State private var meshPopoverHover = false
    @State private var meshDismissTask: Task<Void, Never>?
    @State private var cmdNMonitor: Any?

    @FocusState private var searchFocused: Bool
    @FocusState private var composerFocused: Bool

    private var p620Alias: String {
        if let host = dispatch.hosts.first(where: {
            $0.alias.lowercased().contains("p620") || $0.hostname.lowercased().contains("p620")
        }) {
            return host.alias
        }
        return "p620"
    }

    private var projectOptionsForComposer: [String] {
        var set = Set(memoryStore.availableProjects)
        for task in store.allTasks {
            let raw = task.projectText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !raw.isEmpty && raw != "unassigned" {
                let name = (raw as NSString).lastPathComponent
                if !name.isEmpty && name.lowercased() != "global" {
                    set.insert(name)
                }
            }
        }
        return set.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    private var filteredEntries: [MemoryEntryItem] {
        let now = Date()
        let trimmedQuery = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        return memoryStore.entries.filter { entry in
            if entry.deleted {
                if !showDeleted { return false }
            } else if entry.isArchived {
                if !showArchived { return false }
            }

            switch selectedScope {
            case .all:
                break
            case .global:
                if entry.project != "global" { return false }
            case .project(let name):
                if entry.project != name { return false }
            }

            if let bucket = bucketFilter.bucket, entry.bucket != bucket {
                return false
            }

            if last24hOnly && !entry.isWithin24Hours(now: now) {
                return false
            }

            if nodeFilter != .all && entry.host.lowercased() != nodeFilter.rawValue {
                return false
            }

            if !trimmedQuery.isEmpty {
                let haystack = [
                    entry.text,
                    entry.project,
                    entry.host,
                    entry.bucket.rawValue,
                    entry.id,
                    entry.taskRef ?? ""
                ].joined(separator: " ").lowercased()
                if !haystack.contains(trimmedQuery) {
                    return false
                }
            }

            return true
        }
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            VStack(alignment: .leading, spacing: 0) {
                topBar
                Divider().overlay(DS.Palette.divider)
                secondaryToolbar
                Divider().overlay(DS.Palette.divider)

                if let error = memoryStore.errorMessage {
                    errorBanner(error)
                    Divider().overlay(DS.Palette.divider)
                }

                if showPromptPreview {
                    promptPreviewCanvas
                } else {
                    entriesCanvas
                }
            }

            if let undoEntry = memoryStore.pendingUndoEntry {
                undoToastBar(entry: undoEntry)
                    .padding(.horizontal, 24)
                    .padding(.bottom, 16)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(DS.Palette.surface)
        .onAppear {
            syncComposerScopeWithSelection()
            installCmdNMonitor()
            memoryStore.startPolling(sshAlias: p620Alias, scope: selectedScope, query: searchText)
        }
        .onDisappear {
            memoryStore.stopPolling()
            meshDismissTask?.cancel()
            removeCmdNMonitor()
        }
        .onReceive(NotificationCenter.default.publisher(for: .loopFocusMemorySearch)) { _ in
            showPromptPreview = false
            searchFocused = true
        }
        .onChange(of: selectedScope) {
            syncComposerScopeWithSelection()
            visibleLimit = 120
            memoryStore.refreshPromptPreview(scope: selectedScope, query: searchText)
        }
        .onChange(of: searchText) {
            visibleLimit = 120
            memoryStore.refreshPromptPreview(scope: selectedScope, query: searchText)
        }
    }

    // MARK: - Top Bar (Single Line)

    private var topBar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 7) {
                Image(systemName: "brain")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(DS.Palette.accent)
                Text("Memory")
                    .interfaceFont(size: 15, weight: .semibold)
                    .foregroundStyle(DS.Palette.textPrimary)
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    scopePill(.all, label: "All", count: memoryStore.totalActiveCount)
                    scopePill(.global, label: "Global", count: memoryStore.globalActiveCount)
                    ForEach(memoryStore.projectsWithActiveCounts, id: \.name) { item in
                        scopePill(.project(item.name), label: item.name, count: item.count)
                    }
                }
                .padding(.vertical, 2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 6) {
                if let copied = copiedLabel {
                    Text("已复制 \(copied)")
                        .font(DS.Font.mono(9.5))
                        .foregroundStyle(DS.Palette.success)
                }

                MemoryMeshStatusCapsule(
                    localNode: memoryStore.localNodeLabel,
                    isUsingLocalKernel: memoryStore.isUsingLocalKernel,
                    lastSyncDate: memoryStore.lastSyncDate,
                    allMountsHealthy: memoryStore.allMountsHealthy,
                    isPresented: $meshPopoverPresented,
                    onHoverChanged: handleAnchorHover,
                    onToggleTap: { meshPopoverPresented.toggle() }
                )
                .nativeFloatingPopover(isPresented: $meshPopoverPresented, preferredEdge: .minY) {
                    meshStatusPopover
                }
            }
        }
        .padding(.horizontal, 24)
        .frame(height: 46)
    }

    private func scopePill(_ scope: MemoryScope, label: String, count: Int) -> some View {
        let selected = selectedScope == scope
        return Button {
            selectedScope = scope
        } label: {
            HStack(spacing: 5) {
                Text(label)
                    .interfaceFont(size: 11.5, weight: selected ? .semibold : .regular)
                    .lineLimit(1)
                Text("\(count)")
                    .font(DS.Font.mono(9.5, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(selected ? DS.Palette.textSecondary : DS.Palette.textTertiary)
            }
            .foregroundStyle(selected ? DS.Palette.textPrimary : DS.Palette.textSecondary)
            .padding(.horizontal, 8)
            .frame(height: 24)
            .background(RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(selected ? DS.Palette.selection : Color.clear))
            .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous)
                .strokeBorder(selected ? DS.Palette.border : Color.clear, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .focusable(false)
    }

    // MARK: - Secondary Single-Line Toolbar

    private var secondaryToolbar: some View {
        HStack(spacing: 8) {
            // Bucket segmented control
            HStack(spacing: 2) {
                ForEach(MemoryBucketFilter.allCases) { filter in
                    let selected = bucketFilter == filter
                    Button {
                        bucketFilter = filter
                    } label: {
                        HStack(spacing: 4) {
                            if filter == .decisions {
                                Circle().fill(DS.Palette.accent).frame(width: 5, height: 5)
                            } else if filter == .research {
                                Circle().fill(DS.Palette.synthetic).frame(width: 5, height: 5)
                            }
                            Text(filter.title)
                                .font(DS.Font.meta)
                        }
                        .foregroundStyle(selected ? DS.Palette.textPrimary : DS.Palette.textSecondary)
                        .padding(.horizontal, 7)
                        .frame(height: 22)
                        .background(RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(selected ? DS.Palette.surface : Color.clear))
                    }
                    .buttonStyle(.plain)
                    .focusable(false)
                }
            }
            .padding(2)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(DS.Palette.surfaceSecondary))
            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(DS.Palette.border, lineWidth: 1))

            // 24h quick toggle
            Button {
                last24hOnly.toggle()
            } label: {
                Text("24h")
                    .font(DS.Font.mono(10, weight: last24hOnly ? .semibold : .medium))
                    .foregroundStyle(last24hOnly ? DS.Palette.accent : DS.Palette.textSecondary)
                    .padding(.horizontal, 8)
                    .frame(height: 24)
                    .background(RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(last24hOnly ? DS.Palette.accent.opacity(0.12) : DS.Palette.surfaceSecondary.opacity(0.6)))
                    .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .strokeBorder(last24hOnly ? DS.Palette.accent.opacity(0.4) : DS.Palette.border, lineWidth: 1))
            }
            .buttonStyle(.plain)
            .focusable(false)

            // Node filter pills
            HStack(spacing: 2) {
                ForEach(MemoryNodeFilter.allCases) { node in
                    let selected = nodeFilter == node
                    Button {
                        nodeFilter = node
                    } label: {
                        Text(node.title)
                            .font(DS.Font.mono(10, weight: selected ? .semibold : .regular))
                            .foregroundStyle(selected ? DS.Palette.textPrimary : DS.Palette.textSecondary)
                            .padding(.horizontal, 6)
                            .frame(height: 22)
                            .background(RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(selected ? DS.Palette.surface : Color.clear))
                    }
                    .buttonStyle(.plain)
                    .focusable(false)
                }
            }
            .padding(2)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(DS.Palette.surfaceSecondary))
            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(DS.Palette.border, lineWidth: 1))

            // Search field (⌘F)
            HStack(spacing: 5) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 10))
                    .foregroundStyle(DS.Palette.textTertiary)
                TextField("Search ⌘F", text: $searchText)
                    .textFieldStyle(.plain)
                    .font(DS.Font.meta)
                    .focused($searchFocused)
                if !searchText.isEmpty {
                    Button {
                        searchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 10))
                            .foregroundStyle(DS.Palette.textTertiary)
                    }
                    .buttonStyle(.plain)
                    .focusable(false)
                }
            }
            .padding(.horizontal, 8)
            .frame(minWidth: 130, idealWidth: 180, maxWidth: 220)
            .frame(height: 26)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(DS.Palette.surfaceSecondary))
            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(DS.Palette.border, lineWidth: 1))

            Spacer(minLength: 4)

            // Prompt budget progress bar
            promptBudgetIndicator

            // Prompt Preview toggle
            Button {
                showPromptPreview.toggle()
                if showPromptPreview {
                    memoryStore.refreshPromptPreview(scope: selectedScope, query: searchText)
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "doc.plaintext")
                        .font(.system(size: 10))
                    Text("Preview")
                        .font(DS.Font.metaEmphasis)
                }
                .foregroundStyle(showPromptPreview ? DS.Palette.accent : DS.Palette.textSecondary)
                .padding(.horizontal, 8)
                .frame(height: 26)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(showPromptPreview ? DS.Palette.accent.opacity(0.12) : DS.Palette.surfaceSecondary))
                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(showPromptPreview ? DS.Palette.accent.opacity(0.45) : DS.Palette.border, lineWidth: 1))
            }
            .buttonStyle(.plain)
            .focusable(false)
            .help("查看 Prompt 注入预览与预算截断")

            // Overflow menu: Archived / Deleted tombstones
            Menu {
                Toggle("显示 Archived 归档", isOn: $showArchived)
                Toggle("显示 Deleted 墓碑", isOn: $showDeleted)
                Divider()
                Button("在 Finder 中打开记忆目录") {
                    NSWorkspace.shared.activateFileViewerSelecting([memoryStore.memoryRootURL])
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle((showArchived || showDeleted) ? DS.Palette.accent : DS.Palette.textSecondary)
                    .frame(width: 26, height: 26)
                    .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill((showArchived || showDeleted) ? DS.Palette.accent.opacity(0.12) : DS.Palette.surfaceSecondary))
                    .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder((showArchived || showDeleted) ? DS.Palette.accent.opacity(0.4) : DS.Palette.border, lineWidth: 1))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("归档与已删除墓碑视图选项")
        }
        .padding(.horizontal, 24)
        .frame(height: 38)
    }

    private var promptBudgetIndicator: some View {
        let used = memoryStore.promptPreview?.usedChars ?? 0
        let maxChars = max(1, memoryStore.promptPreview?.maxChars ?? MemoryMarkdownCodec.defaultMaxPromptChars)
        let ratio = min(1.0, Double(used) / Double(maxChars))
        let truncated = memoryStore.promptPreview?.truncatedCount ?? 0
        let barColor: Color = truncated > 0 ? DS.Palette.error : (ratio >= 0.8 ? DS.Palette.warning : DS.Palette.accent)

        return HStack(spacing: 6) {
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(DS.Palette.border)
                    Capsule()
                        .fill(barColor)
                        .frame(width: max(used > 0 ? 3 : 0, geo.size.width * ratio))
                }
            }
            .frame(width: 48, height: 4)

            Text("\(formatCharsK(used)) / \(formatCharsK(maxChars)) chars")
                .font(DS.Font.mono(9.5, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(truncated > 0 ? DS.Palette.error : DS.Palette.textSecondary)
        }
        .help("Prompt 注入预算（\(used) / \(maxChars) chars，截断 \(truncated) 条）")
    }

    // MARK: - Main Canvas: Entries List + Quick-Add

    private var entriesCanvas: some View {
        let items = filteredEntries
        let visibleItems = Array(items.prefix(visibleLimit))

        return ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                inlineQuickAddBar

                if items.isEmpty {
                    emptyEntriesState
                } else {
                    VStack(spacing: 0) {
                        ForEach(visibleItems) { entry in
                            MemoryEntryRow(
                                entry: entry,
                                showScopeBadge: selectedScope == .all,
                                isExpanded: expandedEntryID == entry.id,
                                isEditing: editingEntryID == entry.id,
                                editingDraft: $editingDraft,
                                onToggleExpand: {
                                    expandedEntryID = (expandedEntryID == entry.id) ? nil : entry.id
                                },
                                onStartEdit: {
                                    editingEntryID = entry.id
                                    editingDraft = entry.text
                                },
                                onSaveEdit: {
                                    let textToSave = editingDraft
                                    Task {
                                        let ok = await memoryStore.editEntry(
                                            entry,
                                            newText: textToSave,
                                            sshAlias: p620Alias,
                                            activeScope: selectedScope,
                                            query: searchText
                                        )
                                        if ok { editingEntryID = nil }
                                    }
                                },
                                onCancelEdit: {
                                    editingEntryID = nil
                                },
                                onOpenTask: { taskRef in
                                    openTaskRef(taskRef)
                                },
                                onCopy: {
                                    copyValue(entry.text, label: entry.id)
                                },
                                onCopyPath: {
                                    copyValue(entry.localFilePath, label: "路径")
                                },
                                onRevealPath: {
                                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: entry.localFilePath)])
                                },
                                onDelete: {
                                    Task {
                                        await memoryStore.deleteEntry(
                                            entry,
                                            sshAlias: p620Alias,
                                            activeScope: selectedScope,
                                            query: searchText
                                        )
                                    }
                                },
                                onRestore: {
                                    Task {
                                        await memoryStore.restoreEntry(
                                            entry,
                                            sshAlias: p620Alias,
                                            activeScope: selectedScope,
                                            query: searchText
                                        )
                                    }
                                }
                            )
                            if entry.id != visibleItems.last?.id {
                                Divider().overlay(DS.Palette.divider.opacity(0.7))
                            }
                        }
                    }
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(DS.Palette.surface))
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(DS.Palette.border, lineWidth: 1))
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

                    if items.count > visibleItems.count {
                        Button("加载更多（剩余 \(items.count - visibleItems.count) 条）") {
                            visibleLimit += 120
                        }
                        .buttonStyle(.plain)
                        .font(DS.Font.metaEmphasis)
                        .foregroundStyle(DS.Palette.accent)
                        .padding(.top, 2)
                    }
                }
            }
            .padding(.horizontal, 24)
            .padding(.top, 14)
            .padding(.bottom, memoryStore.pendingUndoEntry != nil ? 64 : 28)
        }
    }

    private var inlineQuickAddBar: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Menu {
                    Button("Global") {
                        isAddingCustomProject = false
                        draftProject = "global"
                    }
                    if !projectOptionsForComposer.isEmpty {
                        Divider()
                        ForEach(projectOptionsForComposer, id: \.self) { proj in
                            Button(proj) {
                                isAddingCustomProject = false
                                draftProject = proj
                            }
                        }
                    }
                    Divider()
                    Button("新项目…") {
                        isAddingCustomProject = true
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(isAddingCustomProject ? "新项目" : (draftProject == "global" ? "Global" : draftProject))
                            .font(DS.Font.mono(10.5, weight: .medium))
                            .lineLimit(1)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 8, weight: .semibold))
                    }
                    .foregroundStyle(DS.Palette.textPrimary)
                    .padding(.horizontal, 8)
                    .frame(height: 24)
                    .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(DS.Palette.surfaceSecondary))
                    .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(DS.Palette.border, lineWidth: 1))
                }
                .menuStyle(.borderlessButton)
                .fixedSize()

                HStack(spacing: 2) {
                    ForEach(MemoryBucket.allCases) { b in
                        let selected = draftBucket == b
                        let dotColor = b == .decisions ? DS.Palette.accent : DS.Palette.synthetic
                        Button {
                            draftBucket = b
                        } label: {
                            HStack(spacing: 4) {
                                Circle().fill(dotColor).frame(width: 5.5, height: 5.5)
                                Text(b.title).font(DS.Font.meta)
                            }
                            .foregroundStyle(selected ? DS.Palette.textPrimary : DS.Palette.textSecondary)
                            .padding(.horizontal, 7)
                            .frame(height: 22)
                            .background(RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(selected ? DS.Palette.surface : Color.clear))
                        }
                        .buttonStyle(.plain)
                        .focusable(false)
                    }
                }
                .padding(2)
                .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(DS.Palette.surfaceSecondary))
                .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(DS.Palette.border, lineWidth: 1))

                TextField("写入一条跨节点决策或研究结论…（⌘N 聚焦 · ⌘↵ 落盘并同步）", text: $draftText)
                    .textFieldStyle(.plain)
                    .font(DS.Font.body)
                    .foregroundStyle(DS.Palette.textPrimary)
                    .focused($composerFocused)

                let canSubmit = !draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !memoryStore.isMutating
                Button {
                    submitQuickAdd()
                } label: {
                    HStack(spacing: 4) {
                        if memoryStore.isMutating {
                            ProgressView().controlSize(.mini).scaleEffect(0.7)
                        } else {
                            Text("⌘↵")
                                .font(DS.Font.mono(9.5, weight: .semibold))
                        }
                    }
                    .foregroundStyle(canSubmit ? DS.Palette.accent : DS.Palette.textTertiary)
                    .padding(.horizontal, 8)
                    .frame(height: 24)
                    .background(RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(canSubmit ? DS.Palette.accent.opacity(0.12) : DS.Palette.surfaceSecondary))
                    .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .strokeBorder(canSubmit ? DS.Palette.accent.opacity(0.4) : DS.Palette.border, lineWidth: 1))
                }
                .buttonStyle(.plain)
                .disabled(!canSubmit)
                .keyboardShortcut(.return, modifiers: .command)
            }

            if isAddingCustomProject {
                HStack(spacing: 8) {
                    Text("Project")
                        .font(DS.Font.mono(9.5, weight: .semibold))
                        .foregroundStyle(DS.Palette.textTertiary)
                    TextField("输入项目目录名（如 loop / tradox / orion-hft）", text: $customProjectName)
                        .textFieldStyle(.plain)
                        .font(DS.Font.mono(11))
                        .foregroundStyle(DS.Palette.textPrimary)
                }
                .padding(.horizontal, 8)
                .frame(height: 26)
                .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(DS.Palette.surfaceSecondary))
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(DS.Palette.surfaceSecondary.opacity(0.45)))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(DS.Palette.border, lineWidth: 1))
    }

    private var emptyEntriesState: some View {
        VStack(spacing: 8) {
            Image(systemName: "tray")
                .font(.system(size: 18))
                .foregroundStyle(DS.Palette.textTertiary)
            Text("当前筛选条件下暂无记忆条目")
                .font(DS.Font.meta)
                .foregroundStyle(DS.Palette.textSecondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 44)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(DS.Palette.surfaceSecondary.opacity(0.3)))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(DS.Palette.border, lineWidth: 1))
    }

    // MARK: - Prompt Preview Canvas

    private var promptPreviewCanvas: some View {
        let preview = memoryStore.promptPreview
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Text("PROMPT INJECTION PREVIEW")
                    .font(DS.Font.mono(9.5, weight: .semibold))
                    .tracking(0.8)
                    .foregroundStyle(DS.Palette.textTertiary)

                Text(selectedScope.title)
                    .font(DS.Font.mono(10, weight: .medium))
                    .foregroundStyle(DS.Palette.textSecondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(RoundedRectangle(cornerRadius: 4).fill(DS.Palette.surfaceSecondary))

                if let preview {
                    Text("\(preview.usedChars) / \(preview.maxChars) chars · \(preview.includedIDs.count)/\(preview.activeCount) 条注入")
                        .font(DS.Font.mono(10))
                        .monospacedDigit()
                        .foregroundStyle(DS.Palette.textSecondary)

                    if preview.truncatedCount > 0 {
                        Text("已截断 \(preview.truncatedCount) 条")
                            .font(DS.Font.mono(9.5, weight: .semibold))
                            .foregroundStyle(DS.Palette.warning)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(RoundedRectangle(cornerRadius: 4).fill(DS.Palette.warning.opacity(0.14)))
                    }
                }

                Spacer(minLength: 0)

                if let rendered = preview?.renderedText, !rendered.isEmpty {
                    headerActionButton(title: "复制", icon: "doc.on.doc") {
                        copyValue(rendered, label: "Prompt")
                    }
                }

                headerActionButton(
                    title: "刷新",
                    icon: "arrow.clockwise"
                ) {
                    memoryStore.reloadFromDisk(scope: selectedScope, query: searchText)
                }
            }

            ScrollView {
                let text = preview?.renderedText.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                Text(text.isEmpty ? "（当前作用域无可注入的活跃记忆）" : text)
                    .font(DS.Font.mono(11.5))
                    .foregroundStyle(text.isEmpty ? DS.Palette.textTertiary : DS.Palette.textPrimary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(DS.Palette.surfaceSecondary.opacity(0.45)))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(DS.Palette.border, lineWidth: 1))
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    // MARK: - Mesh Status Popover

    private var meshStatusPopover: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 6) {
                Text("MESH SYNC")
                    .font(DS.Font.mono(9, weight: .semibold))
                    .tracking(0.6)
                    .foregroundStyle(DS.Palette.textTertiary)
                Text(memoryStore.isUsingLocalKernel ? "Local" : "SSH Relay")
                    .font(DS.Font.mono(9, weight: .medium))
                    .foregroundStyle(DS.Palette.textSecondary)
                Spacer(minLength: 0)
                Button {
                    Task {
                        await memoryStore.syncNow(sshAlias: p620Alias, scope: selectedScope, query: searchText)
                    }
                } label: {
                    HStack(spacing: 4) {
                        if memoryStore.isSyncing {
                            ProgressView().controlSize(.mini).scaleEffect(0.65)
                        } else {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 8.5, weight: .semibold))
                        }
                        Text("立即同步")
                            .font(DS.Font.mono(9.5, weight: .semibold))
                    }
                    .foregroundStyle(DS.Palette.accent)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(RoundedRectangle(cornerRadius: 4).fill(DS.Palette.accent.opacity(0.14)))
                }
                .buttonStyle(.plain)
                .focusable(false)
                .disabled(memoryStore.isSyncing)
            }

            VStack(alignment: .leading, spacing: 6) {
                ForEach(memoryStore.meshNodeStatuses) { status in
                    HStack(spacing: 8) {
                        Circle()
                            .fill(status.entryCount > 0 || status.isLocal || status.isHub ? DS.Palette.success : DS.Palette.textTertiary)
                            .frame(width: 6, height: 6)
                        Text(status.node)
                            .font(DS.Font.mono(11, weight: .semibold))
                            .foregroundStyle(DS.Palette.textPrimary)
                        if status.isHub {
                            Text("HUB")
                                .font(DS.Font.mono(8.5, weight: .semibold))
                                .foregroundStyle(DS.Palette.accent)
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1)
                                .background(RoundedRectangle(cornerRadius: 3).fill(DS.Palette.accent.opacity(0.12)))
                        }
                        if status.isLocal {
                            Text("本机")
                                .font(DS.Font.mono(8.5, weight: .medium))
                                .foregroundStyle(DS.Palette.textSecondary)
                        }
                        Spacer(minLength: 12)
                        Text("\(status.entryCount) 条")
                            .font(DS.Font.mono(10))
                            .monospacedDigit()
                            .foregroundStyle(DS.Palette.textSecondary)
                        Text(WorkspaceRelativeTime.short(since: status.lastActivityDate))
                            .font(DS.Font.mono(9.5))
                            .monospacedDigit()
                            .foregroundStyle(DS.Palette.textTertiary)
                            .frame(width: 28, alignment: .trailing)
                    }
                }
            }

            Divider().overlay(DS.Palette.divider)

            HStack(spacing: 6) {
                Text("INSTRUCTION MOUNTS")
                    .font(DS.Font.mono(9, weight: .semibold))
                    .tracking(0.6)
                    .foregroundStyle(DS.Palette.textTertiary)
                Spacer(minLength: 0)
                if !memoryStore.allMountsHealthy {
                    Button("一键修复") {
                        memoryStore.repairInstructionMounts()
                    }
                    .buttonStyle(.plain)
                    .font(DS.Font.mono(9.5, weight: .semibold))
                    .foregroundStyle(DS.Palette.accent)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(RoundedRectangle(cornerRadius: 4).fill(DS.Palette.accent.opacity(0.14)))
                }
            }

            VStack(alignment: .leading, spacing: 5) {
                ForEach(memoryStore.mountItems) { mount in
                    HStack(spacing: 8) {
                        Circle()
                            .fill(mount.state == .mounted ? DS.Palette.success : DS.Palette.warning)
                            .frame(width: 6, height: 6)
                        Text("~/\(mount.filename)")
                            .font(DS.Font.mono(10.5, weight: .medium))
                            .foregroundStyle(DS.Palette.textPrimary)
                        Spacer(minLength: 8)
                        Text(mount.state.label)
                            .font(DS.Font.mono(9.5, weight: .medium))
                            .foregroundStyle(mount.state == .mounted ? DS.Palette.success : DS.Palette.warning)
                    }
                }
            }
        }
        .padding(12)
        .frame(width: 268)
        .onHover { inside in
            meshPopoverHover = inside
            updateMeshPopoverHoverState()
        }
    }

    // MARK: - Helpers

    private func errorBanner(_ message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 11))
                .foregroundStyle(DS.Palette.warning)
            Text(message)
                .font(DS.Font.meta)
                .foregroundStyle(DS.Palette.textSecondary)
                .lineLimit(2)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 6)
        .background(DS.Palette.warning.opacity(0.08))
    }

    private func undoToastBar(entry: MemoryEntryItem) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "trash")
                .font(.system(size: 11))
                .foregroundStyle(DS.Palette.textSecondary)
            Text("已删除：\(entry.text)")
                .font(DS.Font.meta)
                .foregroundStyle(DS.Palette.textPrimary)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 8)
            Button("Undo") {
                Task {
                    await memoryStore.restoreEntry(
                        entry,
                        sshAlias: p620Alias,
                        activeScope: selectedScope,
                        query: searchText
                    )
                }
            }
            .buttonStyle(.plain)
            .font(DS.Font.metaEmphasis)
            .foregroundStyle(DS.Palette.accent)

            Button {
                memoryStore.dismissUndoBanner()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(DS.Palette.textTertiary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .frame(height: 34)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(DS.Palette.surfaceSecondary))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(DS.Palette.border, lineWidth: 1))
        .shadow(color: Color.black.opacity(0.14), radius: 10, y: 3)
    }

    private func headerActionButton(
        title: String,
        icon: String,
        spinning: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if spinning {
                    ProgressView().controlSize(.mini).scaleEffect(0.7)
                } else {
                    Image(systemName: icon)
                        .font(.system(size: 10.5, weight: .medium))
                }
                Text(title)
                    .font(DS.Font.metaEmphasis)
            }
            .foregroundStyle(DS.Palette.textSecondary)
            .padding(.horizontal, 9)
            .frame(height: 26)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(DS.Palette.surfaceSecondary))
            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(DS.Palette.border, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .focusable(false)
    }

    private func submitQuickAdd() {
        let targetProject: String? = {
            if isAddingCustomProject {
                let custom = customProjectName.trimmingCharacters(in: .whitespacesAndNewlines)
                return custom.isEmpty ? nil : custom
            }
            return draftProject == "global" ? nil : draftProject
        }()

        let textToWrite = draftText
        Task {
            let ok = await memoryStore.writeEntry(
                project: targetProject,
                bucket: draftBucket,
                text: textToWrite,
                sshAlias: p620Alias,
                activeScope: selectedScope,
                query: searchText
            )
            if ok {
                draftText = ""
                if isAddingCustomProject, let targetProject {
                    isAddingCustomProject = false
                    customProjectName = ""
                    draftProject = targetProject
                }
            }
        }
    }

    private func syncComposerScopeWithSelection() {
        isAddingCustomProject = false
        switch selectedScope {
        case .all, .global:
            draftProject = "global"
        case .project(let name):
            draftProject = name
        }
    }

    private func openTaskRef(_ taskRef: String) {
        if let task = store.allTasks.first(where: { $0.taskRef == taskRef }) {
            workspace.open(task: task, store: store, placement: .currentPane)
        } else {
            store.beginSelection(taskRef)
        }
    }

    private func copyValue(_ value: String, label: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(value, forType: .string)
        copiedLabel = label
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
            if copiedLabel == label { copiedLabel = nil }
        }
    }

    private func handleAnchorHover(_ inside: Bool) {
        meshAnchorHover = inside
        if inside {
            meshDismissTask?.cancel()
            meshPopoverPresented = true
        } else {
            updateMeshPopoverHoverState()
        }
    }

    private func updateMeshPopoverHoverState() {
        meshDismissTask?.cancel()
        guard !meshAnchorHover && !meshPopoverHover else { return }
        meshDismissTask = Task {
            try? await Task.sleep(nanoseconds: 220_000_000)
            guard !Task.isCancelled else { return }
            if !meshAnchorHover && !meshPopoverHover {
                meshPopoverPresented = false
            }
        }
    }

    private func focusComposer() {
        showPromptPreview = false
        DispatchQueue.main.async {
            composerFocused = true
        }
    }

    private func installCmdNMonitor() {
        guard cmdNMonitor == nil else { return }
        cmdNMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            guard flags == .command,
                  event.charactersIgnoringModifiers?.lowercased() == "n",
                  !workspace.isSettingsMode,
                  workspace.isFocusedPaneMemory else {
                return event
            }
            focusComposer()
            return nil
        }
    }

    private func removeCmdNMonitor() {
        if let monitor = cmdNMonitor {
            NSEvent.removeMonitor(monitor)
            cmdNMonitor = nil
        }
    }

    private func formatCharsK(_ count: Int) -> String {
        if count >= 1000 {
            return String(format: "%.1fk", Double(count) / 1000.0)
        }
        return "\(count)"
    }
}

// MARK: - Isolated Mesh Status Capsule

private struct MemoryMeshStatusCapsule: View {
    let localNode: String
    let isUsingLocalKernel: Bool
    let lastSyncDate: Date?
    let allMountsHealthy: Bool
    @Binding var isPresented: Bool
    let onHoverChanged: (Bool) -> Void
    let onToggleTap: () -> Void

    var body: some View {
        SwiftUI.TimelineView(.periodic(from: .now, by: 5)) { context in
            let elapsed = lastSyncDate.map { WorkspaceRelativeTime.short(since: $0, now: context.date) } ?? "—"
            let route = localNode == "p620" ? "p620 hub" : "\(localNode)→p620"
            let dotColor: Color = {
                if !allMountsHealthy { return DS.Palette.warning }
                return lastSyncDate == nil ? DS.Palette.textTertiary : DS.Palette.success
            }()

            Button(action: onToggleTap) {
                HStack(spacing: 5) {
                    Circle()
                        .fill(dotColor)
                        .frame(width: 6, height: 6)
                    Text("\(route) · \(elapsed)")
                        .font(DS.Font.mono(10, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(DS.Palette.textSecondary)
                }
                .padding(.horizontal, 9)
                .frame(height: 26)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(DS.Palette.surfaceSecondary))
                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(DS.Palette.border, lineWidth: 1))
            }
            .buttonStyle(.plain)
            .focusable(false)
            .onHover(perform: onHoverChanged)
            .help(isUsingLocalKernel ? "三端同步状态与本机指令挂载" : "Air 轻量 SSH 模式 · 经 P620 Hub 同步")
        }
    }
}

// MARK: - Flat Memory Entry Row

private struct MemoryEntryRow: View {
    let entry: MemoryEntryItem
    let showScopeBadge: Bool
    let isExpanded: Bool
    let isEditing: Bool
    @Binding var editingDraft: String

    let onToggleExpand: () -> Void
    let onStartEdit: () -> Void
    let onSaveEdit: () -> Void
    let onCancelEdit: () -> Void
    let onOpenTask: (String) -> Void
    let onCopy: () -> Void
    let onCopyPath: () -> Void
    let onRevealPath: () -> Void
    let onDelete: () -> Void
    let onRestore: () -> Void

    @State private var hovering = false

    private var barColor: Color {
        if entry.deleted { return DS.Palette.textTertiary }
        return entry.bucket == .decisions ? DS.Palette.accent : DS.Palette.synthetic
    }

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            Rectangle()
                .fill(barColor)
                .frame(width: 2.5)

            VStack(alignment: .leading, spacing: 6) {
                if isEditing {
                    HStack(spacing: 8) {
                        TextField("编辑记忆内容…", text: $editingDraft)
                            .textFieldStyle(.plain)
                            .font(DS.Font.body)
                            .foregroundStyle(DS.Palette.textPrimary)
                        Button("保存", action: onSaveEdit)
                            .buttonStyle(.plain)
                            .font(DS.Font.metaEmphasis)
                            .foregroundStyle(DS.Palette.accent)
                            .keyboardShortcut(.return, modifiers: .command)
                        Button("取消", action: onCancelEdit)
                            .buttonStyle(.plain)
                            .font(DS.Font.meta)
                            .foregroundStyle(DS.Palette.textSecondary)
                            .keyboardShortcut(.cancelAction)
                    }
                    .padding(.vertical, 2)
                } else {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(entry.text.isEmpty ? "（已删除条目）" : entry.text)
                            .font(DS.Font.body)
                            .foregroundStyle(entry.deleted ? DS.Palette.textTertiary : DS.Palette.textPrimary)
                            .strikethrough(entry.deleted)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)

                        if hovering {
                            hoverActionStrip
                        } else {
                            quietTrailingMetadata
                        }
                    }
                }

                if isExpanded {
                    expandedMetadataStrip
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
        }
        .background(hovering ? DS.Palette.hover : Color.clear)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture {
            guard !isEditing else { return }
            onToggleExpand()
        }
    }

    private var quietTrailingMetadata: some View {
        HStack(spacing: 6) {
            if entry.deleted {
                tagPill("DELETED", color: DS.Palette.error)
            } else if entry.isArchived {
                tagPill("ARCHIVED", color: DS.Palette.textTertiary)
            }
            if showScopeBadge {
                Text(entry.scopeLabel)
                    .font(DS.Font.mono(9.5, weight: .medium))
                    .foregroundStyle(DS.Palette.textSecondary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(RoundedRectangle(cornerRadius: 4).fill(DS.Palette.surfaceSecondary))
            }
            Text(entry.host)
                .font(DS.Font.mono(9.5))
                .foregroundStyle(DS.Palette.textTertiary)
            Text(entry.shortDay)
                .font(DS.Font.mono(9.5))
                .monospacedDigit()
                .foregroundStyle(DS.Palette.textTertiary)
        }
        .fixedSize()
    }

    private var hoverActionStrip: some View {
        HStack(spacing: 6) {
            if entry.deleted {
                rowActionButton(title: "Restore", icon: "arrow.uturn.backward", tint: DS.Palette.success, action: onRestore)
                rowActionButton(title: "Copy", icon: "doc.on.doc", tint: DS.Palette.textSecondary, action: onCopy)
            } else {
                rowActionButton(title: "Edit", icon: "pencil", tint: DS.Palette.textSecondary, action: onStartEdit)
                if let taskRef = entry.taskRef {
                    rowActionButton(title: "Task", icon: "arrow.up.right.square", tint: DS.Palette.accent) {
                        onOpenTask(taskRef)
                    }
                }
                rowActionButton(title: "Copy", icon: "doc.on.doc", tint: DS.Palette.textSecondary, action: onCopy)
                rowActionButton(title: "Delete", icon: "trash", tint: DS.Palette.error, action: onDelete)
            }
        }
        .fixedSize()
    }

    private var expandedMetadataStrip: some View {
        HStack(spacing: 10) {
            Text("id: \(entry.id)")
                .font(DS.Font.mono(9.5))
                .foregroundStyle(DS.Palette.textTertiary)

            if let taskRef = entry.taskRef {
                Button {
                    onOpenTask(taskRef)
                } label: {
                    Text("task: \(taskRef)")
                        .font(DS.Font.mono(9.5, weight: .medium))
                        .foregroundStyle(DS.Palette.accent)
                }
                .buttonStyle(.plain)
                .focusable(false)
            }

            Button {
                onRevealPath()
            } label: {
                Text(entry.relativePath)
                    .font(DS.Font.mono(9.5))
                    .foregroundStyle(DS.Palette.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .buttonStyle(.plain)
            .focusable(false)
            .help(entry.localFilePath)

            Spacer(minLength: 0)

            Button("复制路径", action: onCopyPath)
                .buttonStyle(.plain)
                .font(DS.Font.mono(9.5))
                .foregroundStyle(DS.Palette.textSecondary)
                .focusable(false)
        }
        .padding(.top, 2)
    }

    private func rowActionButton(
        title: String,
        icon: String,
        tint: Color,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 3) {
                Image(systemName: icon)
                    .font(.system(size: 9.5, weight: .medium))
                Text(title)
                    .font(DS.Font.mono(9.5, weight: .medium))
            }
            .foregroundStyle(tint)
            .padding(.horizontal, 6)
            .frame(height: 20)
            .background(RoundedRectangle(cornerRadius: 4).fill(DS.Palette.surfaceSecondary))
            .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(DS.Palette.border, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .focusable(false)
    }

    private func tagPill(_ text: String, color: Color) -> some View {
        Text(text)
            .font(DS.Font.mono(8.5, weight: .semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(RoundedRectangle(cornerRadius: 4).fill(color.opacity(0.12)))
    }
}
