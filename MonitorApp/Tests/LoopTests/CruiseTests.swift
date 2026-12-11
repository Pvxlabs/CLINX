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
}
