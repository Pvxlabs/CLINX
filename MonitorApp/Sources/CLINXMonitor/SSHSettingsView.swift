import SwiftUI

struct SSHSettingsView: View {
    @EnvironmentObject var dispatch: DispatchStore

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
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack(alignment: .firstTextBaseline) {
                    Text("配置 SSH 远程主机（如 P620），写入 ~/.ssh/config 并自动探测可用 CLI 与项目目录。")
                        .font(DS.Font.body)
                        .foregroundStyle(DS.Palette.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    Button("刷新 ~/.ssh/config") {
                        dispatch.mergeDiscoveredSSHConfig()
                        feedbackIsError = false
                        feedback = "已重新扫描 ~/.ssh/config。"
                    }
                    .controlSize(.small)
                }

                // Configured hosts
                VStack(alignment: .leading, spacing: 8) {
                    Text("已配置的 SSH 主机")
                        .font(DS.Font.bodyEmphasis)
                        .foregroundStyle(DS.Palette.textSecondary)

                    if dispatch.hosts.isEmpty {
                        Text("尚未发现 SSH 主机，可在下方快速填入 P620 模板或手动新增。")
                            .font(DS.Font.meta)
                            .foregroundStyle(DS.Palette.textTertiary)
                            .padding(12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(RoundedRectangle(cornerRadius: 8).fill(DS.Palette.surfaceSecondary))
                    } else {
                        VStack(spacing: 6) {
                            ForEach(dispatch.hosts) { host in
                                hostRow(host)
                            }
                        }
                    }
                }

                Rectangle().fill(DS.Palette.divider).frame(height: 1)

                // Add / Edit form
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text(editingID == nil ? "新增 SSH 主机" : "编辑 SSH 主机：\(alias)")
                            .font(DS.Font.bodyEmphasis)
                            .foregroundStyle(DS.Palette.textSecondary)
                        Spacer()
                        if editingID != nil {
                            Button("取消编辑") { resetForm() }
                                .controlSize(.small)
                        } else {
                            Button("填入 P620 模板") { fillP620Template() }
                                .controlSize(.small)
                        }
                    }

                    HStack(spacing: 8) {
                        labeledField("主机别名", placeholder: "p620", text: $alias, mono: true)
                            .frame(width: 140)
                        labeledField("地址（Tailscale / IP）", placeholder: "workstation-p620.tail691100.ts.net", text: $hostname, mono: true)
                    }

                    HStack(spacing: 8) {
                        labeledField("用户名", placeholder: "留空使用默认用户", text: $user, mono: true)
                        labeledField("端口", placeholder: "22", text: $portText, mono: true)
                            .frame(width: 80)
                        labeledField("私钥路径", placeholder: "~/.ssh/id_ed25519", text: $identityFile, mono: true)
                    }

                    labeledField("远端项目根目录", placeholder: "/work/dev", text: $workspaceRoot, mono: true)

                    HStack {
                        Toggle("保存时同步写入 ~/.ssh/config", isOn: $writeToSSHConfig)
                            .font(DS.Font.meta)
                        Spacer()
                        Button("保存") { saveOnly() }
                            .disabled(alias.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        Button("保存并测试连接") { saveAndProbe() }
                            .buttonStyle(.borderedProminent)
                            .disabled(alias.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || dispatch.probingHostID != nil)
                    }
                }

                if let probe = lastProbe {
                    probeSummaryCard(probe)
                }

                if let feedback {
                    Text(feedback)
                        .font(DS.Font.meta)
                        .foregroundStyle(feedbackIsError ? DS.Palette.error : DS.Palette.success)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
    }

    private func hostRow(_ host: SSHHostProfile) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Circle()
                    .fill(statusColor(for: host))
                    .frame(width: 7, height: 7)
                Text(host.alias)
                    .font(DS.Font.bodyEmphasis)
                    .foregroundStyle(DS.Palette.textPrimary)
                Text(host.endpointSummary)
                    .font(DS.Font.mono(10.5))
                    .foregroundStyle(DS.Palette.textTertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 6)

                ForEach(host.availableCLIs, id: \.self) { cli in
                    Text(CLIProviderOption.displayName(for: cli))
                        .font(DS.Font.micro)
                        .foregroundStyle(DS.Palette.textSecondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(RoundedRectangle(cornerRadius: 4).fill(DS.Palette.surface))
                        .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(DS.Palette.border, lineWidth: 1))
                }

                if dispatch.probingHostID == host.id {
                    ProgressView().controlSize(.small).scaleEffect(0.65)
                } else {
                    Button("测试") {
                        Task {
                            let res = await dispatch.probeHost(host)
                            lastProbe = res
                            feedbackIsError = !res.sshReachable
                            feedback = res.sshReachable ? "主机 \(host.alias) 自检完成。" : res.detail
                        }
                    }
                    .controlSize(.small)
                }

                Button("编辑") { loadIntoForm(host) }
                    .controlSize(.small)

                Button(role: .destructive) {
                    dispatch.removeHost(id: host.id)
                    if editingID == host.id { resetForm() }
                } label: {
                    Image(systemName: "trash").font(.system(size: 11))
                }
                .buttonStyle(.plain)
                .foregroundStyle(DS.Palette.textTertiary)
                .help("移除主机配置")
            }

