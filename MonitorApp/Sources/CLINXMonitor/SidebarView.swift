import AppKit
import SwiftUI

/// The single merged Linear-style sidebar.
///
/// Layout rules for this column:
/// - deterministic `VStack` (not lazy) so a row never gets re-hosted across groups;
/// - every `ForEach` identity carries its group prefix, because the same conversation can
///   legitimately appear under Running, Recent and Workspace at the same time;
/// - fixed row geometry (28pt, 16pt icon slot, fixed paddings) with selection expressed
///   only as a background fill — no font-weight or trailing-label changes;
/// - all disclosures and selection changes run in a no-animation transaction.
struct SidebarView: View {
    @ObservedObject var store: MonitorStore
    @ObservedObject var workspace: WorkspaceStore

    @FocusState private var searchFocused: Bool

    init(store: MonitorStore, workspace: WorkspaceStore) {
        _store = ObservedObject(wrappedValue: store)
        _workspace = ObservedObject(wrappedValue: workspace)
    }

    var body: some View {
        let all = workspace.sidebarThreads(store: store).filter(matchesSearch)
        let running = WorkspaceStore.sortedByActivity(all.filter(\.isRunning))
        let recent = WorkspaceStore.sortedByActivity(all.filter { !$0.isRunning })
        let groups = workspace.projectGroups(from: all)
        let visibleRecent = Array(recent.prefix(workspace.recentLimit))

        let runningRows = running.map { SidebarRow(id: "running::\($0.id)", thread: $0) }
        let recentRows = visibleRecent.map { SidebarRow(id: "recent::\($0.id)", thread: $0) }
        let projectSections = groups.map {
            SidebarProjectSection(id: "project-header::\($0.id)", project: $0)
        }
        let focusedIdentity = workspace.focusedThreadIdentity(store: store)

        return VStack(spacing: 0) {
            header
            if workspace.searchVisible {
                searchBar
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    newChatRow
                        .id("nav::new-chat")

                    if !runningRows.isEmpty {
                        groupGap
                        runningSection(runningRows, focusedIdentity: focusedIdentity)
                            .id("section::running")
                    }

                    if !recent.isEmpty {
                        groupGap
                        recentSection(count: recent.count,
                                      rows: recentRows,
                                      focusedIdentity: focusedIdentity)
                            .id("section::recent")
                    }

                    if !projectSections.isEmpty {
                        groupGap
                        workspaceSection(projectSections, focusedIdentity: focusedIdentity)
                            .id("section::workspace")
                    }
                }
                .padding(.horizontal, 6)
                .padding(.top, 6)
                .padding(.bottom, 16)
            }
            .focusEffectDisabledIfAvailable()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(DS.Palette.canvas)
        .captureGeometry("sidebar")
        .onChange(of: workspace.searchVisible) { visible in
            if !visible { searchFocused = false }
        }
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 2) {
            nodeMenu
            Spacer(minLength: 4)
            searchButton
            newChatButton
        }
        .padding(.horizontal, 8)
        .frame(height: DS.Metric.sidebarHeaderHeight)
    }

    private var nodeMenu: some View {
        Menu {
            Button {
                Task { await store.refresh() }
            } label: {
                Label("刷新节点状态", systemImage: "arrow.clockwise")
            }
            Divider()
            Button {
                openSettings(tab: "Devices")
            } label: {
                Label("设备与连接设置…", systemImage: "desktopcomputer")
            }
            Button {
                openSettings(tab: "SSH")
            } label: {
                Label("SSH 主机设置…", systemImage: "terminal")
            }
            if store.linkedDeviceID != nil {
                Divider()
                Button("断开已配对设备", role: .destructive) {
                    store.disconnectPairedDevice()
                }
            }
        } label: {
            HStack(spacing: 6) {
                Circle()
                    .fill(store.runtimeStatus.color)
                    .frame(width: 7, height: 7)
                Text(nodeName)
                    .interfaceFont(size: 12, weight: .semibold)
                    .foregroundStyle(DS.Palette.textPrimary)
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(DS.Palette.textTertiary)
            }
            .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("节点状态与连接设置")
    }

    private var nodeName: String {
        let name = store.linkedDeviceName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return "CLINX · \(name.isEmpty ? "P620" : name)"
    }

    private var searchButton: some View {
        Button(action: toggleSearch) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(workspace.searchVisible ? DS.Palette.textPrimary : DS.Palette.textSecondary)
                .frame(width: 24, height: 24)
                .background(RoundedRectangle(cornerRadius: 6)
                    .fill(workspace.searchVisible ? DS.Palette.hover : Color.clear))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .keyboardShortcut("f", modifiers: .command)
        .help("搜索会话  ⌘F")
        .accessibilityLabel("搜索会话")
    }

    private var newChatButton: some View {
        Button {
            let flags = NSEvent.modifierFlags
            withoutAnimation {
                workspace.openNewChat(placement: flags.contains(.option) ? .rightSplit : .currentPane)
            }
        } label: {
            Image(systemName: "square.and.pencil")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(DS.Palette.textSecondary)
                .frame(width: 24, height: 24)
                .background(Circle().strokeBorder(DS.Palette.border, lineWidth: 1))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .help("新建对话（Option + 点击：在右侧分屏打开）")
        .accessibilityLabel("新建对话")
    }

    private var searchBar: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 10.5))
                .foregroundStyle(DS.Palette.textTertiary)
            TextField("搜索会话…", text: $workspace.searchText)
                .textFieldStyle(.plain)
                .font(DS.Font.meta)
                .focused($searchFocused)
            if !workspace.searchText.isEmpty {
                Button {
                    workspace.searchText = ""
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
        .frame(height: DS.Metric.sidebarRowHeight)
        .background(RoundedRectangle(cornerRadius: 6).fill(DS.Palette.surfaceSecondary))
        .padding(.horizontal, 8)
        .padding(.bottom, 6)
    }

    private func toggleSearch() {
        withoutAnimation {
            workspace.searchVisible.toggle()
        }
        if workspace.searchVisible {
            DispatchQueue.main.async { searchFocused = true }
        } else {
            workspace.searchText = ""
            searchFocused = false
        }
    }

    private func openSettings(tab: String?) {
        if let tab {
            UserDefaults.standard.set(tab, forKey: "monitor.settingsTab")
        }
        SettingsOpener.open()
        if tab == "SSH" {
            NotificationCenter.default.post(name: .clinxOpenSSHSettings, object: nil)
        }
    }

    // MARK: - Quick entry

    private var newChatRow: some View {
        SidebarNavRow(
            system: "square.and.pencil",
            title: "New chat",
            selected: workspace.isFocusedPaneNewChat
        ) {
            let flags = NSEvent.modifierFlags
            withoutAnimation {
                workspace.openNewChat(placement: flags.contains(.option) ? .rightSplit : .currentPane)
            }
        }
    }

    private var groupGap: some View {
        Color.clear.frame(height: 14)
    }

    // MARK: - Running

    private func runningSection(_ rows: [SidebarRow],
                                focusedIdentity: String?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Running")
                .font(DS.Font.sectionLabel)
                .foregroundStyle(DS.Palette.textTertiary)
                .padding(.horizontal, 8)
                .frame(height: 24, alignment: .leading)

            ForEach(rows) { row in
                threadRow(row.thread, indent: 8, focusedIdentity: focusedIdentity)
            }
        }
    }

    // MARK: - Recent

    private func recentSection(count: Int,
                               rows: [SidebarRow],
                               focusedIdentity: String?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            disclosureHeader("Recent", collapsed: workspace.recentCollapsed) {
                withoutAnimation { workspace.toggleRecent() }
            }

            if !workspace.recentCollapsed {
                ForEach(rows) { row in
                    threadRow(row.thread, indent: 8, focusedIdentity: focusedIdentity)
                }
                if count > rows.count {
                    Button("Load more") {
                        withoutAnimation { workspace.loadMoreRecent() }
                    }
                    .buttonStyle(.plain)
                    .font(DS.Font.micro)
                    .foregroundStyle(DS.Palette.accent)
                    .padding(.leading, 24)
                    .frame(height: 24)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .help("显示更多最近会话")
                }
            }
        }
    }

    // MARK: - Workspace projects

    private func workspaceSection(_ sections: [SidebarProjectSection],
                                  focusedIdentity: String?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            disclosureHeader("Workspace", collapsed: workspace.workspaceCollapsed) {
                withoutAnimation { workspace.toggleWorkspace() }
            }

            if !workspace.workspaceCollapsed {
                ForEach(sections) { section in
                    SidebarProjectRow(
                        project: section.project,
                        expanded: workspace.isProjectExpanded(section.project.id)
                    ) {
                        withoutAnimation { workspace.toggleProject(section.project.id) }
                    }

                    if workspace.isProjectExpanded(section.project.id) {
                        ForEach(section.project.threads.map {
                            SidebarRow(id: "project::\(section.project.id)::\($0.id)", thread: $0)
                        }) { row in
                            threadRow(row.thread, indent: 16, focusedIdentity: focusedIdentity)
                        }
                    }
                }
            }
        }
    }

    // MARK: - Shared rows

    private func disclosureHeader(_ title: String,
                                  collapsed: Bool,
                                  action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 2) {
                Text(title)
                    .font(DS.Font.sectionLabel)
                    .foregroundStyle(DS.Palette.textTertiary)
                Image(systemName: collapsed ? "chevron.right" : "chevron.down")
                    .font(.system(size: 7, weight: .semibold))
                    .foregroundStyle(DS.Palette.textTertiary)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .frame(height: 24)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
    }

    private func threadRow(_ thread: WorkspaceSidebarThread,
                           indent: CGFloat,
                           focusedIdentity: String?) -> some View {
        SidebarThreadRow(
            thread: thread,
            indent: indent,
            selected: focusedIdentity == thread.id,
            onOpen: { open(thread) },
            onOpenPane: {
                withoutAnimation {
                    workspace.open(task: thread.task, store: store, placement: .currentPane)
                }
            },
            onOpenRight: {
                withoutAnimation {
                    workspace.open(task: thread.task, store: store, placement: .rightSplit)
                }
            },
            onOpenTab: {
                withoutAnimation {
                    workspace.open(task: thread.task, store: store, placement: .newTab)
                }
            },
            onArchive: {
                withoutAnimation { store.archiveLocally(thread.task) }
            }
        )
    }

    // MARK: - Routing

    private func open(_ thread: WorkspaceSidebarThread) {
        let flags = NSEvent.modifierFlags
        withoutAnimation {
            if flags.contains(.command) {
                workspace.open(task: thread.task, store: store, placement: .newTab)
            } else if flags.contains(.option) {
                workspace.open(task: thread.task, store: store, placement: .rightSplit)
            } else {
                workspace.open(task: thread.task, store: store, placement: .currentPane)
            }
        }
    }

    /// Sidebar interactions must not interpolate row positions. Even if an ambient
    /// animation exists, this transaction forces an immediate, drift-free switch.
    private func withoutAnimation(_ action: () -> Void) {
        var transaction = Transaction()
        transaction.animation = nil
        withTransaction(transaction) { action() }
    }

    private func matchesSearch(_ thread: WorkspaceSidebarThread) -> Bool {
        let query = workspace.searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return true }
        let haystack = [thread.title, thread.task.taskRef, thread.project, thread.task.hostText]
            .joined(separator: " ")
            .lowercased()
        return haystack.contains(query.lowercased())
    }
}

