import AppKit
import SwiftUI

/// Self-Recursive ML Flywheel closed-loop control console.
///
/// Strict Linear aesthetic: flat surfaces, 1px hairline borders, tabular figures,
/// zero redundant subtitles.
struct FlywheelDashboardView: View {
    @ObservedObject var store: MonitorStore
    @ObservedObject var workspace: WorkspaceStore
    @EnvironmentObject private var dispatch: DispatchStore
    @ObservedObject private var flywheel = FlywheelStore.shared

    @State private var copiedText: String?
    @State private var confirmStopColab = false
    @State private var confirmTriggerInner = false
    @State private var expandedArmID: String?
    @State private var showReportExcerpt = false
    @State private var expandedExpRef: String?

    @State private var showRejectComposer = false
    @State private var rejectArmTarget: String?
    @State private var lessonCategory: String = "FALSIFIED"
    @State private var lessonInput: String = ""
    @State private var selectedFailureFilter: String?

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

            if let banner = flywheel.actionBanner {
                HStack(spacing: 8) {
                    Circle()
                        .fill(DS.Palette.accent)
                        .frame(width: 5.5, height: 5.5)
                    Text(banner)
                        .font(DS.Font.mono(10.5, weight: .medium))
                        .foregroundStyle(DS.Palette.textPrimary)
                    Spacer()
                    Button {
                        flywheel.actionBanner = nil
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(DS.Palette.textTertiary)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 7)
                .background(DS.Palette.accent.opacity(0.08))
                Divider().overlay(DS.Palette.divider)
            }

            if let error = flywheel.errorMessage, flywheel.snapshot == nil {
                errorState(error)
            } else if flywheel.snapshot == nil && flywheel.isLoading {
                loadingState
            } else if let snap = flywheel.snapshot {
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        kpiStrip(snap: snap, run: flywheel.selectedRun)

                        liveRollupAndDriftStrip(live: snap.liveChampion)

                        if let run = flywheel.selectedRun {
                            pipelineStrip(run: run)
                            arenaSection(run: run, live: snap.liveChampion)
                        }

                        badCasesSection(snap: snap)

                        campaignsSection(campaigns: snap.campaigns)

                        memorySection(items: snap.memory, currentRunID: flywheel.selectedRun?.runID)

                        experimentLedgerSection(exps: snap.experiments)
                    }
                    .padding(.horizontal, 24)
                    .padding(.top, 16)
                    .padding(.bottom, 30)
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
            Text("将在 \(p620Alias) 执行 colab stop --all，终止所有活跃的云端 GPU 会话以停止扣费。")
        }
        .alert("立即运行内环重训流水线？", isPresented: $confirmTriggerInner) {
            Button("启动内环") {
                Task { await flywheel.triggerInnerLoop(sshAlias: p620Alias) }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将在 \(p620Alias) 后台启动 systemd 内环服务（只读同步东京实盘 → 构建数据集 → Colab GPU 训练 → Gate 1-3 擂台评估，结束后自动执行 colab stop --all）。")
        }
    }

    // MARK: - Top Control Bar

