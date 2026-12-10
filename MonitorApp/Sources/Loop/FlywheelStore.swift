import Combine
import Foundation
import SwiftUI

// MARK: - Flywheel Models

struct FlywheelSnapshot: Codable, Equatable {
    let generatedAtUTC: String
    let hostAlias: String
    let runs: [FlywheelRun]
    let liveFeedback: FlywheelLiveFeedback?
    let experiments: [FlywheelExperiment]

    enum CodingKeys: String, CodingKey {
        case generatedAtUTC = "generated_at_utc"
        case hostAlias = "host_alias"
        case runs
        case liveFeedback = "live_feedback"
        case experiments
    }
}

struct FlywheelRun: Codable, Identifiable, Equatable {
    let runID: String
    let updatedAtUTC: String?
    let currentStep: String?
    let steps: [FlywheelStep]
    let verdict: FlywheelVerdict?
    let gate3OOS: [FlywheelReplayRow]

    var id: String { runID }

    var isRunning: Bool {
        steps.contains { $0.state.lowercased() == "running" }
    }

    var overallState: String {
        if steps.contains(where: { $0.state.lowercased() == "running" }) { return "RUNNING" }
        if steps.contains(where: { $0.state.lowercased() == "failed" }) { return "FAILED" }
        if verdict != nil { return "DONE" }
        if !steps.isEmpty && steps.allSatisfy({ $0.state.lowercased() == "done" }) { return "DONE" }
        return "IDLE"
    }

    enum CodingKeys: String, CodingKey {
        case runID = "run_id"
        case updatedAtUTC = "updated_at_utc"
        case currentStep = "current_step"
        case steps
        case verdict
        case gate3OOS = "gate3_oos"
    }
}

struct FlywheelStep: Codable, Identifiable, Equatable {
    let key: String
    let label: String
    let state: String
    let updatedAtUTC: String?
    let elapsedSec: Double?

    var id: String { key }

    enum CodingKeys: String, CodingKey {
        case key
        case label
        case state
        case updatedAtUTC = "updated_at_utc"
        case elapsedSec = "elapsed_sec"
    }
}

struct FlywheelVerdict: Codable, Equatable {
    let verdict: String
    let winnerArm: String?
    let generatedAtUTC: String?
    let challengers: [FlywheelChallengerScore]
    let colabUsage: FlywheelColabUsage?
    let gate1PassCount: Int
    let gate1TotalCount: Int
    let gate2Summary: [String: FlywheelGate2Arm]
    let winnerSHAs: [String: String]

    enum CodingKeys: String, CodingKey {
        case verdict
        case winnerArm = "winner_arm"
        case generatedAtUTC = "generated_at_utc"
        case challengers
        case colabUsage = "colab_usage"
        case gate1PassCount = "gate1_pass_count"
        case gate1TotalCount = "gate1_total_count"
        case gate2Summary = "gate2_summary"
        case winnerSHAs = "winner_shas"
    }
}

struct FlywheelChallengerScore: Codable, Identifiable, Equatable {
    let arm: String
    let meanOOSNetUSD: Double
    let meanOOSNetBps: Double
    let net12ms: Double
    let net25ms: Double
    let bothBeatChampion: Bool
    let positiveBothLatencies: Bool
    let ddOK: Bool
    let eligible: Bool

    var id: String { arm }

    enum CodingKeys: String, CodingKey {
        case arm
        case meanOOSNetUSD = "mean_oos_net_usd"
        case meanOOSNetBps = "mean_oos_net_bps"
        case net12ms = "net_1_2ms"
        case net25ms = "net_2_5ms"
        case bothBeatChampion = "both_beat_champion"
        case positiveBothLatencies = "positive_both_latencies"
        case ddOK = "dd_ok"
        case eligible
    }
}

struct FlywheelGate2Arm: Codable, Equatable {
    let eventsCancelled: Int
    let roundsCancelled: Int
    let stopLossUSDCovered: Double

    enum CodingKeys: String, CodingKey {
        case eventsCancelled = "events_cancelled"
        case roundsCancelled = "rounds_cancelled"
        case stopLossUSDCovered = "stop_loss_usd_covered_by_cancel"
    }
}

