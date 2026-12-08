import AppKit
import SwiftUI

/// Linear-style desktop shell: one merged sidebar, a workspace tab strip in the window
/// header, and a floating canvas that can host one conversation or two independent panes.
///
/// The window header remains a single 38pt bar directly under the native traffic lights.
/// The old 52pt icon rail, the separate task list column and the 40pt bottom band are gone;
/// width is spent on the conversation instead.
struct MonitorRootView: View {
    @ObservedObject var store: MonitorStore
    @StateObject private var updateManager: AppUpdateManager
    @StateObject private var workspace: WorkspaceStore
    @State private var historyOpen = false
    @State private var listPopover: ListPopover?
    @Environment(\.displayScale) private var displayScale

    private var borderWidth: CGFloat { 1 / max(displayScale, 1) }

    init(store: MonitorStore) {
        _store = ObservedObject(wrappedValue: store)
        _workspace = StateObject(wrappedValue: WorkspaceStore())
        _updateManager = StateObject(wrappedValue: AppUpdateManager(serviceProvider: { [weak store] in
            store?.appUpdateService
        }))
    }

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .top) {
                VStack(spacing: 0) {
                    topBar

                    HStack(spacing: 0) {
                        if workspace.sidebarVisible && !workspace.usesOverlaySidebar {
                            SidebarView(store: store, workspace: workspace)
                                .frame(width: DS.Metric.workspaceSidebarWidth)
                                .transition(.move(edge: .leading).combined(with: .opacity))
                        }

                        WorkspaceCanvasView(store: store, workspace: workspace)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(DS.Palette.canvas)

                // Synthetic-mode edge anchored to the window's absolute top (y=0).
                if store.syntheticScenario != nil {
                    Rectangle().fill(DS.Palette.synthetic)
                        .frame(height: 2)
                        .frame(maxWidth: .infinity)
                }

                if workspace.usesOverlaySidebar {
                    overlaySidebar(proxy)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .ignoresSafeArea()
            .overlay(alignment: .topLeading) { historyOverlay(proxy) }
            .overlay(alignment: .topLeading) { popoverOverlay }
            .overlay(alignment: .bottomTrailing) {
                RuntimeStatus(state: store.runtimeStatus, environment: store.runtimeEnvironment)
                    .help([store.connectivityNote, store.connectivityDetail, store.connectivityTail]
                        .compactMap { $0 }.joined(separator: " · "))
                    .padding(.bottom, DS.Metric.workspaceCanvasInset + 8)
                    .padding(.trailing, DS.Metric.workspaceCanvasInset + 10)
            }
            .onAppear {
                workspace.updateWindowWidth(proxy.size.width)
                updateManager.start()
            }
            .onChange(of: proxy.size.width) { workspace.updateWindowWidth($0) }
            .onChange(of: store.selectedRef) { _ in workspace.followSelection(store: store) }
            .onChange(of: listPopover) { if $0 != nil { historyOpen = false } }
            .onChange(of: historyOpen) { if $0 { listPopover = nil } }
        }
        .background(FullSizeContentConfigurator())
        .onExitCommand {
            if listPopover != nil {
                listPopover = nil
            } else if historyOpen {
                historyOpen = false
            } else if store.selectedRef != nil {
                store.clearSelection()
            }
        }
    }

    // MARK: - Header

    private var topBar: some View {
        HStack(spacing: 0) {
            WindowDragRegion().frame(width: 76)

            HStack(spacing: 4) {
                ToolbarIconButton(system: "sidebar.left", size: 14,
                                  help: workspace.sidebarVisible ? "收起侧边栏  ⌘\\" : "展开侧边栏  ⌘\\",
                                  active: workspace.sidebarVisible) {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        workspace.toggleSidebar()
                    }
                }
                .keyboardShortcut("\\", modifiers: .command)
                .accessibilityLabel(workspace.sidebarVisible ? "收起侧边栏" : "展开侧边栏")

                ToolbarIconButton(system: "clock", size: 14, help: "Recently viewed", active: historyOpen) {
                    historyOpen.toggle()
                }
                .accessibilityLabel("Recently viewed")

                ToolbarIconButton(system: "archivebox", size: 13.5,
                                  help: store.archiveSyncActive
                                    ? "已归档对话 · 已同步 (\(store.currentArchives.count))"
                                    : "已归档对话 (\(store.currentArchives.count))",
                                  active: listPopover == .archive) {
                    listPopover = listPopover == .archive ? nil : .archive
                }
                .accessibilityLabel("Archived conversations")

                ToolbarIconButton(system: "line.3.horizontal.decrease", size: 13.5,
                                  help: "筛选与排序",
                                  active: listPopover == .options
                                    || store.projectFilter != nil
                                    || store.hostFilter != nil
                                    || store.view != .recent
                                    || store.timeWindow != .all
                                    || store.executionOrder != .activity) {
                    listPopover = listPopover == .options ? nil : .options
                }
                .accessibilityLabel("Filter and sort")

                ToolbarIconButton(system: "chevron.left", help: "Back  ⌘[") {
                    store.goBack()
                }
                .disabled(!store.canGoBack)
                .opacity(store.canGoBack ? 1 : 0.35)
                .accessibilityLabel("Back")
                .keyboardShortcut("[", modifiers: .command)

                ToolbarIconButton(system: "chevron.right", help: "Forward  ⌘]") {
                    store.goForward()
                }
                .disabled(!store.canGoForward)
                .opacity(store.canGoForward ? 1 : 0.35)
                .accessibilityLabel("Forward")
                .keyboardShortcut("]", modifiers: .command)
            }
            .padding(.trailing, 8)

            WorkspaceTabStrip(store: store, workspace: workspace)
                .padding(.leading, 4)
                .layoutPriority(1)

            WindowDragRegion()
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            HStack(spacing: 8) {
                if updateManager.availableRelease != nil || updateManager.phase != .idle {
                    AppUpdatePill(manager: updateManager)
                }
                ToolbarIconButton(system: "rectangle.split.2x1", size: 12.5,
                                  help: workspace.activeTabHasSplit ? "关闭左右分屏  ⌘D" : "左右分屏  ⌘D",
                                  active: workspace.activeTabHasSplit) {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        workspace.toggleSplit()
                    }
                }
                .keyboardShortcut("d", modifiers: .command)
                .accessibilityLabel("切换左右分屏")

                ToolbarIconButton(system: "arrow.clockwise", help: "Refresh  ⌘R") {
                    Task { await store.refresh() }
                }
                .captureGeometry("refresh")

                ToolbarIconButton(system: "gearshape", help: "Settings  ⌘,") {
                    SettingsOpener.open()
                }
                .captureGeometry("settings")
            }
            .padding(.trailing, 12)
        }
        .frame(height: DS.Metric.contentHeaderHeight)
        .captureGeometry("header")
        .background(DS.Palette.canvas)
    }

    // MARK: - Overlays

    /// Narrow window + split: the sidebar floats above the canvas as a drawer instead of
    /// squeezing both panes. The dimmed backdrop dismisses it.
    private func overlaySidebar(_ proxy: GeometryProxy) -> some View {
        ZStack(alignment: .topLeading) {
            Color.black.opacity(0.16)
                .contentShape(Rectangle())
                .onTapGesture {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        workspace.dismissOverlaySidebar()
                    }
                }
                .padding(.top, DS.Metric.contentHeaderHeight)

            SidebarView(store: store, workspace: workspace)
                .frame(width: DS.Metric.workspaceSidebarWidth,
                       height: max(0, proxy.size.height - DS.Metric.contentHeaderHeight - 12))
                .background(RoundedRectangle(cornerRadius: 10).fill(DS.Palette.canvas))
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(DS.Palette.border, lineWidth: borderWidth))
                .shadow(color: .black.opacity(0.18), radius: 18, x: 6, y: 4)
                .padding(.top, DS.Metric.contentHeaderHeight + 6)
                .padding(.leading, 6)
        }
        .ignoresSafeArea()
    }

    @ViewBuilder
    private func historyOverlay(_ proxy: GeometryProxy) -> some View {
        if historyOpen {
            ZStack(alignment: .topLeading) {
                Color.clear.contentShape(Rectangle())
                    .onTapGesture { historyOpen = false }
                NavigationHistoryView(store: store) { historyOpen = false }
                    .frame(width: min(520, max(280, proxy.size.width - 140)))
                    .background(DS.Palette.surface)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .overlay(RoundedRectangle(cornerRadius: 12)
                        .strokeBorder(DS.Palette.border, lineWidth: borderWidth))
                    .shadow(color: .black.opacity(0.12), radius: 12, y: 5)
                    .padding(.top, DS.Metric.contentHeaderHeight)
                    .padding(.leading, 124)
            }
            .ignoresSafeArea()
        }
    }

    @ViewBuilder
    private var popoverOverlay: some View {
        if let popover = listPopover {
            ZStack(alignment: .topLeading) {
                Color.clear.contentShape(Rectangle())
                    .onTapGesture { listPopover = nil }
                Group {
                    switch popover {
                    case .archive: LocalArchiveView(store: store)
                    case .options: FilterPopover(store: store)
                    }
                }
                .background(DS.Palette.surface)
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(DS.Palette.border, lineWidth: borderWidth))
                .shadow(color: .black.opacity(0.12), radius: 12, y: 5)
                .padding(.leading, popover == .archive ? 154 : 188)
                .padding(.top, DS.Metric.contentHeaderHeight)
            }
            .ignoresSafeArea()
            .background {
                Button("Close list options", action: { listPopover = nil })
                    .keyboardShortcut(.cancelAction)
                    .hidden()
                    .accessibilityHidden(true)
            }
        }
    }
}

