import AppKit
import SwiftUI

/// Top-level ORION-HFT Self-Recursive ML Flywheel dashboard.
///
/// Strict Linear aesthetic: flat surfaces, 1px hairline borders, tabular figures,
/// zero redundant subtitles or decorative headers.
struct FlywheelDashboardView: View {
    @ObservedObject var store: MonitorStore
    @ObservedObject var workspace: WorkspaceStore
    @EnvironmentObject private var dispatch: DispatchStore
    @ObservedObject private var flywheel = FlywheelStore.shared

    @State private var copiedText: String?
    @State private var confirmStopColab = false
    @State private var expandedExpRef: String?

    private var p620Alias: String {
        if let host = dispatch.hosts.first(where: {
            $0.alias.lowercased().contains("p620") || $0.hostname.lowercased().contains("p620")
        }) {
            return host.alias
        }
        return "p620"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            topBar

            Divider().overlay(DS.Palette.divider)

            if let error = flywheel.errorMessage, flywheel.snapshot == nil {
                errorState(error)
            } else if flywheel.snapshot == nil && flywheel.isLoading {
                loadingState
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        if let run = flywheel.selectedRun {
                            kpiStrip(run: run)
                            pipelineStrip(run: run)
                            arenaSection(run: run)
                        }
                        experimentLedgerSection
                    }
                    .padding(.horizontal, 24)
                    .padding(.top, 18)
                    .padding(.bottom, 28)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(DS.Palette.surface)
        .onAppear {
            flywheel.startPolling(sshAlias: p620Alias)
        }
        .onDisappear {
            flywheel.stopPolling()
        }
        .alert("释放 Colab GPU 运行时？", isPresented: $confirmStopColab) {
            Button("立即释放", role: .destructive) {
                Task { await flywheel.stopColabRuntimes(sshAlias: p620Alias) }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将在 \(p620Alias) 上执行 colab stop --all，终止所有活跃 Colab GPU 会话以防止 CU 泄漏。")
        }
    }

    // MARK: - Top Bar

    private var topBar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 7) {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(DS.Palette.accent)
                Text("Flywheel")
                    .interfaceFont(size: 15, weight: .semibold)
                    .foregroundStyle(DS.Palette.textPrimary)
            }

