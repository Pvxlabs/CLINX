import AppKit
import SwiftUI
import XCTest
@testable import Loop

final class TaskSummaryPopoverTests: XCTestCase {
    private func makeTask(
        taskRef: String = "tsk_demo_summary_01",
        project: String = "/Users/tinzleung/github/loop",
        capsuleId: String? = nil,
        capsuleName: String? = nil
    ) throws -> ObservedTask {
        let base = try XCTUnwrap(SyntheticTasks.all().first)
        return ObservedTask(
            schemaVersion: base.schemaVersion,
            taskRef: taskRef,
            executionRef: "exec_demo_summary_01",
            project: project,
            title: base.title,
            host: base.host,
            state: base.state,
            stage: base.stage,
            executionState: base.executionState,
            executionStage: base.executionStage,
            model: base.model,
            reasoning: base.reasoning,
            currentActivity: base.currentActivity,
            blocker: nil,
            timestamps: base.timestamps,
            elapsedSeconds: base.elapsedSeconds,
            codexRunning: base.codexRunning,
            retryRequired: false,
            mutationBoundary: base.mutationBoundary,
            routing: base.routing,
            phases: base.phases,
            progressPercent: base.progressPercent,
            progressBasis: base.progressBasis,
            recentEvents: base.recentEvents,
            hostOperations: [],
            hostOperationsHasMore: false,
            finalResult: base.finalResult,
            artifacts: [],
            artifactsStatus: base.artifactsStatus,
            menuState: base.menuState,
            capsuleId: capsuleId,
            capsuleName: capsuleName
        )
    }

    func testShortSkillTitleExtractsPrefixBeforeColon() {
        XCTAssertEqual(
            TaskSummaryContext.shortSkillTitle(from: "Linear 极简 UI：MonitorApp 严格遵循 DesignTokens.swift"),
            "Linear 极简 UI"
        )
        XCTAssertEqual(
            TaskSummaryContext.shortSkillTitle(from: "ADR-007: Pure Rust Backend"),
            "ADR-007"
        )
        XCTAssertEqual(
            TaskSummaryContext.shortSkillTitle(from: "  零样本防过拟合门禁  "),
            "零样本防过拟合门禁"
        )
    }

    func testActivityInvocationExtractorParsesMCPsAndSkillsAndIgnoresProse() {
        let messages: [ActivityMessage] = [
            ActivityMessage(
                id: "m1",
                ordinal: 1,
                revision: 1,
                timestampMs: nil,
                kind: "feedback",
                text: "**Tool · mcp__github__get_issue**\n\n> {\"issue\":42}",
                truncated: false,
                role: "assistant",
                itemType: "tool_call",
                toolName: "mcp__github__get_issue"
            ),
            ActivityMessage(
                id: "m2",
                ordinal: 2,
                revision: 1,
                timestampMs: nil,
                kind: "feedback",
                text: "**Tool · mcp__orion-hft__query_bars**",
                truncated: false,
                role: nil,
                itemType: nil,
                toolName: nil
            ),
            ActivityMessage(
                id: "m3",
                ordinal: 3,
                revision: 1,
                timestampMs: nil,
                kind: "feedback",
                text: "**Tool · Skill**\n\n> {\"skill\":\"pine-manager\"}",
                truncated: false,
                role: "assistant",
                itemType: "tool_call",
                toolName: "Skill"
            ),
            ActivityMessage(
                id: "m4",
                ordinal: 4,
                revision: 1,
                timestampMs: nil,
                kind: "feedback",
                text: "**Read** `/Users/tinzleung/.gemini/skills/run-workflow/SKILL.md`",
                truncated: false,
                role: "assistant",
                itemType: "tool_call",
                toolName: "read_file"
            ),
            ActivityMessage(
                id: "m5",
                ordinal: 5,
                revision: 1,
                timestampMs: nil,
                kind: "feedback",
                text: "Normal assistant text mentioning mcp__fake__tool should not count as an invocation.",
                truncated: false,
                role: "assistant",
                itemType: "message",
                toolName: nil
            ),
        ]

        let extracted = TaskActivityInvocationExtractor.extract(from: messages)
        XCTAssertEqual(extracted.mcps, ["github", "orion-hft"])
        XCTAssertEqual(extracted.skills, ["pine-manager", "run-workflow"])
    }

