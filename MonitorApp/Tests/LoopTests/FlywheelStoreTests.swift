import XCTest
@testable import Loop

final class FlywheelStoreTests: XCTestCase {
    func testDecodesDynamicSchemaV2SnapshotWithoutHardcodedChampionOrDates() throws {
        let json = """
        {
          "schema": "loop-flywheel-ui/2",
          "generated_at_utc": "2026-12-10T14:08:00Z",
          "host_alias": "p620",
          "selected_spec_path": "/hot/orion-research/toxshield-flywheel/manifest/flywheel_spec_v3.json",
          "instances": [
            {
              "flywheel_id": "toxshield-leadmm",
              "display_name": "ToxShield · LeadMM",
              "spec_path": "/hot/orion-research/toxshield-flywheel/manifest/flywheel_spec_v3.json",
              "root_dir": "/hot/orion-research/toxshield-flywheel",
              "schema": "toxshield-flywheel/3",
              "symbols": ["MU", "SKHYNIX"],
              "is_selected": true
            }
          ],
          "scheduler": {
            "timer_unit": "orion-toxshield-flywheel.timer",
            "service_unit": "orion-toxshield-flywheel.service",
            "timer_enabled": true,
            "service_running": false,
            "lock_held": false,
            "service_result": "success",
            "next_trigger_utc": "2026-12-11T00:26:15Z",
            "seconds_until_next": 37095,
            "last_trigger_utc": "2026-12-10T00:25:11Z"
          },
          "live_champion": {
            "arm": "V2_cross_accel_gbdt",
            "version_label": "LeadMM v1.1.6 · ToxShield v2 (40d)",
            "deployed_at_utc": "2026-12-10T03:09:09Z",
            "models_dir": "/work/orion-hft/models/toxshield-v2",
            "model_shas": {"MU": "e233fca9", "SKHYNIX": "e3d8320b"},
            "synced_at_utc": "2026-12-10T14:07:36Z",
            "fills_total": 8850,
            "rounds_total": 4500,
            "stops_total": 110,
            "tox_snapshots_total": 76,
            "post_deploy": {
              "window_label": "上线后 (2026-12-10 03:09 UTC+)",
              "rounds": 41,
              "stops": 0,
              "stop_rate_pct": 0.0,
              "net_pnl_usd": 0.329,
              "stops_net_pnl_usd": 0.0,
              "mean_net_bp": 2.085,
              "maker_exit_pct": 100.0,
              "inflight_rounds": 22
            },
            "latest_day": {
              "window_label": "2026-12-10",
              "rounds": 52,
              "stops": 0,
              "stop_rate_pct": 0.0,
              "net_pnl_usd": 0.382,
              "stops_net_pnl_usd": 0.0,
              "mean_net_bp": 1.928,
              "maker_exit_pct": 100.0,
              "inflight_rounds": 25
            },
            "eval_window": {
              "window_label": "上线后 (2026-12-10 03:09 UTC+)",
              "rounds": 41,
              "stops": 0,
              "stop_rate_pct": 0.0,
              "net_pnl_usd": 0.329,
              "stops_net_pnl_usd": 0.0,
              "mean_net_bp": 2.085,
              "maker_exit_pct": 100.0,
              "inflight_rounds": 22
            },
            "daily_rollups": [
              {
                "date": "2026-12-10",
                "rounds": 52,
                "stops": 0,
                "stop_rate_pct": 0.0,
                "net_pnl_usd": 0.382,
                "stops_net_pnl_usd": 0.0,
                "mean_net_bp": 1.928,
                "maker_exit_pct": 100.0
              }
            ],
            "drift": {
              "state": "HEALTHY",
              "live_net_bps": 2.085,
              "replay_net_bps": -0.41,
              "delta_bps": 2.495,
              "summary": "实盘与回测对齐良好"
            }
          },
          "failure_modes": [
            {
              "mode": "SLOW_DRIFT_BLEED",
              "label": "持仓慢漂移止损 (Exit Head 靶点)",
              "events": 9,
              "rounds": 12,
              "loss_usd": -0.9287
            }
          ],
          "bad_cases": [
            {
              "event_id": "bc_20261210_15",
              "date": "2026-12-10",
              "utc_time": "13:29:44.137",
              "symbol": "MU",
              "side": "BUY",
              "rounds_count": 1,
              "hold_sec": 17.1,
              "net_pnl_usd": -0.089,
              "worst_net_bp": -40.64,
              "is_inflight": false,
              "cancel_rtt_p90_ms": 2.0,
              "is_post_deploy": true,
              "failure_mode": "SLOW_DRIFT_BLEED",
              "diagnosis": "持仓 17.1s 慢漂移恶化止损",
              "rescued_by_v3": null,
              "v3_counterfactual": null
            }
          ],
          "runs": [
            {
              "run_id": "20261210_v3_best_pair",
              "updated_at_utc": "2026-12-10T07:16:00Z",
              "overall_state": "DONE",
              "current_step": "05_emit_report",
              "steps": [
                {"key": "01_sync_live_feedback", "label": "01 Live Sync", "state": "done", "updated_at_utc": null, "elapsed_sec": 3.2, "reused": false}
              ],
              "verdict": "CANDIDATE_READY",
              "winner_arm": "V3_best_pair",
              "live_champion_arm": "V2_cross_accel_gbdt",
              "delta_vs_live_usd": 0.5247,
              "gate1_pass_count": 2,
              "gate1_total_count": 2,
              "winner_shas": {"MU": "867211d0", "SKHYNIX": "543234bb"},
              "promotion_bundle_dir": null,
              "colab_usage": null,
              "oos_window_label": "Strict OOS",
              "multiday_window_label": "4-Day OOS",
              "arms": [
                {
                  "arm": "V2_cross_accel_gbdt",
                  "role": "LIVE",
                  "is_live_champion": true,
                  "is_winner": false,
                  "net_1_2ms": -0.5804,
                  "net_2_5ms": -0.8339,
                  "mean_oos_net_usd": -0.7072,
                  "mean_oos_net_bps": -0.41,
                  "multiday_mean_net_usd": -1.3405,
                  "max_dd_usd": 1.4026,
                  "stops_total": 7,
                  "events_rescued": 3,
                  "events_total": 9,
                  "usd_saved": 0.6791,
                  "per_symbol": [
                    {"symbol": "MU", "net_1_2ms": 0.2333, "net_2_5ms": -0.0465, "net_bps_1_2ms": 0.312, "stops_1_2ms": 1, "maker_pct": 99.3}
                  ]
                },
                {
                  "arm": "V3_best_pair",
                  "role": "WINNER",
                  "is_live_champion": false,
                  "is_winner": true,
                  "net_1_2ms": -0.0124,
                  "net_2_5ms": -0.3525,
                  "mean_oos_net_usd": -0.1825,
                  "mean_oos_net_bps": -0.103,
                  "multiday_mean_net_usd": -0.8412,
                  "max_dd_usd": 0.7018,
                  "stops_total": 5,
                  "events_rescued": 8,
                  "events_total": 9,
                  "usd_saved": 1.2282,
                  "per_symbol": []
                }
              ],
              "feature_gains": {"MU": ["h3_bleed_pressure_bps (839k)"]},
              "report_excerpt": "# V3_best_pair"
            }
          ],
          "campaigns": [],
          "memory": [
            {"id": "1656eb897505", "category": "VERIFIED", "timestamp": "2026-12-10T04:01:34Z", "task_ref": "tsk_1", "bucket": "research", "text": "V2 OOS verified"}
          ],
          "experiments": []
        }
        """
        let snap = try FlywheelStore.decodeSnapshot(from: Data(json.utf8))
        XCTAssertEqual(snap.schema, "loop-flywheel-ui/2")
        XCTAssertEqual(snap.liveChampion.arm, "V2_cross_accel_gbdt")
        XCTAssertEqual(snap.liveChampion.postDeploy.rounds, 41)
        XCTAssertEqual(snap.liveChampion.drift.state, "HEALTHY")
        XCTAssertEqual(snap.scheduler.countdownText, "10h 18m")
        XCTAssertEqual(snap.badCases.first?.isPostDeploy, true)
        XCTAssertEqual(snap.runs.first?.winnerRow?.arm, "V3_best_pair")
        XCTAssertEqual(snap.runs.first?.winnerRow?.rescuedSummaryText, "8/9 · $1.23")
        XCTAssertEqual(snap.runs.first?.liveChampionRow?.arm, "V2_cross_accel_gbdt")
    }

