#!/usr/bin/env python3
"""flywheel_control.py — Dynamic Spec-Driven Control Plane, Bad-Case Miner,
Live-vs-Replay Drift Sentinel, Outer-Loop Campaign Launcher, and Memory Feedback
for Loop Flywheel UI & CLI.

Strictly read-only toward Tokyo live production and /cold/orion-market-data.
"""
from __future__ import annotations

import argparse
import fcntl
import hashlib
import json
import os
import re
import sqlite3
import subprocess
import sys
from collections import defaultdict
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

DEFAULT_SPEC = Path("/hot/orion-research/toxshield-flywheel/manifest/flywheel_spec_v3.json")

STAGE_LABELS = [
    ("01_sync_live_feedback", "01 Live Sync"),
    ("02_build_dataset", "02 Dataset"),
    ("03_colab_train", "03 Colab GPU"),
    ("04_golden_and_arena", "04 Arena"),
    ("05_emit_report", "05 Verdict"),
]


def utc_now() -> datetime:
    return datetime.now(timezone.utc)


def utc_now_iso() -> str:
    return utc_now().strftime("%Y-%m-%dT%H:%M:%SZ")


def read_json(path: Path) -> Any:
    try:
        return json.loads(path.read_text(encoding="utf-8")) if path.is_file() else None
    except Exception:
        return None


def parse_iso_ts(raw: str | None) -> float | None:
    if not raw:
        return None
    s = raw.strip()
    if not s:
        return None
    try:
        if s.endswith("Z"):
            s = s[:-1] + "+00:00"
        return datetime.fromisoformat(s).timestamp()
    except Exception:
        return None


def sha256_file(path: Path) -> str | None:
    if not path.is_file():
        return None
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(65536), b""):
            h.update(chunk)
    return h.hexdigest()


def discover_instances(active_spec_path: Path) -> list[dict[str, Any]]:
    search_root = Path("/hot/orion-research")
    found: dict[str, dict[str, Any]] = {}
    candidates: list[Path] = []
    if search_root.is_dir():
        for d in sorted(search_root.glob("*-flywheel")):
            m_dir = d / "manifest"
            if m_dir.is_dir():
                for name in ("flywheel_spec_v3.json", "flywheel_spec_v2.json", "flywheel_spec.json"):
                    cand = m_dir / name
                    if cand.is_file():
                        candidates.append(cand)
                        break
    if active_spec_path.is_file() and active_spec_path not in candidates:
        candidates.insert(0, active_spec_path)

    for sp in candidates:
        doc = read_json(sp) or {}
        fid = str(doc.get("flywheel_id") or sp.parent.parent.name)
        disp = str(doc.get("display_name") or fid)
        found[str(sp.resolve())] = {
            "flywheel_id": fid,
            "display_name": disp,
            "spec_path": str(sp.resolve()),
            "root_dir": str(doc.get("root_dir") or sp.parent.parent),
            "schema": str(doc.get("schema") or "flywheel/1"),
            "symbols": list(doc.get("symbols") or []),
            "is_selected": sp.resolve() == active_spec_path.resolve(),
        }
    return list(found.values())


def load_live_champion_config(spec: dict[str, Any], root: Path) -> dict[str, Any]:
    manifest_path = Path(
        spec.get("live_champion_manifest")
        or (root / "manifest" / "live_champion.json")
    )
    doc = read_json(manifest_path) or {}
    models_dir = Path(
        doc.get("models_dir")
        or spec.get("paths", {}).get("live_champion_models_dir")
        or "/work/orion-hft/models/toxshield-v2"
    )
    if not models_dir.is_dir():
        models_dir = Path(spec.get("paths", {}).get("champion_models_dir") or "/work/orion-hft/models/toxshield-v1")

    symbols = list(doc.get("target_symbols") or spec.get("symbols") or ["MU", "SKHYNIX"])
    shas: dict[str, str] = {}
    for sym in symbols:
        m_file = models_dir / f"{sym}_toxshield_model.json"
        digest = sha256_file(m_file)
        if digest:
            shas[sym] = digest

    return {
        "flywheel_id": str(doc.get("flywheel_id") or spec.get("flywheel_id") or "toxshield-leadmm"),
        "display_name": str(doc.get("display_name") or spec.get("display_name") or "ToxShield · LeadMM"),
        "arm": str(doc.get("arm") or "V2_cross_accel_gbdt"),
        "version_label": str(doc.get("version_label") or "LeadMM v1.1.6 · ToxShield v2 (40d)"),
        "deployed_at_utc": str(doc.get("deployed_at_utc") or "2026-12-10T03:09:09Z"),
        "models_dir": str(models_dir),
        "legacy_anchor_arm": str(doc.get("legacy_anchor_arm") or "Champion_v1"),
        "symbols": symbols,
        "model_shas": shas,
        "timer_unit": str(doc.get("timer_unit") or "orion-toxshield-flywheel.timer"),
        "service_unit": str(doc.get("service_unit") or "orion-toxshield-flywheel.service"),
    }