struct FlywheelColabUsage: Codable, Equatable {
    let balanceBeforeCU: Double?
    let balanceAfterCU: Double?
    let cuDelta: Double?
    let finalActiveAssignments: Int?
    let sessionShape: String?

    enum CodingKeys: String, CodingKey {
        case balanceBeforeCU = "balance_before_cu"
        case balanceAfterCU = "balance_after_cu"
        case cuDelta = "cu_delta"
        case finalActiveAssignments = "final_active_assignments"
        case sessionShape = "session_shape"
    }
}

struct FlywheelReplayRow: Codable, Identifiable, Equatable {
    let configName: String
    let placeMS: Double
    let netUSD: Double
    let netBps: Double
    let fills: Int
    let makerPct: Double
    let stopTriggers: Int
    let maxDDUSD: Double

    var id: String { "\(configName)_\(placeMS)" }

    enum CodingKeys: String, CodingKey {
        case configName = "config_name"
        case placeMS = "place_ms"
        case netUSD = "net_usd"
        case netBps = "net_bps"
        case fills
        case makerPct = "maker_pct"
        case stopTriggers = "stop_triggers"
        case maxDDUSD = "max_dd_usd"
    }
}

struct FlywheelLiveFeedback: Codable, Equatable {
    let fillsTotal: Int
    let roundsTotal: Int
    let stopsTotal: Int
    let roundsNetPnLUSD: Double
    let stopsNetPnLUSD: Double
    let dec09Rounds: Int?
    let dec09Stops: Int?

    enum CodingKeys: String, CodingKey {
        case fillsTotal = "fills_total"
        case roundsTotal = "rounds_total"
        case stopsTotal = "stops_total"
        case roundsNetPnLUSD = "rounds_net_pnl_usd"
        case stopsNetPnLUSD = "stops_net_pnl_usd"
        case dec09Rounds = "dec09_rounds"
        case dec09Stops = "dec09_stops"
    }
}

struct FlywheelExperiment: Codable, Identifiable, Equatable {
    let expRef: String
    let jobRef: String?
    let taskRef: String?
    let name: String
    let state: String
    let verdict: String
    let verdictNote: String?
    let gitSHA: String?
    let durationSeconds: Int?
    let createdAt: String?
    let metricsSummary: [FlywheelMetricKV]

    var id: String { expRef }

    enum CodingKeys: String, CodingKey {
        case expRef = "exp_ref"
        case jobRef = "job_ref"
        case taskRef = "task_ref"
        case name
        case state
        case verdict
        case verdictNote = "verdict_note"
        case gitSHA = "git_sha"
        case durationSeconds = "duration_seconds"
        case createdAt = "created_at"
        case metricsSummary = "metrics_summary"
    }
}

struct FlywheelMetricKV: Codable, Identifiable, Equatable {
    let key: String
    let value: String
    var id: String { key }
}

struct ColabSentinelStatus: Equatable {
    let balanceCU: Double?
    let activeAssignments: Int?
    let checkedAt: Date
    let rawError: String?

    var isLeaking: Bool { (activeAssignments ?? 0) > 0 }
}

// MARK: - Store

@MainActor
final class FlywheelStore: ObservableObject {
    static let shared = FlywheelStore()

    @Published private(set) var snapshot: FlywheelSnapshot?
    @Published private(set) var selectedRunID: String?
    @Published private(set) var isLoading = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var lastUpdated: Date?

    @Published private(set) var colabSentinel: ColabSentinelStatus?
    @Published private(set) var isProbingColab = false
    @Published private(set) var isStoppingColab = false

    private var pollTask: Task<Void, Never>?

    var selectedRun: FlywheelRun? {
        guard let runs = snapshot?.runs, !runs.isEmpty else { return nil }
        if let selectedRunID, let match = runs.first(where: { $0.runID == selectedRunID }) {
            return match
        }
        return runs.first
    }

    func selectRun(_ runID: String) {
        selectedRunID = runID
    }