            if let msg = host.lastCheckMessage, !msg.isEmpty {
                Text(msg)
                    .font(DS.Font.micro)
                    .foregroundStyle(host.isReachable == false ? DS.Palette.error : DS.Palette.textTertiary)
                    .lineLimit(2)
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(DS.Palette.surfaceSecondary))
    }

    private func probeSummaryCard(_ probe: HostProbeResult) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("环境自检结果")
                .font(DS.Font.bodyEmphasis)
                .foregroundStyle(DS.Palette.textPrimary)
            checkLine("SSH 免密连通", ok: probe.sshReachable)
            checkLine("远端 CLINX 引擎与 MCP（clinx-engine / clinx-mcp）", ok: probe.mcpReady && probe.engineReady)
            checkLine("tmux 交互会话支持", ok: probe.tmuxReady)
            checkLine(
                probe.availableCLIs.isEmpty
                    ? "远端可用 CLI：未检测到 claude / agy"
                    : "远端可用 CLI：\(probe.availableCLIs.map(CLIProviderOption.displayName(for:)).joined(separator: "、"))",
                ok: !probe.availableCLIs.isEmpty
            )
            checkLine(
                probe.projects.isEmpty
                    ? "项目目录扫描：未在根目录找到子目录"
                    : "项目目录扫描：已发现 \(probe.projects.count) 个项目",
                ok: !probe.projects.isEmpty
            )
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(DS.Palette.surfaceSecondary))
    }

    private func checkLine(_ text: String, ok: Bool) -> some View {
        HStack(spacing: 6) {
            Image(systemName: ok ? "checkmark.circle.fill" : "xmark.circle.fill")
                .font(.system(size: 11))
                .foregroundStyle(ok ? DS.Palette.success : DS.Palette.error)
            Text(text)
                .font(DS.Font.meta)
                .foregroundStyle(DS.Palette.textSecondary)
        }
    }

    private func labeledField(_ title: String, placeholder: String, text: Binding<String>, mono: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(DS.Font.micro).foregroundStyle(DS.Palette.textTertiary)
            TextField(placeholder, text: text)
                .textFieldStyle(.roundedBorder)
                .font(mono ? DS.Font.mono(11.5) : DS.Font.body)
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
            feedback = writeToSSHConfig ? "已保存 \(profile.alias) 并写入 ~/.ssh/config。" : "已保存 \(profile.alias)。"
            resetForm()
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
            feedback = "已保存 \(profile.alias)，正在检测连接与远端 CLI…"
            Task {
                let res = await dispatch.probeHost(profile)
                lastProbe = res
                feedbackIsError = !res.sshReachable
                feedback = res.sshReachable ? "连接成功，已更新可用 CLI 与项目列表。" : res.detail
            }
        } catch {
            feedbackIsError = true
            feedback = error.localizedDescription
        }
    }
}
