import Foundation
import XCTest
@testable import Loop

final class CruiseTests: XCTestCase {
    func testCruiseSnapshotDecodesSnakeCaseKernelPayload() throws {
        let json = """
        {
          "schema_version": "1",
          "config": {
            "auto_idle_enabled": true,
            "frequency": "hourly",
            "idle_threshold_minutes": 60,
            "max_proposals_per_run": 5
          },
          "proposals": [
            {
              "id": "crp_abc123",
              "capsule_id": "strategy-dev",
              "capsule_name": "策略研发",
              "title": "ORION Stage 4 跨标的微秒延迟基线",
              "why_now": "当前主线卡在跨标的延迟抖动诊断",
              "action_prompt": "只读检查 ORION Stage 4 延迟采样日志",
              "demo_hint": "loop-job run 50ms 延迟直方图",
              "status": "pending",
              "created_at": "2026-12-11T03:00:00Z",
              "decided_at": null,
              "dismiss_reason": null
            }
          ],
          "last_runs": {
            "strategy-dev": {
              "ran_at": "2026-12-11T03:00:00Z",
              "status": "ok",
              "summary": "生成 1 条演进建议",
              "proposal_count": 1
            }
          }
        }
        """

        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let snap = try decoder.decode(CruiseStateSnapshot.self, from: Data(json.utf8))

        XCTAssertEqual(snap.schemaVersion, "1")
        XCTAssertTrue(snap.config.autoIdleEnabled)
        XCTAssertEqual(snap.config.frequency, "hourly")
        XCTAssertEqual(snap.config.idleThresholdMinutes, 60)
        XCTAssertEqual(snap.config.maxProposalsPerRun, 2) // clamped to 1...2

        XCTAssertEqual(snap.proposals.count, 1)
        let prop = snap.proposals[0]
        XCTAssertEqual(prop.id, "crp_abc123")
        XCTAssertEqual(prop.capsuleId, "strategy-dev")
        XCTAssertEqual(prop.capsuleName, "策略研发")
        XCTAssertEqual(prop.demoHint, "loop-job run 50ms 延迟直方图")
        XCTAssertEqual(prop.status, "pending")

        let run = snap.lastRuns["strategy-dev"]
        XCTAssertNotNil(run)
        XCTAssertEqual(run?.status, "ok")
        XCTAssertEqual(run?.proposalCount, 1)
    }

    func testCruiseConfigDefaultsAndSnakeCaseEncoding() throws {
        let def = CruiseConfig.defaultConfig
        XCTAssertFalse(def.autoIdleEnabled)
        XCTAssertEqual(def.frequency, "manual")
        XCTAssertEqual(def.idleThresholdMinutes, 30)
        XCTAssertEqual(def.maxProposalsPerRun, 2)

        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let data = try encoder.encode(def)
        let dict = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        XCTAssertEqual(dict?["auto_idle_enabled"] as? Bool, false)
        XCTAssertEqual(dict?["frequency"] as? String, "manual")
        XCTAssertEqual(dict?["idle_threshold_minutes"] as? Int, 30)
        XCTAssertEqual(dict?["max_proposals_per_run"] as? Int, 2)
    }

