import SwiftUI

struct SSHSettingsView: View {
    @EnvironmentObject var dispatch: DispatchStore

    @State private var modalOpen = false
    @State private var editingID: String?
    @State private var alias = ""
    @State private var hostname = ""
    @State private var user = ""
    @State private var portText = "22"
    @State private var identityFile = "~/.ssh/id_ed25519"
    @State private var workspaceRoot = "/work/dev"
    @State private var writeToSSHConfig = true
    @State private var modalError: String?

    @State private var feedback: String?
    @State private var feedbackIsError = false
    @State private var lastProbe: HostProbeResult?

    var body: some View {
        LinearSettingsPage(
            title: "SSH 主机",
            subtitle: "管理远端执行主机与免密 SSH 通道，用于派发任务与访问工作区"
        ) {
            HStack(spacing: 8) {
                LinearPillButton(title: "同步配置", systemImage: "arrow.clockwise") {
                    dispatch.mergeDiscoveredSSHConfig()
                    feedbackIsError = false
                    feedback = "已同步 ~/.ssh/config"
                }
                LinearPillButton(title: "新增主机", systemImage: "plus", style: .primary) {
                    resetForm()
                    modalOpen = true
                }
            }
        } content: {
            if let feedback {
                Text(feedback)
                    .font(DS.Font.meta)
                    .foregroundStyle(feedbackIsError ? DS.Palette.error : DS.Palette.success)
            }

            LinearSettingsSection("已配置主机") {
                if dispatch.hosts.isEmpty {
                    HStack(spacing: 12) {
                        Text("暂无已配置的 SSH 主机")
                            .font(DS.Font.meta)
                            .foregroundStyle(DS.Palette.textTertiary)
                        Spacer()
                        LinearPillButton(title: "新增主机", systemImage: "plus") {
                            resetForm()
                            modalOpen = true
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 15)
                } else {
                    ForEach(Array(dispatch.hosts.enumerated()), id: \.element.id) { idx, host in
                        if idx > 0 { LinearSettingsDivider(inset: 16) }
                        hostRow(host)
                    }
                }
            }

            if let probe = lastProbe {
                LinearSettingsSection("最近检测") {
                    HStack(spacing: 14) {
                        probeBadge("SSH", ok: probe.sshReachable)
                        probeBadge("Engine", ok: probe.mcpReady && probe.engineReady)
                        probeBadge("tmux", ok: probe.tmuxReady)
                        probeBadge(
                            probe.availableCLIs.isEmpty
                                ? "CLI"
                                : probe.availableCLIs.map(CLIProviderOption.displayName(for:)).joined(separator: " / "),
                            ok: !probe.availableCLIs.isEmpty
                        )
                        Spacer(minLength: 0)
                        if !probe.projects.isEmpty {
                            Text("\(probe.projects.count) 个仓库")
                                .font(DS.Font.mono(10.5))
                                .foregroundStyle(DS.Palette.textTertiary)
                        }
                    }
                    .padding(.horizontal, 16)
                    .frame(height: 46)
                }
            }
        }
        .linearModal(isPresented: $modalOpen, onDismiss: { resetForm() }) {
            hostEditorModal
        }
    }

    private var hostEditorModal: some View {
        let isEditing = editingID != nil
        let isAliasEmpty = alias.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        return LinearSettingsModal(
            title: isEditing ? "管理主机 · \(alias)" : "新增 SSH 主机",
            subtitle: "配置远端主机连接信息与默认项目根目录",
            width: 480,
            onClose: {
                modalOpen = false
                resetForm()
            }
        ) {
            if !isEditing {
                HStack {
                    Text("快速预设")
                        .font(DS.Font.meta)
                        .foregroundStyle(DS.Palette.textTertiary)
                    Spacer()
                    LinearPillButton(title: "填充 P620 模板") {
                        fillP620Template()
                    }
                }
            }

            LinearModalCard {
                LinearModalFieldRow(label: "别名") {
                    LinearInlineField(placeholder: "p620", text: $alias, mono: true, width: 256)
                }
                LinearSettingsDivider(inset: 14)
                LinearModalFieldRow(label: "主机地址") {
                    LinearInlineField(placeholder: "workstation-p620.tail691100.ts.net", text: $hostname, mono: true, width: 256)
                }
                LinearSettingsDivider(inset: 14)
                LinearModalFieldRow(label: "用户名与端口") {
                    HStack(spacing: 8) {
                        LinearInlineField(placeholder: "默认用户", text: $user, mono: true, width: 176)
                        LinearInlineField(placeholder: "22", text: $portText, mono: true, width: 72)
                    }
                }
                LinearSettingsDivider(inset: 14)
                LinearModalFieldRow(label: "私钥路径") {
                    LinearInlineField(placeholder: "~/.ssh/id_ed25519", text: $identityFile, mono: true, width: 256)
                }
                LinearSettingsDivider(inset: 14)
                LinearModalFieldRow(label: "项目根目录") {
                    LinearInlineField(placeholder: "/work/dev", text: $workspaceRoot, mono: true, width: 256)
                }
                LinearSettingsDivider(inset: 14)
                LinearModalFieldRow(label: "写入 ~/.ssh/config") {
                    Toggle("写入 ~/.ssh/config", isOn: $writeToSSHConfig)
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .labelsHidden()
                        .tint(DS.Palette.accent)
                }
            }

            if let modalError {
                Text(modalError)
                    .font(DS.Font.meta)
                    .foregroundStyle(DS.Palette.error)
            }
        } footerLeading: {
            if let editingID {
                LinearPillButton(title: "删除主机", style: .destructive) {
                    dispatch.removeHost(id: editingID)
                    feedbackIsError = false
                    feedback = "已移除主机 \(alias)"
                    modalOpen = false
                    resetForm()
                }
            }
        } footerTrailing: {
            LinearPillButton(title: "取消") {
                modalOpen = false
                resetForm()
            }
            LinearPillButton(title: "保存", disabled: isAliasEmpty) {
                saveOnly()
            }
            LinearPillButton(
                title: "保存并检测",
                style: .primary,
                disabled: isAliasEmpty || dispatch.probingHostID != nil
            ) {
                saveAndProbe()
            }
        }
    }

    private func hostRow(_ host: SSHHostProfile) -> some View {
        HStack(spacing: 12) {
            Circle()
                .fill(statusColor(for: host))
                .frame(width: 7, height: 7)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(host.alias)
                        .interfaceFont(size: 13, weight: .medium)
                        .foregroundStyle(DS.Palette.textPrimary)
                    ForEach(host.availableCLIs, id: \.self) { cli in
                        Text(CLIProviderOption.displayName(for: cli))
                            .font(DS.Font.mono(9.5))
                            .foregroundStyle(DS.Palette.textSecondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1.5)
                            .background(RoundedRectangle(cornerRadius: 4).fill(DS.Palette.surface))
                            .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(DS.Palette.border, lineWidth: 1))
                    }
                }
                Text(host.endpointSummary)
                    .font(DS.Font.mono(10.5))
                    .foregroundStyle(DS.Palette.textTertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 10)

            if dispatch.probingHostID == host.id {
                ProgressView()
                    .controlSize(.small)
                    .scaleEffect(0.75)
                    .frame(width: 48)
            } else {
                LinearPillButton(title: "检测") {
                    Task {
                        let res = await dispatch.probeHost(host)
                        lastProbe = res
                        feedbackIsError = !res.sshReachable
                        feedback = res.sshReachable ? "\(host.alias) 连通正常" : res.detail
                    }
                }
            }

            LinearPillButton(title: "管理") {
                loadIntoForm(host)
                modalOpen = true
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(minHeight: 54)
    }

    private func probeBadge(_ title: String, ok: Bool) -> some View {
        HStack(spacing: 5) {
            Image(systemName: ok ? "checkmark.circle.fill" : "xmark.circle.fill")
                .font(.system(size: 11))
                .foregroundStyle(ok ? DS.Palette.success : DS.Palette.error)
            Text(title)
                .interfaceFont(size: 12, weight: .medium)
                .foregroundStyle(DS.Palette.textPrimary)
        }
    }

    private func statusColor(for host: SSHHostProfile) -> Color {
        guard let reachable = host.isReachable else { return DS.Palette.unknown }
        return reachable ? DS.Palette.success : DS.Palette.error
    }

    private func loadIntoForm(_ host: SSHHostProfile) {
        editingID = host.id
        alias = host.alias
        hostname = host.hostname
        user = host.user
        portText = "\(host.port)"
        identityFile = host.identityFile
        workspaceRoot = host.workspaceRoot
        modalError = nil
    }

    private func fillP620Template() {
        editingID = nil
        alias = "p620"
        hostname = "workstation-p620.tail691100.ts.net"
        user = NSUserName()
        portText = "22"
        identityFile = "~/.ssh/id_ed25519"
        workspaceRoot = "/work/dev"
        writeToSSHConfig = true
        modalError = nil
    }

    private func resetForm() {
        editingID = nil
        alias = ""
        hostname = ""
        user = ""
        portText = "22"
        identityFile = "~/.ssh/id_ed25519"
        workspaceRoot = "/work/dev"
        modalError = nil
    }

    private func buildProfile() -> SSHHostProfile {
        SSHHostProfile(
            id: editingID ?? "ssh:\(alias.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())",
            alias: alias,
            hostname: hostname,
            user: user,
            port: Int(portText.trimmingCharacters(in: .whitespaces)) ?? 22,
            identityFile: identityFile,
            workspaceRoot: workspaceRoot
        )
    }

    private func saveOnly() {
        let profile = buildProfile()
        do {
            try dispatch.saveHost(profile, writeToSSHConfig: writeToSSHConfig)
            feedbackIsError = false
            feedback = "已保存 \(profile.alias)"
            modalOpen = false
            resetForm()
        } catch {
            modalError = error.localizedDescription
        }
    }

    private func saveAndProbe() {
        let profile = buildProfile()
        do {
            try dispatch.saveHost(profile, writeToSSHConfig: writeToSSHConfig)
            dispatch.selectedTarget = .ssh(alias: profile.alias)
            feedbackIsError = false
            feedback = "正在检测 \(profile.alias)…"
            modalOpen = false
            resetForm()
            Task {
                let res = await dispatch.probeHost(profile)
                lastProbe = res
                feedbackIsError = !res.sshReachable
                feedback = res.sshReachable ? "\(profile.alias) 连通正常" : res.detail
            }
        } catch {
            modalError = error.localizedDescription
        }
    }
}
