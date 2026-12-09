import SwiftUI

/// Linear-style Settings page for Loop's built-in Supervisor (TypeSafe AI JEV + OpenCode Go DeepSeek).
/// Supports adding, updating, testing, and deleting API keys stored in `~/.config/loop/supervisor.env` (0600).
struct SupervisorSettingsView: View {
    @EnvironmentObject var supervisor: SupervisorStore

    @State private var jevInput = ""
    @State private var opencodeInput = ""
    @State private var budgetInput = ""

    @State private var notice: String?
    @State private var noticeIsError = false
    @State private var testingJev = false
    @State private var testingOpenCode = false

    private let fieldWidth: CGFloat = 240

    var body: some View {
        LinearSettingsPage(title: "Supervisor & Keys") {
            HStack(spacing: 8) {
                if let notice {
                    Text(notice)
                        .font(DS.Font.meta)
                        .foregroundStyle(noticeIsError ? DS.Palette.error : DS.Palette.success)
                }
                LinearIconButton(
                    systemImage: "arrow.clockwise",
                    disabled: supervisor.isRefreshing,
                    help: "刷新用量与连通状态"
                ) {
                    Task { await supervisor.refreshUsage() }
                }
            }
        } content: {
            // MARK: - TypeSafe AI JEV (System 1)
            LinearSettingsSection("JEV · System 1 快速决策") {
                LinearSettingsRow(
                    title: "API Key",
                    meta: supervisor.jevKeyMask ?? "未配置（写入 ~/.config/loop/supervisor.env）",
                    monoMeta: true,
                    badge: statusBadge(configured: supervisor.hasJevKey, online: supervisor.jevOnline),
                    badgeColor: statusColor(configured: supervisor.hasJevKey, online: supervisor.jevOnline)
                ) {
                    HStack(spacing: 6) {
                        LinearInlineSecureField(
                            placeholder: supervisor.hasJevKey ? "输入新 Key 覆盖…" : "apikey_…",
                            text: $jevInput,
                            width: fieldWidth,
                            onSubmit: { saveJev() }
                        )
                        LinearPillButton(
                            title: supervisor.hasJevKey ? "更新" : "添加",
                            style: .primary,
                            disabled: jevInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        ) {
                            saveJev()
                        }
                        if supervisor.hasJevKey {
                            LinearPillButton(title: testingJev ? "测试中…" : "测试", disabled: testingJev) {
                                testJev()
                            }
                            LinearIconButton(systemImage: "trash", destructive: true, help: "删除 JEV API Key") {
                                deleteJev()
                            }
                        }
                    }
                }

                LinearSettingsDivider(inset: 16)

                LinearSettingsRow(
                    title: "本月 Token 预算",
                    meta: "已用 \(SupervisorStore.formatTokenCount(supervisor.jevMeter.totalTokens)) · \(supervisor.jevMeter.calls) 次决策 · 剩余 \(Int(supervisor.jevRemainingPercent.rounded()))%",
                    monoMeta: true
                ) {
                    HStack(spacing: 6) {
                        LinearInlineField(
                            placeholder: "\(SupervisorStore.defaultJevBudget)",
                            text: $budgetInput,
                            mono: true,
                            width: 140,
                            onSubmit: { saveBudget() }
                        )
                        LinearPillButton(
                            title: "应用",
                            disabled: UInt64(budgetInput.trimmingCharacters(in: .whitespacesAndNewlines)) == nil
                        ) {
                            saveBudget()
                        }
                    }
                }
            }

            // MARK: - OpenCode Go DeepSeek (System 2)
            LinearSettingsSection("OpenCode Go · System 2 编排与执行") {
                LinearSettingsRow(
                    title: "API Key",
                    meta: supervisor.opencodeKeyMask ?? "未配置（写入 ~/.config/loop/supervisor.env）",
                    monoMeta: true,
                    badge: statusBadge(configured: supervisor.hasOpenCodeKey, online: supervisor.opencodeOnline),
                    badgeColor: statusColor(configured: supervisor.hasOpenCodeKey, online: supervisor.opencodeOnline)
                ) {
                    HStack(spacing: 6) {
                        LinearInlineSecureField(
                            placeholder: supervisor.hasOpenCodeKey ? "输入新 Key 覆盖…" : "oc_sk_…",
                            text: $opencodeInput,
                            width: fieldWidth,
                            onSubmit: { saveOpenCode() }
                        )
                        LinearPillButton(
                            title: supervisor.hasOpenCodeKey ? "更新" : "添加",
                            style: .primary,
                            disabled: opencodeInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        ) {
                            saveOpenCode()
                        }
                        if supervisor.hasOpenCodeKey {
                            LinearPillButton(title: testingOpenCode ? "测试中…" : "测试", disabled: testingOpenCode) {
                                testOpenCode()
                            }
                            LinearIconButton(systemImage: "trash", destructive: true, help: "删除 OpenCode Go API Key") {
                                deleteOpenCode()
                            }
                        }
                    }
                }

                if let quota = supervisor.opencodeQuota {
                    LinearSettingsDivider(inset: 16)
                    VStack(spacing: 8) {
                        if let rolling = quota.rolling {
                            quotaDetailRow(label: "5h 滚动窗口", window: rolling)
                        }
                        if let weekly = quota.weekly {
                            quotaDetailRow(label: "周度额度", window: weekly)
                        }
                        if let monthly = quota.monthly {
                            quotaDetailRow(label: "月度套餐余量", window: monthly)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                }
            }

            // MARK: - Composer Bar Usage Display
            LinearSettingsSection("启动栏用量显示") {
                LinearSettingsRow(
                    title: "+ Loop 顶部横条",
                    meta: "选择在 + Loop 输入框上方横条显示的套餐余量，点击横条空白处可展开全部套餐"
                ) {
                    Picker("", selection: $supervisor.featuredUsagePlan) {
                        ForEach(SupervisorStore.UsagePlan.allCases) { plan in
                            Text(plan.displayName).tag(plan)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(width: 210)
                }
            }

            // MARK: - Local Daemon / MCP Info
            LinearSettingsSection("本地守护与 MCP 工具") {
                LinearSettingsRow(
                    title: "凭据文件",
                    meta: supervisor.envFilePath,
                    monoMeta: true,
                    badge: "chmod 600",
                    badgeColor: DS.Palette.success
                ) {
                    EmptyView()
                }
                LinearSettingsDivider(inset: 16)
                LinearSettingsRow(
                    title: "已暴露 MCP 工具",
                    meta: "loop_supervisor_triage · loop_supervisor_run · loop_supervisor_supervise · loop_supervisor_usage",
                    monoMeta: true
                ) {
                    EmptyView()
                }
            }
        }
        .task {
            supervisor.loadFromDisk()
            budgetInput = "\(supervisor.jevMonthlyBudget)"
            await supervisor.refreshUsage()
        }
    }

    private func quotaDetailRow(label: String, window: SupervisorStore.QuotaWindow) -> some View {
        let remaining = window.remainingPercent
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(label)
                    .interfaceFont(size: 12, weight: .medium)
                    .foregroundStyle(DS.Palette.textSecondary)
                Spacer()
                Text("剩余 \(Int(remaining.rounded()))% · 已用 \(Int(window.usedPercent.rounded()))%")
                    .font(DS.Font.mono(10.5))
                    .foregroundStyle(DS.Palette.textTertiary)
            }
            UsageProgressTrack(remainingPercent: remaining, tint: barColor(remaining: remaining))
                .frame(height: 5)
        }
    }

    private func statusBadge(configured: Bool, online: Bool?) -> String {
        if !configured { return "未配置" }
        switch online {
        case .some(true): return "在线"
        case .some(false): return "异常"
        case .none: return "已配置"
        }
    }

    private func statusColor(configured: Bool, online: Bool?) -> Color {
        if !configured { return DS.Palette.textTertiary }
        switch online {
        case .some(true): return DS.Palette.success
        case .some(false): return DS.Palette.error
        case .none: return DS.Palette.stale
        }
    }

    private func barColor(remaining: Double) -> Color {
        if remaining <= 15 { return DS.Palette.error }
        if remaining <= 35 { return DS.Palette.stale }
        return DS.Palette.success
    }

    private func saveJev() {
        do {
            try supervisor.saveJevKey(jevInput)
            jevInput = ""
            noticeIsError = false
            notice = "JEV API Key 已保存"
        } catch {
            noticeIsError = true
            notice = "保存失败：\(error.localizedDescription)"
        }
    }

    private func deleteJev() {
        do {
            try supervisor.deleteJevKey()
            noticeIsError = false
            notice = "已删除 JEV API Key"
        } catch {
            noticeIsError = true
            notice = "删除失败：\(error.localizedDescription)"
        }
    }

    private func testJev() {
        testingJev = true
        Task {
            let res = await supervisor.testJevConnection()
            testingJev = false
            switch res {
            case .success(let msg):
                noticeIsError = false
                notice = msg
            case .failure(let err):
                noticeIsError = true
                notice = err.localizedDescription
            }
        }
    }

    private func saveOpenCode() {
        do {
            try supervisor.saveOpenCodeKey(opencodeInput)
            opencodeInput = ""
            noticeIsError = false
            notice = "OpenCode Go API Key 已保存"
        } catch {
            noticeIsError = true
            notice = "保存失败：\(error.localizedDescription)"
        }
    }

    private func deleteOpenCode() {
        do {
            try supervisor.deleteOpenCodeKey()
            noticeIsError = false
            notice = "已删除 OpenCode Go API Key"
        } catch {
            noticeIsError = true
            notice = "删除失败：\(error.localizedDescription)"
        }
    }

    private func testOpenCode() {
        testingOpenCode = true
        Task {
            let res = await supervisor.testOpenCodeConnection()
            testingOpenCode = false
            switch res {
            case .success(let msg):
                noticeIsError = false
                notice = msg
            case .failure(let err):
                noticeIsError = true
                notice = err.localizedDescription
            }
        }
    }

    private func saveBudget() {
        guard let val = UInt64(budgetInput.trimmingCharacters(in: .whitespacesAndNewlines)) else { return }
        do {
            try supervisor.saveJevMonthlyBudget(val)
            noticeIsError = false
            notice = "JEV 月度预算已更新"
        } catch {
            noticeIsError = true
            notice = "更新失败：\(error.localizedDescription)"
        }
    }
}

/// Reusable slim Linear-style progress track showing remaining quota.
struct UsageProgressTrack: View {
    let remainingPercent: Double
    let tint: Color

    var body: some View {
        GeometryReader { geo in
            let fraction = CGFloat(max(0, min(1, remainingPercent / 100.0)))
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(DS.Palette.border)
                Capsule()
                    .fill(tint)
                    .frame(width: max(fraction > 0 ? 4 : 0, geo.size.width * fraction))
            }
        }
    }
}