            if let runs = flywheel.snapshot?.runs, !runs.isEmpty {
                HStack(spacing: 4) {
                    ForEach(runs) { run in
                        let selected = run.runID == flywheel.selectedRun?.runID
                        Button {
                            flywheel.selectRun(run.runID)
                        } label: {
                            HStack(spacing: 5) {
                                Circle()
                                    .fill(runStateColor(run.overallState))
                                    .frame(width: 5.5, height: 5.5)
                                Text(run.runID)
                                    .font(DS.Font.mono(10.5, weight: selected ? .semibold : .regular))
                            }
                            .foregroundStyle(selected ? DS.Palette.textPrimary : DS.Palette.textSecondary)
                            .padding(.horizontal, 8)
                            .frame(height: 24)
                            .background(RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill(selected ? DS.Palette.selection : Color.clear))
                            .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .strokeBorder(selected ? DS.Palette.border : Color.clear, lineWidth: 1))
                        }
                        .buttonStyle(.plain)
                        .focusable(false)
                    }
                }
                .padding(.leading, 4)
            }

            Spacer(minLength: 8)

            if let copied = copiedText {
                Text("已复制 \(copied)")
                    .font(DS.Font.mono(9.5))
                    .foregroundStyle(DS.Palette.success)
            }

            if let updated = flywheel.lastUpdated {
                Text(updated.formatted(date: .omitted, time: .standard))
                    .font(DS.Font.mono(9.5))
                    .monospacedDigit()
                    .foregroundStyle(DS.Palette.textTertiary)
            }

            headerActionButton(
                title: "刷新",
                icon: "arrow.clockwise",
                spinning: flywheel.isLoading
            ) {
                Task {
                    await flywheel.refresh(sshAlias: p620Alias)
                    await flywheel.probeColab(sshAlias: p620Alias)
                }
            }
        }
        .padding(.horizontal, 24)
        .frame(height: 46)
    }

    private func headerActionButton(title: String,
                                    icon: String,
                                    spinning: Bool = false,
                                    action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if spinning {
                    ProgressView()
                        .controlSize(.mini)
                        .scaleEffect(0.7)
                } else {
                    Image(systemName: icon)
                        .font(.system(size: 10.5, weight: .medium))
                }
                Text(title)
                    .font(DS.Font.metaEmphasis)
            }
            .foregroundStyle(DS.Palette.textSecondary)
            .padding(.horizontal, 9)
            .frame(height: 26)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(DS.Palette.surfaceSecondary))
            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(DS.Palette.border, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .focusable(false)
    }

    // MARK: - KPI Strip

    private func kpiStrip(run: FlywheelRun) -> some View {
        let winnerScore = run.verdict?.challengers.first(where: { $0.arm == run.verdict?.winnerArm })
            ?? run.verdict?.challengers.first

        return LazyVGrid(
            columns: [GridItem(.adaptive(minimum: 195), spacing: 10)],
            alignment: .leading,
            spacing: 10
        ) {
            kpiCard(
                label: "STAGE",
                value: run.currentStep ?? "—",
                accent: runStateColor(run.overallState),
                badge: run.overallState
            )

            kpiCard(
                label: "VERDICT",
                value: run.verdict?.winnerArm ?? "Pending",
                accent: verdictColor(run.verdict?.verdict ?? "PENDING"),
                badge: run.verdict?.verdict ?? "IN PROGRESS"
            )

            kpiCard(
                label: "OOS MEAN",
                value: winnerScore.map { String(format: "$%.4f", $0.meanOOSNetUSD) } ?? "—",
                accent: winnerScore.map { $0.meanOOSNetUSD >= 0 ? DS.Palette.success : DS.Palette.warning } ?? DS.Palette.textTertiary,
                badge: winnerScore.map { String(format: "%+.3f bp", $0.meanOOSNetBps) } ?? "—"
            )

            colabSentinelCard(run: run)
        }
    }

    private func kpiCard(label: String, value: String, accent: Color, badge: String) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Text(label)
                    .font(DS.Font.mono(9, weight: .semibold))
                    .tracking(0.6)
                    .foregroundStyle(DS.Palette.textTertiary)
                Spacer(minLength: 4)
                Text(badge)
                    .font(DS.Font.mono(8.5, weight: .semibold))
                    .foregroundStyle(accent)
                    .padding(.horizontal, 5.5)
                    .padding(.vertical, 2)
                    .background(RoundedRectangle(cornerRadius: 4).fill(accent.opacity(0.12)))
            }
            Text(value)
                .font(DS.Font.mono(13.5, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(DS.Palette.textPrimary)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(DS.Palette.surfaceSecondary.opacity(0.55)))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
            .strokeBorder(DS.Palette.border, lineWidth: 1))
    }

    private func colabSentinelCard(run: FlywheelRun) -> some View {
        let liveCU = flywheel.colabSentinel?.balanceCU ?? run.verdict?.colabUsage?.balanceAfterCU
        let active = flywheel.colabSentinel?.activeAssignments ?? run.verdict?.colabUsage?.finalActiveAssignments
        let leaking = (active ?? 0) > 0
        let accent: Color = leaking ? DS.Palette.error : DS.Palette.success

        return VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Text("COLAB GPU")
                    .font(DS.Font.mono(9, weight: .semibold))
                    .tracking(0.6)
                    .foregroundStyle(DS.Palette.textTertiary)
                Spacer(minLength: 4)
                if leaking {
                    Button {
                        confirmStopColab = true
                    } label: {
                        Text(flywheel.isStoppingColab ? "STOPPING" : "STOP (\(active ?? 0))")
                            .font(DS.Font.mono(8.5, weight: .semibold))
                            .foregroundStyle(DS.Palette.error)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(RoundedRectangle(cornerRadius: 4).fill(DS.Palette.error.opacity(0.15)))
                    }
                    .buttonStyle(.plain)
                    .focusable(false)
                } else {
                    Text(active.map { "ACTIVE \($0)" } ?? (flywheel.isProbingColab ? "PROBING" : "IDLE"))
                        .font(DS.Font.mono(8.5, weight: .semibold))
                        .foregroundStyle(accent)
                        .padding(.horizontal, 5.5)
                        .padding(.vertical, 2)
                        .background(RoundedRectangle(cornerRadius: 4).fill(accent.opacity(0.12)))
                }
            }
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(liveCU.map { String(format: "%.2f CU", $0) } ?? "—")
                    .font(DS.Font.mono(13.5, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(DS.Palette.textPrimary)
                if let delta = run.verdict?.colabUsage?.cuDelta {
                    Text(String(format: "-%.2f", delta))
                        .font(DS.Font.mono(9.5))
                        .monospacedDigit()
                        .foregroundStyle(DS.Palette.textTertiary)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(DS.Palette.surfaceSecondary.opacity(0.55)))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
            .strokeBorder(leaking ? DS.Palette.error.opacity(0.5) : DS.Palette.border, lineWidth: 1))
    }

    // MARK: - Pipeline Strip

    private func pipelineStrip(run: FlywheelRun) -> some View {
        HStack(spacing: 6) {
            ForEach(run.steps) { step in
                let color = runStateColor(step.state)
                HStack(spacing: 6) {
                    Circle()
                        .fill(color)
                        .frame(width: 6, height: 6)
                    Text(step.label)
                        .font(DS.Font.mono(10, weight: step.state.lowercased() == "running" ? .semibold : .medium))
                        .foregroundStyle(step.state.lowercased() == "pending" ? DS.Palette.textTertiary : DS.Palette.textPrimary)
                        .lineLimit(1)
                    Spacer(minLength: 2)
                    if let sec = step.elapsedSec {
                        Text(formatDuration(Int(sec.rounded())))
                            .font(DS.Font.mono(9))
                            .monospacedDigit()
                            .foregroundStyle(DS.Palette.textTertiary)
                    }
                }
                .padding(.horizontal, 9)
                .frame(height: 30)
                .frame(maxWidth: .infinity)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(step.state.lowercased() == "running"
                          ? DS.Palette.running.opacity(0.08)
                          : DS.Palette.surfaceSecondary.opacity(0.45)))
                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(step.state.lowercased() == "running"
                                  ? DS.Palette.running.opacity(0.35)
                                  : DS.Palette.border.opacity(0.8), lineWidth: 1))
            }
        }
    }

    // MARK: - Arena Leaderboard

    private func arenaSection(run: FlywheelRun) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("ARENA LEADERBOARD")
                    .font(DS.Font.mono(9.5, weight: .semibold))
                    .tracking(0.8)
                    .foregroundStyle(DS.Palette.textTertiary)
                if let live = flywheel.snapshot?.liveFeedback {
                    Text("\(live.fillsTotal) fills · \(live.stopsTotal) stops")
                        .font(DS.Font.mono(9.5))
                        .monospacedDigit()
                        .foregroundStyle(DS.Palette.textTertiary)
                }
                Spacer(minLength: 0)
                if let verdict = run.verdict, verdict.gate1TotalCount > 0 {
                    Text("Gate1 \(verdict.gate1PassCount)/\(verdict.gate1TotalCount)")
                        .font(DS.Font.mono(9, weight: .semibold))
                        .foregroundStyle(verdict.gate1PassCount == verdict.gate1TotalCount ? DS.Palette.success : DS.Palette.error)
                }
            }

            if let verdict = run.verdict, !verdict.challengers.isEmpty {
                arenaTable(run: run, verdict: verdict)
            } else {
                HStack(spacing: 8) {
                    Image(systemName: "clock")
                        .font(.system(size: 11))
                        .foregroundStyle(DS.Palette.textTertiary)
                    Text("等待当前轮次 Arena 回放完成")
                        .font(DS.Font.meta)
                        .foregroundStyle(DS.Palette.textSecondary)
                }
                .padding(.horizontal, 12)
                .frame(height: 40)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(DS.Palette.surfaceSecondary.opacity(0.35)))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(DS.Palette.border, lineWidth: 1))
            }
        }
    }

    private func arenaTable(run: FlywheelRun, verdict: FlywheelVerdict) -> some View {
        let champ12 = run.gate3OOS.first { $0.configName == "Champion_v1" && abs($0.placeMS - 1.2) < 0.1 }
        let champ25 = run.gate3OOS.first { $0.configName == "Champion_v1" && abs($0.placeMS - 2.5) < 0.1 }

        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("ARM")
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text("1.2ms OOS")
                    .frame(width: 86, alignment: .trailing)
                Text("2.5ms OOS")
                    .frame(width: 86, alignment: .trailing)
                Text("MEAN bps")
                    .frame(width: 80, alignment: .trailing)
                Text("STOPS COV")
                    .frame(width: 84, alignment: .trailing)
                Text("STATUS")
                    .frame(width: 78, alignment: .trailing)
            }
            .font(DS.Font.mono(8.5, weight: .semibold))
            .foregroundStyle(DS.Palette.textTertiary)
            .padding(.horizontal, 12)
            .frame(height: 28)
            .background(DS.Palette.surfaceSecondary.opacity(0.7))

            Divider().overlay(DS.Palette.divider)

            if champ12 != nil || champ25 != nil {
                let g2 = verdict.gate2Summary["Champion_v1"]
                let meanBps: Double = {
                    let vals = [champ12?.netBps, champ25?.netBps].compactMap { $0 }
                    return vals.isEmpty ? 0 : vals.reduce(0, +) / Double(vals.count)
                }()
                arenaRow(
                    arm: "Champion_v1",
                    isWinner: false,
                    net12: champ12?.netUSD,
                    net25: champ25?.netUSD,
                    meanBps: meanBps,
                    stopsText: g2.map { "\($0.eventsCancelled)/7 · $\(String(format: "%.2f", $0.stopLossUSDCovered))" } ?? "—",
                    statusText: "LIVE",
                    statusColor: DS.Palette.textSecondary
                )
                Divider().overlay(DS.Palette.divider.opacity(0.6))
            }

            ForEach(verdict.challengers) { c in
                let isWinner = c.arm == verdict.winnerArm
                let g2 = verdict.gate2Summary[c.arm]
                let statusText = isWinner ? "WINNER" : (c.eligible ? "ELIGIBLE" : "HOLD")
                let statusColor: Color = isWinner ? DS.Palette.success : (c.eligible ? DS.Palette.accent : DS.Palette.textTertiary)
                arenaRow(
                    arm: c.arm,
                    isWinner: isWinner,
                    net12: c.net12ms,
                    net25: c.net25ms,
                    meanBps: c.meanOOSNetBps,
                    stopsText: g2.map { "\($0.eventsCancelled)/7 · $\(String(format: "%.2f", $0.stopLossUSDCovered))" } ?? "—",
                    statusText: statusText,
                    statusColor: statusColor
                )
                if c.id != verdict.challengers.last?.id {
                    Divider().overlay(DS.Palette.divider.opacity(0.6))
                }
            }

            if !verdict.winnerSHAs.isEmpty {
                Divider().overlay(DS.Palette.divider)
                HStack(spacing: 10) {
                    Text("WINNER SHA-256")
                        .font(DS.Font.mono(8.5, weight: .semibold))
                        .foregroundStyle(DS.Palette.textTertiary)
                    ForEach(verdict.winnerSHAs.keys.sorted(), id: \.self) { sym in
                        if let sha = verdict.winnerSHAs[sym] {
                            Button {
                                copyValue(sha, label: "\(sym) SHA")
                            } label: {
                                HStack(spacing: 4) {
                                    Text(sym)
                                        .font(DS.Font.mono(9, weight: .semibold))
                                        .foregroundStyle(DS.Palette.textSecondary)
                                    Text(String(sha.prefix(12)))
                                        .font(DS.Font.mono(9))
                                        .foregroundStyle(DS.Palette.textTertiary)
                                }
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(RoundedRectangle(cornerRadius: 4).fill(DS.Palette.surfaceSecondary))
                            }
                            .buttonStyle(.plain)
                            .focusable(false)
                            .help("点击复制完整 SHA-256: \(sha)")
                        }
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 12)
                .frame(height: 30)
            }
        }
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(DS.Palette.surface))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
            .strokeBorder(DS.Palette.border, lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func arenaRow(arm: String,
                          isWinner: Bool,
                          net12: Double?,
                          net25: Double?,
                          meanBps: Double,
                          stopsText: String,
                          statusText: String,
                          statusColor: Color) -> some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Circle()
                    .fill(isWinner ? DS.Palette.success : DS.Palette.border)
                    .frame(width: 5.5, height: 5.5)
                Text(arm)
                    .font(DS.Font.mono(10.5, weight: isWinner ? .semibold : .medium))
                    .foregroundStyle(DS.Palette.textPrimary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Text(net12.map { String(format: "$%.4f", $0) } ?? "—")
                .font(DS.Font.mono(10.5, weight: .medium))
                .monospacedDigit()
                .foregroundStyle((net12 ?? 0) >= 0 ? DS.Palette.success : DS.Palette.textPrimary)
                .frame(width: 86, alignment: .trailing)

            Text(net25.map { String(format: "$%.4f", $0) } ?? "—")
                .font(DS.Font.mono(10.5, weight: .medium))
                .monospacedDigit()
                .foregroundStyle((net25 ?? 0) >= 0 ? DS.Palette.success : DS.Palette.textPrimary)
                .frame(width: 86, alignment: .trailing)

            Text(String(format: "%+.3f", meanBps))
                .font(DS.Font.mono(10.5, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(meanBps >= 0 ? DS.Palette.success : DS.Palette.warning)
                .frame(width: 80, alignment: .trailing)

            Text(stopsText)
                .font(DS.Font.mono(9.5))
                .monospacedDigit()
                .foregroundStyle(DS.Palette.textSecondary)
                .frame(width: 84, alignment: .trailing)

            Text(statusText)
                .font(DS.Font.mono(8.5, weight: .semibold))
                .foregroundStyle(statusColor)
                .padding(.horizontal, 5.5)
                .padding(.vertical, 2)
                .background(RoundedRectangle(cornerRadius: 4).fill(statusColor.opacity(0.12)))
                .frame(width: 78, alignment: .trailing)
        }
        .padding(.horizontal, 12)
        .frame(height: 34)
        .background(isWinner ? DS.Palette.success.opacity(0.04) : Color.clear)
    }

    // MARK: - Experiment Ledger (loop-exp)

    private var experimentLedgerSection: some View {
        let exps = flywheel.snapshot?.experiments ?? []

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("EXPERIMENT LEDGER")
                    .font(DS.Font.mono(9.5, weight: .semibold))
                    .tracking(0.8)
                    .foregroundStyle(DS.Palette.textTertiary)
                Text("loop-exp · #toxshield-flywheel")
                    .font(DS.Font.mono(9.5))
                    .foregroundStyle(DS.Palette.textTertiary)
                Spacer(minLength: 0)
                Text("\(exps.count)")
                    .font(DS.Font.mono(9.5))
                    .monospacedDigit()
                    .foregroundStyle(DS.Palette.textTertiary)
            }

            if exps.isEmpty {
                Text("暂无实验记录")
                    .font(DS.Font.meta)
                    .foregroundStyle(DS.Palette.textTertiary)
                    .padding(.vertical, 8)
            } else {
                VStack(spacing: 0) {
                    ForEach(exps) { exp in
                        experimentRow(exp)
                        if exp.id != exps.last?.id {
                            Divider().overlay(DS.Palette.divider.opacity(0.6))
                        }
                    }
                }
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(DS.Palette.surface))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(DS.Palette.border, lineWidth: 1))
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
        }
    }

    private func experimentRow(_ exp: FlywheelExperiment) -> some View {
        let isExpanded = expandedExpRef == exp.expRef
        let vColor = verdictColor(exp.verdict)

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Circle()
                    .fill(runStateColor(exp.state))
                    .frame(width: 5.5, height: 5.5)

                Text(exp.name)
                    .font(DS.Font.mono(10.5, weight: .medium))
                    .foregroundStyle(DS.Palette.textPrimary)
                    .lineLimit(1)

                Text(String(exp.expRef.prefix(12)))
                    .font(DS.Font.mono(9.5))
                    .foregroundStyle(DS.Palette.textTertiary)

                if let sha = exp.gitSHA {
                    Text(String(sha.prefix(7)))
                        .font(DS.Font.mono(9))
                        .foregroundStyle(DS.Palette.textTertiary)
                }

                Spacer(minLength: 4)

                ForEach(exp.metricsSummary.prefix(3)) { kv in
                    HStack(spacing: 3) {
                        Text(kv.key)
                            .font(DS.Font.mono(8.5))
                            .foregroundStyle(DS.Palette.textTertiary)
                        Text(kv.value)
                            .font(DS.Font.mono(9.5, weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(DS.Palette.textPrimary)
                    }
                }

                if let dur = exp.durationSeconds {
                    Text(formatDuration(dur))
                        .font(DS.Font.mono(9.5))
                        .monospacedDigit()
                        .foregroundStyle(DS.Palette.textTertiary)
                        .frame(width: 44, alignment: .trailing)
                }

                Text(exp.verdict)
                    .font(DS.Font.mono(8.5, weight: .semibold))
                    .foregroundStyle(vColor)
                    .padding(.horizontal, 5.5)
                    .padding(.vertical, 2)
                    .background(RoundedRectangle(cornerRadius: 4).fill(vColor.opacity(0.12)))
                    .frame(width: 72, alignment: .trailing)
            }
            .contentShape(Rectangle())
            .onTapGesture {
                expandedExpRef = isExpanded ? nil : exp.expRef
            }

            if isExpanded {
                HStack(spacing: 8) {
                    if let note = exp.verdictNote, !note.isEmpty {
                        Text(note)
                            .font(DS.Font.meta)
                            .foregroundStyle(DS.Palette.textSecondary)
                            .lineLimit(3)
                    }
                    Spacer(minLength: 8)
                    Button("复制 ID") {
                        copyValue(exp.expRef, label: String(exp.expRef.prefix(12)))
                    }
                    .buttonStyle(.plain)
                    .font(DS.Font.mono(9.5, weight: .medium))
                    .foregroundStyle(DS.Palette.accent)

                    if let taskRef = exp.taskRef,
                       let task = store.allTasks.first(where: { $0.taskRef == taskRef }) {
                        Button("打开会话") {
                            workspace.open(task: task, store: store, placement: .currentPane)
                        }
                        .buttonStyle(.plain)
                        .font(DS.Font.mono(9.5, weight: .medium))
                        .foregroundStyle(DS.Palette.accent)
                    }
                }
                .padding(.top, 2)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    // MARK: - States & Helpers

    private var loadingState: some View {
        VStack(spacing: 10) {
            Spacer()
            ProgressView().controlSize(.small)
            Text("正在连接 \(p620Alias)…")
                .font(DS.Font.meta)
                .foregroundStyle(DS.Palette.textSecondary)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func errorState(_ message: String) -> some View {
        VStack(spacing: 10) {
            Spacer()
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 18))
                .foregroundStyle(DS.Palette.warning)
            Text(message)
                .font(DS.Font.meta)
                .foregroundStyle(DS.Palette.textSecondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)
            headerActionButton(title: "重试", icon: "arrow.clockwise") {
                Task { await flywheel.refresh(sshAlias: p620Alias) }
            }
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func copyValue(_ value: String, label: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(value, forType: .string)
        copiedText = label
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
            if copiedText == label { copiedText = nil }
        }
    }

    private func runStateColor(_ state: String) -> Color {
        switch state.uppercased() {
        case "RUNNING": return DS.Palette.running
        case "DONE", "COMPLETED": return DS.Palette.success
        case "FAILED", "ERROR": return DS.Palette.error
        default: return DS.Palette.textTertiary
        }
    }

    private func verdictColor(_ verdict: String) -> Color {
        switch verdict.uppercased() {
        case "PASS", "PROMOTE": return DS.Palette.success
        case "MARGINAL", "CANDIDATE_IMPROVED_HOLD": return DS.Palette.warning
        case "NO_GO", "FAIL", "FAILED": return DS.Palette.error
        default: return DS.Palette.textSecondary
        }
    }

    private func formatDuration(_ seconds: Int) -> String {
        if seconds < 60 { return "\(seconds)s" }
        let m = seconds / 60
        let s = seconds % 60
        return "\(m)m\(s)s"
    }
}
