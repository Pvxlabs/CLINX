import AppKit
import SwiftUI

/// Three-pane desktop shell: Sidebar · List · Inspector, under one compact header.
///
/// Figma source of truth: the hand-tuned `MonitorWindow` renders in
/// `CLINX Monitor UI/UX Redesign` (`OgzTpC5hnbctXciUVN6wri`), page `5:3841` (Live / Healthy).
/// The header is a single 38pt bar — native traffic lights and the
/// tool buttons all sit on that one level; there is no separate macOS toolbar or search row.
struct MonitorRootView: View {
    @ObservedObject var store: MonitorStore
    @StateObject private var updateManager: AppUpdateManager
    @State private var windowWidth: CGFloat = 1440
    @State private var listExpanded = true
    @State private var historyOpen = false
    @State private var listPopover: ListPopover?
    @State private var preferredListWidth: CGFloat?
    @State private var listResizeStartWidth: CGFloat?
    @Environment(\.displayScale) private var displayScale

    private var sidebarWidth: CGFloat { DS.Metric.sidebarRailWidth }
    private var listWidth: CGFloat {
        let defaultWidth = windowWidth < 1000 ? DS.Metric.listWidthNarrow
            : (windowWidth < 1280 ? DS.Metric.listWidthMedium : DS.Metric.listWidthWide)
        let maximum = max(DS.Metric.listWidthNarrow,
                          windowWidth - sidebarWidth - 8 - DS.Metric.inspectorMinWidth)
        return min(max(preferredListWidth ?? defaultWidth, DS.Metric.listWidthNarrow), maximum)
    }
    private var inspectorWidth: CGFloat { max(0, windowWidth - sidebarWidth - (listExpanded ? listWidth : 0) - 8) }
    private var inspectorStacked: Bool { inspectorWidth < DS.Metric.inspectorStackThreshold }
    private var borderWidth: CGFloat { 1 / max(displayScale, 1) }

    init(store: MonitorStore) {
        _store = ObservedObject(wrappedValue: store)
        _updateManager = StateObject(wrappedValue: AppUpdateManager(serviceProvider: { [weak store] in
            store?.appUpdateService
        }))
    }

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .top) {
                VStack(spacing: 0) {
                    header
                    HStack(spacing: 0) {
                        SidebarView(store: store, rail: true) {
                            if !listExpanded { listExpanded = true }
                        }
                            .frame(width: sidebarWidth)
                            .captureGeometry("sidebar")
                            .background(DS.Palette.canvas)

                        HStack(spacing: 0) {
                            if listExpanded {
                                ExecutionListView(store: store, popover: $listPopover)
                                    .frame(width: listWidth)
                                    .captureGeometry("list")
                                    // Draw the shared boundary once, inside the list's existing bounds.
                                    .overlay(alignment: .trailing) {
                                        Rectangle().fill(DS.Palette.border)
                                            .frame(width: borderWidth)
                                            .allowsHitTesting(false)
                                    }
                                    .overlay(alignment: .trailing) {
                                        Color.clear
                                            .frame(width: 10)
                                            .contentShape(Rectangle())
                                            .offset(x: 5)
                                            .onHover { hovering in
                                                if hovering { NSCursor.resizeLeftRight.set() }
                                                else { NSCursor.arrow.set() }
                                            }
                                            .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .global)
                                                .onChanged { value in
                                                    let start = listResizeStartWidth ?? listWidth
                                                    listResizeStartWidth = start
                                                    preferredListWidth = start + value.translation.width
                                                }
                                                .onEnded { _ in
                                                    preferredListWidth = listWidth
                                                    listResizeStartWidth = nil
                                                })
                                            .accessibilityLabel("Resize task list")
                                            .accessibilityValue("\(Int(listWidth)) points")
                                    }
                            }

                            InspectorView(store: store, stacked: inspectorStacked)
                                .frame(maxWidth: .infinity)
                                .captureGeometry("inspector")
                        }
                        .clipShape(PanelShape(radius: DS.Metric.panelRadius,
                                             corners: [.topLeft, .bottomLeft, .topRight, .bottomRight]))
                        .overlay {
                            PanelShape(radius: DS.Metric.panelRadius,
                                       corners: [.topLeft, .bottomLeft, .topRight, .bottomRight])
                                .strokeBorder(DS.Palette.border, lineWidth: borderWidth)
                                .allowsHitTesting(false)
                        }
                        // One outer border and one shared separator, each one backing pixel.
                        // The panels stop 40pt above the window bottom in every layout.
                        .padding(.bottom, DS.Metric.contentBottomInset)
                        .padding(.trailing, 8)
                        .frame(maxHeight: .infinity)
                        .background(DS.Palette.canvas)
                    }
                    .frame(maxHeight: .infinity)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(DS.Palette.canvas)

                // Synthetic-mode edge anchored to the window's absolute top (y=0), drawn as a
                // ZStack sibling so it is not pushed by the safe-area inset that `.overlay` sees.
                if store.syntheticScenario != nil {
                    Rectangle().fill(DS.Palette.synthetic)
                        .frame(height: 2)
                        .frame(maxWidth: .infinity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .ignoresSafeArea()
            .overlay(alignment: .topLeading) {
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
            .overlay(alignment: .topLeading) {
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
            // Environment + connection live here now: one transparent, read-only label in the
            // window's bottom-right corner rather than a capsule in the toolbar.
            .overlay(alignment: .bottomTrailing) {
                RuntimeStatus(state: store.runtimeStatus, environment: store.runtimeEnvironment)
                    .help([store.connectivityNote, store.connectivityDetail, store.connectivityTail]
                        .compactMap { $0 }.joined(separator: " · "))
                    .padding(.bottom, DS.Metric.runtimeStatusBottomInset)
                    .padding(.trailing, DS.Metric.runtimeStatusTrailingInset)
            }
            .onAppear {
                windowWidth = proxy.size.width
                updateManager.start()
            }
            .onChange(of: proxy.size.width) { windowWidth = $0 }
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

    // MARK: header

    /// One compact header with navigation following the native traffic lights.
    private var header: some View {
        HStack(spacing: 0) {
            WindowDragRegion().frame(width: 90)
            HStack(spacing: 6) {
                ToolbarIconButton(system: "sidebar.left", size: 14,
                                  help: listExpanded ? "Collapse task list" : "Expand task list") {
                    historyOpen = false
                    listExpanded.toggle()
                }
                .accessibilityLabel(listExpanded ? "Collapse task list" : "Expand task list")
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
                ToolbarIconButton(system: "chevron.left", help: "Back  ⌘[") { store.goBack() }
                    .disabled(!store.canGoBack)
                    .opacity(store.canGoBack ? 1 : 0.35)
                    .accessibilityLabel("Back")
                    .keyboardShortcut("[", modifiers: .command)
                ToolbarIconButton(system: "chevron.right", help: "Forward  ⌘]") { store.goForward() }
                    .disabled(!store.canGoForward)
                    .opacity(store.canGoForward ? 1 : 0.35)
                    .accessibilityLabel("Forward")
                    .keyboardShortcut("]", modifiers: .command)
            }
            .padding(.trailing, 8)
            WindowDragRegion()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            HStack(spacing: 10) {
                if updateManager.availableRelease != nil || updateManager.phase != .idle {
                    AppUpdatePill(manager: updateManager)
                }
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
