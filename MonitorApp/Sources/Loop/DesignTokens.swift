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

// MARK: - Unified Liquid Glass Surface Modifier & Native Floating Popover

extension View {
    /// Applies Loop's unified translucent frosted-glass surface matching the task pane's
    /// top Runtime module (`ManagedJobsPanelView`).
    ///
    /// `.glassEffect(.regular, in: shape)` is applied directly to `self` so macOS 26 hosts
    /// the view's content inside `NSGlassEffectView` (never occluded by a sibling layer).
    /// The outer elevation shadow is rendered strictly outside `shape` in `.background` via
    /// an inverted cutout mask so child controls inside modals stay completely flat with zero
    /// shadow propagation and live backdrop blur remains untouched.
    func loopGlassSurface(
        cornerRadius: CGFloat = DS.Glass.cornerRadius,
        elevated: Bool = true
    ) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let shadowOpacity = elevated ? DS.Glass.elevatedShadowOpacity : DS.Glass.compactShadowOpacity
        let shadowRadius = elevated ? DS.Glass.elevatedShadowRadius : DS.Glass.compactShadowRadius
        let shadowY = elevated ? DS.Glass.elevatedShadowY : DS.Glass.compactShadowY
        let shadowBleed = shadowRadius * 2 + shadowY + 8
        return self
            .clipShape(shape)
            .glassEffect(.regular, in: shape)
            .background {
                shape
                    .fill(Color.black)
                    .shadow(
                        color: Color.black.opacity(shadowOpacity),
                        radius: shadowRadius,
                        x: 0,
                        y: shadowY
                    )
                    .mask {
                        Rectangle()
                            .padding(-shadowBleed)
                            .overlay {
                                shape.blendMode(.destinationOut)
                            }
                            .compositingGroup()
                    }
                    .allowsHitTesting(false)
            }
    }
}

/// Official AppKit `NSPopover` bridge for Loop's translucent Liquid Glass popovers.
///
/// Keeping the hosted SwiftUI content completely transparent (without opaque card fills)
/// lets AppKit's macOS 26 `NSPopover` own the native Liquid Glass material, rim, shadow,
/// anchor positioning, and dynamic content sizing with zero backdrop/content detachment.
struct NativeFloatingPopover<Content: View>: NSViewRepresentable {
    @Binding var isPresented: Bool
    var preferredEdge: NSRectEdge = .maxY
    @ViewBuilder var content: () -> Content

    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> NSView { NSView() }

    private final class PopoverHostingController: NSHostingController<AnyView> {
        weak var owningPopover: NSPopover?

        override func viewDidLayout() {
            super.viewDidLayout()
            guard let popover = owningPopover, popover.isShown else { return }
            let fitting = view.fittingSize
            guard fitting.width > 0, fitting.height > 0 else { return }
            if abs(popover.contentSize.width - fitting.width) > 0.5 ||
               abs(popover.contentSize.height - fitting.height) > 0.5 {
                popover.contentSize = fitting
            }
        }
    }

    func updateNSView(_ view: NSView, context: Context) {
        let coordinator = context.coordinator
        coordinator.presentation = $isPresented
        coordinator.anchor = view

        if isPresented, let hostWindow = view.window {
            coordinator.popover.appearance = hostWindow.effectiveAppearance
            let root = AnyView(
                content()
                    .onExitCommand { coordinator.popover.performClose(nil) }
            )
            if let host = coordinator.popover.contentViewController as? PopoverHostingController {
                host.rootView = root
                let fitting = host.view.fittingSize
                if fitting.width > 0, fitting.height > 0,
                   (abs(coordinator.popover.contentSize.width - fitting.width) > 0.5 ||
                    abs(coordinator.popover.contentSize.height - fitting.height) > 0.5) {
                    coordinator.popover.contentSize = fitting
                }
            } else {
                let host = PopoverHostingController(rootView: root)
                host.owningPopover = coordinator.popover
                host.sizingOptions = [.preferredContentSize]
                host.view.wantsLayer = true
                host.view.layer?.backgroundColor = NSColor.clear.cgColor
                coordinator.popover.contentViewController = host
            }
            if !coordinator.popover.isShown, let vc = coordinator.popover.contentViewController {
                let fitting = vc.view.fittingSize
                if fitting.width > 0, fitting.height > 0 {
                    coordinator.popover.contentSize = fitting
                }
                coordinator.popover.show(relativeTo: view.bounds, of: view, preferredEdge: preferredEdge)
                vc.view.window?.isOpaque = false
                vc.view.window?.backgroundColor = .clear
                vc.view.window?.makeKey()
            }
        } else if coordinator.popover.isShown {
            coordinator.popover.close()
        }
    }

    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) {
        coordinator.presentation = nil
        coordinator.popover.close()
        coordinator.popover.contentViewController = nil
    }

    @MainActor final class Coordinator: NSObject, NSPopoverDelegate {
        let popover: NSPopover = {
            let p = NSPopover()
            p.behavior = .transient
            p.animates = true
            return p
        }()
        var presentation: Binding<Bool>?
        weak var anchor: NSView?

        override init() {
            super.init()
            popover.delegate = self
        }

        func popoverDidClose(_ notification: Notification) {
            if let binding = presentation, binding.wrappedValue {
                DispatchQueue.main.async {
                    binding.wrappedValue = false
                }
            }
        }
    }
}

extension View {
    /// Presents content inside a unified macOS 26 native Liquid Glass popover.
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

