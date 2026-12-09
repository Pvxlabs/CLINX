import SwiftUI

struct SSHSettingsView: View {
    @EnvironmentObject var dispatch: DispatchStore

    @State private var formExpanded = false
    @State private var editingID: String?
    @State private var alias = ""
    @State private var hostname = ""
    @State private var user = ""
    @State private var portText = "22"
    @State private var identityFile = "~/.ssh/id_ed25519"
    @State private var workspaceRoot = "/work/dev"
    @State private var writeToSSHConfig = true
    @State private var feedback: String?
    @State private var feedbackIsError = false
    @State private var lastProbe: HostProbeResult?

    var body: some View {
        LinearSettingsPage(title: "SSH 主机") {
            HStack(spacing: 8) {
                LinearPillButton(title: "同步配置", systemImage: "arrow.clockwise") {
                    dispatch.mergeDiscoveredSSHConfig()
                    feedbackIsError = false
                    feedback = "已同步 ~/.ssh/config"
                }
                if !formExpanded {
                    LinearPillButton(title: "新增主机", systemImage: "plus", style: .primary) {
                        resetForm()
                        formExpanded = true
                    }
                }
            }
        } content: {
            if let feedback {
                Text(feedback)
                    .font(DS.Font.meta)
                    .foregroundStyle(feedbackIsError ? DS.Palette.error : DS.Palette.success)
            }

            if formExpanded || dispatch.hosts.isEmpty {
                hostFormCard
            }

            LinearSettingsSection("已配置") {
                if dispatch.hosts.isEmpty {
                    Text("暂无 SSH 主机")
                        .font(DS.Font.meta)
                        .foregroundStyle(DS.Palette.textTertiary)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 14)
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
                    .frame(height: 44)
                }
            }
        }
    }

    private var hostFormCard: some View {
        LinearSettingsSection(editingID == nil ? "新增主机" : "编辑主机 · \(alias)") {
            if editingID == nil {
                LinearPillButton(title: "P620 模板") { fillP620Template() }
            }
        } content: {
            LinearSettingsRow(title: "别名") {
                LinearInlineField(placeholder: "p620", text: $alias, mono: true, width: 200)
            }
            LinearSettingsDivider(inset: 16)
            LinearSettingsRow(title: "主机地址") {
                LinearInlineField(placeholder: "workstation-p620.tail691100.ts.net", text: $hostname, mono: true, width: 280)
            }
            LinearSettingsDivider(inset: 16)
            LinearSettingsRow(title: "用户名与端口") {
                HStack(spacing: 8) {
                    LinearInlineField(placeholder: "默认用户", text: $user, mono: true, width: 150)
                    LinearInlineField(placeholder: "22", text: $portText, mono: true, width: 72)
                }
            }
            LinearSettingsDivider(inset: 16)
            LinearSettingsRow(title: "私钥路径") {
                LinearInlineField(placeholder: "~/.ssh/id_ed25519", text: $identityFile, mono: true, width: 260)
            }
            LinearSettingsDivider(inset: 16)
            LinearSettingsRow(title: "项目根目录") {
                LinearInlineField(placeholder: "/work/dev", text: $workspaceRoot, mono: true, width: 260)
            }
            LinearSettingsDivider(inset: 16)
            LinearSettingsRow(title: "写入 ~/.ssh/config") {
                Toggle("写入 ~/.ssh/config", isOn: $writeToSSHConfig)
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .labelsHidden()
                    .tint(DS.Palette.accent)
            }
            LinearSettingsDivider()
            HStack(spacing: 8) {
                Spacer()
                if !dispatch.hosts.isEmpty || editingID != nil {
                    LinearPillButton(title: "取消") {
                        resetForm()
                        formExpanded = false
                    }
                }
                LinearPillButton(
                    title: "保存",
                    disabled: alias.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ) {
                    saveOnly()
                }
                LinearPillButton(
                    title: "保存并检测",
                    style: .primary,
                    disabled: alias.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || dispatch.probingHostID != nil
                ) {
                    saveAndProbe()
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
    }

    private func hostRow(_ host: SSHHostProfile) -> some View {
        HStack(spacing: 10) {
            Circle()
                .fill(statusColor(for: host))
                .frame(width: 7, height: 7)

            VStack(alignment: .leading, spacing: 2) {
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

            LinearPillButton(title: "编辑") {
                loadIntoForm(host)
                formExpanded = true
            }

            LinearIconButton(systemImage: "trash", destructive: true, help: "移除主机") {
                dispatch.removeHost(id: host.id)
                if editingID == host.id {
                    resetForm()
                    formExpanded = false
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
        .frame(minHeight: 50)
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
    }

    private func resetForm() {
        editingID = nil
        alias = ""
        hostname = ""
        user = ""
        portText = "22"
        identityFile = "~/.ssh/id_ed25519"
        workspaceRoot = "/work/dev"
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
            resetForm()
            formExpanded = false
        } catch {
            feedbackIsError = true
            feedback = error.localizedDescription
        }
    }

    private func saveAndProbe() {
        let profile = buildProfile()
        do {
            try dispatch.saveHost(profile, writeToSSHConfig: writeToSSHConfig)
            dispatch.selectedTarget = .ssh(alias: profile.alias)
            feedbackIsError = false
            feedback = "正在检测 \(profile.alias)…"
            resetForm()
            formExpanded = false
            Task {
                let res = await dispatch.probeHost(profile)
                lastProbe = res
                feedbackIsError = !res.sshReachable
                feedback = res.sshReachable ? "\(profile.alias) 连通正常" : res.detail
            }
        } catch {
            feedbackIsError = true
            feedback = error.localizedDescription
        }
    }
}

