import XCTest
import Combine
import MarkdownUI
import AppKit
import SwiftUI
@testable import CLINXMonitor

private func message(_ id: String, _ order: Int64, _ revision: Int64, _ text: String,
                     kind: String = "feedback") -> ActivityMessage {
    ActivityMessage(id: id, ordinal: order, revision: revision, timestampMs: order * 1000,
                    kind: kind, text: text, truncated: false)
}

private func page(_ messages: [ActivityMessage], execution: String = "exec_test",
                  cursor: String = "next", older: String? = nil) -> ActivityPage {
    ActivityPage(schemaVersion: "1", taskRef: "task_test", executionRef: execution,
                 observedAt: "2026-10-02T04:00:00Z", source: "CODEX_NATIVE_HISTORY", availability: "AVAILABLE",
                 reason: nil, items: messages, nextCursor: cursor, olderCursor: older, hasMore: older != nil)
}

@MainActor
final class ActivityTests: XCTestCase {
    func testMultilineCodeBlockGrowsToDisplayEveryLine() {
        func height(_ lines: Int) -> CGFloat {
            let text = "```text\n" + (1...lines).map { "Line \($0): evidence" }.joined(separator: "\n") + "\n```"
            let host = NSHostingView(rootView: ActivityMarkdownView(
                text: text, prepared: MarkdownContent(text)).frame(width: 400))
            return host.fittingSize.height
        }
        XCTAssertGreaterThan(height(20) - height(2), 200,
            "Code must grow vertically instead of truncating inside the horizontal scroll view")
    }

    func testToolResultAndErrorCollapseToAOneLineSummary() throws {
        let result = try XCTUnwrap(ToolOutputSummary.parse(
            "**Tool result**\n\n> first line\n> second line"))
        XCTAssertEqual(result.kind, .result)
        XCTAssertEqual(result.preview, "first line")
        XCTAssertEqual(result.lineCount, 2)
        XCTAssertFalse(result.kind.isError)

        let error = try XCTUnwrap(ToolOutputSummary.parse("**Tool error**\n\n> permission denied"))
        XCTAssertEqual(error.kind, .error)
        XCTAssertTrue(error.kind.isError)
        XCTAssertEqual(error.preview, "permission denied")
    }

    func testThinkingAlwaysCollapsesToASingleLineSummary() throws {
        let thinking = try XCTUnwrap(ToolOutputSummary.parse(
            "**Thinking**\n\nreasoning stays visible\nsecond line"))
        XCTAssertEqual(thinking.kind, .thinking)
        XCTAssertEqual(thinking.title, "Thinking")
        XCTAssertEqual(thinking.preview, "reasoning stays visible")
        XCTAssertFalse(thinking.kind.prefersMonospacedBody)
        XCTAssertNil(ToolOutputSummary.parse("Assistant response\nwith several lines\nand detail"))
    }

    func testSmallToolCallsStayExpandedButLargeParametersCollapse() throws {
        XCTAssertNil(ToolOutputSummary.parse("**Tool · Read**\n\n> {\"file_path\":\"/tmp/x\"}"))

        let manyLines = "**Tool · Write**\n\n" +
            (0..<7).map { "line \($0)" }.joined(separator: "\n")
        let byLines = try XCTUnwrap(ToolOutputSummary.parse(manyLines))
        XCTAssertEqual(byLines.kind, .toolCall)
        XCTAssertEqual(byLines.title, "Tool · Write")
        XCTAssertTrue(byLines.kind.prefersMonospacedBody)

        let longParameter = "**Tool · Bash**\n\n" + String(repeating: "x", count: 301)
        XCTAssertEqual(ToolOutputSummary.parse(longParameter)?.kind, .toolCall)
    }

    func testOversizedAssistantBodyCollapsesBeforeMarkdownPreparation() throws {
        let text = String(repeating: "detailed evidence line\n", count: 300)
        let decoded = try JSONDecoder().decode(ActivityMessage.self,
            from: JSONEncoder().encode(message("long", 1, 1, text)))
        XCTAssertEqual(decoded.toolOutput?.kind, .longText)
        XCTAssertNil(decoded.formattedText,
            "A >4000 byte body must not be parsed into a MarkdownUI tree at decode time")
        XCTAssertLessThanOrEqual(decoded.toolOutput?.preview.count ?? 0,
                                 ActivityContentPolicy.previewCharacterLimit + 1)

        // A wide table is oversized even when the byte count is small.
        let table = "| " + (0..<11).map { "c\($0)" }.joined(separator: " | ") + " |\n" +
                    "| " + (0..<11).map { _ in "---" }.joined(separator: " | ") + " |"
        XCTAssertEqual(ToolOutputSummary.parse(table)?.kind, .longText)
        XCTAssertTrue(ActivityContentPolicy.requiresPreview(table))
    }

