import SwiftUI

/// Linear-style Settings page for Loop's built-in Supervisor (TypeSafe AI JEV + OpenCode Go DeepSeek).
/// All API key edits, connectivity tests, deletions, and budget adjustments happen inside unified
/// `LinearSettingsModal` dialogs so the main list stays calm and uncluttered.
struct SupervisorSettingsView: View {
    private enum ActiveModal: Identifiable {
        case jevKey
        case jevBudget
        case opencodeKey

        var id: String {
            switch self {
            case .jevKey: return "jevKey"
            case .jevBudget: return "jevBudget"
            case .opencodeKey: return "opencodeKey"
            }
        }
    }

    private enum BudgetChoice: Equatable {
        case preset(UInt64)
        case custom
    }

    @EnvironmentObject var supervisor: SupervisorStore

    @State private var activeModal: ActiveModal?
    @State private var keyInput = ""
    @State private var modalFeedback: String?
    @State private var modalFeedbackIsError = false
    @State private var testingInModal = false

    @State private var budgetChoice: BudgetChoice = .preset(10_000_000)
    @State private var customBudgetInput = ""

    @State private var notice: String?
    @State private var noticeIsError = false

    private let budgetPresets: [(label: String, value: UInt64)] = [
        ("5M", 5_000_000),
        ("10M", 10_000_000),
        ("50M", 50_000_000),
    ]

