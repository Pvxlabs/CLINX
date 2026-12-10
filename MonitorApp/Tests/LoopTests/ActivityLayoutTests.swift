import AppKit
import MarkdownUI
import SwiftUI
import XCTest
@testable import Loop

@MainActor
final class ActivityLayoutTests: XCTestCase {
    func testRecordedHistoryRealizesVisibleRowsInsteadOfAllTwentyReports() async throws {
        let entries = (0..<20).map { index in
            ObservationActivityEntry(eventId: "receipt-\(index)", turnId: "turn-\(index)",
                executionRef: nil, sourceSeq: Int64(index), recordedAt: Double(index),
                nativeState: "COMPLETED", businessResult: nil, kind: "result",
                text: "## Report \(index)\n\n" + report, artifacts: [])
        }
        let renderer = ObservationHistoryRenderer()
        let prepared = await renderer.render(scope: "layout-fixture", activity: entries, response: nil)
        XCTAssertEqual(prepared.updates.count, 20)
        func check(_ lazy: Bool) throws {
            var appeared = Set<String>()
            let rows = ForEach(prepared.updates) { entry in
                RecordedObservationUpdateView(entry: entry)
                    .onAppear { appeared.insert(entry.id) }
            }
            let content = ScrollView {
                if lazy {
                    LazyVStack(alignment: .leading, spacing: 24) { rows }
                        .frame(maxWidth: ActivityMarkdownView.readingWidth)
                } else {
                    VStack(alignment: .leading, spacing: 24) { rows }
                        .frame(maxWidth: ActivityMarkdownView.readingWidth)
                }
            }
            let view = NSHostingView(rootView: content)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 850, height: 600),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            window.contentView = view
            let start = ContinuousClock.now
            window.layoutIfNeeded()
            view.layoutSubtreeIfNeeded()
            let elapsed = start.duration(to: .now)
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            print("HISTORY_LAYOUT_METRIC lazy=\(lazy) initial=\(elapsed) realized=\(appeared.count)/20")
            if lazy {
                XCTAssertGreaterThan(appeared.count, 0)
                XCTAssertLessThan(appeared.count, 20, "Off-screen reports must not all be realized on expansion")
            } else {
                XCTAssertEqual(appeared.count, 20, "Control reproduces the old eager history layout")
            }
            if let folder = ProcessInfo.processInfo.environment["LOOP_LAYOUT_EVIDENCE_DIR"] {
                try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
                let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                view.cacheDisplay(in: view.bounds, to: bitmap)
                let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                try png.write(to: URL(fileURLWithPath: folder).appendingPathComponent("history-lazy-\(lazy).png"))
            }
            window.contentView = nil
        }
        for lazy in [false, true] { try check(lazy) }
    }

    private let paragraph = "历史 Checkpoint 还显示：20 Cell 的 cursor 推进包含合法 HOLD；BTC/ETH/SOL/ZEC 的 CONT 为 `R3_NO_COVERED_CANDIDATES`，SUI/CONT 有 1 个 deferred candidate。相关 Adapter fail-closed、scope 隔离及 R3 dependency 回归共 9 项通过。现在将结果写入已有 canonical 文档，明确本轮阻塞、历史可复用范围和最小后续读取需求。"

    private var report: String {
        "**P1.6 本轮可达验收结论为 BLOCKED，生产继续 NOT_DEPLOYED。**\n\n" +
        Array(repeating: paragraph, count: 6).joined(separator: "\n\n") +
        "\n\n| 验收项 | 结果 |\n| --- | --- |\n| REAL_DATA_20_CELL | BLOCKED |\n| SOURCE_ACK_CRASH | PASS |\n\n" +
        "```text\nLIQUIDATION_GAP_RCA=BLOCKED\nLIVE_QUALIFICATION=BLOCKED\n```"
    }

    private func host(width: CGFloat, size: Double = 15) -> NSHostingView<some View> {
        let defaults = UserDefaults(suiteName: "LOOPMonitorTests.layout.\(UUID().uuidString)")!
        defaults.set(size, forKey: "monitor.text.contentSize")
        return NSHostingView(rootView:
            VStack(alignment: .leading, spacing: 24) {
                Text("Codex · Final response 09:48:25").font(.caption).foregroundStyle(.black)
                ActivityMarkdownView(text: report, prepared: MarkdownContent(report))
                Text("Recorded feedback · execution status is shown above").font(.caption).foregroundStyle(.black)
            }
            .frame(width: width, alignment: .leading)
            .defaultAppStorage(defaults)
            .background(Color.white)
            .environment(\.colorScheme, .light))
    }

    func testChineseMarkdownReservesFullHeightWhenWidthAndFontChange() {
        let wide = host(width: 800).fittingSize.height
        let narrow = host(width: 400).fittingSize.height
        let larger = host(width: 400, size: 24).fittingSize.height
        XCTAssertGreaterThan(wide, 400)
        XCTAssertGreaterThan(narrow, wide + 100)
        XCTAssertGreaterThan(larger, narrow + 200)
    }

    func testConstrainedTranscriptDoesNotCompressMarkdownOverAdjacentLabels() {
        let text = report
        let reference = NSHostingView(rootView:
            ActivityMarkdownView(text: text, prepared: MarkdownContent(text))
                .fixedSize(horizontal: false, vertical: true).frame(width: 480))
        let required = reference.fittingSize.height
        var frames: [String: CGRect] = [:]
        let transcript = NSHostingView(rootView:
            VStack(alignment: .leading, spacing: 24) {
                Text("Codex · Final response").font(.caption)
                ActivityMarkdownView(text: text, prepared: MarkdownContent(text))
                    .background(GeometryReader { geometry in
                        Color.clear.preference(key: TranscriptFrames.self,
                            value: ["body": geometry.frame(in: .named("transcript"))])
                    })
                Text("Recorded feedback · execution status is shown above").font(.caption)
                    .background(GeometryReader { geometry in
                        Color.clear.preference(key: TranscriptFrames.self,
                            value: ["footer": geometry.frame(in: .named("transcript"))])
                    })
            }
            .coordinateSpace(name: "transcript")
            .onPreferenceChange(TranscriptFrames.self) { frames = $0 })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 300),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        defer { window.contentView = nil }
        window.contentView = transcript
        window.layoutIfNeeded()
        transcript.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        let body = frames["body"] ?? .zero
        let footer = frames["footer"] ?? .zero
        XCTAssertGreaterThanOrEqual(body.height, required - 1,
            "A compressed Markdown container lets its full-height paragraphs draw over the next label")
        XCTAssertGreaterThanOrEqual(footer.minY, body.maxY + 20)
    }

    func testCaptureChineseTranscriptAtNarrowAndWideWidths() throws {
        guard let folder = ProcessInfo.processInfo.environment["LOOP_LAYOUT_EVIDENCE_DIR"] else { return }
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        for width: CGFloat in [400, 800] {
            for size: Double in [15, 24] {
                let view = host(width: width, size: size)
                view.frame = NSRect(origin: .zero, size: view.fittingSize)
                view.layoutSubtreeIfNeeded()
                let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                view.cacheDisplay(in: view.bounds, to: bitmap)
                let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                try data.write(to: URL(fileURLWithPath: folder)
                    .appendingPathComponent("transcript-\(Int(width))-\(Int(size)).png"))
            }
        }
    }

    func testFastScrollAcrossMultiTurnVariableHeightActivityViewNeverHangs() async throws {
        let store = MonitorStore(service: SyntheticObserverService(scenario: .blocked))
        await store.refresh()
        let base = try XCTUnwrap(store.allTasks.first)
        let longBody = (0..<4).map { idx in
            "## 第 \(idx + 1) 阶段深度分析报告\n\n" + report
        }.joined(separator: "\n\n")
        let turns: [ObservedTask] = (0..<8).map { idx in
            let ref = "tsk_fastscroll_\(idx)"
            let exec = "exec_fastscroll_\(idx)"
            ConversationTurnStore.shared.record(
                taskRef: ref,
                prompt: "请检查第 \(idx + 1) 阶段量化回测与延迟分布指标",
                parentTaskID: idx == 0 ? nil : "tsk_fastscroll_\(idx - 1)",
                host: "p620"
            )
            return ObservedTask(
                schemaVersion: base.schemaVersion,
                taskRef: ref,
                executionRef: exec,
                project: base.project,
                title: "Fast Scroll Turn \(idx)",
                host: base.host,
                state: "COMPLETED",
                stage: "COMPLETED",
                executionState: "COMPLETED",
                executionStage: "COMPLETED",
                model: base.model,
                reasoning: base.reasoning,
                currentActivity: base.currentActivity,
                blocker: nil,
                timestamps: base.timestamps,
                elapsedSeconds: 12,
                codexRunning: false,
                retryRequired: false,
                mutationBoundary: base.mutationBoundary,
                routing: base.routing,
                phases: base.phases,
                progressPercent: 100,
                progressBasis: base.progressBasis,
                recentEvents: base.recentEvents,
                hostOperations: base.hostOperations,
                hostOperationsHasMore: false,
                finalResult: FinalResult(
                    executionRef: exec,
                    status: "PASS",
                    summary: idx.isMultiple(of: 2) ? longBody : "简短确认：阶段 \(idx) 已收敛。",
                    validation: nil,
                    blockers: nil,
                    nextState: nil,
                    receivedAt: base.timestamps.observedAt,
                    changedFiles: nil,
                    textTruncated: false,
                    redaction: "NONE"
                ),
                artifacts: [],
                artifactsStatus: base.artifactsStatus,
                menuState: base.menuState
            )
        }

        let activityView = ActivityView(
            turns: turns,
            threadIdentity: "tmux:p620:fastscroll",
            service: nil
        )
        let hosting = NSHostingView(rootView: activityView)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 920, height: 640),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        defer { window.contentView = nil }
        window.contentView = hosting
        window.layoutIfNeeded()
        hosting.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        func findScrollView(in root: NSView) -> NSScrollView? {
            if let sv = root as? NSScrollView { return sv }
            for sub in root.subviews {
                if let found = findScrollView(in: sub) { return found }
            }
            return nil
        }

        let scrollView = try XCTUnwrap(findScrollView(in: hosting))
        let docView = try XCTUnwrap(scrollView.documentView)
        let maxY = max(0, docView.bounds.height - scrollView.contentView.bounds.height)
        XCTAssertGreaterThan(maxY, 1000)

        let start = ContinuousClock.now
        let targets: [CGFloat] = [maxY, 0, maxY * 0.75, maxY * 0.15, maxY, 0, maxY * 0.5, maxY, 0]
        for i in 0..<45 {
            let y = targets[i % targets.count]
            scrollView.contentView.scroll(to: NSPoint(x: 0, y: y))
            scrollView.reflectScrolledClipView(scrollView.contentView)
            NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: scrollView)
            hosting.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.002))
        }
        let elapsed = start.duration(to: .now)
        print("FAST_SCROLL_45_JUMPS_METRIC elapsed=\(elapsed) docHeight=\(docView.bounds.height)")
        XCTAssertLessThan(elapsed, .seconds(1.2), "Fast scrolling must never enter a transaction flush loop")
    }
}

private struct TranscriptFrames: PreferenceKey {
    static var defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, latest in latest })
    }
}
