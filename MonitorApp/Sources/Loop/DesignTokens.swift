import AppKit
import SwiftUI

/// Central design-token layer.
///
/// Values are read from the Figma source of truth: `LOOP Monitor UI/UX Redesign`
/// (Figma Make, file `gjtQIi4778Yoh5cvRv5gwS`) — `src/index.css` (`:root` / `[data-theme='dark']`)
/// and the "Design Tokens" page of that file. Nothing here is a per-view magic number.
///
/// Typography note: the Figma file lists `Inter` with an `SF Pro` fallback for UI text and
/// `SF Mono` for technical identifiers. This app ships no web fonts, so the UI uses the
/// macOS system font (SF Pro) and every identifier/code/timestamp uses SF Mono via
/// `.monospaced` — the same substitution the design's own font stack requests on macOS.
enum DS {

    // MARK: - Color

    enum Palette {
        /// `--bg` / `--surface`
        static let surface = dynamic(0xFCFCFC, 0x0F1011)
        /// `--canvas`, also the window chrome behind the panes
        static let canvas = dynamic(0xF4F4F5, 0x08090A)
        /// `--sidebar`
        static let sidebar = dynamic(0xF4F4F5, 0x08090A)
        /// `--surface-2`
        static let surfaceSecondary = dynamic(0xF4F4F5, 0x17181A)
        /// `--border`
        static let border = dynamic(0xE4E4E7, 0x23252A)
        /// `--divider`
        static let divider = dynamic(0xEFEFF1, 0x1B1C1F)
        /// `--text-1` (headings & primary UI labels)
        static let textPrimary = dynamic(0x1B1B1F, 0xF7F8F8)
        /// Editorial body prose & list items — lower contrast than headings to eliminate glare
        static let textBody = dynamic(0x42454E, 0xABB0BA)
        /// Inline bold emphasis inside body prose — lifted above body without competing with titles
        static let textBodyStrong = dynamic(0x22242A, 0xD5D9E1)
        /// Quiet code & log blocks — small muted tone matching Thought / execution metadata
        static let codeLogText = dynamic(0x6E727D, 0x7E848F)
        /// `--text-2`
        static let textSecondary = dynamic(0x62626B, 0x8A8F98)
        /// `--text-3`
        static let textTertiary = dynamic(0x8F8F98, 0x62666D)
        /// `--selection`
        static let selection = dynamic(0xECECEF, 0x1C1D21)
        /// `--selection-strong` / `--focus`
        static let accent = dynamic(0x5E6AD2, 0x7C84E8)
        /// `--hover`
        static let hover = dynamic(0xF1F1F3, 0x16171A)
        /// `--synthetic`
        static let synthetic = dynamic(0x9B59D0, 0xB07BE3)
        /// Recessed container surface for the unfocused pane in split-pane mode (structural focus, zero overlay mask)
        static let inactivePaneSurface = dynamic(0xF1F2F5, 0x090A0C)

        // Status colors
        static let running = dynamic(0x5E6AD2, 0x7C84E8)
        static let success = dynamic(0x3D9A64, 0x4CB782)
        static let warning = dynamic(0xD27B1E, 0xF2994A)
        static let error = dynamic(0xD4483E, 0xEB5757)
        static let stale = dynamic(0xB8962A, 0xD8B443)
        static let unknown = dynamic(0x9A9AA3, 0x6B6F76)
    }

    // MARK: - Metrics

    enum Metric {
        /// Figma: "Single 52px unified toolbar".
        static let toolbarHeight: CGFloat = 52
        /// Compact single-line 36px task row.
        static let rowHeight: CGFloat = 36
        static let listHeaderHeight: CGFloat = 40
        static let listGroupHeaderHeight: CGFloat = 32
        static let paginationHeight: CGFloat = 26
        static let connectivityStripHeight: CGFloat = 28
        static let inspectorTabsHeight: CGFloat = 34
        static let sidebarItemHeight: CGFloat = 28
        static let sidebarRailWidth: CGFloat = 52
        static let sidebarWidth: CGFloat = 208
        static let listWidthWide: CGFloat = 264
        static let listWidthMedium: CGFloat = 250
        static let listWidthNarrow: CGFloat = 228
        static let windowRadius: CGFloat = 0
        static let panelRadius: CGFloat = 10
        static let blockerRadius: CGFloat = 8
        static let controlRadius: CGFloat = 5
        static let windowMinWidth: CGFloat = 900
        static let windowMinHeight: CGFloat = 600
        static let inspectorMinWidth: CGFloat = 320
        static let inspectorStackThreshold: CGFloat = 760

