import SwiftUI
import XCTest
@testable import Loop

final class PromptMarkdownAndTitleTests: XCTestCase {
    func testDistillExtractsConciseTitleBeforeSubtitleDash() {
        let prompt = "# 任务：Orion-MicroFM Stage 1 — 初始化研发主线、落地 `SPEC_v0.1.md`、全量扫描 `v2-multi-venue` 59 标的画像与冻结 `SPLIT_CHARTER_v0.1.json`"
        XCTAssertEqual(TaskTitleFormatter.distill(prompt), "Orion-MicroFM Stage 1")
    }

    func testDistillSkipsBareSectionHeaderAndConversationalFiller() {
        let structured = """
        ## 目标
        完成 Orion-MicroFM 数据画像扫描与基准冻结
        """
        XCTAssertEqual(
            TaskTitleFormatter.distill(structured),
            "完成 Orion-MicroFM 数据画像扫描与基准冻结"
        )

        XCTAssertEqual(
            TaskTitleFormatter.distill("看看我们ORION-HFT 运行状态和内存占用"),
            "ORION-HFT 运行状态和内存占用"
        )
    }

    func testDistillStripsProjectPrefixAndPreservesCoreTitle() {
        XCTAssertEqual(
            TaskTitleFormatter.distill("orion-microfm「Stage 4 零分配 Rust AVX2」", strippingProject: "orion-microfm"),
            "Stage 4 零分配 Rust AVX2"
        )
        XCTAssertEqual(
            TaskTitleFormatter.distill("orion-microfm「Stage 1.6", strippingProject: "orion-microfm"),
            "Stage 1.6"
        )
        XCTAssertEqual(
            TaskTitleFormatter.distill("Orion-MicroFM Stage 4 零分配 Rust AVX2", strippingProject: "orion-microfm"),
            "Stage 4 零分配 Rust AVX2"
        )
        XCTAssertEqual(
            TaskTitleFormatter.distill("Loop「彻底清除 process 僵尸句柄」", strippingProject: "loop"),
            "彻底清除 process 僵尸句柄"
        )
        XCTAssertEqual(
            TaskTitleFormatter.distill("[Critic Audit R4] toxshield 回放审计"),
            "[Critic Audit R4] toxshield 回放审计"
        )
    }

    func testUserPromptPreviewClosesUnclosedCodeFence() {
        let longPrompt = """
        # 任务：测试代码块折叠
        1. 第一步
        2. 第二步
        3. 第三步
        4. 第四步
        5. 第五步
        6. 第六步
        7. 第七步
        ```python
        print("line 1")
        print("line 2")
        ```
        """
        let preview = UserMessageBubbleView.previewText(for: longPrompt, maxLines: 10, maxChars: 700)
        let fenceLines = preview.components(separatedBy: "\n").filter {
            $0.trimmingCharacters(in: .whitespaces).hasPrefix("```")
        }
        XCTAssertEqual(fenceLines.count % 2, 0, "Collapsed preview must keep fenced code blocks balanced")
    }

    func testUserPromptMarkdownDetectionAndCompactRender() {
        let prompt = """
        # 任务：Orion-MicroFM Stage 1
        ## 0. 严格隔离与只读红线
        1. **严格只读路径**：严禁修改 `/cold/orion-market-data`
        """
        XCTAssertTrue(UserMessageBubbleView.hasMarkdownStructure(prompt))
        XCTAssertFalse(UserMessageBubbleView.hasMarkdownStructure("检查一下当前进度"))

        let rendered = SelectableMarkdownRenderer.render(prompt, style: TypographyStyle(), compact: true)
        XCTAssertFalse(rendered.string.contains("**"))
        XCTAssertFalse(rendered.string.contains("# "))
        XCTAssertTrue(rendered.string.contains("Orion-MicroFM Stage 1"))
        XCTAssertTrue(rendered.string.contains("严格只读路径"))
    }

