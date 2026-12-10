import XCTest
@testable import Loop

final class StructuredOptionParserTests: XCTestCase {
    func testParsesMultiGroupAgyConfirmationMessage() {
        let message = """
        抱歉刚才漏掉了选项正文，以下是需要确认的 4 项（可直接回复「全按推荐」或如「1A 2A 3A 4B」）：

        1. 本机 Tradox 主仓库存放路径
        - A (推荐): ~/Developer/Tradox
        - B: ~/github/Tradox
        - C: 其他路径（请指定）

        2. 合并前是否先只读核对 p620
        - A (推荐): 先 SSH 只读检查 p620 上 Tradox 仓库的 git log / 分支
        - B: 不检查 p620，直接在本机基于 origin/main 提交这 33 个文件变更

        3. 提交与推送方式
        - A (推荐): 跑完测试与边界检查后，按功能拆分成干净的 commits 提交到 main 并推送到 origin/main
        - B: 只提交到本地 main，暂不 git push
        - C: 提交并推送到新分支

        4. 旧文件夹清理与客户端 .app
        - A (推荐): 确认代码全部安全入库后，删除 Developer 下全部 37 个 Tradox* 目录
        - B: 同 A，清理完成后重新编译安装
        - C: 暂不删除，先全部移入 Archives 归档
        """

        let parsed = StructuredOptionParser.parse(message)
        XCTAssertNotNil(parsed)
        XCTAssertEqual(parsed?.source, StructuredOptionParser.fallbackSource)
        XCTAssertEqual(parsed?.effectiveQuestions.count, 4)

        let q1 = parsed?.effectiveQuestions[0]
        XCTAssertEqual(q1?.header, "第 1 项")
        XCTAssertEqual(q1?.question, "本机 Tradox 主仓库存放路径")
        XCTAssertEqual(q1?.options.count, 3)
        XCTAssertTrue(StructuredOptionParser.isRecommended(q1!.options[0]))
        XCTAssertFalse(StructuredOptionParser.isRecommended(q1!.options[1]))
    }

    func testIgnoresOrdinaryTechnicalSummaryWithoutLetteredChoices() {
        let summary = """
        已完成本机 Tradox 相关文件夹的全面盘点：

        1. HDL 公开合约绑定与自动重连: backend/src/hdl.rs
        2. 原生浮层 Popover 模板与 Ruler Tooltip 重构
        3. 矩阵面板间距与快照投影修复
        4. 图表填充布局
        """

        XCTAssertNil(StructuredOptionParser.parse(summary))
    }

    func testIgnoresOptionsInsideFencedCodeBlocks() {
        let codeDoc = """
        示例格式如下：
        ```markdown
        1. 示例问题
        - A (推荐): 选项一
        - B: 选项二
        ```
        以上仅作参考。
        """

        XCTAssertNil(StructuredOptionParser.parse(codeDoc))
    }

    func testIgnoresMarkdownHeadingsSeparatedByCodeBlock() {
        let report = """
        已完成 Flywheel 与 Supervisor 架构核查，以下为关键方案确认总结：

        #### A. Rust 权威内核与原子合并
        ```rust
        pub fn merge_markdown_map_locked() {}
        ```

        #### B. SwiftUI 单画布投影
        该部分直接读取本地 `~/.local/share/loop/memory/` 并展示结果。
        """

        XCTAssertNil(StructuredOptionParser.parse(report))
    }

    func testIgnoresMarkdownHeadingsWithoutCodeBlock() {
        let report = """
        #### A. 第一阶段设计说明
        已完成状态同步协议梳理。

        #### B. 第二阶段构建验证
        已完成编译检查。
        """

        XCTAssertNil(StructuredOptionParser.parse(report))
    }

    func testDoesNotMergeOptionsAcrossFencedCodeBlock() {
        let splitAcrossCode = """
        请选择方案：
        - A: 方案一
        ```sh
        echo "sample"
        ```
        - B: 方案二
        """

        XCTAssertNil(StructuredOptionParser.parse(splitAcrossCode))
    }

    func testIgnoresPlainLetteredSectionsWithoutChoiceIntent() {
        let report = """
        已完成以下修复：
        A. 修复了缓存失效问题
        B. 优化了渲染管线延迟
        """

        XCTAssertNil(StructuredOptionParser.parse(report))
    }

    func testParsesRealQuestionWithLetteredChoices() {
        let prompt = """
        请问接下来怎么处理？
        - A: 先部署到 P620
        - B: 先跑本地测试
        """

        let parsed = StructuredOptionParser.parse(prompt)
        XCTAssertNotNil(parsed)
        XCTAssertEqual(parsed?.source, StructuredOptionParser.fallbackSource)
        XCTAssertEqual(parsed?.effectiveQuestions.count, 1)
        XCTAssertEqual(parsed?.effectiveQuestions.first?.question, "请问接下来怎么处理？")
        XCTAssertEqual(parsed?.effectiveQuestions.first?.options.count, 2)
    }
}