    private var topBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "arrow.triangle.2.circlepath")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(DS.Palette.accent)

            instancePicker

            if let sched = flywheel.snapshot?.scheduler {
                let active = sched.serviceRunning || sched.lockHeld
                let color: Color = active ? DS.Palette.running : (sched.timerEnabled ? DS.Palette.success : DS.Palette.textTertiary)
                HStack(spacing: 4) {
                    Circle()
                        .fill(color)
                        .frame(width: 5, height: 5)
                    Text(active ? "INNER RUNNING" : "00:25 UTC · \(sched.countdownText)")
                        .font(DS.Font.mono(9.5, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(DS.Palette.textSecondary)
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(RoundedRectangle(cornerRadius: 5).fill(DS.Palette.surfaceSecondary))
                .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(DS.Palette.border, lineWidth: 1))
            }

            if let runs = flywheel.snapshot?.runs, !runs.isEmpty {
                Menu {
                    ForEach(runs) { r in
                        Button {
                            flywheel.selectRun(r.runID)
                        } label: {
                            HStack {
                                Text("\(r.runID) · \(r.winnerArm ?? r.verdict)")
                                if r.runID == flywheel.selectedRun?.runID {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 5) {
                        Text(flywheel.selectedRun?.runID ?? "选择批次")
                            .font(DS.Font.mono(10.5, weight: .medium))
                            .foregroundStyle(DS.Palette.textPrimary)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundStyle(DS.Palette.textTertiary)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3.5)
                    .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(DS.Palette.surfaceSecondary))
                    .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(DS.Palette.border, lineWidth: 1))
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }

            Spacer(minLength: 8)

            if let copiedText {
                Text("已复制 \(copiedText)")
                    .font(DS.Font.mono(9.5, weight: .medium))
                    .foregroundStyle(DS.Palette.success)
            }

            headerActionButton(
                title: "同步实盘",
                icon: "arrow.down.circle",
                spinning: flywheel.isSyncingLive
            ) {
                Task { await flywheel.syncLiveFeedback(sshAlias: p620Alias) }
            }
            .help("从东京实盘只读拉取最新成交与特征快照，并重新提炼 Bad Cases")

            headerActionButton(
                title: "运行内环",
                icon: "play.circle",
                spinning: flywheel.isTriggeringInner
            ) {
                confirmTriggerInner = true
            }
            .help("立即在 P620 触发一轮 5 阶段内环训练与擂台评估")

            headerPrimaryButton(
                title: "外环自进化",
                icon: "sparkles",
                spinning: flywheel.isStartingCampaign
            ) {
                Task {
                    if let taskRef = await flywheel.startOuterCampaign(
                        sshAlias: p620Alias,
                        focusMode: selectedFailureFilter,
                        monitor: store
                    ) {
                        openTaskIfAvailable(taskRef)
                    }
                }
            }
            .help("基于自动提炼的实盘残余亏损靶点与已证伪禁区，在隔离 Worktree 启动多轮 Researcher+Critic 自进化 Campaign")

            headerActionButton(
                title: "刷新",
                icon: "arrow.clockwise",
                spinning: flywheel.isLoading || flywheel.isProbingColab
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

    @ViewBuilder
    private var instancePicker: some View {
        let instances = flywheel.snapshot?.instances ?? []
        if instances.count > 1 {
            Menu {
                ForEach(instances) { inst in
                    Button {
                        flywheel.selectInstance(inst.specPath, sshAlias: p620Alias)
                    } label: {
                        HStack {
                            Text(inst.displayName)
                            if inst.isSelected { Image(systemName: "checkmark") }
                        }
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Text(instances.first(where: { $0.isSelected })?.displayName ?? "Flywheel")
                        .interfaceFont(size: 13.5, weight: .semibold)
                        .foregroundStyle(DS.Palette.textPrimary)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(DS.Palette.textTertiary)
                }
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
        } else {
            Text(instances.first?.displayName ?? "ToxShield · LeadMM")
                .interfaceFont(size: 13.5, weight: .semibold)
                .foregroundStyle(DS.Palette.textPrimary)
        }
    }

    private func headerActionButton(title: String,
                                    icon: String,
                                    spinning: Bool = false,
                                    action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if spinning {
                    ProgressView().controlSize(.mini).scaleEffect(0.7)
                } else {
                    Image(systemName: icon).font(.system(size: 10.5, weight: .medium))
                }
                Text(title).font(DS.Font.metaEmphasis)
            }
            .foregroundStyle(DS.Palette.textSecondary)
            .padding(.horizontal, 9)
            .frame(height: 26)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(DS.Palette.surfaceSecondary))
            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(DS.Palette.border, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .focusable(false)
        .disabled(spinning)
    }

    private func headerPrimaryButton(title: String,
                                     icon: String,
                                     spinning: Bool = false,
                                     action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if spinning {
                    ProgressView().controlSize(.mini).scaleEffect(0.7)
                } else {
                    Image(systemName: icon).font(.system(size: 10.5, weight: .semibold))
                }
                Text(title).font(DS.Font.metaEmphasis)
            }
            .foregroundStyle(Color.white)
            .padding(.horizontal, 10)
            .frame(height: 26)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(DS.Palette.accent))
        }
        .buttonStyle(.plain)
        .focusable(false)
        .disabled(spinning)
    }

    // MARK: - 4-Card KPI & Drift Strip

    private func kpiStrip(snap: FlywheelSnapshot, run: FlywheelRun?) -> some View {
        let live = snap.liveChampion
        let post = live.postDeploy.rounds > 0 ? live.postDeploy : live.latestDay
        let drift = live.drift
        let winnerRow = run?.winnerRow

        return LazyVGrid(
            columns: [GridItem(.adaptive(minimum: 205), spacing: 10)],
            alignment: .leading,
            spacing: 10
        ) {
            kpiCard(
                label: "LIVE CHAMPION",
                value: live.arm,
                subline: String(format: "%@ · $%+.3f (%+.2f bp) · %d rds / %d stops",
                                live.postDeploy.rounds > 0 ? "上线后" : live.latestDay.windowLabel,
                                post.netPnlUSD, post.meanNetBp, post.rounds, post.stops),
                accent: DS.Palette.success,
                badge: "LIVE"
            )

            kpiCard(
                label: "LIVE ↔ REPLAY DRIFT",
                value: String(format: "%+.2f bp vs %+.2f bp", drift.liveNetBps, drift.replayNetBps),
                subline: "特征快照 \(live.toxSnapshotsTotal) 条 · Maker 平仓 \(String(format: "%.0f%%", post.makerExitPct))",
                accent: driftColor(drift.state),
                badge: "\(drift.state) (\(String(format: "%+.2f", drift.deltaBps)) bp)"
            )

            kpiCard(
                label: "ARENA CHALLENGER",
                value: run?.winnerArm ?? "Pending",
                subline: {
                    if let w = winnerRow {
                        let deltaTxt = run?.deltaVsLiveUSD.map { String(format: "vs LIVE %+.4f$", $0) } ?? ""
                        return String(format: "OOS $%.4f (%+.2f bp) %@", w.meanOOSNetUSD, w.meanOOSNetBps, deltaTxt)
                    }
                    return "等待评估结果"
                }(),
                accent: verdictColor(run?.verdict ?? "PENDING"),
                badge: run?.verdict ?? "IDLE"
            )

            colabSentinelCard(run: run)
        }
    }

    private func kpiCard(label: String, value: String, subline: String, accent: Color, badge: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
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
                    .lineLimit(1)
            }
            Text(value)
                .font(DS.Font.mono(13, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(DS.Palette.textPrimary)
                .lineLimit(1)
                .truncationMode(.tail)
            Text(subline)
                .font(DS.Font.mono(9.5))
                .monospacedDigit()
                .foregroundStyle(DS.Palette.textSecondary)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(DS.Palette.surfaceSecondary.opacity(0.55)))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(DS.Palette.border, lineWidth: 1))
    }

    private func colabSentinelCard(run: FlywheelRun?) -> some View {
        let liveCU = flywheel.colabSentinel?.balanceCU ?? run?.colabUsage?.balanceAfterCU
        let active = flywheel.colabSentinel?.activeAssignments ?? run?.colabUsage?.finalActiveAssignments
        let leaking = (active ?? 0) > 0
        let accent: Color = leaking ? DS.Palette.error : DS.Palette.success

        return VStack(alignment: .leading, spacing: 6) {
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
                            .background(RoundedRectangle(cornerRadius: 4).fill(DS.Palette.error.opacity(0.14)))
                    }
                    .buttonStyle(.plain)
                } else {
                    Text(active == nil ? "PROBING" : "0 ACTIVE")
                        .font(DS.Font.mono(8.5, weight: .semibold))
                        .foregroundStyle(active == nil ? DS.Palette.textTertiary : accent)
                        .padding(.horizontal, 5.5)
                        .padding(.vertical, 2)
                        .background(RoundedRectangle(cornerRadius: 4)
                            .fill((active == nil ? DS.Palette.textTertiary : accent).opacity(0.12)))
                }
            }
            Text(liveCU.map { String(format: "%.2f CU", $0) } ?? "—")
                .font(DS.Font.mono(13, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(DS.Palette.textPrimary)
            Text(run?.colabUsage?.cuDelta.map { String(format: "单轮消耗 %.2f CU · %@", $0, run?.colabUsage?.sessionShape ?? "L4") } ?? "退出自动执行 colab stop --all")
                .font(DS.Font.mono(9.5))
                .foregroundStyle(DS.Palette.textSecondary)
                .lineLimit(1)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(DS.Palette.surfaceSecondary.opacity(0.55)))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
            .strokeBorder(leaking ? DS.Palette.error.opacity(0.45) : DS.Palette.border, lineWidth: 1))
    }

    // MARK: - Live Daily Rollups & Drift Diagnostic Bar

    private func liveRollupAndDriftStrip(live: FlywheelLiveChampion) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Circle()
                    .fill(driftColor(live.drift.state))
                    .frame(width: 6, height: 6)
                Text(live.versionLabel)
                    .font(DS.Font.mono(10, weight: .semibold))
                    .foregroundStyle(DS.Palette.textPrimary)
                Text("·")
                    .foregroundStyle(DS.Palette.textTertiary)
                Text(live.drift.summary)
                    .font(DS.Font.meta)
                    .foregroundStyle(DS.Palette.textSecondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                ForEach(live.modelSHAs.keys.sorted(), id: \.self) { sym in
                    if let sha = live.modelSHAs[sym] {
                        Button {
                            copyValue(sha, label: "LIVE \(sym)")
                        } label: {
                            Text("\(sym):\(sha.prefix(7))")
                                .font(DS.Font.mono(8.5))
                                .foregroundStyle(DS.Palette.textTertiary)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 2)
                                .background(RoundedRectangle(cornerRadius: 4).fill(DS.Palette.surfaceSecondary))
                        }
                        .buttonStyle(.plain)
                        .help("点击复制线上 \(sym) 模型 SHA-256: \(sha)")
                    }
                }
            }

            if !live.dailyRollups.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(live.dailyRollups.prefix(6)) { day in
                            HStack(spacing: 6) {
                                Text(String(day.date.suffix(5)))
                                    .font(DS.Font.mono(9.5, weight: .semibold))
                                    .foregroundStyle(DS.Palette.textPrimary)
                                Text(String(format: "$%+.2f", day.netPnlUSD))
                                    .font(DS.Font.mono(9.5, weight: .medium))
                                    .monospacedDigit()
                                    .foregroundStyle(day.netPnlUSD >= 0 ? DS.Palette.success : DS.Palette.warning)
                                Text(String(format: "%+.1fbp", day.meanNetBp))
                                    .font(DS.Font.mono(9))
                                    .monospacedDigit()
                                    .foregroundStyle(DS.Palette.textSecondary)
                                Text("\(day.rounds)r/\(day.stops)s")
                                    .font(DS.Font.mono(8.5))
                                    .monospacedDigit()
                                    .foregroundStyle(day.stops == 0 ? DS.Palette.success : DS.Palette.textTertiary)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(RoundedRectangle(cornerRadius: 5).fill(DS.Palette.surfaceSecondary.opacity(0.45)))
                            .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(DS.Palette.border, lineWidth: 1))
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(DS.Palette.surface))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(DS.Palette.border, lineWidth: 1))
    }

    // MARK: - 5-Stage Pipeline Strip

    private func pipelineStrip(run: FlywheelRun) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                sectionHeader("INNER PIPELINE")
                if let ts = run.updatedAtUTC {
                    Text(ts)
                        .font(DS.Font.mono(9.5))
                        .foregroundStyle(DS.Palette.textTertiary)
                }
                Spacer()
                if run.gate1TotalCount > 0 {
                    let g1OK = run.gate1PassCount == run.gate1TotalCount
                    Text("GATE 1 GOLDEN \(run.gate1PassCount)/\(run.gate1TotalCount)")
                        .font(DS.Font.mono(8.5, weight: .semibold))
                        .foregroundStyle(g1OK ? DS.Palette.success : DS.Palette.error)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(RoundedRectangle(cornerRadius: 4)
                            .fill((g1OK ? DS.Palette.success : DS.Palette.error).opacity(0.12)))
                }
            }

            HStack(spacing: 8) {
                ForEach(run.steps) { step in
                    let color = runStateColor(step.state)
                    HStack(spacing: 6) {
                        Circle().fill(color).frame(width: 6, height: 6)
                        Text(step.label)
                            .font(DS.Font.mono(10, weight: .medium))
                            .foregroundStyle(DS.Palette.textPrimary)
                            .lineLimit(1)
                        Spacer(minLength: 2)
                        if let sec = step.elapsedSec {
                            Text(step.reused ? "cached" : formatDuration(Int(sec)))
                                .font(DS.Font.mono(9))
                                .foregroundStyle(DS.Palette.textTertiary)
                        }
                    }
                    .padding(.horizontal, 10)
                    .frame(height: 30)
                    .frame(maxWidth: .infinity)
                    .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(DS.Palette.surfaceSecondary.opacity(0.4)))
                    .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(step.state.lowercased() == "running" ? DS.Palette.running : DS.Palette.border, lineWidth: 1))
                }
            }
        }
    }

    // MARK: - Dynamic Arena Leaderboard + Attribution + Promotion Gate

    private func arenaSection(run: FlywheelRun, live: FlywheelLiveChampion) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                sectionHeader("CHAMPION VS CHALLENGERS ARENA")
                Text("\(run.oosWindowLabel) · \(run.multidayWindowLabel) · 点击任意行查看分品种拆解")
                    .font(DS.Font.mono(9))
                    .foregroundStyle(DS.Palette.textTertiary)
                Spacer()
                if run.reportExcerpt != nil {
                    Button {
                        showReportExcerpt.toggle()
                    } label: {
                        Text(showReportExcerpt ? "收起报告摘要" : "查看归因摘要")
                            .font(DS.Font.mono(9.5, weight: .medium))
                            .foregroundStyle(DS.Palette.accent)
                    }
                    .buttonStyle(.plain)
                }
            }

            if run.arms.isEmpty {
                Text("当前批次尚无擂台回测结果")
                    .font(DS.Font.meta)
                    .foregroundStyle(DS.Palette.textSecondary)
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 8).fill(DS.Palette.surfaceSecondary.opacity(0.35)))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(DS.Palette.border, lineWidth: 1))
            } else {
                VStack(spacing: 0) {
                    HStack(spacing: 8) {
                        Text("ARM").frame(maxWidth: .infinity, alignment: .leading)
                        Text("1.2ms OOS").frame(width: 82, alignment: .trailing)
                        Text("2.5ms OOS").frame(width: 82, alignment: .trailing)
                        Text("4D MEAN").frame(width: 82, alignment: .trailing)
                        Text("MEAN bps").frame(width: 74, alignment: .trailing)
                        Text("RESCUED").frame(width: 90, alignment: .trailing)
                        Text("ROLE").frame(width: 74, alignment: .trailing)
                    }
                    .font(DS.Font.mono(8.5, weight: .semibold))
                    .foregroundStyle(DS.Palette.textTertiary)
                    .padding(.horizontal, 12)
                    .frame(height: 28)
                    .background(DS.Palette.surfaceSecondary.opacity(0.7))

                    Divider().overlay(DS.Palette.divider)

                    ForEach(run.arms) { row in
                        arenaArmRowView(row: row, run: run)
                        if row.id != run.arms.last?.id {
                            Divider().overlay(DS.Palette.divider.opacity(0.6))
                        }
                    }

                    // Winner Promotion & Rejection Gate Footer
                    if let winner = run.winnerRow, !winner.isLiveChampion {
                        Divider().overlay(DS.Palette.divider)
                        promotionGateFooter(run: run, winner: winner)
                    }
                }
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(DS.Palette.surface))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(DS.Palette.border, lineWidth: 1))
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }

            if showReportExcerpt, let excerpt = run.reportExcerpt {
                Text(excerpt)
                    .font(DS.Font.mono(10))
                    .foregroundStyle(DS.Palette.codeLogText)
                    .textSelection(.enabled)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 8).fill(DS.Palette.surfaceSecondary.opacity(0.45)))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(DS.Palette.border, lineWidth: 1))
            }
        }
    }

    private func arenaArmRowView(row: FlywheelArmRow, run: FlywheelRun) -> some View {
        let isExpanded = expandedArmID == "\(run.runID):\(row.arm)"
        let rColor = roleColor(row.role)

        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(row.isWinner ? DS.Palette.success : (row.isLiveChampion ? DS.Palette.accent : DS.Palette.border))
                        .frame(width: 5.5, height: 5.5)
                    Text(row.arm)
                        .font(DS.Font.mono(10.5, weight: (row.isWinner || row.isLiveChampion) ? .semibold : .medium))
                        .foregroundStyle(DS.Palette.textPrimary)
                        .lineLimit(1)
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundStyle(DS.Palette.textTertiary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Text(row.net12ms.map { String(format: "$%.4f", $0) } ?? "—")
                    .font(DS.Font.mono(10.5, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle((row.net12ms ?? 0) >= 0 ? DS.Palette.success : DS.Palette.textPrimary)
                    .frame(width: 82, alignment: .trailing)

                Text(row.net25ms.map { String(format: "$%.4f", $0) } ?? "—")
                    .font(DS.Font.mono(10.5, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle((row.net25ms ?? 0) >= 0 ? DS.Palette.success : DS.Palette.textPrimary)
                    .frame(width: 82, alignment: .trailing)

                Text(row.multidayMeanNetUSD.map { String(format: "$%.4f", $0) } ?? "—")
                    .font(DS.Font.mono(10.5, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle((row.multidayMeanNetUSD ?? 0) >= 0 ? DS.Palette.success : DS.Palette.textSecondary)
                    .frame(width: 82, alignment: .trailing)

                Text(String(format: "%+.3f", row.meanOOSNetBps))
                    .font(DS.Font.mono(10.5, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(row.meanOOSNetBps >= 0 ? DS.Palette.success : DS.Palette.warning)
                    .frame(width: 74, alignment: .trailing)

                Text(row.rescuedSummaryText)
                    .font(DS.Font.mono(9.5))
                    .monospacedDigit()
                    .foregroundStyle(DS.Palette.textSecondary)
                    .frame(width: 90, alignment: .trailing)

                Text(row.role)
                    .font(DS.Font.mono(8.5, weight: .semibold))
                    .foregroundStyle(rColor)
                    .padding(.horizontal, 5.5)
                    .padding(.vertical, 2)
                    .background(RoundedRectangle(cornerRadius: 4).fill(rColor.opacity(0.12)))
                    .frame(width: 74, alignment: .trailing)
            }
            .padding(.horizontal, 12)
            .frame(height: 34)
            .background(row.isWinner ? DS.Palette.success.opacity(0.04) : (row.isLiveChampion ? DS.Palette.accent.opacity(0.035) : Color.clear))
            .contentShape(Rectangle())
            .onTapGesture {
                let key = "\(run.runID):\(row.arm)"
                expandedArmID = (expandedArmID == key) ? nil : key
            }

            if isExpanded {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 16) {
                        ForEach(row.perSymbol) { sym in
                            HStack(spacing: 6) {
                                Text(sym.symbol)
                                    .font(DS.Font.mono(9.5, weight: .semibold))
                                    .foregroundStyle(DS.Palette.textPrimary)
                                Text("1.2ms \(sym.net12ms.map { String(format: "$%+.4f", $0) } ?? "—")")
                                    .font(DS.Font.mono(9.5))
                                    .foregroundStyle((sym.net12ms ?? 0) >= 0 ? DS.Palette.success : DS.Palette.textSecondary)
                                Text("2.5ms \(sym.net25ms.map { String(format: "$%+.4f", $0) } ?? "—")")
                                    .font(DS.Font.mono(9.5))
                                    .foregroundStyle((sym.net25ms ?? 0) >= 0 ? DS.Palette.success : DS.Palette.textSecondary)
                                if let mk = sym.makerPct {
                                    Text(String(format: "Maker %.1f%%", mk))
                                        .font(DS.Font.mono(9))
                                        .foregroundStyle(DS.Palette.textTertiary)
                                }
                                if let st = sym.stops12ms {
                                    Text("\(st) stops")
                                        .font(DS.Font.mono(9))
                                        .foregroundStyle(st == 0 ? DS.Palette.success : DS.Palette.warning)
                                }
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(RoundedRectangle(cornerRadius: 5).fill(DS.Palette.surface))
                            .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(DS.Palette.border, lineWidth: 1))
                        }
                        if let dd = row.maxDDUSD {
                            Text(String(format: "MaxDD $%.3f", dd))
                                .font(DS.Font.mono(9.5))
                                .foregroundStyle(DS.Palette.textTertiary)
                        }
                        Spacer()
                    }

                    if row.isWinner && !run.featureGains.isEmpty {
                        ForEach(run.featureGains.keys.sorted(), id: \.self) { sym in
                            if let feats = run.featureGains[sym] {
                                Text("Top Features (\(sym)): \(feats.joined(separator: " · "))")
                                    .font(DS.Font.mono(9))
                                    .foregroundStyle(DS.Palette.textTertiary)
                                    .lineLimit(1)
                            }
                        }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(DS.Palette.surfaceSecondary.opacity(0.35))
            }
        }
    }

    private func promotionGateFooter(run: FlywheelRun, winner: FlywheelArmRow) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("PROMOTION GATE")
                    .font(DS.Font.mono(8.5, weight: .semibold))
                    .foregroundStyle(DS.Palette.textTertiary)

                ForEach(run.winnerSHAs.keys.sorted(), id: \.self) { sym in
                    if let sha = run.winnerSHAs[sym] {
                        Button {
                            copyValue(sha, label: "\(sym) SHA")
                        } label: {
                            HStack(spacing: 4) {
                                Text(sym).font(DS.Font.mono(9, weight: .semibold)).foregroundStyle(DS.Palette.textSecondary)
                                Text(String(sha.prefix(10))).font(DS.Font.mono(9)).foregroundStyle(DS.Palette.textTertiary)
                            }
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(RoundedRectangle(cornerRadius: 4).fill(DS.Palette.surfaceSecondary))
                        }
                        .buttonStyle(.plain)
                        .help("点击复制候选 \(sym) 模型 SHA-256: \(sha)")
                    }
                }

                Spacer(minLength: 8)

                Button {
                    rejectArmTarget = winner.arm
                    lessonCategory = "FALSIFIED"
                    showRejectComposer.toggle()
                } label: {
                    Text("驳回并记入禁区")
                        .font(DS.Font.mono(9.5, weight: .medium))
                        .foregroundStyle(DS.Palette.warning)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(RoundedRectangle(cornerRadius: 5).fill(DS.Palette.warning.opacity(0.10)))
                }
                .buttonStyle(.plain)

                Button {
                    Task {
                        if let taskRef = await flywheel.launchPromotionPreflightTask(
                            sshAlias: p620Alias,
                            run: run,
                            arm: winner,
                            monitor: store
                        ) {
                            openTaskIfAvailable(taskRef)
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "checkmark.shield")
                            .font(.system(size: 10, weight: .semibold))
                        Text("发起晋升预检")
                            .font(DS.Font.mono(9.5, weight: .semibold))
                    }
                    .foregroundStyle(Color.white)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(RoundedRectangle(cornerRadius: 5).fill(DS.Palette.success))
                }
                .buttonStyle(.plain)
                .help("在 /work/dev/orion-hft 创建只读一致性与灰度晋升预检会话（不自动重启东京实盘）")
            }

            if showRejectComposer {
                HStack(spacing: 8) {
                    Text("驳回原因 / 禁区规则:")
                        .font(DS.Font.mono(9.5))
                        .foregroundStyle(DS.Palette.textSecondary)
                    TextField("例如：SKHYNIX 2.5ms 延迟下仍为负收益，需单独拆分品种阈值后再晋升", text: $lessonInput)
                        .textFieldStyle(.roundedBorder)
                        .font(DS.Font.mono(10.5))
                    Button("写入记忆") {
                        let note = lessonInput
                        lessonInput = ""
                        showRejectComposer = false
                        Task {
                            _ = await flywheel.recordLesson(
                                sshAlias: p620Alias,
                                category: "FALSIFIED",
                                text: note,
                                arm: rejectArmTarget ?? winner.arm,
                                runID: run.runID
                            )
                        }
                    }
                    .buttonStyle(.plain)
                    .font(DS.Font.mono(9.5, weight: .semibold))
                    .foregroundStyle(DS.Palette.accent)
                    .disabled(lessonInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(DS.Palette.surfaceSecondary.opacity(0.25))
    }

    // MARK: - Auto-Mined Bad Cases & Targeted Outer-Loop Trigger

    private func badCasesSection(snap: FlywheelSnapshot) -> some View {
        let filteredCases = snap.badCases.filter { bc in
            guard let f = selectedFailureFilter else { return true }
            return bc.failureMode == f
        }

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                sectionHeader("AUTO-MINED LIVE BAD CASES")
                Text("优先展示当前线上模型部署后的残余大额逆向切片（<= -15bp 或止损）")
                    .font(DS.Font.mono(9))
                    .foregroundStyle(DS.Palette.textTertiary)
                Spacer()
                if selectedFailureFilter != nil {
                    Button("显示全部") { selectedFailureFilter = nil }
                        .buttonStyle(.plain)
                        .font(DS.Font.mono(9.5, weight: .medium))
                        .foregroundStyle(DS.Palette.accent)
                }
            }

            if !snap.failureModes.isEmpty {
                HStack(spacing: 8) {
                    ForEach(snap.failureModes) { fm in
                        let selected = selectedFailureFilter == fm.mode
                        HStack(spacing: 6) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(fm.label)
                                    .font(DS.Font.mono(9.5, weight: .semibold))
                                    .foregroundStyle(DS.Palette.textPrimary)
                                    .lineLimit(1)
                                Text("\(fm.events) 次事件 / \(fm.rounds) 轮 · \(String(format: "$%.3f", fm.lossUSD))")
                                    .font(DS.Font.mono(9))
                                    .monospacedDigit()
                                    .foregroundStyle(DS.Palette.warning)
                            }
                            Spacer(minLength: 4)
                            Button {
                                Task {
                                    if let taskRef = await flywheel.startOuterCampaign(
                                        sshAlias: p620Alias,
                                        focusMode: fm.mode,
                                        monitor: store
                                    ) {
                                        openTaskIfAvailable(taskRef)
                                    }
                                }
                            } label: {
                                Text("定向进化 ↗")
                                    .font(DS.Font.mono(8.5, weight: .semibold))
                                    .foregroundStyle(DS.Palette.accent)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 3)
                                    .background(RoundedRectangle(cornerRadius: 4).fill(DS.Palette.accent.opacity(0.12)))
                            }
                            .buttonStyle(.plain)
                            .help("针对「\(fm.label)」自动打包亏损切片并启动外环 Campaign")
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 7)
                            .fill(selected ? DS.Palette.accent.opacity(0.08) : DS.Palette.surfaceSecondary.opacity(0.45)))
                        .overlay(RoundedRectangle(cornerRadius: 7)
                            .strokeBorder(selected ? DS.Palette.accent : DS.Palette.border, lineWidth: 1))
                        .contentShape(Rectangle())
                        .onTapGesture {
                            selectedFailureFilter = selected ? nil : fm.mode
                        }
                    }
                }
            }

            if filteredCases.isEmpty {
                Text("当前筛选条件下无实盘止损或重度逆向切片")
                    .font(DS.Font.meta)
                    .foregroundStyle(DS.Palette.textTertiary)
                    .padding(.vertical, 6)
            } else {
                VStack(spacing: 0) {
                    ForEach(filteredCases.prefix(8)) { bc in
                        HStack(spacing: 8) {
                            if bc.isPostDeploy {
                                Text("LIVE v2")
                                    .font(DS.Font.mono(8, weight: .semibold))
                                    .foregroundStyle(DS.Palette.accent)
                                    .padding(.horizontal, 4.5)
                                    .padding(.vertical, 1.5)
                                    .background(RoundedRectangle(cornerRadius: 3.5).fill(DS.Palette.accent.opacity(0.14)))
                            } else {
                                Text(String(bc.date.suffix(5)))
                                    .font(DS.Font.mono(8.5))
                                    .foregroundStyle(DS.Palette.textTertiary)
                            }

                            Text(String(bc.utcTime.prefix(8)))
                                .font(DS.Font.mono(9.5))
                                .monospacedDigit()
                                .foregroundStyle(DS.Palette.textSecondary)
                                .frame(width: 60, alignment: .leading)

                            Text("\(bc.symbol) \(bc.side)")
                                .font(DS.Font.mono(10, weight: .semibold))
                                .foregroundStyle(DS.Palette.textPrimary)
                                .frame(width: 108, alignment: .leading)

                            Text(String(format: "%.1fs · %dr", bc.holdSec, bc.roundsCount))
                                .font(DS.Font.mono(9.5))
                                .monospacedDigit()
                                .foregroundStyle(DS.Palette.textSecondary)
                                .frame(width: 72, alignment: .trailing)

                            Text(String(format: "$%.3f (%.1fbp)", bc.netPnlUSD, bc.worstNetBp))
                                .font(DS.Font.mono(9.5, weight: .medium))
                                .monospacedDigit()
                                .foregroundStyle(DS.Palette.error)
                                .frame(width: 122, alignment: .trailing)

                            Text(bc.diagnosis)
                                .font(DS.Font.meta)
                                .foregroundStyle(DS.Palette.textSecondary)
                                .lineLimit(1)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.leading, 6)

                            if let rescued = bc.rescuedByV3 {
                                Text(rescued ? "V3 RESCUED" : "UNSOLVED")
                                    .font(DS.Font.mono(8, weight: .semibold))
                                    .foregroundStyle(rescued ? DS.Palette.success : DS.Palette.warning)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 2)
                                    .background(RoundedRectangle(cornerRadius: 4)
                                        .fill((rescued ? DS.Palette.success : DS.Palette.warning).opacity(0.12)))
                            }
                        }
                        .padding(.horizontal, 12)
                        .frame(height: 31)

                        if bc.id != filteredCases.prefix(8).last?.id {
                            Divider().overlay(DS.Palette.divider.opacity(0.6))
                        }
                    }
                }
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(DS.Palette.surface))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(DS.Palette.border, lineWidth: 1))
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
        }
    }

    // MARK: - Outer-Loop Self-Evolution Campaigns (loop-job campaign)

    private func campaignsSection(campaigns: [FlywheelCampaign]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                sectionHeader("OUTER-LOOP SELF-EVOLUTION CAMPAIGNS")
                Text("Git Worktree 隔离实验臂 · Researcher + 独立只读 Critic 证伪漏斗")
                    .font(DS.Font.mono(9))
                    .foregroundStyle(DS.Palette.textTertiary)
                Spacer()
                Text("\(campaigns.count)")
                    .font(DS.Font.mono(9.5))
                    .foregroundStyle(DS.Palette.textTertiary)
            }

            if campaigns.isEmpty {
                HStack(spacing: 10) {
                    Text("尚未启动外环 Campaign — 点击顶部「外环自进化」或任意亏损靶点的「定向进化 ↗」即可开启多轮结构探索。")
                        .font(DS.Font.meta)
                        .foregroundStyle(DS.Palette.textTertiary)
                    Spacer()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(RoundedRectangle(cornerRadius: 8).fill(DS.Palette.surfaceSecondary.opacity(0.3)))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(DS.Palette.border, lineWidth: 1))
            } else {
                VStack(spacing: 0) {
                    ForEach(campaigns) { cmp in
                        let sColor = campaignStateColor(cmp.state)
                        HStack(spacing: 10) {
                            Circle().fill(sColor).frame(width: 6, height: 6)

                            Text(cmp.title)
                                .font(DS.Font.mono(10.5, weight: .semibold))
                                .foregroundStyle(DS.Palette.textPrimary)
                                .lineLimit(1)

                            Text("R\(cmp.currentRound)/\(cmp.maxRounds) · S\(cmp.currentStage)")
                                .font(DS.Font.mono(9.5))
                                .monospacedDigit()
                                .foregroundStyle(DS.Palette.textSecondary)

                            if let m = cmp.bestMetric {
                                Text(String(format: "best %.4f", m))
                                    .font(DS.Font.mono(9.5, weight: .medium))
                                    .foregroundStyle(DS.Palette.success)
                            }

                            Spacer()

                            if let tRef = cmp.activeTaskRef ?? cmp.criticTaskRef {
                                Button("打开会话") {
                                    openTaskIfAvailable(tRef)
                                }
                                .buttonStyle(.plain)
                                .font(DS.Font.mono(9.5, weight: .medium))
                                .foregroundStyle(DS.Palette.accent)
                            }

                            if cmp.state == "AWAITING_APPROVAL" {
                                Button("批准") {
                                    Task {
                                        await flywheel.performCampaignAction(
                                            sshAlias: p620Alias,
                                            action: "approve",
                                            campaignRef: cmp.campaignRef
                                        )
                                    }
                                }
                                .buttonStyle(.plain)
                                .font(DS.Font.mono(9, weight: .semibold))
                                .foregroundStyle(DS.Palette.success)

                                Button("驳回") {
                                    Task {
                                        await flywheel.performCampaignAction(
                                            sshAlias: p620Alias,
                                            action: "reject",
                                            campaignRef: cmp.campaignRef,
                                            note: "人工审核未达晋升标准"
                                        )
                                    }
                                }
                                .buttonStyle(.plain)
                                .font(DS.Font.mono(9, weight: .semibold))
                                .foregroundStyle(DS.Palette.warning)
                            } else if cmp.state == "RUNNING" {
                                Button("取消") {
                                    Task {
                                        await flywheel.performCampaignAction(
                                            sshAlias: p620Alias,
                                            action: "cancel",
                                            campaignRef: cmp.campaignRef
                                        )
                                    }
                                }
                                .buttonStyle(.plain)
                                .font(DS.Font.mono(9))
                                .foregroundStyle(DS.Palette.error)
                            }

                            Text(cmp.state)
                                .font(DS.Font.mono(8.5, weight: .semibold))
                                .foregroundStyle(sColor)
                                .padding(.horizontal, 5.5)
                                .padding(.vertical, 2)
                                .background(RoundedRectangle(cornerRadius: 4).fill(sColor.opacity(0.12)))
                        }
                        .padding(.horizontal, 12)
                        .frame(height: 34)

                        if cmp.id != campaigns.last?.id {
                            Divider().overlay(DS.Palette.divider.opacity(0.6))
                        }
                    }
                }
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(DS.Palette.surface))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(DS.Palette.border, lineWidth: 1))
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
        }
    }

    // MARK: - Self-Learning Knowledge Stream (research.md Priors & Guardrails)

    @State private var quickLessonText: String = ""
    @State private var quickLessonCategory: String = "FALSIFIED"

    private func memorySection(items: [FlywheelMemoryItem], currentRunID: String?) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                sectionHeader("LEARNED PRIORS & FALSIFIED DEAD-ENDS")
                Text("每次外环自动注入 · 防止重复尝试已证伪方向")
                    .font(DS.Font.mono(9))
                    .foregroundStyle(DS.Palette.textTertiary)
                Spacer()
                Text("\(items.count)")
                    .font(DS.Font.mono(9.5))
                    .foregroundStyle(DS.Palette.textTertiary)
            }

            HStack(spacing: 8) {
                Menu {
                    Button("禁区 / 已证伪 (FALSIFIED)") { quickLessonCategory = "FALSIFIED" }
                    Button("有效规律 (VERIFIED)") { quickLessonCategory = "VERIFIED" }
                    Button("待验证假设 (HYPOTHESIS)") { quickLessonCategory = "HYPOTHESIS" }
                } label: {
                    let cColor = memoryCategoryColor(quickLessonCategory)
                    HStack(spacing: 4) {
                        Text(quickLessonCategory)
                            .font(DS.Font.mono(8.5, weight: .semibold))
                            .foregroundStyle(cColor)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 7.5, weight: .semibold))
                            .foregroundStyle(cColor)
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 4)
                    .background(RoundedRectangle(cornerRadius: 5).fill(cColor.opacity(0.12)))
                }
                .menuStyle(.borderlessButton)
                .fixedSize()

                TextField("添加经验或证伪禁区（回车直接写入 P620 共享记忆，下一轮 Campaign 自动生效）…", text: $quickLessonText)
                    .textFieldStyle(.plain)
                    .font(DS.Font.mono(10.5))
                    .onSubmit {
                        submitQuickLesson(runID: currentRunID)
                    }

                Button("沉淀") {
                    submitQuickLesson(runID: currentRunID)
                }
                .buttonStyle(.plain)
                .font(DS.Font.mono(9.5, weight: .semibold))
                .foregroundStyle(DS.Palette.accent)
                .disabled(quickLessonText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || flywheel.isRecordingLesson)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 7).fill(DS.Palette.surfaceSecondary.opacity(0.45)))
            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(DS.Palette.border, lineWidth: 1))

            if !items.isEmpty {
                VStack(spacing: 0) {
                    ForEach(items.prefix(8)) { item in
                        let cColor = memoryCategoryColor(item.category)
                        HStack(alignment: .top, spacing: 8) {
                            Text(item.category)
                                .font(DS.Font.mono(8, weight: .semibold))
                                .foregroundStyle(cColor)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 2)
                                .background(RoundedRectangle(cornerRadius: 3.5).fill(cColor.opacity(0.12)))
                                .frame(width: 74, alignment: .leading)

                            Text(item.text)
                                .font(DS.Font.mono(10))
                                .foregroundStyle(DS.Palette.textPrimary)
                                .lineLimit(2)
                                .frame(maxWidth: .infinity, alignment: .leading)

                            Text(String(item.timestamp.prefix(10)))
                                .font(DS.Font.mono(8.5))
                                .foregroundStyle(DS.Palette.textTertiary)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)

                        if item.id != items.prefix(8).last?.id {
                            Divider().overlay(DS.Palette.divider.opacity(0.6))
                        }
                    }
                }
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(DS.Palette.surface))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(DS.Palette.border, lineWidth: 1))
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
        }
    }

    private func submitQuickLesson(runID: String?) {
        let text = quickLessonText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let cat = quickLessonCategory
        quickLessonText = ""
        Task {
            _ = await flywheel.recordLesson(
                sshAlias: p620Alias,
                category: cat,
                text: text,
                arm: nil,
                runID: runID
            )
        }
    }

    // MARK: - Experiment Ledger (loop-exp)

    private func experimentLedgerSection(exps: [FlywheelExperiment]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                sectionHeader("EXPERIMENT LEDGER")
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
                    .padding(.vertical, 6)
            } else {
                VStack(spacing: 0) {
                    ForEach(exps.prefix(10)) { exp in
                        experimentRow(exp)
                        if exp.id != exps.prefix(10).last?.id {
                            Divider().overlay(DS.Palette.divider.opacity(0.6))
                        }
                    }
                }
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(DS.Palette.surface))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(DS.Palette.border, lineWidth: 1))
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
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(RoundedRectangle(cornerRadius: 3).fill(DS.Palette.surfaceSecondary))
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
                        .frame(width: 48, alignment: .trailing)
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

                    if let taskRef = exp.taskRef {
                        Button("打开会话") {
                            openTaskIfAvailable(taskRef)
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

    private func sectionHeader(_ text: String) -> some View {
        Text(text)
            .font(DS.Font.mono(9.5, weight: .semibold))
            .tracking(0.8)
            .foregroundStyle(DS.Palette.textTertiary)
    }

    private func openTaskIfAvailable(_ taskRef: String) {
        if let task = store.allTasks.first(where: { $0.taskRef == taskRef }) {
            workspace.open(task: task, store: store, placement: .currentPane)
        } else {
            store.beginSelection(taskRef)
            Task { @MainActor in
                for _ in 0..<6 {
                    try? await Task.sleep(nanoseconds: 400_000_000)
                    store.wakePolling()
                    await store.refresh()
                    if let found = store.allTasks.first(where: { $0.taskRef == taskRef }) {
                        workspace.open(task: found, store: store, placement: .currentPane)
                        break
                    }
                }
            }
        }
    }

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
                .frame(maxWidth: 440)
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

    private func driftColor(_ state: String) -> Color {
        switch state.uppercased() {
        case "HEALTHY": return DS.Palette.success
        case "WARMING_UP": return DS.Palette.accent
        case "WATCH": return DS.Palette.warning
        case "DRIFT_ALERT", "DEGRADED": return DS.Palette.error
        default: return DS.Palette.textSecondary
        }
    }

    private func roleColor(_ role: String) -> Color {
        switch role.uppercased() {
        case "WINNER": return DS.Palette.success
        case "LIVE": return DS.Palette.accent
        case "ELIGIBLE": return DS.Palette.running
        case "V1 BASE": return DS.Palette.textSecondary
        default: return DS.Palette.textTertiary
        }
    }

    private func campaignStateColor(_ state: String) -> Color {
        switch state.uppercased() {
        case "RUNNING": return DS.Palette.running
        case "AWAITING_APPROVAL": return DS.Palette.warning
        case "PROMOTED", "COMPLETED": return DS.Palette.success
        case "STOPPED_NOGO", "FAILED", "CANCELLED": return DS.Palette.error
        default: return DS.Palette.textSecondary
        }
    }

    private func memoryCategoryColor(_ cat: String) -> Color {
        switch cat.uppercased() {
        case "VERIFIED": return DS.Palette.success
        case "FALSIFIED": return DS.Palette.error
        case "HYPOTHESIS": return DS.Palette.accent
        default: return DS.Palette.textSecondary
        }
    }

    private func runStateColor(_ state: String) -> Color {
        switch state.lowercased() {
        case "running": return DS.Palette.running
        case "done", "completed": return DS.Palette.success
        case "failed", "error": return DS.Palette.error
        default: return DS.Palette.textTertiary
        }
    }

    private func verdictColor(_ verdict: String) -> Color {
        switch verdict.uppercased() {
        case "PASS", "PROMOTE", "CANDIDATE_READY": return DS.Palette.success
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