    func testMemoryCapsuleDecodesWithAndWithoutPreferenceSignals() throws {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase

        let legacyJSON = """
        {
          "id": "loop-dev",
          "name": "Loop 开发",
          "icon": "arrow.triangle.2.circlepath",
          "origin": "builtin",
          "description": "LOOP 引擎",
          "repos": ["loop"],
          "memory_projects": ["loop"],
          "mcps": ["loop"],
          "use_count": 3,
          "updated_at": "2026-12-11T00:00:00Z"
        }
        """
        let legacy = try decoder.decode(MemoryCapsule.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(legacy.preferenceSignals, CapsulePreferences())

        let withPrefsJSON = """
        {
          "id": "loop-dev",
          "name": "Loop 开发",
          "icon": "arrow.triangle.2.circlepath",
          "origin": "builtin",
          "description": "LOOP 引擎",
          "preference_signals": {
            "liked": ["极简卡片"],
            "disliked": ["冗余弹窗"]
          }
        }
        """
        let withPrefs = try decoder.decode(MemoryCapsule.self, from: Data(withPrefsJSON.utf8))
        XCTAssertEqual(withPrefs.preferenceSignals.liked, ["极简卡片"])
        XCTAssertEqual(withPrefs.preferenceSignals.disliked, ["冗余弹窗"])
    }

    @MainActor
    func testAutoPendingCruiseProposalsAndActivationToggle() async throws {
        let store = MonitorStore(service: SyntheticObserverService(scenario: .healthy))
        XCTAssertFalse(store.isCruiseActiveOrRunning)
        XCTAssertTrue(store.pendingCruiseProposals(for: "auto").isEmpty)

        let json = """
        {
          "schema_version": "1",
          "config": {
            "auto_idle_enabled": false,
            "frequency": "manual",
            "idle_threshold_minutes": 30,
            "max_proposals_per_run": 2
          },
          "proposals": [
            {
              "id": "crp_1",
              "capsule_id": "loop-dev",
              "capsule_name": "Loop 开发",
              "title": "极简 Safari 巡航状态校验",
              "why_now": "Auto 模式下应展示所有待决策提案",
              "action_prompt": "检查 Cruise 同步",
              "status": "pending",
              "created_at": "2026-12-11T04:00:00Z"
            },
            {
              "id": "crp_2",
              "capsule_id": "strategy-dev",
              "capsule_name": "策略研发",
              "title": "忽略的已处理提案",
              "why_now": "不应出现",
              "action_prompt": "ignore",
              "status": "dismissed",
              "created_at": "2026-12-11T03:00:00Z"
            }
          ],
          "last_runs": {}
        }
        """
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let snap = try decoder.decode(CruiseStateSnapshot.self, from: Data(json.utf8))

        store.applyCruiseSnapshotForTesting(snap)

        XCTAssertEqual(store.pendingCruiseProposals(for: "auto").map(\.id), ["crp_1"])
        XCTAssertEqual(store.pendingCruiseProposals(for: "").map(\.id), ["crp_1"])
        XCTAssertEqual(store.pendingCruiseProposals(for: "loop-dev").map(\.id), ["crp_1"])
        XCTAssertTrue(store.pendingCruiseProposals(for: "strategy-dev").isEmpty)

        store.toggleCruiseActivation(capsuleID: "auto")
        XCTAssertTrue(store.cruiseActivated)
        XCTAssertTrue(store.isCruiseActiveOrRunning)

        store.toggleCruiseActivation(capsuleID: "auto")
        XCTAssertFalse(store.cruiseActivated)
        XCTAssertFalse(store.isCruiseActiveOrRunning)
    }

    @MainActor
    func testAdoptCruiseProposalBindsCapsuleAndProjectUntilSubmitCompletes() {
        let suite = "com.pvxlabs.loop.cruise.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = MonitorStore(service: SyntheticObserverService(scenario: .healthy), defaults: defaults)
        let dispatch = DispatchStore(defaults: defaults)
        dispatch.localWorkspaceRoot = "/tmp/nonexistent-root-\(UUID().uuidString)"
        dispatch.localProjects = ["/tmp/fake/loop", "/tmp/fake/ORION"]
        let p620Profile = SSHHostProfile(
            alias: "p620",
            hostname: "p620.local",
            recentProjects: ["/work/dev/ORION", "/home/pvxlabs/dev/loop"]
        )
        if let idx = dispatch.hosts.firstIndex(where: { $0.alias.caseInsensitiveCompare("p620") == .orderedSame }) {
            dispatch.hosts[idx] = p620Profile
        } else {
            dispatch.hosts.append(p620Profile)
        }
        dispatch.selectedTarget = .local

        let proposal = CruiseProposal(
            id: "crp_strat_1",
            capsuleId: "strategy-dev",
            capsuleName: "策略研发",
            title: "ORION 回测滑点基线",
            whyNow: "验证胶囊与项目绑定",
            actionPrompt: "检查 ORION 回测滑点统计"
        )
        let draft = store.makeAdoptedCruiseDraft(for: proposal)
        let applied = dispatch.applyAdoptedCruiseDraft(draft, capsules: store.capsules)

        XCTAssertEqual(applied.capsuleID, "strategy-dev")
        XCTAssertEqual(applied.workspace, "/tmp/fake/ORION")
        XCTAssertEqual(dispatch.selectedCapsuleID, "strategy-dev")
        XCTAssertEqual(dispatch.selectedProject, "/tmp/fake/ORION")

        let binding = dispatch.currentNewTaskSubmissionBinding()
        let args = DispatchClient.makeSubmitTaskArguments(
            workspace: binding.workspace,
            provider: "claude",
            prompt: proposal.actionPrompt,
            title: nil,
            project: binding.projectName,
            parentTaskID: nil,
            continueSession: false,
            capsuleID: binding.capsuleID
        )
        XCTAssertEqual(args["capsule_id"] as? String, "strategy-dev")
        XCTAssertEqual(args["workspace"] as? String, "/tmp/fake/ORION")
        XCTAssertEqual(args["project"] as? String, "ORION")

        dispatch.selectedTarget = .ssh(alias: "p620")
        let sshApplied = dispatch.applyAdoptedCruiseDraft(draft, capsules: store.capsules)
        XCTAssertEqual(sshApplied.capsuleID, "strategy-dev")
        XCTAssertEqual(sshApplied.workspace, "/work/dev/ORION")
        XCTAssertEqual(dispatch.selectedCapsuleID, "strategy-dev")
        XCTAssertEqual(dispatch.selectedProject, "/work/dev/ORION")

        dispatch.resetNewTaskSubmissionBinding()
        XCTAssertEqual(dispatch.selectedCapsuleID, "auto")
        XCTAssertEqual(dispatch.selectedProject, "")

        let unmatchedProposal = CruiseProposal(
            id: "crp_infra_1",
            capsuleId: "infra-ops",
            capsuleName: "数据与运维",
            title: "节点磁盘巡检",
            whyNow: "无本地路径匹配时不应清空 capsuleId",
            actionPrompt: "巡检 infra 存储状态"
        )
        let unmatchedDraft = store.makeAdoptedCruiseDraft(for: unmatchedProposal)
        let unmatchedApplied = dispatch.applyAdoptedCruiseDraft(unmatchedDraft, capsules: store.capsules)
        XCTAssertEqual(unmatchedApplied.capsuleID, "infra-ops")
        XCTAssertEqual(unmatchedApplied.workspace, "")
        XCTAssertEqual(dispatch.selectedCapsuleID, "infra-ops")
        XCTAssertEqual(dispatch.selectedProject, "")
    }

    @MainActor
    func testNewTaskAppearResetGuardRespectsStagedBoundAndRestoredDrafts() {
        XCTAssertFalse(
            TaskComposerCard.shouldResetBindingOnNewTaskAppear(
                hasStagedDraft: true,
                hasBoundAdoptedDraft: false,
                restoredDraft: nil
            )
        )
        XCTAssertFalse(
            TaskComposerCard.shouldResetBindingOnNewTaskAppear(
                hasStagedDraft: false,
                hasBoundAdoptedDraft: true,
                restoredDraft: nil
            )
        )
        XCTAssertFalse(
            TaskComposerCard.shouldResetBindingOnNewTaskAppear(
                hasStagedDraft: false,
                hasBoundAdoptedDraft: false,
                restoredDraft: ComposerDraftRestore(
                    text: "retry prompt",
                    capsuleID: "loop-dev",
                    workspace: "/Users/tinzleung/github/loop"
                )
            )
        )
        XCTAssertTrue(
            TaskComposerCard.shouldResetBindingOnNewTaskAppear(
                hasStagedDraft: false,
                hasBoundAdoptedDraft: false,
                restoredDraft: nil
            )
        )
        XCTAssertTrue(
            TaskComposerCard.shouldResetBindingOnNewTaskAppear(
                hasStagedDraft: false,
                hasBoundAdoptedDraft: false,
                restoredDraft: ComposerDraftRestore(
                    text: "plain prompt",
                    capsuleID: "auto",
                    workspace: ""
                )
            )
        )
    }

    @MainActor
    func testInspectorAdoptStagesDraftWithPromptCapsuleAndRepoHintsOnce() {
        let store = MonitorStore(service: SyntheticObserverService(scenario: .healthy))
        let proposal = CruiseProposal(
            id: "crp_inspector_1",
            capsuleId: "strategy-dev",
            capsuleName: "策略研发",
            title: "ORION Stage 4 采样",
            whyNow: "需要进入 +Loop 确认参数后发送",
            actionPrompt: "检查 ORION Stage 4 采样频率"
        )

        let staged = store.stageAdoptedCruiseProposal(proposal)
        XCTAssertEqual(store.stagedCruiseDraft?.id, staged.id)
        XCTAssertEqual(staged.proposalID, "crp_inspector_1")
        XCTAssertEqual(staged.capsuleID, "strategy-dev")
        XCTAssertEqual(staged.actionPrompt, "检查 ORION Stage 4 采样频率")
        XCTAssertTrue(staged.repoHints.contains("ORION"))

        let consumed = store.consumeStagedCruiseDraft()
        XCTAssertEqual(consumed, staged)
        XCTAssertNil(store.stagedCruiseDraft)
        XCTAssertNil(store.consumeStagedCruiseDraft())
    }

    func testCruiseProposalDisplayTypeAndImpactWithLegacyFallback() throws {
        let json = """
        {
          "id": "crp_typed_1",
          "capsule_id": "loop-dev",
          "capsule_name": "Loop 开发",
          "title": "收敛巡航提案展示样式",
          "proposal_type": "体验打磨",
          "impact": "用圆形光球与三要素展开说明替代原始提示词，降低决策心智负担",
          "why_now": "当前提案卡片信息密度过高",
          "action_prompt": "raw internal prompt should never be shown as impact",
          "status": "pending",
          "created_at": "2026-12-11T11:40:00Z"
        }
        """
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let typed = try decoder.decode(CruiseProposal.self, from: Data(json.utf8))
        XCTAssertEqual(typed.displayType, "体验打磨")
        XCTAssertEqual(typed.displayImpact, "用圆形光球与三要素展开说明替代原始提示词，降低决策心智负担")

        let legacy = CruiseProposal(
            id: "crp_legacy_1",
            capsuleId: "strategy-dev",
            capsuleName: "策略研发",
            title: "ORION 回测滑点基线",
            whyNow: "当前回测缺少跨标的滑点对比基线",
            actionPrompt: "DO NOT SHOW THIS PROMPT"
        )
        XCTAssertEqual(legacy.displayType, "策略验证")
        XCTAssertEqual(legacy.displayImpact, "当前回测缺少跨标的滑点对比基线")
        XCTAssertNotEqual(legacy.displayImpact, legacy.actionPrompt)
    }
}