    func testOnlyLargeUnlabelledQuotedBlocksCollapse() {
        XCTAssertNil(ToolOutputSummary.parse("> one\n> two"))
        let large = (0..<9).map { "> line \($0)" }.joined(separator: "\n")
        XCTAssertEqual(ToolOutputSummary.parse(large)?.kind, ToolOutputSummary.Kind.output)
        let longLine = "> " + String(repeating: "x", count: 500)
        XCTAssertEqual(ToolOutputSummary.parse(longLine)?.kind, ToolOutputSummary.Kind.output)
    }

    func testDecodedMessagePreparesTheToolSummaryWithoutChangingWireText() throws {
        let original = message("tool", 1, 1, "**Tool result**\n\n> body")
        let data = try JSONEncoder().encode(original)
        let wire = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertNil(wire["toolOutput"])
        XCTAssertEqual(wire["text"] as? String, original.text)
        let decoded = try JSONDecoder().decode(ActivityMessage.self, from: data)
        XCTAssertEqual(decoded.text, original.text)
        XCTAssertEqual(decoded.toolOutput?.preview, "body")
    }

    func testCollapsedToolOutputDoesNotPrepareTheFullMarkdownBody() throws {
        // A collapsed card renders a one-line summary, so decode-time Markdown
        // preparation would parse up to 16 KB that the user never opens.
        let body = String(repeating: "output line with `code` and **bold**\n", count: 400)
        let original = message("large-tool", 1, 1, "**Tool result**\n\n" + body)
        let decoded = try JSONDecoder().decode(ActivityMessage.self,
            from: JSONEncoder().encode(original))

        XCTAssertNotNil(decoded.toolOutput)
        XCTAssertNil(decoded.formattedText,
            "A collapsed tool return must not build its full Markdown tree before expansion")

        // Ordinary feedback keeps the eager preparation used by the transcript.
        let feedback = message("feedback", 2, 1, "**kept**")
        XCTAssertNotNil(feedback.formattedText)
        XCTAssertNil(feedback.toolOutput)
    }

    func testActivityPageAcceptsOptionalTmuxMetadata() throws {
        let json: [String: Any] = [
            "schema_version": "1", "task_ref": "task_test", "execution_ref": "exec_test",
            "observed_at": "2026-10-02T04:00:00Z", "source": "CODEX_NATIVE_HISTORY",
            "availability": "AVAILABLE", "reason": NSNull(), "items": [],
            "next_cursor": NSNull(), "older_cursor": NSNull(), "has_more": false,
            "execution_mode": "tmux", "tmux_session": "clx-demo"
        ]
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let page = try decoder.decode(ActivityPage.self,
            from: JSONSerialization.data(withJSONObject: json))
        XCTAssertEqual(page.executionMode, "tmux")
        XCTAssertEqual(page.tmuxSession, "clx-demo")

        var legacy = json
        legacy.removeValue(forKey: "execution_mode")
        legacy.removeValue(forKey: "tmux_session")
        let old = try decoder.decode(ActivityPage.self,
            from: JSONSerialization.data(withJSONObject: legacy))
        XCTAssertNil(old.executionMode)
        XCTAssertNil(old.tmuxSession)
    }

    func testUnchangedBackgroundPollOnlyPublishesSyncTime() async throws {
        let store = ActivityStore(taskRef: "task_test", executionRef: "exec_test",
                                  service: EmptyDeltaActivityService())
        try store.accept(page([message("a", 1, 1, "existing")]), initial: true)
        var transcriptUpdates = 0
        var syncUpdates = 0
        let transcript = store.objectWillChange.sink { transcriptUpdates += 1 }
        let sync = store.syncStatus.objectWillChange.sink { syncUpdates += 1 }
        await store.refresh()
        XCTAssertEqual(transcriptUpdates, 0, "An empty background delta must not invalidate the scroll tree")
        XCTAssertEqual(syncUpdates, 1, "The sync label must still refresh at the existing frequency")
        XCTAssertEqual(store.messages.first?.text, "existing")
        XCTAssertEqual(store.cursor, "delta")
        // Replayed messages must likewise leave the transcript unchanged.
        try store.accept(page([message("a", 1, 1, "existing")]))
        XCTAssertEqual(transcriptUpdates, 0)
        withExtendedLifetime((transcript, sync)) {}
    }

