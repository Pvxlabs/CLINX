import XCTest
@testable import Loop

final class MemoryStoreTests: XCTestCase {
    func testParsesActiveAndTombstoneMarkdownEntries() {
        let sample = """
        # Loop Decisions & Pitfalls · loop

        <!-- loop-mem:id=abc123def456 ts=2026-12-09T23:56:57.105Z updated_at=2026-12-10T01:00:00.000Z host=imac task=tsk_100 bucket=decisions -->
        - **[2026-12-09 · imac]** Use deterministic VStack instead of variable-height LazyVStack.

        <!-- loop-mem:id=deadbeef0001 ts=2026-12-08T10:00:00.000Z updated_at=2026-12-10T02:00:00.000Z host=p620 task=- bucket=decisions deleted=1 -->
        - **[2026-12-08 · p620]** Retired draft rule.
        """

        let items = MemoryMarkdownCodec.parseMarkdownDocument(
            sample,
            project: "loop",
            bucket: .decisions,
            isArchived: false,
            relativePath: "projects/loop/decisions.md",
            localFilePath: "/tmp/projects/loop/decisions.md"
        )

        XCTAssertEqual(items.count, 2)
        XCTAssertEqual(items[0].id, "abc123def456")
        XCTAssertEqual(items[0].host, "imac")
        XCTAssertEqual(items[0].project, "loop")
        XCTAssertEqual(items[0].bucket, .decisions)
        XCTAssertEqual(items[0].taskRef, "tsk_100")
        XCTAssertFalse(items[0].deleted)
        XCTAssertEqual(items[0].text, "Use deterministic VStack instead of variable-height LazyVStack.")

        XCTAssertEqual(items[1].id, "deadbeef0001")
        XCTAssertTrue(items[1].deleted)
        XCTAssertNil(items[1].taskRef)
        XCTAssertEqual(items[1].text, "Retired draft rule.")
    }

    func testInfersProjectBucketAndArchiveFromRelativePath() {
        let globalDoc = MemoryMarkdownCodec.inferProjectAndBucket(fromRelativePath: "global/decisions.md")
        XCTAssertEqual(globalDoc.project, "global")
        XCTAssertEqual(globalDoc.bucket, .decisions)
        XCTAssertFalse(globalDoc.isArchived)

        let projectArchive = MemoryMarkdownCodec.inferProjectAndBucket(fromRelativePath: "projects/orion-hft/archive/research.md")
        XCTAssertEqual(projectArchive.project, "orion-hft")
        XCTAssertEqual(projectArchive.bucket, .research)
        XCTAssertTrue(projectArchive.isArchived)

        XCTAssertFalse(MemoryMarkdownCodec.isSafeRelativeMarkdownPath("../escape.md"))
        XCTAssertFalse(MemoryMarkdownCodec.isSafeRelativeMarkdownPath("/abs/path.md"))
        XCTAssertTrue(MemoryMarkdownCodec.isSafeRelativeMarkdownPath("projects/loop/decisions.md"))
    }

    func testDetectsThreeNodeHostIdentities() {
        XCTAssertEqual(MemoryNodeIdentity.detectLocalNodeLabel(envNodeName: "air", hostname: "iMac.local"), "air")
        XCTAssertEqual(MemoryNodeIdentity.detectLocalNodeLabel(envNodeName: nil, hostname: "MacBook-Air.local"), "air")
        XCTAssertEqual(MemoryNodeIdentity.detectLocalNodeLabel(envNodeName: nil, hostname: "Tinz-iMac.local"), "imac")
        XCTAssertEqual(MemoryNodeIdentity.detectLocalNodeLabel(envNodeName: nil, hostname: "thinkstation-p620"), "p620")
    }

    func testChecksAndIdempotentlyRepairsInstructionMounts() throws {
        let tempHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("loop-mem-mount-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempHome, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempHome) }

        try "# Existing AGENTS\nKeep rules intact.\n".write(
            to: tempHome.appendingPathComponent("AGENTS.md"),
            atomically: true,
            encoding: .utf8
        )

        let before = MemoryInstructionMountService.checkMounts(homeDirectory: tempHome)
        XCTAssertEqual(before.first(where: { $0.filename == "AGENTS.md" })?.state, .missingReference)
        XCTAssertEqual(before.first(where: { $0.filename == "CLAUDE.md" })?.state, .fileMissing)

        let repaired = try MemoryInstructionMountService.repairMounts(homeDirectory: tempHome)
        XCTAssertTrue(repaired.allSatisfy { $0.state == .mounted })

        let agentsContent = try String(contentsOf: tempHome.appendingPathComponent("AGENTS.md"), encoding: .utf8)
        XCTAssertTrue(agentsContent.contains("# Existing AGENTS"))
        XCTAssertTrue(agentsContent.contains("~/.local/share/loop/memory/"))

        // Idempotent second repair must not duplicate the managed block.
        _ = try MemoryInstructionMountService.repairMounts(homeDirectory: tempHome)
        let afterSecond = try String(contentsOf: tempHome.appendingPathComponent("AGENTS.md"), encoding: .utf8)
        XCTAssertEqual(afterSecond.components(separatedBy: MemoryInstructionMountService.startMarker).count - 1, 1)
    }
}
