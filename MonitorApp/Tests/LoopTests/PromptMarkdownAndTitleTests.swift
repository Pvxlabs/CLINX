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

    func testDistillDoesNotPrematurelyTruncateMediumSidebarTitles() {
        let title = "Loop「彻底清除 process 僵尸句柄」"
        XCTAssertEqual(TaskTitleFormatter.distill(title), title)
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
    }
}