    func testContextResolvesBoundCapsuleMergesInvocationsAndDeduplicatesCurrentRepo() throws {
        let capsule = MemoryCapsule(
            id: "loop-dev",
            name: "Loop 开发",
            icon: "arrow.triangle.2.circlepath",
            origin: .builtin,
            description: "LOOP dev",
            repos: ["loop", "orion-microfm"],
            memoryProjects: ["loop"],
            mcps: ["github", "imac-loop", "loop"],
            skillsAndRunbooks: [
                "Linear 极简 UI：MonitorApp 严格遵循 DesignTokens.swift",
                "ADR-007 纯 Rust 后端：Rust 为唯一后端运行时",
            ]
        )
        let task = try makeTask(capsuleId: "loop-dev", capsuleName: "Loop 开发")
        let messages = [
            ActivityMessage(
                id: "t1",
                ordinal: 1,
                revision: 1,
                timestampMs: nil,
                kind: "feedback",
                text: "**Tool · mcp__loop__loop_list_tasks**",
                truncated: false,
                itemType: "tool_call",
                toolName: "mcp__loop__loop_list_tasks"
            ),
            ActivityMessage(
                id: "t2",
                ordinal: 2,
                revision: 1,
                timestampMs: nil,
                kind: "feedback",
                text: "**Tool · mcp__extra-mcp__ping**",
                truncated: false,
                itemType: "tool_call",
                toolName: "mcp__extra-mcp__ping"
            ),
            ActivityMessage(
                id: "t3",
                ordinal: 3,
                revision: 1,
                timestampMs: nil,
                kind: "feedback",
                text: "**Read** `skills/paseo/SKILL.md`",
                truncated: false,
                itemType: "tool_call",
                toolName: "Read"
            ),
        ]

        let ctx = TaskSummaryContext.resolve(
            latest: task,
            turns: [task],
            capsules: [capsule],
            messages: messages,
            currentRepoName: "loop"
        )

        XCTAssertTrue(ctx.isBound)
        XCTAssertEqual(ctx.capsuleTitle, "Loop 开发")
        XCTAssertEqual(ctx.capsuleIcon, "arrow.triangle.2.circlepath")
        XCTAssertEqual(ctx.otherRepos, ["orion-microfm"])
        XCTAssertEqual(ctx.mcps.map(\.title), ["loop", "extra-mcp", "github", "imac-loop"])
        XCTAssertEqual(ctx.mcps.filter(\.isInvoked).map(\.title), ["loop", "extra-mcp"])
        XCTAssertEqual(ctx.skills.map(\.title), ["paseo", "Linear 极简 UI", "ADR-007 纯 Rust 后端"])
        XCTAssertEqual(ctx.skills.first?.isInvoked, true)
    }

    func testContextFallsBackToCapsuleNameOrAutoUnbound() throws {
        let customTask = try makeTask(capsuleId: "solar-grid-planner", capsuleName: "Solar Grid Planner")
        let customCtx = TaskSummaryContext.resolve(
            latest: customTask,
            turns: [customTask],
            capsules: [],
            messages: []
        )
        XCTAssertTrue(customCtx.isBound)
        XCTAssertEqual(customCtx.capsuleTitle, "Solar Grid Planner")

        let unboundAuto = try makeTask(capsuleId: "auto", capsuleName: nil)
        let unboundAutoCtx = TaskSummaryContext.resolve(
            latest: unboundAuto,
            turns: [unboundAuto],
            capsules: MemoryCapsule.builtinDefaults,
            messages: []
        )
        XCTAssertFalse(unboundAutoCtx.isBound)
        XCTAssertEqual(unboundAutoCtx.capsuleTitle, "Auto / 未绑定")

        let unboundNone = try makeTask(capsuleId: "none", capsuleName: nil)
        let unboundNoneCtx = TaskSummaryContext.resolve(
            latest: unboundNone,
            turns: [unboundNone],
            capsules: MemoryCapsule.builtinDefaults,
            messages: []
        )
        XCTAssertFalse(unboundNoneCtx.isBound)
        XCTAssertEqual(unboundNoneCtx.capsuleTitle, "Auto / 未绑定")
    }