    func testDecodedMarkdownIsPreparedWithoutChangingWirePayload() throws {
        let original = message("a", 1, 1, "**Bold** and `code`\n下一行")
        let data = try JSONEncoder().encode(original)
        let wire = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertNil(wire["formattedText"])
        XCTAssertEqual(wire["text"] as? String, original.text)
        let decoded = try JSONDecoder().decode(ActivityMessage.self, from: data)
        XCTAssertEqual(decoded, original)
        let prepared = try XCTUnwrap(decoded.formattedText)
        let html = prepared.renderHTML()
        XCTAssertTrue(html.contains("<strong>Bold</strong>"))
        XCTAssertTrue(html.contains("<code>code</code>"))
        XCTAssertTrue(prepared.renderPlainText().contains("下一行"))
    }

    func testFeedbackPreparesParagraphsTablesListsAndCodeBlocks() throws {
        let text = """
        ## 验证结果

        First paragraph with **bold** and `inline code`.

        Second paragraph with [details](https://example.com/details).

        | 处理 | 结果 |
        | --- | --- |
        | 主仓库 | 保留 |

        - 第一项
        - 第二项

        > Recorded evidence

        ---

        ```swift
        if ready {
            run()
        }
        ```
        """
        let decoded = try JSONDecoder().decode(ActivityMessage.self,
            from: JSONEncoder().encode(message("formatted", 1, 1, text)))
        XCTAssertEqual(decoded.text, text, "Presentation must preserve the received feedback")
        let html = try XCTUnwrap(decoded.formattedText).renderHTML()
        for tag in ["<h2>", "<p>", "<table>", "<ul>", "<blockquote>", "<hr", "<pre>", "<code"] {
            XCTAssertTrue(html.contains(tag), "Missing structural Markdown: \(tag)")
        }
        XCTAssertTrue(html.contains("<a href=\"https://example.com/details\""))
        XCTAssertTrue(html.contains("    run()"), "Code indentation must survive preparation")
        // Compare the native table structure, which is what SwiftUI displays.
        // The library's HTML exporter does not initialize cmark cell spans.
        let table = try XCTUnwrap(message("table", 1, 1,
            "| 处理 | 结果 |\n| --- | --- |\n| 主仓库 | 保留 |").formattedText)
        let expected = MarkdownContent {
            TextTable([["主仓库", "保留"]]) {
                TextTableColumn(title: "处理") { $0[0] }
                TextTableColumn(title: "结果") { $0[1] }
            }
        }
        XCTAssertEqual(table, expected, "Table headings, rows and columns must remain distinct")
    }

    func testMergesRevisionsInCreationOrderAndIgnoresReplay() throws {
        let store = ActivityStore(taskRef: "task_test", executionRef: "exec_test", service: nil)
        try store.accept(page([message("a", 1, 1, "first"), message("b", 2, 2, "second")]), initial: true)
        try store.accept(page([message("a", 1, 4, "updated"), message("c", 3, 3, "third")]))
        try store.accept(page([message("a", 1, 1, "old")]))
        XCTAssertEqual(store.messages.map(\.text), ["updated", "second", "third"])
        XCTAssertEqual(store.messages.map(\.id), ["a", "b", "c"])
    }

    func testOlderPageDoesNotAdvanceLiveCursorOrOverwriteNewerRevision() throws {
        let store = ActivityStore(taskRef: "task_test", executionRef: "exec_test", service: nil)
        try store.accept(page([message("b", 2, 5, "updated")], cursor: "live5", older: "old2"), initial: true)
        try store.accept(page([message("a", 1, 1, "first"), message("b", 2, 2, "stale")],
                              cursor: "unrelated", older: nil), older: true)
        XCTAssertEqual(store.cursor, "live5")
        XCTAssertNil(store.olderCursor)
        XCTAssertEqual(store.messages.map(\.text), ["first", "updated"])
    }

    func testRejectsWrongExecutionWithoutContaminatingCurrentFeed() throws {
        let store = ActivityStore(taskRef: "task_test", executionRef: "exec_test", service: nil)
        try store.accept(page([message("a", 1, 1, "visible")]))
        XCTAssertThrowsError(try store.accept(page([message("x", 2, 2, "wrong task")], execution: "exec_other")))
        XCTAssertEqual(store.messages.map(\.text), ["visible"])
    }

    func testLateResponseIsDiscardedWhenTabCloses() async {
        let service = DelayedActivityService()
        let store = ActivityStore(taskRef: "task_test", executionRef: "exec_test", service: service)
        let request = Task { await store.refresh() }
        while !(await service.waiting) { await Task.yield() }
        store.stop()
        await service.finish()
        await request.value
        XCTAssertTrue(store.messages.isEmpty)
        XCTAssertNil(store.cursor)
    }

    func testScrollObserverPublishesOnlyBottomStateTransitions() {
        var transition = ActivityScrollTransition()

        XCTAssertEqual(transition.update(false), false)
        XCTAssertNil(transition.update(false))
        XCTAssertNil(transition.update(false))
        XCTAssertEqual(transition.update(true), true)
        XCTAssertNil(transition.update(true))
        XCTAssertEqual(transition.update(false), false)
    }