    func testDecodesDataPrepSnapshotWithActiveRunAndHFTTape() throws {
        let json = """
        {
          "schema_version": "1",
          "generated_at_utc": "2026-12-11T01:15:05Z",
          "host_ready": true,
          "recorder_bin": "/home/tinzleung/.local/bin/orion-mkt-recorder",
          "replay_bin": "/home/tinzleung/.local/bin/hft-replay",
          "cold_sync": {
            "cold_root": "/cold/orion-market-data/v2-multi-venue",
            "cold_root_exists": true,
            "latest_utc_date": "2026-12-11",
            "latest_utc_hour": "00",
            "timer_enabled": true,
            "service_running": false,
            "last_sync_utc": "Fri 2026-12-11 01:00:00 UTC",
            "next_sync_utc": "Fri 2026-12-11 01:30:00 UTC"
          },
          "daily_schedule": {
            "enabled": true,
            "utc_time": "01:15",
            "include_parquet": true,
            "include_tape": true,
            "symbols": ["BTC", "ETH"],
            "threads": 16,
            "timer_active": true,
            "next_trigger_utc": "Sat 2026-12-12 01:15:00 UTC",
            "last_trigger_utc": null
          },
          "active_run": {
            "run_id": "dp_1765415700",
            "dataset_id": "daily-20261210",
            "start_utc": "2026-12-10T00:00:00+00:00",
            "end_utc": "2026-12-11T00:00:00+00:00",
            "symbols": ["BTC", "ETH"],
            "threads": 16,
            "include_parquet": true,
            "include_tape": true,
            "status": "running",
            "current_step": "tape",
            "started_at": "2026-12-11T01:15:00Z",
            "finished_at": null,
            "elapsed_secs": 42,
            "error": null,
            "owner_pid": 12345,
            "steps": [
              {"key": "stage", "label": "01 Stage", "status": "done", "started_at": null, "finished_at": null, "elapsed_secs": 8, "detail": "ok", "error": null},
              {"key": "tape", "label": "06 HFTTAPE", "status": "running", "started_at": null, "finished_at": null, "elapsed_secs": null, "detail": null, "error": null}
            ]
          },
          "recent_runs": [],
          "datasets": [
            {
              "dataset_id": "daily-20261209",
              "sealed": true,
              "has_raw": true,
              "has_parquet": true,
              "has_tape": true,
              "has_qa": true,
              "has_gaps": true,
              "files": 120,
              "rows": 5000000,
              "bytes": 1073741824,
              "unreadable": 0,
              "generated_at_utc": "2026-12-10T01:22:00Z",
              "window_start_utc": "2026-12-09T00:00:00Z",
              "window_end_utc": "2026-12-10T00:00:00Z"
            }
          ]
        }
        """
        let dp = try FlywheelStore.decodeDataPrepSnapshot(from: Data(json.utf8))
        XCTAssertTrue(dp.hostReady)
        XCTAssertEqual(dp.coldSync.latestUTCDate, "2026-12-11")
        XCTAssertEqual(dp.dailySchedule.utcTime, "01:15")
        XCTAssertTrue(dp.dailySchedule.includeTape)
        XCTAssertEqual(dp.activeRun?.datasetID, "daily-20261210")
        XCTAssertEqual(dp.activeRun?.steps.last?.key, "tape")
        XCTAssertEqual(dp.datasets.first?.sealed, true)
        XCTAssertEqual(dp.datasets.first?.hasTape, true)
    }

    func testDispatchClientMakeSubmitTaskArgumentsEncodesReadOnlyAndCapsuleID() {
        let roArgs = DispatchClient.makeSubmitTaskArguments(
            workspace: "/work/dev/orion-hft",
            provider: "pi",
            model: "gemini-4-neon",
            effort: "high",
            prompt: "执行上线前只读一致性预检",
            title: "上线前只读预检",
            project: "orion-hft",
            parentTaskID: nil,
            continueSession: false,
            capsuleID: "strategy-dev",
            readOnly: true
        )
        XCTAssertEqual(roArgs["provider"] as? String, "pi")
        XCTAssertEqual(roArgs["capsule_id"] as? String, "strategy-dev")
        XCTAssertEqual(roArgs["read_only"] as? Bool, true)

        let rwArgs = DispatchClient.makeSubmitTaskArguments(
            workspace: "/work/dev/orion-hft",
            provider: "pi",
            prompt: "常规开发任务",
            title: nil,
            project: nil,
            parentTaskID: nil,
            continueSession: false
        )
        XCTAssertNil(rwArgs["read_only"])
    }
}