// MARK: - Identity wrappers

/// Group-prefixed identities: the same conversation may appear in several groups, so a
/// bare thread id would let SwiftUI move one row between groups during disclosure changes.
private struct SidebarRow: Identifiable {
    let id: String
    let thread: WorkspaceSidebarThread
}

private struct SidebarProjectSection: Identifiable {
    let id: String
    let project: WorkspaceProjectGroup
}

// MARK: - Rows

private struct SidebarNavRow: View {
    let system: String
    let title: String
    let selected: Bool
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: system)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(selected ? DS.Palette.textPrimary : DS.Palette.textSecondary)
                    .frame(width: 16, height: 16)
                Text(title)
                    .interfaceFont(size: 12.5)
                    .foregroundStyle(selected ? DS.Palette.textPrimary : DS.Palette.textSecondary)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.leading, 8)
            .padding(.trailing, 8)
            .frame(height: DS.Metric.sidebarRowHeight)
            .background(RoundedRectangle(cornerRadius: 6)
                .fill(selected ? DS.Palette.selection : (hovering ? DS.Palette.hover : Color.clear)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .onHover { hovering = $0 }
        .help(title)
    }
}

private struct SidebarProjectRow: View {
    let project: WorkspaceProjectGroup
    let expanded: Bool
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                RoundedRectangle(cornerRadius: 4)
                    .fill(DS.Palette.surfaceSecondary)
                    .frame(width: 16, height: 16)
                    .overlay(
                        Image(systemName: "folder")
                            .font(.system(size: 9, weight: .medium))
                            .foregroundStyle(DS.Palette.textSecondary)
                    )
                Text(project.name)
                    .interfaceFont(size: 12.5)
                    .foregroundStyle(DS.Palette.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Image(systemName: expanded ? "chevron.down" : "chevron.right")
                    .font(.system(size: 7, weight: .semibold))
                    .foregroundStyle(DS.Palette.textTertiary)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .frame(height: DS.Metric.sidebarRowHeight)
            .background(RoundedRectangle(cornerRadius: 6)
                .fill(hovering ? DS.Palette.hover : Color.clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .onHover { hovering = $0 }
        .help(project.id)
    }
}

private struct SidebarThreadRow: View {
    let thread: WorkspaceSidebarThread
    let indent: CGFloat
    let selected: Bool
    let onOpen: () -> Void
    let onOpenPane: () -> Void
    let onOpenRight: () -> Void
    let onOpenTab: () -> Void
    let onArchive: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: onOpen) {
            HStack(spacing: 6) {
                StatusGlyphView(glyph: thread.status.glyph,
                                color: thread.status.color,
                                size: 10)
                    .frame(width: 16, height: 16)
                Text(thread.title)
                    .interfaceFont(size: 12.5)
                    .foregroundStyle(selected ? DS.Palette.textPrimary : DS.Palette.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 0)
            }
            .padding(.leading, indent)
            .padding(.trailing, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: DS.Metric.sidebarRowHeight)
            .background(RoundedRectangle(cornerRadius: 6)
                .fill(selected ? DS.Palette.selection : (hovering ? DS.Palette.hover : Color.clear)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .onHover { hovering = $0 }
        .help("\(thread.title)\n\(thread.task.projectText) · \(thread.task.hostText) · \(thread.task.providerDisplayName)")
        .contextMenu {
            Button("在当前窗格打开", action: onOpenPane)
            Button("在右侧分屏打开", action: onOpenRight)
            Button("在新标签页打开", action: onOpenTab)
            if thread.status.canArchiveLocally {
                Divider()
                Button("归档会话", action: onArchive)
            }
        }
        .accessibilityLabel("\(thread.status.label), \(thread.title)")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