// MARK: - App update pill

/// Compact header affordance: only shown while a newer release exists or an
/// install is in flight/failed. Quiet by default, never a modal interruption.
private struct AppUpdatePill: View {
    @ObservedObject var manager: AppUpdateManager
    @State private var hovering = false

    private var isBusy: Bool {
        switch manager.phase {
        case .downloading, .verifying, .installing: return true
        case .idle, .failed: return false
        }
    }

    private var isFailed: Bool {
        if case .failed = manager.phase { return true }
        return false
    }

    private var label: String {
        switch manager.phase {
        case .idle: return "有新版本 · 点击一键更新"
        case .downloading: return "下载中…"
        case .verifying: return "校验中…"
        case .installing: return "正在安装重启…"
        case .failed: return "更新失败，点击重试"
        }
    }

    private var foreground: Color {
        if isFailed { return DS.Palette.error }
        if isBusy { return DS.Palette.textSecondary }
        return DS.Palette.accent
    }

    private var background: Color {
        if isFailed { return DS.Palette.error.opacity(hovering ? 0.20 : 0.12) }
        if isBusy { return DS.Palette.surfaceSecondary }
        return DS.Palette.accent.opacity(hovering ? 0.20 : 0.12)
    }

    private var helpText: String {
        let version = manager.availableRelease.map { "CLINX \($0.version) (build \($0.build))" }
        switch manager.phase {
        case .idle, .downloading, .verifying, .installing:
            guard let release = manager.availableRelease else { return "CLINX 更新" }
            let title = version ?? release.version
            let notes = release.notes?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return notes.isEmpty ? title : "\(title)\n\(notes)"
        case .failed(let message):
            return version.map { "\($0)\n\(message)" } ?? message
        }
    }