    func testManagedJobsPanelUnifiedBarGeometryAndExpandedHeightClamp() {
        XCTAssertEqual(ManagedJobsPanelView<EmptyView>.barHeight, 32)
        XCTAssertEqual(ManagedJobsPanelView<EmptyView>.cornerRadius, 16)
        XCTAssertEqual(ManagedJobsPanelView<EmptyView>.clampedExpandedHeight(forPaneHeight: 0), 360)
        XCTAssertEqual(ManagedJobsPanelView<EmptyView>.clampedExpandedHeight(forPaneHeight: 900), 360)
        XCTAssertEqual(ManagedJobsPanelView<EmptyView>.clampedExpandedHeight(forPaneHeight: 600), 288)
        XCTAssertEqual(ManagedJobsPanelView<EmptyView>.clampedExpandedHeight(forPaneHeight: 240), 160)

        // Short lists hug their measured content height without dead vertical space.
        XCTAssertEqual(
            ManagedJobsPanelView<EmptyView>.resolvedExpandedHeight(contentHeight: 154, jobCount: 4, maxHeight: 360),
            154
        )
        // Long lists cap cleanly at maxHeight and scroll.
        XCTAssertEqual(
            ManagedJobsPanelView<EmptyView>.resolvedExpandedHeight(contentHeight: 540, jobCount: 14, maxHeight: 360),
            360
        )
        // Pre-measurement first-frame estimate stays compact for small lists and capped for large lists.
        XCTAssertEqual(
            ManagedJobsPanelView<EmptyView>.resolvedExpandedHeight(contentHeight: 0, jobCount: 4, maxHeight: 360),
            154
        )
        XCTAssertEqual(
            ManagedJobsPanelView<EmptyView>.resolvedExpandedHeight(contentHeight: 0, jobCount: 15, maxHeight: 360),
            360
        )
    }

    func testUnifiedGlassSurfaceTokensMatchRuntimeModule() {
        XCTAssertEqual(DS.Glass.cornerRadius, ManagedJobsPanelView<EmptyView>.cornerRadius)
        XCTAssertEqual(DS.Glass.cornerRadius, 16)
        XCTAssertEqual(DS.Glass.compactShadowOpacity, 0.05)
        XCTAssertEqual(DS.Glass.compactShadowRadius, 6)
        XCTAssertEqual(DS.Glass.compactShadowY, 2)
        XCTAssertEqual(DS.Glass.elevatedShadowOpacity, 0.14)
        XCTAssertEqual(DS.Glass.elevatedShadowRadius, 14)
        XCTAssertEqual(DS.Glass.elevatedShadowY, 6)
        XCTAssertLessThan(DS.Glass.popoverShadowOpacity, DS.Glass.elevatedShadowOpacity)
        XCTAssertLessThan(DS.Glass.popoverShadowRadius, DS.Glass.elevatedShadowRadius)
        XCTAssertGreaterThanOrEqual(DS.Glass.popoverShadowPadding, DS.Glass.popoverShadowRadius + DS.Glass.popoverShadowY)
    }

    @MainActor
    func testMonitorStorePrioritizesExplicitServerTitleOverPromptBackfill() async {
        let suiteName = "loop.tests.titlePriority.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = MonitorStore(service: SyntheticObserverService(scenario: .running), defaults: defaults)
        await store.refresh()
        guard let task = store.allTasks.first(where: { !TaskTitleFormatter.isPlaceholder($0.title) }) else {
            return XCTFail("Expected a synthetic task with a non-placeholder title")
        }
        let expected = TaskTitleFormatter.distill(task.title, strippingProject: task.workspaceName) ?? task.titleText
        let noisyPrompt = "请在 workstation-p620 的 /hot/orion-research/orion-microfm/ 下执行很长的指令"
        ConversationTurnStore.shared.record(
            taskRef: task.taskRef,
            prompt: noisyPrompt,
            parentTaskID: nil,
            host: task.hostText
        )
        XCTAssertEqual(store.threadTitle(for: task), expected)
        XCTAssertFalse(store.threadTitle(for: task).contains("workstation-p620"))
    }

    @MainActor
    func testMonitorStoreRenameThreadPersistsCustomTitleVerbatim() async {
        let suiteName = "loop.tests.customRename.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = MonitorStore(service: SyntheticObserverService(scenario: .running), defaults: defaults)
        await store.refresh()
        guard let task = store.allTasks.first else {
            return XCTFail("Expected at least one synthetic task")
        }
        store.renameThread(for: task, to: "  Stage 4 零分配 Rust AVX2  ")
        XCTAssertEqual(store.threadTitle(for: task), "Stage 4 零分配 Rust AVX2")

        // Empty or whitespace-only rename is ignored
        store.renameThread(for: task, to: "   ")
        XCTAssertEqual(store.threadTitle(for: task), "Stage 4 零分配 Rust AVX2")
    }
}