    var body: some View {
        LinearSettingsPage(
            title: "Supervisor & Keys",
            subtitle: "管理双层监管模型 API 凭据、月度预算与启动栏用量展示"
        ) {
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
            LinearSettingsSection(
                "JEV · System 1 快速决策",
                subtitle: "负责轻量级意图分流、快速巡检与低延迟监管决策"
            ) {
                LinearSettingsRow(
                    title: "API Key",
                    meta: supervisor.jevKeyMask ?? "尚未配置 · 凭据保存在本地 0600 配置文件",
                    monoMeta: supervisor.hasJevKey,
                    statusColor: statusColor(configured: supervisor.hasJevKey, online: supervisor.jevOnline),
                    badge: statusBadge(configured: supervisor.hasJevKey, online: supervisor.jevOnline),
                    badgeColor: statusColor(configured: supervisor.hasJevKey, online: supervisor.jevOnline)
                ) {
                    LinearPillButton(title: supervisor.hasJevKey ? "管理" : "配置") {
                        openKeyModal(.jevKey)
                    }
                }

                LinearSettingsDivider(inset: 16)

                LinearSettingsRow(
                    title: "本月 Token 预算",
                    meta: "已用 \(SupervisorStore.formatTokenCount(supervisor.jevMeter.totalTokens)) · \(supervisor.jevMeter.calls) 次决策 · 剩余 \(Int(supervisor.jevRemainingPercent.rounded()))%",
                    monoMeta: true
                ) {
                    HStack(spacing: 10) {
                        Text(SupervisorStore.formatTokenCount(supervisor.jevMonthlyBudget))
                            .font(DS.Font.mono(11.5))
                            .foregroundStyle(DS.Palette.textSecondary)
                        LinearPillButton(title: "调整") {
                            openBudgetModal()
                        }
                    }
                }
            }

            // MARK: - OpenCode Go DeepSeek (System 2)
            LinearSettingsSection(
                "OpenCode Go · System 2 编排与执行",
                subtitle: "负责复杂任务编排与多时间窗口配额监控"
            ) {
                LinearSettingsRow(
                    title: "API Key",
                    meta: supervisor.opencodeKeyMask ?? "尚未配置 · 凭据保存在本地 0600 配置文件",
                    monoMeta: supervisor.hasOpenCodeKey,
                    statusColor: statusColor(configured: supervisor.hasOpenCodeKey, online: supervisor.opencodeOnline),
                    badge: statusBadge(configured: supervisor.hasOpenCodeKey, online: supervisor.opencodeOnline),
                    badgeColor: statusColor(configured: supervisor.hasOpenCodeKey, online: supervisor.opencodeOnline)
                ) {
                    LinearPillButton(title: supervisor.hasOpenCodeKey ? "管理" : "配置") {
                        openKeyModal(.opencodeKey)
                    }
                }

                if let quota = supervisor.opencodeQuota {
                    LinearSettingsDivider(inset: 16)
                    VStack(spacing: 10) {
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
                    .padding(.vertical, 14)
                }
            }

            // MARK: - Composer Bar Usage Display
            LinearSettingsSection("启动栏用量显示") {
                LinearSettingsRow(
                    title: "+ Loop 顶部横条",
                    meta: "默认以背景进度展示所选套餐余量，点击横条空白处可展开全部套餐"
                ) {
                    Menu {
                        ForEach(SupervisorStore.UsagePlan.allCases) { plan in
                            Button {
                                supervisor.featuredUsagePlan = plan
                            } label: {
                                if supervisor.featuredUsagePlan == plan {
                                    Label(plan.displayName, systemImage: "checkmark")
                                } else {
                                    Text(plan.displayName)
                                }
                            }
                        }
                    } label: {
                        LinearMenuLabel(title: supervisor.featuredUsagePlan.displayName)
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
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
                    monoMeta: true,
                    wrapMeta: true
                ) {
                    EmptyView()
                }
            }
        }
        .linearModal(item: $activeModal) { modal in
            switch modal {
            case .jevKey:
                apiKeyModal(
                    title: supervisor.hasJevKey ? "管理 JEV API Key" : "配置 JEV API Key",
                    subtitle: "凭据仅写入本机 ~/.config/loop/supervisor.env (chmod 600)",
                    placeholder: supervisor.hasJevKey ? "输入新 Key 以覆盖当前凭据…" : "apikey_…",
                    isConfigured: supervisor.hasJevKey,
                    maskedKey: supervisor.jevKeyMask,
                    online: supervisor.jevOnline,
                    onSave: saveJev,
                    onTest: testJev,
                    onDelete: deleteJev
                )
            case .opencodeKey:
                apiKeyModal(
                    title: supervisor.hasOpenCodeKey ? "管理 OpenCode Go API Key" : "配置 OpenCode Go API Key",
                    subtitle: "凭据仅写入本机 ~/.config/loop/supervisor.env (chmod 600)",
                    placeholder: supervisor.hasOpenCodeKey ? "输入新 Key 以覆盖当前凭据…" : "oc_sk_…",
                    isConfigured: supervisor.hasOpenCodeKey,
                    maskedKey: supervisor.opencodeKeyMask,
                    online: supervisor.opencodeOnline,
                    onSave: saveOpenCode,
                    onTest: testOpenCode,
                    onDelete: deleteOpenCode
                )
            case .jevBudget:
                jevBudgetModal
            }
        }
        .task {
            supervisor.loadFromDisk()
            await supervisor.refreshUsage()
        }
    }

    // MARK: - Unified Modals

    private func apiKeyModal(
        title: String,
        subtitle: String,
        placeholder: String,
        isConfigured: Bool,
        maskedKey: String?,
        online: Bool?,
        onSave: @escaping () -> Void,
        onTest: @escaping () -> Void,
        onDelete: @escaping () -> Void
    ) -> some View {
        LinearSettingsModal(
            title: title,
            subtitle: subtitle,
            width: 450,
            onClose: { activeModal = nil }
        ) {
            LinearModalCard {
                if isConfigured, let maskedKey {
                    LinearModalFieldRow(label: "当前凭据", hint: maskedKey) {
                        HStack(spacing: 8) {
                            HStack(spacing: 5) {
                                Circle()
                                    .fill(statusColor(configured: true, online: online))
                                    .frame(width: 6, height: 6)
                                Text(statusBadge(configured: true, online: online))
                                    .font(DS.Font.mono(10.5))
                                    .foregroundStyle(statusColor(configured: true, online: online))
                            }
                            LinearPillButton(
                                title: testingInModal ? "测试中…" : "测试连通",
                                disabled: testingInModal
                            ) {
                                onTest()
                            }
                        }
                    }
                    LinearSettingsDivider(inset: 14)
                }

                LinearModalStackedField(label: isConfigured ? "更新 API Key" : "API Key") {
                    LinearInlineSecureField(
                        placeholder: placeholder,
                        text: $keyInput,
                        width: nil,
                        onSubmit: onSave
                    )
                }
            }

            if let modalFeedback {
                Text(modalFeedback)
                    .font(DS.Font.meta)
                    .foregroundStyle(modalFeedbackIsError ? DS.Palette.error : DS.Palette.success)
            }
        } footerLeading: {
            if isConfigured {
                LinearPillButton(title: "删除 Key", style: .destructive, disabled: testingInModal) {
                    onDelete()
                }
            }
        } footerTrailing: {
            LinearPillButton(title: "取消") { activeModal = nil }
            LinearPillButton(
                title: isConfigured ? "保存更新" : "保存",
                style: .primary,
                disabled: keyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || testingInModal
            ) {
                onSave()
            }
        }
    }

    private var jevBudgetModal: some View {
        let resolvedBudget: UInt64? = {
            switch budgetChoice {
            case .preset(let val): return val
            case .custom:
                return UInt64(customBudgetInput.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }()

        return LinearSettingsModal(
            title: "调整月度 Token 预算",
            subtitle: "用于计算 JEV 当月配额余量及 + Loop 启动栏进度显示",
            width: 440,
            onClose: { activeModal = nil }
        ) {
            LinearModalCard {
                LinearModalFieldRow(label: "预算额度") {
                    HStack(spacing: 4) {
                        ForEach(budgetPresets, id: \.value) { preset in
                            LinearChoicePill(
                                title: preset.label,
                                selected: budgetChoice == .preset(preset.value)
                            ) {
                                budgetChoice = .preset(preset.value)
                                modalFeedback = nil
                            }
                        }
                        LinearChoicePill(
                            title: "自定义",
                            selected: budgetChoice == .custom
                        ) {
                            budgetChoice = .custom
                            if customBudgetInput.isEmpty {
                                customBudgetInput = "\(supervisor.jevMonthlyBudget)"
                            }
                            modalFeedback = nil
                        }
                    }
                }

                if budgetChoice == .custom {
                    LinearSettingsDivider(inset: 14)
                    LinearModalFieldRow(label: "自定义 Tokens", hint: "正整数") {
                        LinearInlineField(
                            placeholder: "\(SupervisorStore.defaultJevBudget)",
                            text: $customBudgetInput,
                            mono: true,
                            width: 170,
                            onSubmit: {
                                if let val = resolvedBudget { saveBudget(val) }
                            }
                        )
                    }
                }
            }

            if let modalFeedback {
                Text(modalFeedback)
                    .font(DS.Font.meta)
                    .foregroundStyle(modalFeedbackIsError ? DS.Palette.error : DS.Palette.success)
            }
        } footerTrailing: {
            LinearPillButton(title: "取消") { activeModal = nil }
            LinearPillButton(
                title: "应用预算",
                style: .primary,
                disabled: resolvedBudget == nil || (resolvedBudget ?? 0) == 0
            ) {
                if let val = resolvedBudget {
                    saveBudget(val)
                }
            }
        }
    }

    // MARK: - Helpers & Actions

    private func openKeyModal(_ modal: ActiveModal) {
        keyInput = ""
        modalFeedback = nil
        modalFeedbackIsError = false
        testingInModal = false
        activeModal = modal
    }

    private func openBudgetModal() {
        modalFeedback = nil
        modalFeedbackIsError = false
        let current = supervisor.jevMonthlyBudget
        if let matched = budgetPresets.first(where: { $0.value == current }) {
            budgetChoice = .preset(matched.value)
            customBudgetInput = ""
        } else {
            budgetChoice = .custom
            customBudgetInput = "\(current)"
        }
        activeModal = .jevBudget
    }

    private func quotaDetailRow(label: String, window: SupervisorStore.QuotaWindow) -> some View {
        let remaining = window.remainingPercent
        return VStack(alignment: .leading, spacing: 5) {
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
            try supervisor.saveJevKey(keyInput)
            keyInput = ""
            noticeIsError = false
            notice = "JEV API Key 已保存"
            activeModal = nil
        } catch {
            modalFeedbackIsError = true
            modalFeedback = "保存失败：\(error.localizedDescription)"
        }
    }

    private func deleteJev() {
        do {
            try supervisor.deleteJevKey()
            noticeIsError = false
            notice = "已删除 JEV API Key"
            activeModal = nil
        } catch {
            modalFeedbackIsError = true
            modalFeedback = "删除失败：\(error.localizedDescription)"
        }
    }

    private func testJev() {
        testingInModal = true
        modalFeedback = nil
        Task {
            let res = await supervisor.testJevConnection()
            testingInModal = false
            switch res {
            case .success(let msg):
                modalFeedbackIsError = false
                modalFeedback = msg
            case .failure(let err):
                modalFeedbackIsError = true
                modalFeedback = err.localizedDescription
            }
        }
    }

    private func saveOpenCode() {
        do {
            try supervisor.saveOpenCodeKey(keyInput)
            keyInput = ""
            noticeIsError = false
            notice = "OpenCode Go API Key 已保存"
            activeModal = nil
        } catch {
            modalFeedbackIsError = true
            modalFeedback = "保存失败：\(error.localizedDescription)"
        }
    }

    private func deleteOpenCode() {
        do {
            try supervisor.deleteOpenCodeKey()
            noticeIsError = false
            notice = "已删除 OpenCode Go API Key"
            activeModal = nil
        } catch {
            modalFeedbackIsError = true
            modalFeedback = "删除失败：\(error.localizedDescription)"
        }
    }

    private func testOpenCode() {
        testingInModal = true
        modalFeedback = nil
        Task {
            let res = await supervisor.testOpenCodeConnection()
            testingInModal = false
            switch res {
            case .success(let msg):
                modalFeedbackIsError = false
                modalFeedback = msg
            case .failure(let err):
                modalFeedbackIsError = true
                modalFeedback = err.localizedDescription
            }
        }
    }

    private func saveBudget(_ val: UInt64) {
        do {
            try supervisor.saveJevMonthlyBudget(val)
            noticeIsError = false
            notice = "JEV 月度预算已更新为 \(SupervisorStore.formatTokenCount(val))"
            activeModal = nil
        } catch {
            modalFeedbackIsError = true
            modalFeedback = "更新失败：\(error.localizedDescription)"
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