    var body: some View {
        Button(action: { manager.installUpdate() }) {
            HStack(spacing: 6) {
                if isBusy {
                    ProgressView()
                        .controlSize(.mini)
                        .scaleEffect(0.7)
                        .frame(width: 12, height: 12)
                } else {
                    Image(systemName: isFailed ? "exclamationmark.triangle.fill"
                                               : "arrow.down.circle.fill")
                        .font(.system(size: 11.5, weight: .semibold))
                }
                Text(label)
                    .interfaceFont(size: 11.5, weight: .semibold)
                    .lineLimit(1)
            }
            .foregroundStyle(foreground)
            .padding(.horizontal, 10)
            .frame(height: 24)
            .background(background)
            .clipShape(Capsule())
            .overlay(Capsule().strokeBorder(foreground.opacity(isBusy ? 0.10 : 0.18),
                                            lineWidth: 1))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(isBusy)
        .onHover { hovering = $0 }
        .help(helpText)
        .accessibilityLabel(label)
        .accessibilityHint(helpText)
    }
}

// MARK: - Chrome pieces

struct ConnectivityStrip: View {
    @ObservedObject var store: MonitorStore
    let note: String

    private var color: Color {
        switch store.connection7 {
        case .connected: return DS.Palette.success
        case .degraded: return DS.Palette.stale
        case .offline: return DS.Palette.error
        }
    }