        /// Figma: the list/inspector panels sit 40pt above the MonitorWindow bottom in
        /// every layout — desktop, Dark Mode, and Compact Window alike.
        static let contentBottomInset: CGFloat = 40
        /// Figma: the read-only RuntimeStatus docks inside that 40pt band, bottom-right.
        static let runtimeStatusBottomInset: CGFloat = 8
        static let runtimeStatusTrailingInset: CGFloat = 12

        /// User correction: halve the former 76pt header + connection band to 38pt.
        static let contentHeaderHeight: CGFloat = 44

        // MARK: Workspace shell (Linear-style sidebar + tabs + split panes)

        /// One merged Linear-style sidebar replaces the former 52pt rail + 208pt list.
        static let workspaceSidebarWidth: CGFloat = 232
        /// Sidebar top bar (node status, search, new chat) directly under the window header.
        static let sidebarHeaderHeight: CGFloat = 36
        /// Fixed sidebar row geometry: selection never changes height or text metrics.
        static let sidebarRowHeight: CGFloat = 28
        /// Per-pane compact header.
        static let paneHeaderHeight: CGFloat = 36
        /// Floating workspace card.
        static let workspaceCanvasRadius: CGFloat = 10
        static let workspaceCanvasInset: CGFloat = 6
        /// At or above this window width a split keeps all three columns visible.
        static let splitAutoCollapseWidth: CGFloat = 1160
        static let splitHandleHitWidth: CGFloat = 8
        static let splitFractionMin: CGFloat = 0.28
        static let splitFractionMax: CGFloat = 0.72

        /// Figma `Text:align`: the sidebar count's right edge sits 18pt inside the
        /// SidebarItem's right edge, identically for every view and every state.
        static let sidebarCountTrailingInset: CGFloat = 18
    }

    // MARK: - Unified Translucent Glass Surface (Runtime module source of truth)

    /// Shared Liquid Glass & elevation parameters anchored to the task pane's top
    /// Runtime module (`ManagedJobsPanelView`), reused across all modals, popovers,
    /// floating drawers, and toast surfaces throughout Loop.
    enum Glass {
        static let cornerRadius: CGFloat = 16
        static let compactShadowOpacity: Double = 0.05
        static let compactShadowRadius: CGFloat = 6
        static let compactShadowY: CGFloat = 2
        static let elevatedShadowOpacity: Double = 0.14
        static let elevatedShadowRadius: CGFloat = 14
        static let elevatedShadowY: CGFloat = 6
        /// Inner padding reserved around borderless floating glass panels so the
        /// elevated Runtime shadow is never clipped by the window frame.
        static let popoverShadowPadding: CGFloat = 24
    }

    // MARK: - Typography

    enum Font {
        static let inspectorTitle = InterfaceFont(size: 18, weight: .semibold)
        static let rowTitle = InterfaceFont(size: 13, weight: .medium)
        static let body = InterfaceFont(size: 12)
        static let bodyEmphasis = InterfaceFont(size: 12, weight: .medium)
        static let meta = InterfaceFont(size: 11)
        static let metaEmphasis = InterfaceFont(size: 11, weight: .medium)
        static let micro = InterfaceFont(size: 10.5)
        static let microSemibold = InterfaceFont(size: 10.5, weight: .semibold)
        static let sectionLabel = InterfaceFont(size: 10.5, weight: .semibold)
        static let blockerTitle = InterfaceFont(size: 13.5, weight: .semibold)
        static let statValue = InterfaceFont(size: 12.5, weight: .medium)

        static func mono(_ size: CGFloat, weight: SwiftUI.Font.Weight = .regular) -> InterfaceFont {
            InterfaceFont(size: size, weight: weight, design: .monospaced)
        }