    func testTerminalActivityRunStopsAfterResultTail() async throws {
        let service = TerminalActivityService()
        let store = ActivityStore(taskRef: "task_test", executionRef: "exec_test",
                                  service: service, terminal: true)

        await store.run()

        let requestCount = await service.requestCount
        XCTAssertEqual(requestCount, 1)
        XCTAssertEqual(store.messages.map(\.kind), ["result"])
    }

    func testTerminalTailRecoversAfterErrorAndLateResult() async {
        let service = ScriptedActivityService(steps: [
            .success(page([message("feedback-1", 1, 1, "开始")])),
            .failure(.temporary),
            .success(page([message("feedback-2", 2, 1, "继续")])),
            .success(page([message("result", 3, 1, "最终报告", kind: "result")]))
        ])
        let store = ActivityStore(taskRef: "task_test", executionRef: "exec_test",
                                  service: service, terminal: true, sleep: { _ in })

        await store.run()

        XCTAssertEqual(store.messages.map(\.kind), ["feedback", "feedback", "result"])
        XCTAssertNil(store.notice)
    }

    func testLiveAppendsKeepABoundedVisibleWindow() throws {
        let store = ActivityStore(taskRef: "task_test", executionRef: "exec_test", service: nil)
        let initial = (0..<40).map { message("m\($0)", Int64($0), 1, "x") }
        try store.accept(page(initial), initial: true)
        XCTAssertEqual(store.messages.count, 40)

        for batch in 1...5 {
            let start = 40 * batch
            let live = (start..<(start + 40)).map { message("m\($0)", Int64($0), 1, "x") }
            try store.accept(page(live))
        }

        XCTAssertEqual(store.messages.count, ActivityStore.liveWindowLimit)
        XCTAssertEqual(store.messages.first?.id, "m90",
            "Only the newest window stays in the render tree")
        XCTAssertEqual(store.messages.last?.id, "m239")
    }

    func testLoadingOlderExpandsTheWindowWithoutDroppingNewestFeedback() throws {
        let store = ActivityStore(taskRef: "task_test", executionRef: "exec_test", service: nil)
        try store.accept(page((0..<40).map { message("m\($0)", Int64($0), 1, "x") }),
                         initial: true)

        let older = (0..<40).map { message("o\($0)", Int64($0 - 40), 1, "older") }
        try store.accept(page(older, older: "before"), older: true)

        XCTAssertEqual(store.messages.count, 80)
        XCTAssertEqual(store.messages.first?.id, "o0")
        XCTAssertEqual(store.messages.last?.id, "m39")
    }

    func testDisplayBudgetKeepsResultTailReadable() throws {
        let store = ActivityStore(taskRef: "task_test", executionRef: "exec_test", service: nil)
        let initial = (0..<1000).map { message("m\($0)", Int64($0), 1, "x") }
        try store.accept(page(initial), initial: true)
        try store.accept(page([message("result", 1001, 1, "最终报告", kind: "result")]))

        XCTAssertTrue(store.reachedLimit)
        XCTAssertEqual(store.messages.map(\.kind), ["result"])
        XCTAssertNotNil(store.notice)
    }
}

private struct EmptyDeltaActivityService: ActivityServing {
    func activity(_ ref: String, execution: String, after: String?, before: String?) async throws -> ActivityPage {
        page([], cursor: "delta")
    }
}

private actor DelayedActivityService: ActivityServing {
    private var continuation: CheckedContinuation<ActivityPage, Never>?
    var waiting: Bool { continuation != nil }
    func activity(_ ref: String, execution: String, after: String?, before: String?) async throws -> ActivityPage {
        await withCheckedContinuation { continuation = $0 }
    }
    func finish() {
        continuation?.resume(returning: page([message("a", 1, 1, "late")]))
        continuation = nil
    }
}

private actor TerminalActivityService: ActivityServing {
    private(set) var requestCount = 0

    func activity(_ ref: String, execution: String, after: String?, before: String?) async throws -> ActivityPage {
        requestCount += 1
        return page([message("result", 1, 1, "最终报告", kind: "result")])
    }
}

enum ScriptedActivityError: Error { case temporary }

private actor ScriptedActivityService: ActivityServing {
    enum Step {
        case success(ActivityPage)
        case failure(ScriptedActivityError)
    }

    private var steps: [Step]

    init(steps: [Step]) { self.steps = steps }

    func activity(_ ref: String, execution: String, after: String?, before: String?) async throws -> ActivityPage {
        guard !steps.isEmpty else { return page([]) }
        switch steps.removeFirst() {
        case .success(let value): return value
        case .failure(let error): throw error
        }
    }
}