    private var glyph: StatusGlyph {
        store.connection7 == .offline ? .squareCross : .triangle
    }

    var body: some View {
        HStack(spacing: 8) {
            StatusGlyphView(glyph: glyph, color: color, size: 11)
            Text(note)
                .interfaceFont(size: 11.5, weight: .semibold)
                .foregroundStyle(DS.Palette.textPrimary)
            if let detail = store.connectivityDetail {
                Text(detail)
                    .interfaceFont(size: 11.5)
                    .foregroundStyle(DS.Palette.textSecondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            if let tail = store.connectivityTail {
                Text(tail)
                    .font(DS.Font.mono(10))
                    .foregroundStyle(DS.Palette.textTertiary)
            }
        }
        .padding(.horizontal, 16)
        .frame(height: DS.Metric.connectivityStripHeight)
        .background(color.opacity(0.08))
        .overlay(alignment: .bottom) { Rectangle().fill(color.opacity(0.25)).frame(height: 1) }
    }
}

/// Selectively rounded corners (macOS 13 has no `UnevenRoundedRectangle`).
struct PanelShape: InsettableShape {
    enum Corner { case topLeft, topRight, bottomLeft, bottomRight }

    let radius: CGFloat
    let corners: Set<Corner>
    var inset: CGFloat = 0

    func path(in rect: CGRect) -> Path {
        let rect = rect.insetBy(dx: inset, dy: inset)
        var path = Path()
        let cornerRadius = max(0, min(radius - inset, min(rect.width, rect.height) / 2))
        let topLeft = corners.contains(.topLeft) ? cornerRadius : 0
        let topRight = corners.contains(.topRight) ? cornerRadius : 0
        let bottomRight = corners.contains(.bottomRight) ? cornerRadius : 0
        let bottomLeft = corners.contains(.bottomLeft) ? cornerRadius : 0

        path.move(to: CGPoint(x: rect.minX + topLeft, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX - topRight, y: rect.minY))
        path.addArc(center: CGPoint(x: rect.maxX - topRight, y: rect.minY + topRight),
                    radius: topRight, startAngle: .degrees(-90), endAngle: .degrees(0), clockwise: false)
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - bottomRight))
        path.addArc(center: CGPoint(x: rect.maxX - bottomRight, y: rect.maxY - bottomRight),
                    radius: bottomRight, startAngle: .degrees(0), endAngle: .degrees(90), clockwise: false)
        path.addLine(to: CGPoint(x: rect.minX + bottomLeft, y: rect.maxY))
        path.addArc(center: CGPoint(x: rect.minX + bottomLeft, y: rect.maxY - bottomLeft),
                    radius: bottomLeft, startAngle: .degrees(90), endAngle: .degrees(180), clockwise: false)
        path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + topLeft))
        path.addArc(center: CGPoint(x: rect.minX + topLeft, y: rect.minY + topLeft),
                    radius: topLeft, startAngle: .degrees(180), endAngle: .degrees(270), clockwise: false)
        path.closeSubpath()
        return path
    }

    func inset(by amount: CGFloat) -> PanelShape {
        var copy = self
        copy.inset += amount
        return copy
    }
}

/// Opens the app's Settings scene (no `SettingsLink` on macOS 13).
enum SettingsOpener {
    static func open() {
        NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
    }
}