        static let monoID = mono(11)
        static let monoRowMeta = mono(10.5)
        static let monoMicro = mono(9, weight: .semibold)

        /// Figma: TaskRow trailing metadata ("2m ago", "Blocked 6m ago") — one step below
        /// `meta`, so the right-hand column stays quieter than the row's own subject.
        static let rowTrailingSize: CGFloat = 9
        static let rowTrailing = InterfaceFont(size: rowTrailingSize)
    }
}

// MARK: - Dynamic color helper

private func dynamic(_ light: UInt32, _ dark: UInt32) -> Color {
    Color(nsColor: NSColor(name: nil) { appearance in
        let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        return NSColor(srgbHex: isDark ? dark : light)
    })
}

private extension NSColor {
    convenience init(srgbHex hex: UInt32) {
        self.init(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
                  green: CGFloat((hex >> 8) & 0xFF) / 255,
                  blue: CGFloat(hex & 0xFF) / 255,
                  alpha: 1)
    }
}

// MARK: - Split-pane structural focus environment

private struct WorkspacePaneDimmedKey: EnvironmentKey {
    static let defaultValue: Bool = false
}

struct WorkspacePaneActivator: Equatable {
    let paneID: UUID
    let isFocused: Bool
    let action: () -> Void

    init(paneID: UUID = UUID(), isFocused: Bool = true, action: @escaping () -> Void = {}) {
        self.paneID = paneID
        self.isFocused = isFocused
        self.action = action
    }

    func callAsFunction() {
        action()
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.paneID == rhs.paneID && lhs.isFocused == rhs.isFocused
    }
}

private struct ActivateWorkspacePaneKey: EnvironmentKey {
    static let defaultValue = WorkspacePaneActivator()
}

extension EnvironmentValues {
    var isWorkspacePaneDimmed: Bool {
        get { self[WorkspacePaneDimmedKey.self] }
        set { self[WorkspacePaneDimmedKey.self] = newValue }
    }

    var activateWorkspacePane: WorkspacePaneActivator {
        get { self[ActivateWorkspacePaneKey.self] }
        set { self[ActivateWorkspacePaneKey.self] = newValue }
    }
}

// MARK: - Unified Liquid Glass Surface Modifier & Floating Popover

extension View {
    /// Applies Loop's unified translucent frosted-glass surface matching the task pane's
    /// top Runtime module (`ManagedJobsPanelView`).
    ///
    /// Both the Liquid Glass material and the outer drop shadow live strictly in `.background`,
    /// so child controls inside modals and popovers stay completely flat with zero leaked shadows.
    func loopGlassSurface(
        cornerRadius: CGFloat = DS.Glass.cornerRadius,
        elevated: Bool = true
    ) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        return self
            .clipShape(shape)
            .background {
                Color.clear
                    .glassEffect(.regular, in: shape)
                    .shadow(
                        color: Color.black.opacity(elevated ? DS.Glass.elevatedShadowOpacity : DS.Glass.compactShadowOpacity),
                        radius: elevated ? DS.Glass.elevatedShadowRadius : DS.Glass.compactShadowRadius,
                        x: 0,
                        y: elevated ? DS.Glass.elevatedShadowY : DS.Glass.compactShadowY
                    )
            }
    }
}

