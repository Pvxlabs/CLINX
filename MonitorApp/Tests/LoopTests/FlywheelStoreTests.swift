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
}