    func startPolling(sshAlias: String) {
        stopPolling()
        pollTask = Task { [weak self] in
            guard let self else { return }
            await self.refresh(sshAlias: sshAlias)
            await self.probeColab(sshAlias: sshAlias)
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                if Task.isCancelled { break }
                await self.refresh(sshAlias: sshAlias, silent: true)
            }
        }
    }

    func stopPolling() {
        pollTask?.cancel()
        pollTask = nil
    }

    func refresh(sshAlias: String, silent: Bool = false) async {
        if !silent { isLoading = true }
        defer { if !silent { isLoading = false } }

        let script = Self.snapshotPythonScript
        let alias = sshAlias.isEmpty ? "p620" : sshAlias

        let output = await Task.detached(priority: .userInitiated) {
            DispatchClient.runProcess(
                executable: "/usr/bin/ssh",
                arguments: [
                    "-o", "BatchMode=yes",
                    "-o", "ConnectTimeout=5",
                    "-o", "ControlMaster=auto",
                    "-o", "ControlPath=~/.ssh/cm-loop-%C",
                    "-o", "ControlPersist=120",
                    "-T", alias,
                    "python3 - \(alias)"
                ],
                stdinData: script.data(using: .utf8)
            )
        }.value

        guard output.status == 0, let data = output.stdout.data(using: .utf8) else {
            let err = output.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            if errorMessage != (err.isEmpty ? "无法连接 \(alias)（exit \(output.status)）" : err) {
                errorMessage = err.isEmpty ? "无法连接 \(alias)（exit \(output.status)）" : err
            }
            return
        }

        do {
            let decoded = try JSONDecoder().decode(FlywheelSnapshot.self, from: data)
            let contentChanged = self.snapshot == nil ||
                self.snapshot?.hostAlias != decoded.hostAlias ||
                self.snapshot?.runs != decoded.runs ||
                self.snapshot?.liveFeedback != decoded.liveFeedback ||
                self.snapshot?.experiments != decoded.experiments
            if !silent || contentChanged {
                self.snapshot = decoded
                self.lastUpdated = Date()
            }
            if self.errorMessage != nil { self.errorMessage = nil }
            if self.selectedRunID == nil || !decoded.runs.contains(where: { $0.runID == self.selectedRunID }) {
                self.selectedRunID = decoded.runs.first?.runID
            }
        } catch {
            self.errorMessage = "飞轮快照解析失败：\(error.localizedDescription)"
        }
    }

    func probeColab(sshAlias: String) async {
        guard !isProbingColab else { return }
        isProbingColab = true
        defer { isProbingColab = false }

        let alias = sshAlias.isEmpty ? "p620" : sshAlias
        let output = await Task.detached(priority: .utility) {
            DispatchClient.runProcess(
                executable: "/usr/bin/ssh",
                arguments: [
                    "-o", "BatchMode=yes",
                    "-o", "ConnectTimeout=5",
                    "-o", "ControlMaster=auto",
                    "-o", "ControlPath=~/.ssh/cm-loop-%C",
                    "-o", "ControlPersist=120",
                    "-T", alias,
                    "timeout 10 ~/.local/bin/colab status 2>&1 || true"
                ],
                stdinData: nil
            )
        }.value

        let text = output.stdout
        let balance = Self.firstDouble(matching: #"Current balance:\s*([0-9]+(?:\.[0-9]+)?)\s*compute units"#, in: text)
        let active = Self.firstInt(matching: #"Active assignments:\s*(\d+)"#, in: text)
        let err: String? = (balance == nil && active == nil)
            ? (text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Colab 探测超时" : nil)
            : nil

        self.colabSentinel = ColabSentinelStatus(
            balanceCU: balance,
            activeAssignments: active,
            checkedAt: Date(),
            rawError: err
        )
    }

    func stopColabRuntimes(sshAlias: String) async {
        guard !isStoppingColab else { return }
        isStoppingColab = true
        defer { isStoppingColab = false }

        let alias = sshAlias.isEmpty ? "p620" : sshAlias
        _ = await Task.detached(priority: .userInitiated) {
            DispatchClient.runProcess(
                executable: "/usr/bin/ssh",
                arguments: [
                    "-o", "BatchMode=yes",
                    "-o", "ConnectTimeout=5",
                    "-o", "ControlMaster=auto",
                    "-o", "ControlPath=~/.ssh/cm-loop-%C",
                    "-o", "ControlPersist=120",
                    "-T", alias,
                    "timeout 15 ~/.local/bin/colab stop --all 2>&1 || true"
                ],
                stdinData: nil
            )
        }.value

        await probeColab(sshAlias: alias)
    }

    private static func firstDouble(matching pattern: String, in text: String) -> Double? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              match.numberOfRanges > 1,
              let range = Range(match.range(at: 1), in: text) else {
            return nil
        }
        return Double(text[range])
    }

    private static func firstInt(matching pattern: String, in text: String) -> Int? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              match.numberOfRanges > 1,
              let range = Range(match.range(at: 1), in: text) else {
            return nil
        }
        return Int(text[range])
    }

    // MARK: - Remote P620 Collector

    private static let snapshotPythonScript = #"""
import json, subprocess, sys
from datetime import datetime, timezone
from pathlib import Path

host_alias = sys.argv[1] if len(sys.argv) > 1 else "p620"
root = Path("/hot/orion-research/toxshield-flywheel")
runs_dir = root / "runs"

STEP_LABELS = [
    ("01_sync_live_feedback", "01 Live Feedback"),
    ("02_build_dataset", "02 Dataset"),
    ("03_colab_train", "03 Colab GPU"),
    ("04_golden_and_arena", "04 Arena"),
    ("05_emit_report", "05 Verdict"),
]

def read_json(p: Path):
    try:
        return json.loads(p.read_text()) if p.exists() else None
    except Exception:
        return None

runs = []
if runs_dir.exists():
    for run_path in sorted(runs_dir.iterdir(), key=lambda p: p.name, reverse=True):
        if not run_path.is_dir():
            continue
        status_doc = read_json(run_path / "STATUS.json") or {}
        verdict_doc = read_json(run_path / "arena_verdict.json")
        arena_doc = read_json(run_path / "results" / "arena_summary.json")
        raw_steps = status_doc.get("steps") or {}

        steps = []
        for prefix, label in STEP_LABELS:
            matched_key = None
            for k in raw_steps.keys():
                if k == prefix or k.startswith(prefix):
                    matched_key = k
                    break
            if matched_key:
                st = raw_steps[matched_key] or {}
                detail = st.get("detail") or {}
                elapsed = detail.get("total_elapsed_sec") or detail.get("elapsed_sec")
                steps.append({
                    "key": matched_key,
                    "label": label,
                    "state": str(st.get("state") or "pending"),
                    "updated_at_utc": st.get("updated_at_utc"),
                    "elapsed_sec": float(elapsed) if isinstance(elapsed, (int, float)) else None,
                })
            else:
                # Infer done if verdict exists and step wasn't explicitly logged (e.g. 03_colab_train)
                inferred = "done" if (verdict_doc and prefix == "03_colab_train") else "pending"
                steps.append({
                    "key": prefix,
                    "label": label,
                    "state": inferred,
                    "updated_at_utc": None,
                    "elapsed_sec": None,
                })

        verdict_out = None
        if verdict_doc:
            g1 = verdict_doc.get("gate1_golden") or {}
            g1_total = 0
            g1_pass = 0
            for arm_vals in g1.values():
                if isinstance(arm_vals, dict):
                    for sym_v in arm_vals.values():
                        if isinstance(sym_v, dict):
                            g1_total += 1
                            if sym_v.get("pass") or sym_v.get("ok"):
                                g1_pass += 1
            winner_shas = {}
            for sym, info in (verdict_doc.get("winner_models") or {}).items():
                if isinstance(info, dict) and info.get("sha256"):
                    winner_shas[sym] = str(info["sha256"])

            g2_out = {}
            for arm, info in (verdict_doc.get("gate2_summary") or {}).items():
                if isinstance(info, dict):
                    g2_out[arm] = {
                        "events_cancelled": int(info.get("events_cancelled") or 0),
                        "rounds_cancelled": int(info.get("rounds_cancelled") or 0),
                        "stop_loss_usd_covered_by_cancel": float(info.get("stop_loss_usd_covered_by_cancel") or 0.0),
                    }

            verdict_out = {
                "verdict": str(verdict_doc.get("verdict") or "UNKNOWN"),
                "winner_arm": verdict_doc.get("winner_arm"),
                "generated_at_utc": verdict_doc.get("generated_at_utc"),
                "challengers": verdict_doc.get("all_challenger_scores") or [],
                "colab_usage": verdict_doc.get("colab_usage"),
                "gate1_pass_count": g1_pass,
                "gate1_total_count": g1_total,
                "gate2_summary": g2_out,
                "winner_shas": winner_shas,
            }

        gate3_oos = []
        if arena_doc:
            for row in (arena_doc.get("gate3_oos") or []):
                if isinstance(row, dict):
                    gate3_oos.append({
                        "config_name": str(row.get("config_name") or ""),
                        "place_ms": float(row.get("place_ms") or 0.0),
                        "net_usd": float(row.get("net_usd") or 0.0),
                        "net_bps": float(row.get("net_bps") or 0.0),
                        "fills": int(row.get("fills") or 0),
                        "maker_pct": float(row.get("maker_pct") or 0.0),
                        "stop_triggers": int(row.get("stop_triggers") or 0),
                        "max_dd_usd": float(row.get("max_dd_usd") or 0.0),
                    })

        runs.append({
            "run_id": run_path.name,
            "updated_at_utc": status_doc.get("updated_at_utc"),
            "current_step": status_doc.get("current_step"),
            "steps": steps,
            "verdict": verdict_out,
            "gate3_oos": gate3_oos,
        })

live_doc = read_json(root / "data" / "live_feedback" / "live_feedback_summary.json")
live_out = None
if live_doc:
    live_out = {
        "fills_total": int(live_doc.get("fills_total") or 0),
        "rounds_total": int(live_doc.get("rounds_total") or 0),
        "stops_total": int(live_doc.get("stops_total") or 0),
        "rounds_net_pnl_usd": float(live_doc.get("rounds_net_pnl_usd") or 0.0),
        "stops_net_pnl_usd": float(live_doc.get("stops_net_pnl_usd") or 0.0),
        "dec09_rounds": live_doc.get("dec09_rounds"),
        "dec09_stops": live_doc.get("dec09_stops"),
    }

experiments = []
loop_job_bin = Path.home() / ".local" / "bin" / "loop-job"
if loop_job_bin.exists():
    try:
        raw = subprocess.check_output(
            [str(loop_job_bin), "exp", "list", "--tag", "toxshield-flywheel", "--limit", "15", "--json"],
            text=True, timeout=6
        )
        for item in json.loads(raw):
            m_list = []
            metrics = item.get("metrics")
            if isinstance(metrics, dict):
                for k in ["winner_arm", "net_usd", "net_bp", "net_1_2ms", "net_2_5ms", "colab_cu_delta"]:
                    if k in metrics and metrics[k] is not None:
                        val = metrics[k]
                        if isinstance(val, float):
                            s = f"{val:+.4f}" if k != "colab_cu_delta" else f"{val:.2f}"
                        else:
                            s = str(val)
                        m_list.append({"key": k, "value": s})
            experiments.append({
                "exp_ref": str(item.get("exp_ref") or ""),
                "job_ref": item.get("job_ref"),
                "task_ref": item.get("task_ref"),
                "name": str(item.get("name") or ""),
                "state": str(item.get("state") or ""),
                "verdict": str(item.get("verdict") or "EXPLORE"),
                "verdict_note": item.get("verdict_note"),
                "git_sha": item.get("git_sha"),
                "duration_seconds": item.get("duration_seconds"),
                "created_at": item.get("created_at"),
                "metrics_summary": m_list,
            })
    except Exception:
        pass

payload = {
    "generated_at_utc": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    "host_alias": host_alias,
    "runs": runs,
    "live_feedback": live_out,
    "experiments": experiments,
}
print(json.dumps(payload))
"""#
}