/// Borderless translucent floating popover backed by a non-activating `NSPanel`
/// hosting SwiftUI content styled with `.loopGlassSurface(...)`.
///
/// Replaces legacy `NSPopover` chrome so startup Model Selector, Usage, Task Summary,
/// Mesh Status, and custom-path popovers share the exact Liquid Glass material,
/// corner radius, and elevation shadow of the task pane's top Runtime module.
struct NativeFloatingPopover<Content: View>: NSViewRepresentable {
    @Binding var isPresented: Bool
    var preferredEdge: NSRectEdge = .maxY
    @ViewBuilder var content: () -> Content

    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ view: NSView, context: Context) {
        let coordinator = context.coordinator
        coordinator.presentation = $isPresented
        coordinator.anchor = view
        coordinator.preferredEdge = preferredEdge

        if isPresented, let hostWindow = view.window {
            let wrapped = AnyView(
                content()
                    .onExitCommand { coordinator.dismiss() }
                    .loopGlassSurface(cornerRadius: DS.Glass.cornerRadius, elevated: true)
                    .padding(DS.Glass.popoverShadowPadding)
            )
            coordinator.show(content: wrapped, relativeTo: view, in: hostWindow)
        } else {
            coordinator.closePanel(notifyBinding: false)
        }
    }

    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) {
        coordinator.presentation = nil
        coordinator.closePanel(notifyBinding: false)
    }

    private final class FloatingGlassPanel: NSPanel {
        override var canBecomeKey: Bool { true }
        override var canBecomeMain: Bool { false }
    }

    private final class PopoverHostingController: NSHostingController<AnyView> {
        var onLayoutSizeChanged: (() -> Void)?

        override func viewDidLayout() {
            super.viewDidLayout()
            onLayoutSizeChanged?()
        }
    }

    @MainActor final class Coordinator: NSObject {
        var presentation: Binding<Bool>?
        weak var anchor: NSView?
        var preferredEdge: NSRectEdge = .maxY

        private var panel: FloatingGlassPanel?
        private weak var parentWindow: NSWindow?
        private var hostingController: PopoverHostingController?
        private var localMouseMonitor: Any?
        private var globalMouseMonitor: Any?
        private var localKeyMonitor: Any?
        private var windowCloseObserver: NSObjectProtocol?
        private var lastPanelSize: NSSize = .zero

        func show(content: AnyView, relativeTo anchorView: NSView, in hostWindow: NSWindow) {
            if let existing = panel, let host = hostingController {
                existing.appearance = hostWindow.effectiveAppearance
                host.rootView = content
                reposition(relativeTo: anchorView, in: hostWindow)
                if !existing.isVisible {
                    attachAndOrderFront(existing, to: hostWindow)
                }
                return
            }

            let host = PopoverHostingController(rootView: content)
            host.sizingOptions = [.preferredContentSize]
            host.view.wantsLayer = true
            host.view.layer?.backgroundColor = NSColor.clear.cgColor
            host.onLayoutSizeChanged = { [weak self] in
                guard let self, let anchor = self.anchor, let hostWin = anchor.window else { return }
                self.reposition(relativeTo: anchor, in: hostWin)
            }

            let newPanel = FloatingGlassPanel(
                contentRect: NSRect(x: 0, y: 0, width: 100, height: 100),
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            newPanel.isOpaque = false
            newPanel.backgroundColor = .clear
            newPanel.hasShadow = false
            newPanel.isMovable = false
            newPanel.isReleasedWhenClosed = false
            newPanel.level = hostWindow.level
            newPanel.collectionBehavior = [.moveToActiveSpace, .transient, .ignoresCycle]
            newPanel.appearance = hostWindow.effectiveAppearance
            newPanel.contentViewController = host

            self.panel = newPanel
            self.hostingController = host
            self.lastPanelSize = .zero

            reposition(relativeTo: anchorView, in: hostWindow)
            attachAndOrderFront(newPanel, to: hostWindow)
            installMonitors(for: hostWindow)
        }

        private func attachAndOrderFront(_ panel: FloatingGlassPanel, to hostWindow: NSWindow) {
            if parentWindow !== hostWindow {
                if let oldParent = parentWindow {
                    oldParent.removeChildWindow(panel)
                }
                hostWindow.addChildWindow(panel, ordered: .above)
                parentWindow = hostWindow
            }
            panel.orderFront(nil)
        }

        private func reposition(relativeTo anchorView: NSView, in hostWindow: NSWindow) {
            guard let panel, let host = hostingController else { return }
            host.view.layoutSubtreeIfNeeded()
            let fitting = host.view.fittingSize
            guard fitting.width > 1, fitting.height > 1 else { return }

            let pad = DS.Glass.popoverShadowPadding
            let gap: CGFloat = 8
            let margin: CGFloat = 8
            let cardWidth = max(1, fitting.width - pad * 2)
            let cardHeight = max(1, fitting.height - pad * 2)

            let anchorInWindow = anchorView.convert(anchorView.bounds, to: nil)
            let anchorScreen = hostWindow.convertToScreen(anchorInWindow)
            let visible = (hostWindow.screen ?? NSScreen.main)?.visibleFrame
                ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

            var cardX = anchorScreen.midX - cardWidth / 2
            let minCardX = visible.minX + margin
            let maxCardX = max(minCardX, visible.maxX - margin - cardWidth)
            cardX = min(max(cardX, minCardX), maxCardX)

            let openAboveY = anchorScreen.maxY + gap
            let openBelowY = anchorScreen.minY - gap - cardHeight
            var cardY: CGFloat
            if preferredEdge == .maxY {
                cardY = (openAboveY + cardHeight <= visible.maxY - margin) ? openAboveY : openBelowY
            } else {
                cardY = (openBelowY >= visible.minY + margin) ? openBelowY : openAboveY
            }
            let minCardY = visible.minY + margin
            let maxCardY = max(minCardY, visible.maxY - margin - cardHeight)
            cardY = min(max(cardY, minCardY), maxCardY)

            let targetFrame = NSRect(
                x: round(cardX - pad),
                y: round(cardY - pad),
                width: ceil(fitting.width),
                height: ceil(fitting.height)
            )
            if abs(panel.frame.origin.x - targetFrame.origin.x) > 0.5 ||
               abs(panel.frame.origin.y - targetFrame.origin.y) > 0.5 ||
               abs(lastPanelSize.width - targetFrame.width) > 0.5 ||
               abs(lastPanelSize.height - targetFrame.height) > 0.5 {
                lastPanelSize = targetFrame.size
                panel.setFrame(targetFrame, display: true)
            }
        }

        private func installMonitors(for hostWindow: NSWindow) {
            removeMonitors()

            localMouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
                guard let self, let panel = self.panel, panel.isVisible else { return event }
                if event.window === panel {
                    return event
                }
                if let anchor = self.anchor, event.window === anchor.window {
                    let pt = anchor.convert(event.locationInWindow, from: nil)
                    if anchor.bounds.contains(pt) {
                        return event
                    }
                }
                self.dismiss()
                return event
            }

            globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
                Task { @MainActor in
                    self?.dismiss()
                }
            }

            localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let panel = self.panel, panel.isVisible else { return event }
                if event.keyCode == 53 {
                    self.dismiss()
                    return nil
                }
                return event
            }

            windowCloseObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.willCloseNotification,
                object: hostWindow,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    self?.dismiss()
                }
            }
        }

        private func removeMonitors() {
            if let m = localMouseMonitor { NSEvent.removeMonitor(m); localMouseMonitor = nil }
            if let m = globalMouseMonitor { NSEvent.removeMonitor(m); globalMouseMonitor = nil }
            if let m = localKeyMonitor { NSEvent.removeMonitor(m); localKeyMonitor = nil }
            if let obs = windowCloseObserver { NotificationCenter.default.removeObserver(obs); windowCloseObserver = nil }
        }

        func dismiss() {
            closePanel(notifyBinding: true)
        }

        func closePanel(notifyBinding: Bool) {
            removeMonitors()
            if let panel {
                if let parent = parentWindow {
                    parent.removeChildWindow(panel)
                }
                panel.orderOut(nil)
                panel.contentViewController = nil
            }
            parentWindow = nil
            hostingController = nil
            panel = nil
            lastPanelSize = .zero

            if notifyBinding, let binding = presentation, binding.wrappedValue {
                Task { @MainActor in
                    binding.wrappedValue = false
                }
            }
        }
    }
}

extension View {
    /// Presents content inside a unified Liquid Glass floating popover matching the
    /// task pane's top Runtime module (`DS.Glass`).
    /// Note: in AppKit unflipped coordinates, `.maxY` opens above the anchor and `.minY` opens below.
    func nativeFloatingPopover<Content: View>(
        isPresented: Binding<Bool>,
        preferredEdge: NSRectEdge = .maxY,
        @ViewBuilder content: @escaping () -> Content
    ) -> some View {
        background {
            NativeFloatingPopover(
                isPresented: isPresented,
                preferredEdge: preferredEdge,
                content: content
            )
            .allowsHitTesting(false)
        }
    }
}