def probe_lock_held(lock_path: Path) -> bool:
    if not lock_path.exists():
        return False
    try:
        fh = lock_path.open("a+")
        try:
            fcntl.flock(fh.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
            fcntl.flock(fh.fileno(), fcntl.LOCK_UN)
            return False
        except BlockingIOError:
            return True
        finally:
            fh.close()
    except Exception:
        return False


def probe_scheduler(timer_unit: str, service_unit: str, lock_path: Path) -> dict[str, Any]:
    lock_held = probe_lock_held(lock_path)
    props: dict[str, dict[str, str]] = {timer_unit: {}, service_unit: {}}
    try:
        for unit in (timer_unit, service_unit):
            res = subprocess.run(
                [
                    "systemctl", "--user", "show", unit,
                    "-p", "UnitFileState,ActiveState,SubState,Result,NextElapseUSecRealtime,LastTriggerUSec",
                ],
                capture_output=True, text=True, timeout=3, check=False,
            )
            if res.returncode == 0:
                for line in res.stdout.splitlines():
                    if "=" in line:
                        k, v = line.split("=", 1)
                        props[unit][k.strip()] = v.strip()
    except Exception:
        pass

    t_p = props[timer_unit]
    s_p = props[service_unit]
    timer_active = t_p.get("ActiveState") == "active"
    svc_running = s_p.get("ActiveState") in ("activating", "active") or lock_held

    def parse_systemd_ts(raw_val: str) -> float | None:
        if not raw_val or raw_val in ("n/a", "0"):
            return None
        if raw_val.isdigit():
            return int(raw_val) / 1_000_000.0
        r = subprocess.run(["date", "-u", "-d", raw_val, "+%s"], capture_output=True, text=True, timeout=2, check=False)
        return float(r.stdout.strip()) if r.returncode == 0 and r.stdout.strip() else None

    ts_next = parse_systemd_ts(t_p.get("NextElapseUSecRealtime", ""))
    ts_last = parse_systemd_ts(t_p.get("LastTriggerUSec", ""))
    next_utc = datetime.fromtimestamp(ts_next, tz=timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ") if ts_next else None
    sec_until = max(0, int(ts_next - utc_now().timestamp())) if ts_next else None
    last_utc = datetime.fromtimestamp(ts_last, tz=timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ") if ts_last else None

    return {
        "timer_unit": timer_unit,
        "service_unit": service_unit,
        "timer_enabled": timer_active or t_p.get("UnitFileState") == "enabled",
        "service_running": svc_running,
        "lock_held": lock_held,
        "service_result": s_p.get("Result") or "success",
        "next_trigger_utc": next_utc,
        "seconds_until_next": sec_until,
        "last_trigger_utc": last_utc,
    }


def parse_rescued_events_from_report(report_path: Path) -> dict[str, dict[str, Any]]:
    out: dict[str, dict[str, Any]] = {}
    if not report_path.is_file():
        return out
    try:
        for line in report_path.read_text(encoding="utf-8", errors="replace").splitlines():
            if not line.startswith("| ") or "UTC Time" in line or "---" in line:
                continue
            cols = [c.strip() for c in line.strip("|").split("|")]
            if len(cols) >= 11 and re.match(r"^\d{2}:\d{2}:\d{2}", cols[0]):
                utc_t = cols[0]
                sym = cols[1].strip("` ")
                v2_cell = cols[7]
                v3_hold_cell = cols[9]
                v3_full_cell = cols[10]
                rescued_v3 = any(
                    tag in v3_full_cell or tag in v3_hold_cell
                    for tag in ("C/", "/C", "ESC", "Esc", "esc", "W/", "URG")
                )
                out[f"{utc_t}_{sym}"] = {
                    "v2_action": v2_cell,
                    "v3_action": v3_full_cell,
                    "rescued_by_v3": rescued_v3,
                }
    except Exception:
        pass
    return out


def analyze_live_and_mine_bad_cases(
    root: Path,
    live_cfg: dict[str, Any],
    champion_replay_oos: dict[str, Any] | None,
    latest_report_path: Path | None,
) -> tuple[dict[str, Any], list[dict[str, Any]], list[dict[str, Any]]]:
    fb_dir = root / "data" / "live_feedback"
    summary_doc = read_json(fb_dir / "live_feedback_summary.json") or {}
    rounds_file = fb_dir / "live_rounds.jsonl"
    raw_dir = fb_dir / "raw"

    deploy_ts_ms = int((parse_iso_ts(live_cfg["deployed_at_utc"]) or 0.0) * 1000)

    tox_fill_count = 0
    if raw_dir.is_dir():
        for tf in raw_dir.glob("tox-fills-*.jsonl"):
            try:
                with tf.open("r", encoding="utf-8") as f:
                    tox_fill_count += sum(1 for ln in f if ln.strip())
            except Exception:
                pass

    rounds: list[dict[str, Any]] = []
    if rounds_file.is_file():
        try:
            with rounds_file.open("r", encoding="utf-8") as f:
                for line in f:
                    s = line.strip()
                    if s:
                        rounds.append(json.loads(s))
        except Exception:
            pass

    def summarize_bucket(rows: list[dict[str, Any]], label: str) -> dict[str, Any]:
        n = len(rows)
        if n == 0:
            return {
                "window_label": label,
                "rounds": 0,
                "stops": 0,
                "stop_rate_pct": 0.0,
                "net_pnl_usd": 0.0,
                "stops_net_pnl_usd": 0.0,
                "mean_net_bp": 0.0,
                "maker_exit_pct": 0.0,
                "inflight_rounds": 0,
            }
        stops = [r for r in rows if r.get("is_stop")]
        net_usd = sum(float(r.get("net_pnl_usd") or 0.0) for r in rows)
        stops_usd = sum(float(r.get("net_pnl_usd") or 0.0) for r in stops)
        notional_sum = sum(max(1e-9, float(r.get("notional_usd") or 0.0)) for r in rows)
        weighted_bp = (net_usd / notional_sum) * 10_000.0 if notional_sum > 1e-6 else (
            sum(float(r.get("true_net_bp") or 0.0) for r in rows) / n
        )
        maker_exits = sum(1 for r in rows if r.get("exit_maker"))
        inflight = sum(1 for r in rows if r.get("is_inflight"))
        return {
            "window_label": label,
            "rounds": n,
            "stops": len(stops),
            "stop_rate_pct": round((len(stops) / n) * 100.0, 2),
            "net_pnl_usd": round(net_usd, 4),
            "stops_net_pnl_usd": round(stops_usd, 4),
            "mean_net_bp": round(weighted_bp, 3),
            "maker_exit_pct": round((maker_exits / n) * 100.0, 1),
            "inflight_rounds": inflight,
        }

    by_date: dict[str, list[dict[str, Any]]] = defaultdict(list)
    post_deploy_rows: list[dict[str, Any]] = []
    for r in rounds:
        d = str(r.get("date") or "")
        if d:
            by_date[d].append(r)
        if deploy_ts_ms > 0 and int(r.get("open_ts_ms") or 0) >= deploy_ts_ms:
            post_deploy_rows.append(r)

    sorted_dates = sorted(by_date.keys(), reverse=True)
    daily_rollups = []
    for d in sorted_dates[:7]:
        row_sum = summarize_bucket(by_date[d], d)
        row_sum["date"] = d
        daily_rollups.append(row_sum)

    post_stats = summarize_bucket(post_deploy_rows, f"上线后 ({live_cfg['deployed_at_utc'][:16].replace('T', ' ')} UTC+)")
    latest_date = sorted_dates[0] if sorted_dates else "—"
    latest_day_stats = summarize_bucket(by_date.get(latest_date, []), latest_date)

    eval_stats = post_stats
    if post_stats["rounds"] < 25:
        for d in sorted_dates:
            cand = summarize_bucket(by_date[d], f"最近完整交易日 ({d})")
            if cand["rounds"] >= 25:
                eval_stats = cand
                break

    rep_bps = float((champion_replay_oos or {}).get("mean_oos_net_bps") or -0.410)
    rep_stops_pct = float((champion_replay_oos or {}).get("stop_rate_pct") or 1.75)
    live_bps = float(eval_stats["mean_net_bp"])
    delta_bps = round(live_bps - rep_bps, 3)

    if post_stats["rounds"] < 25:
        drift_state = "WARMING_UP"
        drift_summary = (
            f"线上 {live_cfg['arm']} 已部署（样本积累中：{post_stats['rounds']} 轮 / {tox_fill_count} 条特征快照）；"
            f"参考 {eval_stats['window_label']} 实盘 {live_bps:+.2f} bp vs 回测 {rep_bps:+.2f} bp（偏差 {delta_bps:+.2f} bp）"
        )
    elif delta_bps < -0.45 or eval_stats["stop_rate_pct"] > rep_stops_pct * 2.0 + 2.0:
        drift_state = "DRIFT_ALERT"
        drift_summary = (
            f"实盘显著劣化：{live_bps:+.2f} bp（回测预期 {rep_bps:+.2f} bp，偏差 {delta_bps:+.2f} bp），"
            f"止损率 {eval_stats['stop_rate_pct']:.1f}%，建议立即启动外环进化"
        )
    elif delta_bps < -0.20 or eval_stats["stop_rate_pct"] > rep_stops_pct * 1.5 + 1.0:
        drift_state = "WATCH"
        drift_summary = (
            f"轻度负向漂移：实盘 {live_bps:+.2f} bp vs 回测 {rep_bps:+.2f} bp（{delta_bps:+.2f} bp），"
            f"持续观察残余止损切片"
        )
    else:
        drift_state = "HEALTHY"
        drift_summary = (
            f"实盘与回测对齐良好：实盘 {live_bps:+.2f} bp vs 回测 {rep_bps:+.2f} bp（{delta_bps:+.2f} bp），"
            f"止损率 {eval_stats['stop_rate_pct']:.1f}%"
        )

    recent_cut_dates = set(sorted_dates[:2])
    candidate_bad = [
        r for r in rounds
        if (str(r.get("date")) in recent_cut_dates or (deploy_ts_ms > 0 and int(r.get("open_ts_ms") or 0) >= deploy_ts_ms))
        and (r.get("is_stop") or float(r.get("true_net_bp") or 0.0) <= -15.0)
    ]
    candidate_bad.sort(key=lambda r: int(r.get("open_ts_ms") or 0))

    clusters: list[list[dict[str, Any]]] = []
    for r in candidate_bad:
        ts = int(r.get("open_ts_ms") or 0)
        if clusters and abs(ts - int(clusters[-1][-1].get("open_ts_ms") or 0)) <= 5000:
            clusters[-1].append(r)
        else:
            clusters.append([r])

    report_map = parse_rescued_events_from_report(latest_report_path) if latest_report_path else {}

    bad_cases: list[dict[str, Any]] = []
    mode_agg: dict[str, dict[str, Any]] = defaultdict(lambda: {"count": 0, "rounds": 0, "loss_usd": 0.0})

    for idx, grp in enumerate(clusters):
        first = grp[0]
        syms = sorted({str(x.get("symbol")) for x in grp})
        sym_str = "+".join(syms)
        open_ms = int(first.get("open_ts_ms") or 0)
        dt = datetime.fromtimestamp(open_ms / 1000.0, tz=timezone.utc)
        utc_hms = dt.strftime("%H:%M:%S.") + f"{open_ms % 1000:03d}"
        date_s = dt.strftime("%Y-%m-%d")
        max_hold_s = max(float(x.get("hold_ms") or 0.0) / 1000.0 for x in grp)
        loss_usd = sum(float(x.get("net_pnl_usd") or 0.0) for x in grp)
        worst_bp = min(float(x.get("true_net_bp") or 0.0) for x in grp)
        any_inflight = any(bool(x.get("is_inflight")) for x in grp)
        max_rtt_p90 = max(float(x.get("cancel_rtt_p90_ms") or 0.0) for x in grp)
        is_post_deploy = deploy_ts_ms > 0 and open_ms >= deploy_ts_ms

        if len(syms) > 1:
            mode = "CROSS_ASSET_BURST"
            diag = "MU+SKHYNIX 跨品种共振扫单 → 强化跨资产冲击特征 f39 与同步紧急退避"
        elif max_hold_s >= 15.0:
            mode = "SLOW_DRIFT_BLEED"
            diag = f"持仓 {max_hold_s:.1f}s 慢漂移恶化止损 → 持仓期 exit_head 被动 Maker 提前偏置平仓"
        elif any_inflight and max_rtt_p90 >= 250.0:
            mode = "INFLIGHT_CANCEL_RACE"
            diag = f"撤单尾延迟 p90={max_rtt_p90:.0f}ms 在途逆向成交 → 提前 500ms 跨所加速度门控"
        else:
            mode = "FLASH_SWEEP"
            diag = f"{max_hold_s:.1f}s 瞬时逆向击穿 → 缩短反应子网格与非对称尾部 tail_head 报价退避"

        rep_hit = report_map.get(f"{utc_hms}_{syms[0]}")
        rescued = bool(rep_hit["rescued_by_v3"]) if rep_hit else None
        v3_note = rep_hit["v3_action"] if rep_hit else None

        mode_agg[mode]["count"] += 1
        mode_agg[mode]["rounds"] += len(grp)
        mode_agg[mode]["loss_usd"] += loss_usd

        bad_cases.append({
            "event_id": f"bc_{date_s.replace('-', '')}_{idx+1:02d}",
            "date": date_s,
            "utc_time": utc_hms,
            "symbol": sym_str,
            "side": str(first.get("side") or ""),
            "rounds_count": len(grp),
            "hold_sec": round(max_hold_s, 1),
            "net_pnl_usd": round(loss_usd, 4),
            "worst_net_bp": round(worst_bp, 2),
            "is_inflight": any_inflight,
            "cancel_rtt_p90_ms": round(max_rtt_p90, 0),
            "is_post_deploy": is_post_deploy,
            "failure_mode": mode,
            "diagnosis": diag,
            "rescued_by_v3": rescued,
            "v3_counterfactual": v3_note,
        })

    bad_cases.sort(key=lambda x: (not x["is_post_deploy"], x["date"] != latest_date, x["net_pnl_usd"]))

    mode_labels = {
        "SLOW_DRIFT_BLEED": "持仓慢漂移止损 (Exit Head 靶点)",
        "FLASH_SWEEP": "瞬时逆向扫单 (Shock Gate 靶点)",
        "INFLIGHT_CANCEL_RACE": "撤单尾延迟在途成交 (Lead Accel 靶点)",
        "CROSS_ASSET_BURST": "跨品种联动冲击 (Cross-Asset 靶点)",
    }
    failure_modes = [
        {
            "mode": m,
            "label": mode_labels.get(m, m),
            "events": info["count"],
            "rounds": info["rounds"],
            "loss_usd": round(info["loss_usd"], 4),
        }
        for m, info in sorted(mode_agg.items(), key=lambda kv: kv[1]["loss_usd"])
    ]

    try:
        (fb_dir / "bad_cases_latest.json").write_text(
            json.dumps(
                {
                    "generated_at_utc": utc_now_iso(),
                    "live_champion_arm": live_cfg["arm"],
                    "deployed_at_utc": live_cfg["deployed_at_utc"],
                    "failure_modes": failure_modes,
                    "bad_cases": bad_cases[:20],
                },
                indent=2,
                ensure_ascii=False,
            ) + "\n",
            encoding="utf-8",
        )
    except Exception:
        pass

    live_status = {
        "arm": live_cfg["arm"],
        "version_label": live_cfg["version_label"],
        "deployed_at_utc": live_cfg["deployed_at_utc"],
        "models_dir": live_cfg["models_dir"],
        "model_shas": live_cfg["model_shas"],
        "synced_at_utc": summary_doc.get("synced_at_utc"),
        "fills_total": int(summary_doc.get("fills_total") or 0),
        "rounds_total": len(rounds) or int(summary_doc.get("rounds_total") or 0),
        "stops_total": int(summary_doc.get("stops_total") or 0),
        "tox_snapshots_total": tox_fill_count,
        "post_deploy": post_stats,
        "latest_day": latest_day_stats,
        "eval_window": eval_stats,
        "daily_rollups": daily_rollups,
        "drift": {
            "state": drift_state,
            "live_net_bps": live_bps,
            "replay_net_bps": round(rep_bps, 3),
            "delta_bps": delta_bps,
            "summary": drift_summary,
        },
    }
    return live_status, bad_cases[:12], failure_modes


def extract_feature_gains_from_report(report_path: Path) -> dict[str, list[str]]:
    gains: dict[str, list[str]] = {}
    if not report_path.is_file():
        return gains
    try:
        for line in report_path.read_text(encoding="utf-8", errors="replace").splitlines():
            m = re.match(r"^- \*\*`([A-Z0-9]+)`\*\*:\s*(.+)$", line.strip())
            if m:
                sym = m.group(1)
                feats = re.findall(r"`([a-z0-9_]+)`\s*\((\d+)\)", m.group(2))
                if feats:
                    gains[sym] = [f"{name} ({int(val)//1000}k)" for name, val in feats[:5]]
    except Exception:
        pass
    return gains


def collect_runs(root: Path, live_cfg: dict[str, Any]) -> tuple[list[dict[str, Any]], dict[str, Any] | None, Path | None]:
    runs_dir = root / "runs"
    if not runs_dir.is_dir():
        return [], None, None

    live_arm = live_cfg["arm"]
    legacy_arm = live_cfg["legacy_anchor_arm"]
    parsed_runs: list[tuple[float, dict[str, Any]]] = []
    champion_replay_ref: dict[str, Any] | None = None
    latest_report_path: Path | None = None

    global_4d_by_arm: dict[str, dict[str, Any]] = defaultdict(dict)
    for rp in sorted(runs_dir.iterdir(), key=lambda p: p.name):
        r_dir = rp / "results"
        if not r_dir.is_dir():
            continue
        for fp in sorted(r_dir.glob("*multiday*_batch.json"), key=lambda p: p.stat().st_mtime):
            doc = read_json(fp)
            if doc and isinstance(doc.get("results"), list):
                for row in doc["results"]:
                    if isinstance(row, dict) and row.get("config_name"):
                        lat = float(row.get("cancel_latency_ms") or 0.0)
                        lk = "1.2" if abs(lat - 1.2) < 0.2 else "2.5"
                        global_4d_by_arm[str(row["config_name"])][lk] = row

    def parse_g2_metrics(entry: Any) -> tuple[int | None, int | None, float | None]:
        if not isinstance(entry, dict):
            return None, None, None
        ev_rescued: int | None = None
        ev_total: int | None = None
        if entry.get("events_joint_cancel_or_maker_escaped") is not None or entry.get("events_cancelled") is not None:
            ev_rescued = int(
                entry["events_joint_cancel_or_maker_escaped"]
                if entry.get("events_joint_cancel_or_maker_escaped") is not None
                else (entry.get("events_cancelled") or 0)
            )
            ev_total = int(entry.get("events_total") or 7)
        else:
            frac = entry.get("ev_joint_c_or_esc") or entry.get("ev_joint") or entry.get("ev_cancel")
            if isinstance(frac, str) and "/" in frac:
                num_s, den_s = frac.split("/", 1)
                if num_s.strip().isdigit() and den_s.strip().isdigit():
                    ev_rescued = int(num_s.strip())
                    ev_total = int(den_s.strip())
        usd_val: float | None = None
        for uk in (
            "stop_loss_usd_saved_joint_cancel_plus_maker_escape",
            "usd_joint",
            "stop_loss_usd_covered_by_cancel",
            "usd_cancel",
        ):
            if entry.get(uk) is not None:
                usd_val = round(float(entry[uk]), 4)
                break
        return ev_rescued, ev_total, usd_val

    for run_path in sorted(runs_dir.iterdir(), key=lambda p: p.name, reverse=True):
        if not run_path.is_dir():
            continue
        status_doc = read_json(run_path / "STATUS.json") or {}
        verdict_doc = read_json(run_path / "arena_verdict.json")
        report_md_path = run_path / "ARENA_REPORT.md"
        evidence_md_path = run_path / "EVIDENCE.md"

        results_dir = run_path / "results"
        oos_batch = read_json(results_dir / "arena_strict_oos_1209_batch.json")
        oos_batch_mtime: float | None = (
            (results_dir / "arena_strict_oos_1209_batch.json").stat().st_mtime
            if oos_batch and (results_dir / "arena_strict_oos_1209_batch.json").is_file()
            else None
        )
        if not oos_batch and results_dir.is_dir():
            oos_files = sorted(results_dir.glob("*strict_oos*_batch.json"), key=lambda p: p.stat().st_mtime)
            merged_oos: list[dict[str, Any]] = []
            for fp in oos_files:
                doc = read_json(fp)
                if doc and isinstance(doc.get("results"), list):
                    merged_oos.extend(r for r in doc["results"] if isinstance(r, dict))
                    oos_batch_mtime = fp.stat().st_mtime
            if merged_oos:
                oos_batch = {"results": merged_oos}

        m4d_batch = read_json(results_dir / "arena_multiday_1206_1209_batch.json")
        if not m4d_batch and results_dir.is_dir():
            m4d_files = sorted(results_dir.glob("*multiday*_batch.json"), key=lambda p: p.stat().st_mtime)
            merged_m4d: list[dict[str, Any]] = []
            for fp in m4d_files:
                doc = read_json(fp)
                if doc and isinstance(doc.get("results"), list):
                    merged_m4d.extend(r for r in doc["results"] if isinstance(r, dict))
            if merged_m4d:
                m4d_batch = {"results": merged_m4d}

        g2_fallback: dict[str, Any] = {}
        if results_dir.is_dir():
            for fp in sorted(results_dir.glob("gate2*_summary.json"), key=lambda p: p.stat().st_mtime):
                doc = read_json(fp)
                if isinstance(doc, dict):
                    inner = doc.get("summary") if isinstance(doc.get("summary"), dict) else doc
                    for k, v in inner.items():
                        if isinstance(v, dict):
                            g2_fallback[str(k)] = v

        promo_manifest_path = run_path / "promotion_bundle" / "promotion_manifest.json"
        promo_manifest = read_json(promo_manifest_path)

        raw_steps = status_doc.get("steps") or {}
        steps = []
        for prefix, label in STAGE_LABELS:
            matched = next(((k, v) for k, v in raw_steps.items() if k.startswith(prefix) and isinstance(v, dict)), None)
            if matched:
                det = matched[1].get("detail") or {}
                steps.append({
                    "key": prefix,
                    "label": label,
                    "state": str(matched[1].get("state") or "idle"),
                    "updated_at_utc": matched[1].get("updated_at_utc"),
                    "elapsed_sec": det.get("elapsed_sec"),
                    "reused": bool(det.get("reused", False)),
                })
            elif verdict_doc or oos_batch:
                steps.append({
                    "key": prefix,
                    "label": label,
                    "state": "done",
                    "updated_at_utc": None,
                    "elapsed_sec": None,
                    "reused": False,
                })
            else:
                steps.append({
                    "key": prefix,
                    "label": label,
                    "state": "idle",
                    "updated_at_utc": None,
                    "elapsed_sec": None,
                    "reused": False,
                })

        arms_table: list[dict[str, Any]] = []
        verdict_str = "PENDING"
        winner_arm: str | None = None
        gen_utc = status_doc.get("updated_at_utc")
        g1_pass, g1_total = 0, 0
        winner_shas: dict[str, str] = {}
        promo_dir: str | None = None
        colab_usage = None
        feature_gains: dict[str, list[str]] = {}
        oos_window_label = "Strict OOS"
        multiday_window_label = "4-Day OOS"

        if verdict_doc:
            verdict_str = str(verdict_doc.get("verdict") or "DONE")
            winner_arm = verdict_doc.get("winner_arm")
            gen_utc = verdict_doc.get("generated_at_utc") or gen_utc
            colab_usage = verdict_doc.get("colab_usage")
            pb = verdict_doc.get("promotion_bundle") or {}
            if isinstance(pb, dict) and pb.get("bundle_dir"):
                promo_dir = str(pb["bundle_dir"])

            wm = verdict_doc.get("winner_models") or {}
            for sym, info in wm.items():
                if isinstance(info, dict) and info.get("sha256"):
                    winner_shas[sym] = str(info["sha256"])

            for g in (verdict_doc.get("gate1_golden") or []):
                if isinstance(g, dict):
                    g1_total += 1
                    if g.get("passed"):
                        g1_pass += 1

            def index_gate3(rows_raw: Any) -> dict[str, dict[str, Any]]:
                idx_map: dict[str, dict[str, Any]] = defaultdict(dict)
                for r in (rows_raw or []):
                    if not isinstance(r, dict):
                        continue
                    cname = str(r.get("config_name") or "")
                    pms = float(r.get("place_ms") or r.get("cancel_latency_ms") or 0.0)
                    lat_k = "1.2" if abs(pms - 1.2) < 0.2 else ("2.5" if abs(pms - 2.5) < 0.2 else str(pms))
                    idx_map[cname][lat_k] = r
                return idx_map

            oos_rows = verdict_doc.get("gate3_strict_oos_1209")
            if not oos_rows:
                arena_s = read_json(run_path / "results" / "arena_summary.json") or {}
                oos_rows = arena_s.get("gate3_oos")
            m4d_rows = verdict_doc.get("gate3_multiday_1206_1209")

            by_oos = index_gate3(oos_rows)
            by_4d = index_gate3(m4d_rows)
            g2_all = verdict_doc.get("gate2_summary") or {}
            scores_by_arm = {
                str(s.get("arm")): s
                for s in (verdict_doc.get("all_challenger_scores") or [])
                if isinstance(s, dict) and s.get("arm")
            }

            ordered_names: list[str] = []
            for cand_name in [live_arm, winner_arm, legacy_arm] + list(scores_by_arm.keys()) + list(by_oos.keys()):
                if cand_name and cand_name not in ordered_names and (cand_name in by_oos or cand_name in scores_by_arm):
                    ordered_names.append(cand_name)

            for arm_name in ordered_names:
                sc = scores_by_arm.get(arm_name) or {}
                r12 = by_oos.get(arm_name, {}).get("1.2") or {}
                r25 = by_oos.get(arm_name, {}).get("2.5") or {}
                m12 = by_4d.get(arm_name, {}).get("1.2") or {}
                m25 = by_4d.get(arm_name, {}).get("2.5") or {}
                g2 = g2_all.get(arm_name) if isinstance(g2_all, dict) else None

                n12 = sc.get("net_1_2ms") if sc.get("net_1_2ms") is not None else r12.get("net_usd")
                n25 = sc.get("net_2_5ms") if sc.get("net_2_5ms") is not None else r25.get("net_usd")
                mean_usd = sc.get("mean_oos_net_usd")
                if mean_usd is None:
                    vals = [float(x) for x in (n12, n25) if x is not None]
                    mean_usd = sum(vals) / len(vals) if vals else 0.0
                mean_bps = sc.get("mean_oos_net_bps")
                if mean_bps is None:
                    bvals = [float(x) for x in (r12.get("net_bps"), r25.get("net_bps")) if x is not None]
                    mean_bps = sum(bvals) / len(bvals) if bvals else 0.0

                m4d_usd = sc.get("multiday_mean_net_usd")
                if m4d_usd is None:
                    mvals = [float(x) for x in (m12.get("net_usd"), m25.get("net_usd")) if x is not None]
                    m4d_usd = sum(mvals) / len(mvals) if mvals else None

                max_dd = max(
                    float(r12.get("max_dd_usd") or 0.0),
                    float(r25.get("max_dd_usd") or 0.0),
                )
                stops_cnt = int(r12.get("stop_triggers") or 0) + int(r25.get("stop_triggers") or 0)
                fills_cnt = int(r12.get("fills") or 0) + int(r25.get("fills") or 0)

                ev_rescued, ev_total, usd_saved = None, None, None
                if isinstance(g2, dict):
                    ev_total = int(g2.get("events_total") or 7)
                    ev_rescued = int(
                        g2.get("events_joint_cancel_or_maker_escaped")
                        if g2.get("events_joint_cancel_or_maker_escaped") is not None
                        else (g2.get("events_cancelled") or 0)
                    )
                    usd_saved = float(
                        g2.get("stop_loss_usd_saved_joint_cancel_plus_maker_escape")
                        if g2.get("stop_loss_usd_saved_joint_cancel_plus_maker_escape") is not None
                        else (g2.get("stop_loss_usd_covered_by_cancel") or 0.0)
                    )

                per_sym_out = []
                ps12 = r12.get("per_symbol") or {}
                ps25 = r25.get("per_symbol") or {}
                if isinstance(ps12, dict):
                    for sym_k in sorted(set(ps12.keys()) | set(ps25.keys())):
                        s1 = ps12.get(sym_k) or {}
                        s2 = ps25.get(sym_k) or {}
                        per_sym_out.append({
                            "symbol": sym_k,
                            "net_1_2ms": s1.get("net_usd"),
                            "net_2_5ms": s2.get("net_usd"),
                            "net_bps_1_2ms": s1.get("net_bps"),
                            "stops_1_2ms": s1.get("stop_triggers"),
                            "maker_pct": s1.get("maker_pct"),
                        })

                role = "HOLD"
                if arm_name == live_arm:
                    role = "LIVE"
                    if champion_replay_ref is None:
                        stop_rate = (stops_cnt / max(1, fills_cnt)) * 100.0 if fills_cnt else 1.75
                        champion_replay_ref = {
                            "arm": arm_name,
                            "run_id": run_path.name,
                            "mean_oos_net_usd": round(float(mean_usd), 4),
                            "mean_oos_net_bps": round(float(mean_bps), 3),
                            "stop_rate_pct": round(stop_rate, 2),
                        }
                elif arm_name == winner_arm:
                    role = "WINNER"
                elif arm_name == legacy_arm:
                    role = "V1 BASE"
                elif sc.get("eligible"):
                    role = "ELIGIBLE"

                arms_table.append({
                    "arm": arm_name,
                    "role": role,
                    "is_live_champion": arm_name == live_arm,
                    "is_winner": arm_name == winner_arm,
                    "net_1_2ms": round(float(n12), 4) if n12 is not None else None,
                    "net_2_5ms": round(float(n25), 4) if n25 is not None else None,
                    "mean_oos_net_usd": round(float(mean_usd), 4),
                    "mean_oos_net_bps": round(float(mean_bps), 3),
                    "multiday_mean_net_usd": round(float(m4d_usd), 4) if m4d_usd is not None else None,
                    "max_dd_usd": round(max_dd, 4) if max_dd > 0 else None,
                    "stops_total": stops_cnt,
                    "events_rescued": ev_rescued,
                    "events_total": ev_total,
                    "usd_saved": round(usd_saved, 4) if usd_saved is not None else None,
                    "per_symbol": per_sym_out,
                })

            if report_md_path.is_file():
                feature_gains = extract_feature_gains_from_report(report_md_path)
                if latest_report_path is None:
                    latest_report_path = report_md_path

        elif oos_batch and isinstance(oos_batch.get("results"), list):
            mtime = oos_batch_mtime or run_path.stat().st_mtime
            gen_utc = datetime.fromtimestamp(mtime, tz=timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
            by_arm_lat: dict[str, dict[str, Any]] = defaultdict(dict)
            for r in oos_batch["results"]:
                cname = str(r.get("config_name") or "")
                lat = float(r.get("cancel_latency_ms") or 0.0)
                lk = "1.2" if abs(lat - 1.2) < 0.2 else "2.5"
                by_arm_lat[cname][lk] = r

            by_4d_lat: dict[str, dict[str, Any]] = defaultdict(dict)
            if m4d_batch and isinstance(m4d_batch.get("results"), list):
                for r in m4d_batch["results"]:
                    cname = str(r.get("config_name") or "")
                    lat = float(r.get("cancel_latency_ms") or 0.0)
                    lk = "1.2" if abs(lat - 1.2) < 0.2 else "2.5"
                    by_4d_lat[cname][lk] = r

            promoted_name = str(promo_manifest.get("promoted_champion") or "") if isinstance(promo_manifest, dict) else ""
            if isinstance(promo_manifest, dict) and (run_path / "promotion_bundle").is_dir():
                promo_dir = str(run_path / "promotion_bundle")
                pm_g2 = (promo_manifest.get("metrics") or {}).get("gate2_1209_stops")
                if promoted_name and isinstance(pm_g2, dict) and promoted_name not in g2_fallback:
                    g2_fallback[promoted_name] = pm_g2

            best_arm_name = None
            best_score = (-1e18, -1e18)
            for arm_name, lmap in by_arm_lat.items():
                if arm_name == live_arm:
                    continue
                r12 = lmap.get("1.2") or {}
                r25 = lmap.get("2.5") or {}
                n12 = r12.get("acct_net_pnl_usd")
                n25 = r25.get("acct_net_pnl_usd")
                vals = [float(x) for x in (n12, n25) if x is not None]
                mean_u = sum(vals) / len(vals) if vals else -1e18
                m_src = by_4d_lat.get(arm_name) or global_4d_by_arm.get(arm_name) or {}
                mv = [float(x) for x in ((m_src.get("1.2") or {}).get("acct_net_pnl_usd"), (m_src.get("2.5") or {}).get("acct_net_pnl_usd")) if x is not None]
                m4_u = sum(mv) / len(mv) if mv else -1e18
                # Rank by (4-Day mean if available & OOS > 0, Strict OOS mean)
                cand_score = (m4_u if mean_u > 0.0 and mv else -1e18, mean_u)
                if cand_score > best_score:
                    best_score = cand_score
                    best_arm_name = arm_name

            winner_arm = promoted_name if (promoted_name and promoted_name in by_arm_lat) else best_arm_name

            # Dynamic Gate 1 counting from gate1*.json or promotion_manifest gate1_stdout
            if results_dir.is_dir():
                for g1_fp in sorted(results_dir.glob("gate1*.json"), key=lambda p: p.stat().st_mtime):
                    g1_doc = read_json(g1_fp)
                    if isinstance(g1_doc, dict):
                        for gv in g1_doc.values():
                            if isinstance(gv, dict) and "passed" in gv:
                                g1_total += 1
                                if gv.get("passed"):
                                    g1_pass += 1
            if g1_total == 0 and isinstance(promo_manifest, dict):
                g1_out = str((promo_manifest.get("metrics") or {}).get("gate1_stdout") or "")
                m_g1 = re.search(r"pass=(\d+)\s+fail=(\d+)", g1_out)
                if m_g1:
                    p_cnt, f_cnt = int(m_g1.group(1)), int(m_g1.group(2))
                    g1_pass, g1_total = p_cnt, p_cnt + f_cnt

            if winner_arm:
                search_dirs = [
                    run_path / "promotion_bundle" / "models",
                    run_path / "models" / winner_arm,
                    root / "models" / winner_arm,
                ] + sorted(runs_dir.glob(f"*/models/{winner_arm}"), reverse=True)
                for m_dir in search_dirs:
                    for sym in live_cfg["symbols"]:
                        if sym not in winner_shas:
                            d = sha256_file(m_dir / f"{sym}_toxshield_model.json")
                            if d:
                                winner_shas[sym] = d

            for arm_name in sorted(by_arm_lat.keys(), key=lambda a: (a != live_arm, a != winner_arm, a)):
                lmap = by_arm_lat[arm_name]
                r12 = lmap.get("1.2") or {}
                r25 = lmap.get("2.5") or {}
                m_src = by_4d_lat.get(arm_name) or global_4d_by_arm.get(arm_name) or {}
                m12 = m_src.get("1.2") or {}
                m25 = m_src.get("2.5") or {}
                n12 = r12.get("acct_net_pnl_usd")
                n25 = r25.get("acct_net_pnl_usd")
                b12 = r12.get("acct_net_bps")
                b25 = r25.get("acct_net_bps")
                vals = [float(x) for x in (n12, n25) if x is not None]
                bvals = [float(x) for x in (b12, b25) if x is not None]
                mvals = [float(x) for x in (m12.get("acct_net_pnl_usd"), m25.get("acct_net_pnl_usd")) if x is not None]
                mean_oos_val = round(sum(vals) / len(vals), 4) if vals else 0.0
                mean_4d_val = round(sum(mvals) / len(mvals), 4) if mvals else None
                both_lat_pos = (n12 is not None and float(n12) > 0.0) and (n25 is not None and float(n25) > 0.0)

                per_sym_out = []
                ps12_list = {str(s.get("symbol")): s for s in (r12.get("per_symbol") or []) if isinstance(s, dict)}
                ps25_list = {str(s.get("symbol")): s for s in (r25.get("per_symbol") or []) if isinstance(s, dict)}
                for sym_k in sorted(set(ps12_list.keys()) | set(ps25_list.keys())):
                    s1 = ps12_list.get(sym_k) or {}
                    s2 = ps25_list.get(sym_k) or {}
                    per_sym_out.append({
                        "symbol": sym_k,
                        "net_1_2ms": round(float(s1["acct_net_pnl_usd"]), 4) if s1.get("acct_net_pnl_usd") is not None else None,
                        "net_2_5ms": round(float(s2["acct_net_pnl_usd"]), 4) if s2.get("acct_net_pnl_usd") is not None else None,
                        "net_bps_1_2ms": round(float(s1["acct_net_bps"]), 3) if s1.get("acct_net_bps") is not None else None,
                        "stops_1_2ms": s1.get("stop_triggers"),
                        "maker_pct": round(float(s1["maker_vol_pct"]), 2) if s1.get("maker_vol_pct") is not None else None,
                    })

                ev_rescued, ev_total, usd_saved = parse_g2_metrics(g2_fallback.get(arm_name))
                if arm_name == live_arm:
                    role = "LIVE"
                elif arm_name == winner_arm:
                    role = "WINNER"
                elif arm_name == legacy_arm:
                    role = "V1 BASE"
                elif both_lat_pos and (mean_4d_val is None or mean_4d_val > 0.0):
                    role = "ELIGIBLE"
                else:
                    role = "HOLD"

                arms_table.append({
                    "arm": arm_name,
                    "role": role,
                    "is_live_champion": arm_name == live_arm,
                    "is_winner": arm_name == winner_arm,
                    "net_1_2ms": round(float(n12), 4) if n12 is not None else None,
                    "net_2_5ms": round(float(n25), 4) if n25 is not None else None,
                    "mean_oos_net_usd": mean_oos_val,
                    "mean_oos_net_bps": round(sum(bvals) / len(bvals), 3) if bvals else 0.0,
                    "multiday_mean_net_usd": mean_4d_val,
                    "max_dd_usd": round(max(float(r12.get("max_dd_usd") or 0.0), float(r25.get("max_dd_usd") or 0.0)), 4),
                    "stops_total": int(r12.get("stop_triggers") or 0) + int(r25.get("stop_triggers") or 0),
                    "events_rescued": ev_rescued,
                    "events_total": ev_total,
                    "usd_saved": usd_saved,
                    "per_symbol": per_sym_out,
                })

            win_entry = next((a for a in arms_table if a["arm"] == winner_arm), None)
            critic_status = str((promo_manifest or {}).get("critic_audit_status") or "") if isinstance(promo_manifest, dict) else ""
            if critic_status:
                verdict_str = critic_status
            elif win_entry and win_entry["mean_oos_net_usd"] > 0.0 and (win_entry["multiday_mean_net_usd"] is not None and win_entry["multiday_mean_net_usd"] > 0.0) and (g1_total > 0 and g1_pass == g1_total):
                verdict_str = "CANDIDATE_READY"
            elif win_entry and win_entry["mean_oos_net_usd"] > -0.7072:
                verdict_str = "CANDIDATE_IMPROVED_HOLD"
            else:
                verdict_str = "NO_GO_HOLD" 

        report_excerpt = None
        for md_p in (evidence_md_path, report_md_path):
            if md_p.is_file():
                txt = md_p.read_text(encoding="utf-8", errors="replace").strip()
                lines = [ln for ln in txt.splitlines() if ln.strip()][:18]
                report_excerpt = "\n".join(lines)
                break

        live_row = next((a for a in arms_table if a["arm"] == live_arm), None)
        win_row = next((a for a in arms_table if a["arm"] == winner_arm), None)
        delta_vs_live_usd = None
        if live_row and win_row and live_row["arm"] != win_row["arm"]:
            delta_vs_live_usd = round(win_row["mean_oos_net_usd"] - live_row["mean_oos_net_usd"], 4)
        elif win_row and champion_replay_ref and win_row["arm"] != live_arm:
            delta_vs_live_usd = round(win_row["mean_oos_net_usd"] - float(champion_replay_ref["mean_oos_net_usd"]), 4)

        sort_ts = parse_iso_ts(gen_utc) or run_path.stat().st_mtime
        overall_state = "DONE" if (verdict_doc or oos_batch) else "IDLE"
        if any(s["state"] == "running" for s in steps):
            overall_state = "RUNNING"
        elif any(s["state"] in ("failed", "error") for s in steps):
            overall_state = "FAILED"

        parsed_runs.append((
            sort_ts,
            {
                "run_id": run_path.name,
                "updated_at_utc": gen_utc,
                "overall_state": overall_state,
                "current_step": status_doc.get("current_step") or ("05_emit_report" if overall_state == "DONE" else None),
                "steps": steps,
                "verdict": verdict_str,
                "winner_arm": winner_arm,
                "live_champion_arm": live_arm,
                "delta_vs_live_usd": delta_vs_live_usd,
                "gate1_pass_count": g1_pass,
                "gate1_total_count": g1_total,
                "winner_shas": winner_shas,
                "promotion_bundle_dir": promo_dir,
                "colab_usage": colab_usage,
                "oos_window_label": oos_window_label,
                "multiday_window_label": multiday_window_label,
                "arms": arms_table,
                "feature_gains": feature_gains,
                "report_excerpt": report_excerpt,
            },
        ))

    parsed_runs.sort(key=lambda pair: pair[0], reverse=True)
    return [r for _, r in parsed_runs], champion_replay_ref, latest_report_path


def collect_campaigns_and_experiments(db_path: Path, root: Path) -> tuple[list[dict[str, Any]], list[dict[str, Any]]]:
    campaigns_out: list[dict[str, Any]] = []
    experiments_out: list[dict[str, Any]] = []
    if not db_path.is_file():
        return campaigns_out, experiments_out

    try:
        conn = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True)
        conn.row_factory = sqlite3.Row

        has_cmp = conn.execute(
            "SELECT name FROM sqlite_master WHERE type='table' AND name='campaigns'"
        ).fetchone()
        if has_cmp:
            c_rows = conn.execute(
                """
                SELECT campaign_ref, title, goal, workspace, project, strategy_tag, state,
                       provider, model, current_round, max_rounds, current_stage,
                       best_metric, primary_metric, active_task_ref, critic_task_ref,
                       stop_reason, created_at, updated_at
                FROM campaigns
                WHERE strategy_tag LIKE '%toxshield%'
                   OR workspace LIKE '%toxshield%'
                   OR project LIKE '%toxshield%'
                ORDER BY created_at DESC
                LIMIT 10
                """
            ).fetchall()
            for r in c_rows:
                campaigns_out.append({
                    "campaign_ref": r["campaign_ref"],
                    "title": r["title"],
                    "state": r["state"],
                    "provider": r["provider"],
                    "model": r["model"],
                    "current_round": int(r["current_round"] or 0),
                    "max_rounds": int(r["max_rounds"] or 0),
                    "current_stage": int(r["current_stage"] or 1),
                    "best_metric": float(r["best_metric"]) if r["best_metric"] is not None else None,
                    "primary_metric": r["primary_metric"],
                    "active_task_ref": r["active_task_ref"],
                    "critic_task_ref": r["critic_task_ref"],
                    "stop_reason": r["stop_reason"],
                    "updated_at": r["updated_at"],
                })

        e_rows = conn.execute(
            """
            SELECT exp_ref, job_ref, task_ref, name, strategy_tag, state, git_sha,
                   verdict, verdict_note, duration_seconds, created_at, metrics_json
            FROM experiments
            WHERE strategy_tag LIKE '%toxshield%' OR name LIKE '%toxshield%'
            ORDER BY created_at DESC
            LIMIT 16
            """
        ).fetchall()
        for r in e_rows:
            m_raw = {}
            try:
                m_raw = json.loads(r["metrics_json"]) if r["metrics_json"] else {}
            except Exception:
                m_raw = {}
            summary_kv = []
            if isinstance(m_raw, dict):
                for k, v in list(m_raw.items())[:4]:
                    if isinstance(v, (int, float, str, bool)):
                        val_str = f"{v:.4f}" if isinstance(v, float) else str(v)
                        summary_kv.append({"key": str(k), "value": val_str})
            dur_s = int(r["duration_seconds"]) if r["duration_seconds"] is not None else None
            experiments_out.append({
                "exp_ref": r["exp_ref"],
                "job_ref": r["job_ref"],
                "task_ref": r["task_ref"],
                "name": r["name"],
                "strategy_tag": r["strategy_tag"],
                "state": r["state"],
                "git_sha": r["git_sha"],
                "verdict": r["verdict"] or "—",
                "verdict_note": r["verdict_note"],
                "duration_seconds": dur_s,
                "created_at": r["created_at"],
                "metrics_summary": summary_kv,
            })
        conn.close()
    except Exception:
        pass
    return campaigns_out, experiments_out


def collect_memory_entries(mem_root: Path, project_slug: str = "toxshield-flywheel") -> list[dict[str, Any]]:
    candidates = [
        mem_root / "projects" / project_slug / "research.md",
        mem_root / "projects" / project_slug / "decisions.md",
        mem_root / project_slug / "research.md",
        mem_root / project_slug / "decisions.md",
    ]
    seen_ids: set[str] = set()
    entries: list[dict[str, Any]] = []

    marker_re = re.compile(r"<!--\s*loop-mem:([^>]+?)-->")
    bullet_re = re.compile(r"^-\s*(?:\*\*\[([^\]]+)\]\*\*\s*)?(.+)$")

    for p in candidates:
        if not p.is_file():
            continue
        lines = p.read_text(encoding="utf-8", errors="replace").splitlines()
        cur_meta: dict[str, str] = {}
        for ln in lines:
            s = ln.strip()
            m_mark = marker_re.search(s)
            if m_mark:
                cur_meta = {}
                for tok in m_mark.group(1).strip().split():
                    if "=" in tok:
                        k, v = tok.split("=", 1)
                        cur_meta[k] = v
                continue
            if cur_meta.get("deleted") == "1":
                if s.startswith("- "):
                    cur_meta = {}
                continue
            m_bul = bullet_re.match(s)
            if m_bul:
                raw_text = m_bul.group(2).strip()
                eid = cur_meta.get("id") or hashlib.sha1(raw_text.encode()).hexdigest()[:12]
                if eid in seen_ids:
                    cur_meta = {}
                    continue
                seen_ids.add(eid)

                upper_t = raw_text.upper()
                if "[FALSIFIED]" in upper_t or "NO-GO" in upper_t or "NO_GO" in upper_t or "驳回" in raw_text or "禁区" in raw_text or "证伪" in raw_text:
                    cat = "FALSIFIED"
                elif "[HYPOTHESIS]" in upper_t or "待验证" in raw_text or "假设" in raw_text:
                    cat = "HYPOTHESIS"
                else:
                    cat = "VERIFIED"

                clean_text = re.sub(r"^\[(FALSIFIED|VERIFIED|HYPOTHESIS)\]\s*", "", raw_text, flags=re.IGNORECASE)
                entries.append({
                    "id": eid,
                    "category": cat,
                    "timestamp": cur_meta.get("ts") or (m_bul.group(1) or ""),
                    "task_ref": cur_meta.get("task"),
                    "bucket": cur_meta.get("bucket") or p.stem,
                    "text": clean_text,
                })
                cur_meta = {}

    entries.sort(key=lambda e: e.get("timestamp") or "", reverse=True)
    return entries[:24]


def build_ui_snapshot(spec_path: Path, host_alias: str = "p620") -> dict[str, Any]:
    spec = read_json(spec_path) or {}
    root = Path(spec.get("root_dir") or spec_path.parent.parent)
    live_cfg = load_live_champion_config(spec, root)
    lock_path = root / ".flywheel_daily.lock"

    scheduler = probe_scheduler(live_cfg["timer_unit"], live_cfg["service_unit"], lock_path)
    runs, champ_replay_ref, latest_report = collect_runs(root, live_cfg)
    live_status, bad_cases, failure_modes = analyze_live_and_mine_bad_cases(
        root, live_cfg, champ_replay_ref, latest_report
    )

    paths = spec.get("paths") or {}
    db_path = Path(paths.get("loop_engine_db") or (Path.home() / ".local/share/loop/engine.sqlite3"))
    mem_root = Path(paths.get("loop_memory_dir") or (Path.home() / ".local/share/loop/memory"))

    campaigns, experiments = collect_campaigns_and_experiments(db_path, root)
    memory_entries = collect_memory_entries(mem_root, "toxshield-flywheel")
    instances = discover_instances(spec_path)

    return {
        "schema": "loop-flywheel-ui/2",
        "generated_at_utc": utc_now_iso(),
        "host_alias": host_alias,
        "selected_spec_path": str(spec_path.resolve()),
        "instances": instances,
        "scheduler": scheduler,
        "live_champion": live_status,
        "failure_modes": failure_modes,
        "bad_cases": bad_cases,
        "runs": runs,
        "campaigns": campaigns,
        "memory": memory_entries,
        "experiments": experiments,
    }


def cmd_sync_live(spec_path: Path) -> int:
    spec = read_json(spec_path) or {}
    root = Path(spec.get("root_dir") or spec_path.parent.parent)
    py = spec.get("paths", {}).get("python_bin") or sys.executable
    sync_script = root / "01_sync_live_feedback.py"
    res = subprocess.run(
        [str(py), str(sync_script), "--spec", str(spec_path)],
        cwd=str(root),
        capture_output=True,
        text=True,
        timeout=45,
        check=False,
    )
    if res.returncode != 0:
        print(json.dumps({"ok": False, "error": (res.stderr or res.stdout).strip()[:600]}, ensure_ascii=False))
        return 1
    snap = build_ui_snapshot(spec_path)
    print(json.dumps({
        "ok": True,
        "synced_at_utc": snap["live_champion"]["synced_at_utc"],
        "rounds_total": snap["live_champion"]["rounds_total"],
        "bad_cases_mined": len(snap["bad_cases"]),
    }, ensure_ascii=False))
    return 0


def cmd_trigger_inner(spec_path: Path) -> int:
    spec = read_json(spec_path) or {}
    root = Path(spec.get("root_dir") or spec_path.parent.parent)
    live_cfg = load_live_champion_config(spec, root)
    lock_path = root / ".flywheel_daily.lock"
    if probe_lock_held(lock_path):
        print(json.dumps({"ok": False, "error": "内环训练任务已在运行中（.flywheel_daily.lock 已锁定）"}, ensure_ascii=False))
        return 0

    svc = live_cfg["service_unit"]
    res = subprocess.run(
        ["systemctl", "--user", "start", "--no-block", svc],
        capture_output=True,
        text=True,
        timeout=5,
        check=False,
    )
    if res.returncode != 0:
        print(json.dumps({"ok": False, "error": (res.stderr or res.stdout).strip() or f"无法启动 {svc}"}, ensure_ascii=False))
        return 1
    print(json.dumps({"ok": True, "service_unit": svc, "message": f"已触发后台内环流水线 ({svc})"}, ensure_ascii=False))
    return 0


def cmd_start_outer_campaign(
    spec_path: Path,
    focus_mode: str | None,
    provider: str,
    model: str | None,
) -> int:
    snap = build_ui_snapshot(spec_path)
    spec = read_json(spec_path) or {}
    root = Path(spec.get("root_dir") or spec_path.parent.parent)
    live_c = snap["live_champion"]
    runs = snap["runs"]
    latest_run = runs[0] if runs else {}

    bad_cases = snap["bad_cases"]
    if focus_mode:
        focused = [b for b in bad_cases if b["failure_mode"] == focus_mode]
        if focused:
            bad_cases = focused

    bc_lines = []
    for b in bad_cases[:5]:
        bc_lines.append(
            f"- [{b['date']} {b['utc_time']} UTC] {b['symbol']} {b['side']} hold={b['hold_sec']}s "
            f"rds={b['rounds_count']} PnL=${b['net_pnl_usd']:+.4f} ({b['worst_net_bp']:+.1f}bp) "
            f"mode={b['failure_mode']} -> {b['diagnosis']}"
        )
    bc_block = "\n".join(bc_lines) if bc_lines else "- 暂无新增止损切片，聚焦优化 SKHYNIX 严格 OOS 残余负收益"

    falsified = [m["text"] for m in snap["memory"] if m["category"] == "FALSIFIED"][:6]
    falsified_lines = [
        "- 严禁使用 Taker 跨价差平仓（Bitget Taker 先天损耗 1.5~4.0+ bp，必须坚持被动 Maker 偏置退避）",
        "- 严禁解封 f23 时钟记忆特征或引入任何非因果未来泄露（Gate 1 twins-golden 容差必须 < 1e-9，单步 < 25us）",
        "- 严禁直接修改或重启东京实盘、/work/dev/orion-hft 主仓或覆盖 models/V2_cross_accel_gbdt",
    ] + [f"- [历史已证伪] {txt}" for txt in falsified]

    mode_short = {
        "SLOW_DRIFT_BLEED": "慢漂移",
        "FLASH_SWEEP": "瞬时扫单",
        "INFLIGHT_CANCEL_RACE": "在途延迟",
        "CROSS_ASSET_BURST": "跨品共振",
    }.get(focus_mode or "", "残余止损")
    title = f"toxshield「外环·{mode_short}」"
    win_arm = latest_run.get("winner_arm") or "V3_full_entry_exit_coop"
    win_row = next((a for a in (latest_run.get("arms") or []) if a.get("arm") == win_arm), {})
    win_oos = win_row.get("mean_oos_net_usd", -0.56)

    goal = (
        f"{title}\n\n"
        f"## 目标\n"
        f"基于当前线上基线 `{live_c['arm']}`（{live_c['version_label']}）与最新擂台胜出者 "
        f"`{win_arm}`（Strict OOS mean=${win_oos}），"
        f"针对自动提炼的实盘残余亏损 Bad Cases 进行多轮特征/标签/分品种配对自进化，提升双延迟（1.2ms/2.5ms）Strict OOS 与 4-Day 净收益并压降 MaxDD。\n\n"
        f"## 实盘残余亏损靶点（自动提炼）\n"
        f"{bc_block}\n\n"
        f"## 已证伪禁区与硬安全边界（严禁重复踩坑）\n"
        + "\n".join(falsified_lines) + "\n\n"
        f"## 验收与自学习沉淀\n"
        f"1. 在当前隔离 worktree 内完成假设提出、Stage 1 快速筛选与 Stage 2 双延迟 Gate 1-3（`bin/twins-golden-v3` + `bin/hft-replay-v3`）对照验证。\n"
        f"2. 无论假设胜出或被证伪，每轮结束前必须调用 `~/.local/bin/loop-supervisor memory-write --project toxshield-flywheel --bucket research` 写入带 `[VERIFIED]` 或 `[FALSIFIED]` 前缀的量化结论。\n"
        f"3. 输出标准 ```loop-decision JSON 代码块（含 `action`, `hypothesis`, `metric_value`, `reason`）。"
    )

    loop_job = Path(spec.get("paths", {}).get("loop_job_bin") or (Path.home() / ".local/bin/loop-job"))
    cmd = [
        str(loop_job), "campaign", "start",
        "--workspace", str(root),
        "--title", title,
        "--tag", "toxshield-flywheel",
        "--provider", provider,
        "--primary-metric", "mean_oos_net_usd",
        "--max-rounds", "4",
        "--max-no-improve", "2",
        "--goal", goal,
        "--json",
    ]
    if model:
        cmd.extend(["--model", model])
    if provider == "agy":
        cmd.extend(["--critic-provider", "agy", "--critic-model", "gemini-4-carbon"])

    res = subprocess.run(cmd, capture_output=True, text=True, timeout=15, check=False)
    if res.returncode != 0:
        print(json.dumps({"ok": False, "error": (res.stderr or res.stdout).strip()[:600]}, ensure_ascii=False))
        return 1
    try:
        payload = json.loads(res.stdout)
        cmp_obj = payload.get("campaign") or {}
        init_task = (payload.get("initial_task") or {}).get("task_ref") or cmp_obj.get("active_task_ref")
        print(json.dumps({
            "ok": True,
            "campaign_ref": cmp_obj.get("campaign_ref"),
            "initial_task_ref": init_task,
            "title": title,
        }, ensure_ascii=False))
        return 0
    except Exception:
        print(json.dumps({"ok": True, "raw": res.stdout.strip()[:400], "title": title}, ensure_ascii=False))
        return 0


def cmd_record_lesson(spec_path: Path, category: str, text: str, arm: str | None, run_id: str | None) -> int:
    spec = read_json(spec_path) or {}
    sup_bin = Path(spec.get("paths", {}).get("loop_supervisor_bin") or (Path.home() / ".local/bin/loop-supervisor"))
    cat = category.strip().upper()
    if cat not in ("VERIFIED", "FALSIFIED", "HYPOTHESIS"):
        cat = "FALSIFIED"
    prefix_parts = [f"[{cat}]"]
    if run_id:
        prefix_parts.append(f"[{run_id}]")
    if arm:
        prefix_parts.append(f"({arm})")
    entry = " ".join(prefix_parts) + " " + text.strip()

    res = subprocess.run(
        [
            str(sup_bin), "memory-write",
            "--project", "toxshield-flywheel",
            "--bucket", "research",
            "--host", "p620",
            "--no-sync",
            entry,
        ],
        capture_output=True,
        text=True,
        timeout=10,
        check=False,
    )
    if res.returncode != 0:
        print(json.dumps({"ok": False, "error": (res.stderr or res.stdout).strip()[:400]}, ensure_ascii=False))
        return 1
    print(json.dumps({"ok": True, "entry": entry}, ensure_ascii=False))
    return 0


def cmd_campaign_action(spec_path: Path, action: str, campaign_ref: str, note: str | None) -> int:
    spec = read_json(spec_path) or {}
    loop_job = Path(spec.get("paths", {}).get("loop_job_bin") or (Path.home() / ".local/bin/loop-job"))
    if action not in ("approve", "reject", "cancel"):
        print(json.dumps({"ok": False, "error": f"未知动作: {action}"}, ensure_ascii=False))
        return 1
    cmd = [str(loop_job), "campaign", action, campaign_ref, "--json"]
    if note and action in ("approve", "reject"):
        cmd.extend(["--note", note])
    res = subprocess.run(cmd, capture_output=True, text=True, timeout=10, check=False)
    if res.returncode != 0:
        print(json.dumps({"ok": False, "error": (res.stderr or res.stdout).strip()[:400]}, ensure_ascii=False))
        return 1
    if action == "reject" and note:
        cmd_record_lesson(spec_path, "FALSIFIED", f"Campaign {campaign_ref} 驳回: {note}", None, None)
    print(json.dumps({"ok": True, "campaign_ref": campaign_ref, "action": action}, ensure_ascii=False))
    return 0


def main() -> int:
    ap = argparse.ArgumentParser(description="Loop Flywheel Dynamic Control Plane")
    ap.add_argument("--spec", default=str(DEFAULT_SPEC))
    sub = ap.add_subparsers(dest="cmd", required=True)

    p_snap = sub.add_parser("ui-snapshot")
    p_snap.add_argument("--host-alias", default="p620")
    p_snap.add_argument("--spec", default=str(DEFAULT_SPEC))

    p_sync = sub.add_parser("sync-live")
    p_sync.add_argument("--spec", default=str(DEFAULT_SPEC))

    p_trig = sub.add_parser("trigger-inner")
    p_trig.add_argument("--spec", default=str(DEFAULT_SPEC))

    p_camp = sub.add_parser("start-outer-campaign")
    p_camp.add_argument("--spec", default=str(DEFAULT_SPEC))
    p_camp.add_argument("--focus", default=None)
    p_camp.add_argument("--provider", default="agy")
    p_camp.add_argument("--model", default="gemini-4-neon")

    p_cact = sub.add_parser("campaign-action")
    p_cact.add_argument("--spec", default=str(DEFAULT_SPEC))
    p_cact.add_argument("--action", required=True, choices=["approve", "reject", "cancel"])
    p_cact.add_argument("--campaign-ref", required=True)
    p_cact.add_argument("--note", default=None)

    p_les = sub.add_parser("record-lesson")
    p_les.add_argument("--spec", default=str(DEFAULT_SPEC))
    p_les.add_argument("--category", default="FALSIFIED")
    p_les.add_argument("--text", required=True)
    p_les.add_argument("--arm", default=None)
    p_les.add_argument("--run-id", default=None)

    args = ap.parse_args()
    sp = Path(args.spec)
    if args.cmd == "ui-snapshot":
        print(json.dumps(build_ui_snapshot(sp, args.host_alias), ensure_ascii=False))
        return 0
    if args.cmd == "sync-live":
        return cmd_sync_live(sp)
    if args.cmd == "trigger-inner":
        return cmd_trigger_inner(sp)
    if args.cmd == "start-outer-campaign":
        return cmd_start_outer_campaign(sp, args.focus, args.provider, args.model)
    if args.cmd == "campaign-action":
        return cmd_campaign_action(sp, args.action, args.campaign_ref, args.note)
    if args.cmd == "record-lesson":
        return cmd_record_lesson(sp, args.category, args.text, args.arm, args.run_id)
    return 0


if __name__ == "__main__":
    sys.exit(main())