    @MainActor
    func testTaskSummaryPopoverRendersWithoutClippingOrAmbiguousLayout() async throws {
        let store = MonitorStore()
        let task = try makeTask(
            taskRef: "tsk_01abcdef23456789_long_reference_for_gemini_handoff",
            capsuleId: "loop-dev",
            capsuleName: "Loop 开发"
        )
        var copied: [String] = []
        let view = TaskSummaryPopoverView(
            store: store,
            latest: task,
            turns: [task],
            onCopy: { copied.append($0) }
        )
        let host = NSHostingView(rootView: view)
        let fitting = host.fittingSize
        XCTAssertGreaterThanOrEqual(fitting.width, 360)
        XCTAssertLessThanOrEqual(fitting.width, 390)
        XCTAssertGreaterThan(fitting.height, 180)
        XCTAssertLessThan(fitting.height, 560)

        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: fitting),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.contentView = host
        window.orderBack(nil)
        defer { window.orderOut(nil); window.contentView = nil }

        host.layoutSubtreeIfNeeded()
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertFalse(host.hasAmbiguousLayout)
        XCTAssertEqual(host.bounds.width, fitting.width, accuracy: 1.0)
        XCTAssertEqual(host.bounds.height, fitting.height, accuracy: 1.0)

        // Also verify unbound Auto state renders cleanly with zero layout ambiguity.
        let unboundTask = try makeTask(
            taskRef: "tsk_unbound_01",
            capsuleId: "auto",
            capsuleName: nil
        )
        let unboundHost = NSHostingView(rootView: TaskSummaryPopoverView(
            store: store,
            latest: unboundTask,
            turns: [unboundTask],
            onCopy: { copied.append($0) }
        ))
        let unboundFitting = unboundHost.fittingSize
        XCTAssertGreaterThanOrEqual(unboundFitting.width, 360)
        XCTAssertLessThanOrEqual(unboundFitting.width, 390)
        XCTAssertGreaterThan(unboundFitting.height, 140)
        XCTAssertFalse(unboundHost.hasAmbiguousLayout)
    }

    @MainActor
    func testActivityStoreCachedMessagesFeedsTaskSummaryContext() throws {
        let service = StubPopoverActivityService()
        let feed = ActivityStore(
            taskRef: "tsk_cache_ctx_1",
            executionRef: "exec_cache_ctx_1",
            service: service,
            terminal: false
        )
        let page = ActivityPage(
            schemaVersion: "1",
            taskRef: "tsk_cache_ctx_1",
            executionRef: "exec_cache_ctx_1",
            observedAt: "2026-12-11T04:00:00Z",
            source: "CODEX_NATIVE_HISTORY",
            availability: "AVAILABLE",
            reason: nil,
            items: [
                ActivityMessage(
                    id: "c1",
                    ordinal: 1,
                    revision: 1,
                    timestampMs: nil,
                    kind: "feedback",
                    text: "**Tool · mcp__loop__loop_cruise_run**",
                    truncated: false,
                    itemType: "tool_call",
                    toolName: "mcp__loop__loop_cruise_run"
                ),
            ],
            nextCursor: nil,
            olderCursor: nil,
            hasMore: false
        )
        try feed.accept(page, older: false, initial: true)

        let cached = ActivityStore.cachedMessages(
            taskRef: "tsk_cache_ctx_1",
            executionRef: "exec_cache_ctx_1",
            service: service
        )
        XCTAssertEqual(cached.count, 1)
        let extracted = TaskActivityInvocationExtractor.extract(from: cached)
        XCTAssertEqual(extracted.mcps, ["loop"])
    }
}

private final class StubPopoverActivityService: ActivityServing, @unchecked Sendable {
    func activity(_ ref: String, execution: String, after: String?, before: String?) async throws -> ActivityPage {
        ActivityPage(
            schemaVersion: "1",
            taskRef: ref,
            executionRef: execution,
            observedAt: "2026-12-11T04:00:00Z",
            source: "CODEX_NATIVE_HISTORY",
            availability: "AVAILABLE",
            reason: nil,
            items: [],
            nextCursor: nil,
            olderCursor: nil,
            hasMore: false
        )
    }
}
