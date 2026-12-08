import AppKit
import SwiftUI

/// The single merged Linear-style sidebar.
///
/// It replaces the former 52pt icon rail plus 208pt conversation list with one 232pt
/// column on the window canvas: node identity and quick actions on top, then Running,
/// Recent and project-grouped conversations. Selection routes into the workspace panes
/// instead of driving a second list view.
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
        let focusedIdentity = workspace.focusedThreadIdentity(store: store)

        return VStack(spacing: 0) {
            header
            if workspace.searchVisible {
                searchBar
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 1) {
                    runningSection(running, focusedIdentity: focusedIdentity)
                    recentSection(recent, visible: visibleRecent, focusedIdentity: focusedIdentity)
                    projectsSection(groups, focusedIdentity: focusedIdentity)
                }
                .padding(.horizontal, 6)
                .padding(.top, 2)
                .padding(.bottom, 14)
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
            withAnimation(.easeInOut(duration: 0.16)) {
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
        .frame(height: 28)
        .background(RoundedRectangle(cornerRadius: 6).fill(DS.Palette.surfaceSecondary))
        .padding(.horizontal, 8)
        .padding(.bottom, 6)
    }

    private func toggleSearch() {
        withAnimation(.easeInOut(duration: 0.16)) {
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

    // MARK: - Sections

    @ViewBuilder
    private func runningSection(_ items: [WorkspaceSidebarThread],
                                focusedIdentity: String?) -> some View {
        if !items.isEmpty {
            sectionHeader("Running", count: items.count)
            ForEach(items) { thread in
                threadRow(thread, indent: 8, trailing: thread.task.durationText,
                          focusedIdentity: focusedIdentity)
            }
        }
    }

    @ViewBuilder
    private func recentSection(_ items: [WorkspaceSidebarThread],
                               visible: [WorkspaceSidebarThread],
                               focusedIdentity: String?) -> some View {
        if !items.isEmpty {
            Button {
                withAnimation(.easeInOut(duration: 0.16)) { workspace.toggleRecent() }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundStyle(DS.Palette.textTertiary)
                        .rotationEffect(.degrees(workspace.recentCollapsed ? 0 : 90))
                    Text("Recent")
                        .font(DS.Font.sectionLabel)
                        .foregroundStyle(DS.Palette.textSecondary)
                    Spacer(minLength: 4)
                    Text("\(items.count)")
                        .font(DS.Font.micro)
                        .monospacedDigit()
                        .foregroundStyle(DS.Palette.textTertiary)
                }
                .padding(.horizontal, 8)
                .frame(height: 26)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusable(false)

            if !workspace.recentCollapsed {
                ForEach(visible) { thread in
                    threadRow(thread, indent: 8,
                              trailing: WorkspaceRelativeTime.short(since: thread.lastActivity),
                              focusedIdentity: focusedIdentity)
                }
                if items.count > visible.count {
                    Button("Load more") { workspace.loadMoreRecent() }
                        .buttonStyle(.plain)
                        .font(DS.Font.micro)
                        .foregroundStyle(DS.Palette.accent)
                        .padding(.leading, 12)
                        .frame(height: 26)
                        .help("显示更多最近会话")
                }
            }
        }
    }

    @ViewBuilder
    private func projectsSection(_ groups: [WorkspaceProjectGroup],
                                 focusedIdentity: String?) -> some View {
        if !groups.isEmpty {
            sectionHeader("Projects", count: groups.count)
            ForEach(groups) { group in
                projectRow(group)
                if workspace.isProjectExpanded(group.id) {
                    ForEach(group.threads) { thread in
                        threadRow(thread, indent: 20,
                                  trailing: WorkspaceRelativeTime.short(since: thread.lastActivity),
                                  focusedIdentity: focusedIdentity)
                    }
                }
            }
        }
    }

    private func sectionHeader(_ title: String, count: Int) -> some View {
        HStack(spacing: 5) {
            Text(title)
                .font(DS.Font.sectionLabel)
                .foregroundStyle(DS.Palette.textSecondary)
            Text("\(count)")
                .font(DS.Font.micro)
                .monospacedDigit()
                .foregroundStyle(DS.Palette.textTertiary)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8)
        .padding(.top, 12)
        .frame(height: 30)
    }

    private func projectRow(_ group: WorkspaceProjectGroup) -> some View {
        Button {
            withAnimation(.easeInOut(duration: 0.16)) { workspace.toggleProject(group.id) }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(DS.Palette.textTertiary)
                    .rotationEffect(.degrees(workspace.isProjectExpanded(group.id) ? 90 : 0))
                    .frame(width: 9)
                Image(systemName: "folder")
                    .font(.system(size: 11))
                    .foregroundStyle(DS.Palette.textSecondary)
                Text(group.name)
                    .interfaceFont(size: 12.5, weight: .medium)
                    .foregroundStyle(DS.Palette.textPrimary)
                    .lineLimit(1)
                if group.runningCount > 0 {
                    Circle()
                        .fill(DS.Palette.success)
                        .frame(width: 5, height: 5)
                        .help("该项目有运行中的任务")
                }
                Spacer(minLength: 4)
                Text("\(group.threads.count)")
                    .font(DS.Font.micro)
                    .monospacedDigit()
                    .foregroundStyle(DS.Palette.textTertiary)
            }
            .padding(.horizontal, 8)
            .frame(height: 30)
            .background(RoundedRectangle(cornerRadius: 6)
                .fill(workspace.isProjectExpanded(group.id) ? DS.Palette.hover.opacity(0.6) : Color.clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .help(group.id)
    }

    private func threadRow(_ thread: WorkspaceSidebarThread,
                           indent: CGFloat,
                           trailing: String,
                           focusedIdentity: String?) -> some View {
        SidebarThreadRow(
            thread: thread,
            indent: indent,
            selected: focusedIdentity == thread.id,
            trailing: trailing,
            onOpen: { open(thread) },
            onOpenPane: { workspace.open(task: thread.task, store: store, placement: .currentPane) },
            onOpenRight: { workspace.open(task: thread.task, store: store, placement: .rightSplit) },
            onOpenTab: { workspace.open(task: thread.task, store: store, placement: .newTab) },
            onArchive: { store.archiveLocally(thread.task) }
        )
    }

    // MARK: - Routing

    private func open(_ thread: WorkspaceSidebarThread) {
        let flags = NSEvent.modifierFlags
        withAnimation(.easeInOut(duration: 0.16)) {
            if flags.contains(.command) {
                workspace.open(task: thread.task, store: store, placement: .newTab)
            } else if flags.contains(.option) {
                workspace.open(task: thread.task, store: store, placement: .rightSplit)
            } else {
                workspace.open(task: thread.task, store: store, placement: .currentPane)
            }
        }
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

// MARK: - Row

private struct SidebarThreadRow: View {
    let thread: WorkspaceSidebarThread
    let indent: CGFloat
    let selected: Bool
    let trailing: String
    let onOpen: () -> Void
    let onOpenPane: () -> Void
    let onOpenRight: () -> Void
    let onOpenTab: () -> Void
    let onArchive: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: onOpen) {
            HStack(spacing: 7) {
                StatusGlyphView(glyph: thread.status.glyph,
                                color: thread.status.color,
                                size: 10)
                    .frame(width: 10)
                    .help(thread.status.label)
                Text(thread.title)
                    .interfaceFont(size: 12.5, weight: selected ? .medium : .regular)
                    .foregroundStyle(selected ? DS.Palette.textPrimary : DS.Palette.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
                if !trailing.isEmpty {
                    Text(trailing)
                        .font(DS.Font.mono(9.5))
                        .monospacedDigit()
                        .foregroundStyle(DS.Palette.textTertiary)
                        .lineLimit(1)
                        .fixedSize()
                }
            }
            .padding(.leading, indent)
            .padding(.trailing, 8)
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
