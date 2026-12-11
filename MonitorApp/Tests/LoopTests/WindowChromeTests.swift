import AppKit
import SwiftUI
import XCTest
@testable import Loop

final class WindowChromeTests: XCTestCase {
    @MainActor
    func testRepeatedWindowUpdatesDoNotRewriteDragPolicy() {
        _ = NSApplication.shared
        let window = DragPolicyWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 640),
                                      styleMask: [.titled, .closable, .resizable],
                                      backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.isMovableByWindowBackground = true
        let host = NSHostingView(rootView: Color.clear.background(FullSizeContentConfigurator()))
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        let writes = window.dragPolicyWrites
        XCTAssertFalse(window.isMovableByWindowBackground,
                       "animated content must not participate in window dragging")
        for _ in 0..<100 {
            NotificationCenter.default.post(name: NSWindow.didUpdateNotification, object: window)
        }
        XCTAssertEqual(window.dragPolicyWrites, writes,
                       "window updates must not invalidate AppKit's drag regions again")
        assertAlignment(window)
    }

    @MainActor
    func testFullSizeWindowKeepsNativeButtonsInsideTheSingleHeader() {
        let window = makeWindow()
        defer { window.close() }
        FullSizeContentConfigurator.configure(window)

        XCTAssertEqual(DS.Metric.contentHeaderHeight, 44)
        XCTAssertTrue(window.styleMask.contains(.fullSizeContentView))
        XCTAssertTrue(window.titlebarAppearsTransparent)
        XCTAssertEqual(window.titleVisibility, .hidden)
        XCTAssertNil(window.toolbar, "the header must not acquire a second system toolbar")
        assertAlignment(window)
    }

    @MainActor
    func testBridgeReconcilesAppKitRelayoutWithoutATimer() {
        let window = makeWindow()
        defer { window.close() }
        let host = NSHostingView(rootView: Color.clear.background(FullSizeContentConfigurator()))
        window.contentView = host
        host.layoutSubtreeIfNeeded()

        for width in [1440.0, 1100, 900, 1440] {
            window.setFrame(NSRect(x: 0, y: 0, width: width, height: 900), display: false)
            // Model AppKit restoring its standard titlebar layout during an update.
            let button = window.standardWindowButton(.closeButton)!
            button.setFrameOrigin(NSPoint(x: button.frame.minX, y: 6))
            NotificationCenter.default.post(name: NSWindow.didUpdateNotification, object: window)
            assertAlignment(window)
        }
    }

    func testInsetPanelPreservesTheRoundedCornerCenter() {
        let shape = PanelShape(radius: 10, corners: [.topLeft, .bottomLeft]).inset(by: 2)
        let path = shape.path(in: CGRect(x: 0, y: 0, width: 384, height: 812))
        XCTAssertEqual(path.boundingRect, CGRect(x: 2, y: 2, width: 380, height: 808))
        // On the inset quarter-circle around (10, 802), rather than (12, 800).
        XCTAssertTrue(path.contains(CGPoint(x: 7, y: 809)))
        XCTAssertFalse(path.contains(CGPoint(x: 4, y: 808)))
    }

    func testWorkspaceTabStripLayoutGrowsCleanlyAndCompressesBeforeScrolling() {
        let one = WorkspaceTabStrip.computeLayout(tabCount: 1, availableWidth: 800)
        XCTAssertEqual(one.tabWidth, 210)
        XCTAssertEqual(one.stripWidth, 210)
        XCTAssertFalse(one.needsScroll)

        let two = WorkspaceTabStrip.computeLayout(tabCount: 2, availableWidth: 800)
        XCTAssertEqual(two.tabWidth, 210)
        XCTAssertEqual(two.stripWidth, 412)
        XCTAssertFalse(two.needsScroll)

        let three = WorkspaceTabStrip.computeLayout(tabCount: 3, availableWidth: 800)
        XCTAssertEqual(three.tabWidth, 210)
        XCTAssertEqual(three.stripWidth, 614)
        XCTAssertFalse(three.needsScroll)

        let five = WorkspaceTabStrip.computeLayout(tabCount: 5, availableWidth: 800)
        XCTAssertEqual(five.tabWidth, 166)
        XCTAssertEqual(five.stripWidth, 798)
        XCTAssertFalse(five.needsScroll)

        let twelve = WorkspaceTabStrip.computeLayout(tabCount: 12, availableWidth: 800)
        XCTAssertEqual(twelve.tabWidth, 112)
        XCTAssertEqual(twelve.stripWidth, 800)
        XCTAssertTrue(twelve.needsScroll)
    }

    func testFirstTabShapeWithoutLeftConcaveFilletDropsStraightToCanvasEdge() {
        let rect = CGRect(x: 0, y: 0, width: 210, height: 35)
        let flushPath = ChromeTabShape(
            topRadius: DS.Metric.workspaceCanvasRadius,
            bottomRadius: 8,
            hasLeftConcaveFillet: false
        ).path(in: rect)

        // Straight left edge: x=1 at y=28 is inside the tab (no 8pt concave wing cutout).
        XCTAssertTrue(flushPath.contains(CGPoint(x: 1, y: 28)))
        // Right side still retains the concave bottom-right fillet cutout near x=209, y=20.
        XCTAssertFalse(flushPath.contains(CGPoint(x: 209, y: 20)))

        let standardPath = ChromeTabShape(
            topRadius: 9,
            bottomRadius: 8,
            hasLeftConcaveFillet: true
        ).path(in: rect)
        // Standard tabs carve out the left concave wing above the bottom edge.
        XCTAssertFalse(standardPath.contains(CGPoint(x: 1, y: 20)))
    }

    @MainActor
    func testAddingMultipleTabsExpandsTabStripWithoutDragRegionClipping() {
        _ = NSApplication.shared
        let store = MonitorStore()
        let workspace = WorkspaceStore()
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1200, height: 44),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }

        let headerHarness = HStack(spacing: 0) {
            GeometryReader { geo in
                let layout = WorkspaceTabStrip.computeLayout(
                    tabCount: workspace.tabs.count,
                    availableWidth: geo.size.width
                )
                HStack(spacing: 0) {
                    WorkspaceTabStrip(store: store, workspace: workspace, layout: layout, flushLeadingEdge: true)
                        .padding(.top, 9)
                        .frame(width: layout.stripWidth, height: 44, alignment: .bottomLeading)
                    WindowDragRegion()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            WindowDragRegion()
                .frame(width: 36, height: 44)
        }
        .frame(width: 1000, height: 44)

        let host = NSHostingView(rootView: headerHarness)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(workspace.tabs.count, 1)

        workspace.newTab()
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(workspace.tabs.count, 2)
        let twoLayout = WorkspaceTabStrip.computeLayout(tabCount: workspace.tabs.count, availableWidth: 964)
        XCTAssertEqual(twoLayout.stripWidth, 412)
        XCTAssertFalse(twoLayout.needsScroll)

        workspace.newTab()
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(workspace.tabs.count, 3)
        let threeLayout = WorkspaceTabStrip.computeLayout(tabCount: workspace.tabs.count, availableWidth: 964)
        XCTAssertEqual(threeLayout.stripWidth, 614)
        XCTAssertFalse(threeLayout.needsScroll)
    }

    @MainActor
    private func makeWindow() -> NSWindow {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1440, height: 900),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        return window
    }

    @MainActor
    private func assertAlignment(_ window: NSWindow, file: StaticString = #filePath, line: UInt = #line) {
        for type in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            guard let button = window.standardWindowButton(type), let parent = button.superview else {
                XCTFail("missing native window button", file: file, line: line)
                continue
            }
            let rect = button.convert(button.bounds, to: nil)
            XCTAssertEqual(window.frame.height - rect.midY, 22,
                           accuracy: 0.01, file: file, line: line)
            XCTAssertTrue(parent.bounds.contains(button.frame), "native hit region must not clip",
                          file: file, line: line)
            var ancestor: NSView? = parent.superview
            while let view = ancestor {
                XCTAssertTrue(view.bounds.contains(button.convert(button.bounds, to: view)),
                              "an enclosing titlebar container must not clip the native button",
                              file: file, line: line)
                ancestor = view.superview
            }
        }
    }
}

private final class DragPolicyWindow: NSWindow {
    var dragPolicyWrites = 0

    override var isMovableByWindowBackground: Bool {
        get { super.isMovableByWindowBackground }
        set {
            dragPolicyWrites += 1
            super.isMovableByWindowBackground = newValue
        }
    }
}
