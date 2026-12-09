import SwiftUI

/// Codex Desktop-inspired task summary popover:
/// - 更改 (Git repository + branch + +/- diff counts + quick actions)
/// - Worktrees (full list of repository worktrees with CMUX open, copy path, add & remove)
/// - 任务概览 (compact metadata + optional Gemini origin link, no raw Events list)
struct TaskSummaryPopoverView: View {
    let latest: ObservedTask
    let threadID: String
    @Binding var originDraft: String
    let onSaveOrigin: (String) -> Void
    let onCopy: (String) -> Void

    @State private var gitSnapshot: RepoGitSnapshot?
    @State private var isLoadingGit = true
    @State private var newBranchVisible = false
    @State private var newBranchName = ""
    @State private var isMutatingWorktree = false
    @State private var actionError: String?
    @State private var overviewExpanded = false

    private var executionTarget: ExecutionTarget {
        ConversationTurnStore.shared.resolveTarget(for: latest)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            gitChangesSection
            Rectangle().fill(Color.primary.opacity(0.08)).frame(height: 1)
            worktreesSection
            Rectangle().fill(Color.primary.opacity(0.08)).frame(height: 1)
            overviewSection
        }
        .padding(16)
        .frame(width: 390)
        .task(id: latest.executionIdentity) {
            await loadGitSnapshot()
        }
    }

    // MARK: - Section 1: 更改 (Git status)

    private var gitChangesSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("更改")
                    .font(DS.Font.sectionLabel)
                    .foregroundStyle(DS.Palette.textSecondary)
                Spacer(minLength: 8)
                Button {
                    Task { await loadGitSnapshot() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(DS.Palette.textTertiary)
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .focusable(false)
                .disabled(isLoadingGit)
                .help("刷新 Git 与 Worktree 状态")
            }

            if isLoadingGit && gitSnapshot == nil {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.mini)
                        .scaleEffect(0.75)
                    Text("正在读取仓库状态…")
                        .font(DS.Font.meta)
                        .foregroundStyle(DS.Palette.textTertiary)
                }
                .padding(.vertical, 4)
            } else if let snap = gitSnapshot, snap.isGitRepo {
                GitRepoStatusRow(
                    snapshot: snap,
                    onOpenCMUX: {
                        TmuxSessionAccess.openDirectory(target: executionTarget, path: snap.repoRoot)
                    },
                    onCopyPath: { onCopy(snap.repoRoot) },
                    onRefresh: { Task { await loadGitSnapshot() } }
                )
            } else {
                HStack(spacing: 8) {
                    Image(systemName: "folder")
                        .font(.system(size: 12))
                        .foregroundStyle(DS.Palette.textTertiary)
                    Text(gitSnapshot?.errorMessage ?? "当前目录不是 Git 仓库")
                        .font(DS.Font.meta)
                        .foregroundStyle(DS.Palette.textTertiary)
                        .lineLimit(2)
                }
                .padding(.vertical, 2)
            }
        }
    }

    // MARK: - Section 2: Worktrees

    private var worktreesSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text("Worktrees")
                    .font(DS.Font.sectionLabel)
                    .foregroundStyle(DS.Palette.textSecondary)
                if let count = gitSnapshot?.worktrees.count, count > 0 {
                    Text("\(count)")
                        .font(DS.Font.mono(10))
                        .monospacedDigit()
                        .foregroundStyle(DS.Palette.textTertiary)
                }
                Spacer(minLength: 8)
                if gitSnapshot?.isGitRepo == true {
                    Button {
                        newBranchVisible.toggle()
                        actionError = nil
                    } label: {
                        Image(systemName: newBranchVisible ? "xmark" : "plus")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(DS.Palette.textSecondary)
                            .frame(width: 22, height: 22)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .focusable(false)
                    .help(newBranchVisible ? "取消新建" : "新建 Worktree")
                }
            }

            if newBranchVisible, let snap = gitSnapshot, snap.isGitRepo {
                HStack(spacing: 6) {
                    TextField("输入分支名（如 feat/xxx）…", text: $newBranchName)
                        .textFieldStyle(.roundedBorder)
                        .font(DS.Font.meta)
                        .onSubmit { createWorktree(repoRoot: snap.repoRoot) }
                    Button("创建") {
                        createWorktree(repoRoot: snap.repoRoot)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(isMutatingWorktree || newBranchName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }

            if let actionError, !actionError.isEmpty {
                Text(actionError)
                    .font(DS.Font.micro)
                    .foregroundStyle(DS.Palette.error)
                    .lineLimit(2)
            }

            if let snap = gitSnapshot, snap.isGitRepo {
                if snap.worktrees.isEmpty {
                    Text("未检测到 worktree")
                        .font(DS.Font.meta)
                        .foregroundStyle(DS.Palette.textTertiary)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(snap.worktrees) { wt in
                                WorktreeItemRow(
                                    item: wt,
                                    canRemove: !wt.isMain && !wt.isCurrent && !isMutatingWorktree,
                                    onOpenCMUX: {
                                        TmuxSessionAccess.openDirectory(target: executionTarget, path: wt.path)
                                    },
                                    onCopyPath: { onCopy(wt.path) },
                                    onRemove: { removeWorktree(repoRoot: snap.repoRoot, worktreePath: wt.path) }
                                )
                            }
                        }
                    }
                    .frame(maxHeight: 190)
                }
            } else if !isLoadingGit {
                Text("绑定 Git 仓库后可在此查看与管理所有 worktree")
                    .font(DS.Font.meta)
                    .foregroundStyle(DS.Palette.textTertiary)
            }
        }
    }

    // MARK: - Section 3: Compact Task Overview

    private var overviewSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                overviewExpanded.toggle()
            } label: {
                HStack(spacing: 6) {
                    Text("任务信息")
                        .font(DS.Font.sectionLabel)
                        .foregroundStyle(DS.Palette.textSecondary)
                    Text("\(latest.hostText) · \(latest.providerDisplayName)")
                        .font(DS.Font.mono(10))
                        .foregroundStyle(DS.Palette.textTertiary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Image(systemName: overviewExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(DS.Palette.textTertiary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusable(false)

            if overviewExpanded {
                MetadataGrid(rows: latest.overviewRows)

                HStack(spacing: 6) {
                    TextField("关联 Gemini 对话名称…", text: $originDraft)
                        .textFieldStyle(.roundedBorder)
                        .font(DS.Font.meta)
                        .onSubmit { onSaveOrigin(originDraft) }
                    Button("保存") { onSaveOrigin(originDraft) }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
                .padding(.top, 2)
            }
        }
    }

    // MARK: - Actions

    private func loadGitSnapshot() async {
        isLoadingGit = true
        let target = executionTarget
        let ws = latest.projectText
        let snapshot = await GitWorktreeService.inspect(target: target, workspace: ws)
        gitSnapshot = snapshot
        isLoadingGit = false
    }

    private func createWorktree(repoRoot: String) {
        let branch = newBranchName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !branch.isEmpty else { return }
        isMutatingWorktree = true
        actionError = nil
        let target = executionTarget
        Task {
            let result = await GitWorktreeService.addWorktree(target: target, repoRoot: repoRoot, branchName: branch)
            isMutatingWorktree = false
            switch result {
            case .success:
                newBranchName = ""
                newBranchVisible = false
                await loadGitSnapshot()
            case .failure(let err):
                actionError = err.localizedDescription
            }
        }
    }

    private func removeWorktree(repoRoot: String, worktreePath: String) {
        isMutatingWorktree = true
        actionError = nil
        let target = executionTarget
        Task {
            let result = await GitWorktreeService.removeWorktree(target: target, repoRoot: repoRoot, worktreePath: worktreePath)
            isMutatingWorktree = false
            switch result {
            case .success:
                await loadGitSnapshot()
            case .failure(let err):
                actionError = err.localizedDescription
            }
        }
    }
}

// MARK: - Sub-rows (Codex Desktop style)

private struct GitRepoStatusRow: View {
    let snapshot: RepoGitSnapshot
    let onOpenCMUX: () -> Void
    let onCopyPath: () -> Void
    let onRefresh: () -> Void

    @State private var hovering = false

    var body: some View {
        Menu {
            Button(action: onOpenCMUX) {
                Label("在 CMUX 中打开仓库", systemImage: "terminal")
            }
            Button(action: onCopyPath) {
                Label("复制仓库路径", systemImage: "doc.on.doc")
            }
            Divider()
            Button(action: onRefresh) {
                Label("刷新状态", systemImage: "arrow.clockwise")
            }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "arrow.triangle.branch")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(DS.Palette.textSecondary)
                Text("\(snapshot.repoName) · \(snapshot.currentBranch)")
                    .interfaceFont(size: 13, weight: .medium)
                    .foregroundStyle(DS.Palette.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 8)
                if snapshot.additions > 0 || snapshot.deletions > 0 {
                    HStack(spacing: 5) {
                        if snapshot.additions > 0 {
                            Text("+\(snapshot.additions)")
                                .font(DS.Font.mono(11.5))
                                .monospacedDigit()
                                .foregroundStyle(DS.Palette.success)
                        }
                        if snapshot.deletions > 0 {
                            Text("-\(snapshot.deletions)")
                                .font(DS.Font.mono(11.5))
                                .monospacedDigit()
                                .foregroundStyle(DS.Palette.error)
                        }
                    }
                } else if snapshot.dirtyFiles > 0 {
                    Text("\(snapshot.dirtyFiles) 处未跟踪")
                        .font(DS.Font.mono(10.5))
                        .foregroundStyle(DS.Palette.stale)
                } else {
                    Text("干净")
                        .font(DS.Font.micro)
                        .foregroundStyle(DS.Palette.textTertiary)
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 36)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(hovering ? 0.095 : 0.055)))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.primary.opacity(hovering ? 0.12 : 0.07), lineWidth: 1))
            .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .onHover { hovering = $0 }
        .help(snapshot.repoRoot)
    }
}

private struct WorktreeItemRow: View {
    let item: GitWorktreeItem
    let canRemove: Bool
    let onOpenCMUX: () -> Void
    let onCopyPath: () -> Void
    let onRemove: () -> Void

    @State private var hovering = false
    @State private var removeHovering = false

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: item.isCurrent ? "checkmark.circle.fill" : "arrow.triangle.branch")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(item.isCurrent ? DS.Palette.accent : DS.Palette.textTertiary)
                .frame(width: 14)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(item.branch)
                        .interfaceFont(size: 12.5, weight: item.isCurrent ? .semibold : .regular)
                        .foregroundStyle(DS.Palette.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if item.isCurrent {
                        Text("当前")
                            .font(DS.Font.micro)
                            .foregroundStyle(DS.Palette.accent)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(RoundedRectangle(cornerRadius: 3).fill(DS.Palette.accent.opacity(0.14)))
                    } else if item.isMain {
                        Text("主仓库")
                            .font(DS.Font.micro)
                            .foregroundStyle(DS.Palette.textTertiary)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(RoundedRectangle(cornerRadius: 3).fill(Color.primary.opacity(0.06)))
                    }
                    if item.dirtyCount > 0 {
                        Text("\(item.dirtyCount) 改动")
                            .font(DS.Font.mono(9.5))
                            .foregroundStyle(DS.Palette.stale)
                    }
                }
                Text(item.path)
                    .font(DS.Font.mono(10))
                    .foregroundStyle(DS.Palette.textTertiary)
                    .lineLimit(1)
                    .truncationMode(.head)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 2) {
                Button(action: onOpenCMUX) {
                    Image(systemName: "terminal")
                        .font(.system(size: 11))
                        .foregroundStyle(DS.Palette.textSecondary)
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .focusable(false)
                .help("在 CMUX 中打开此 Worktree")

                Button(action: onCopyPath) {
                    Image(systemName: "doc.on.doc")
                        .font(.system(size: 10.5))
                        .foregroundStyle(DS.Palette.textTertiary)
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .focusable(false)
                .help("复制路径")

                if canRemove {
                    Button(action: onRemove) {
                        Image(systemName: "trash")
                            .font(.system(size: 10.5))
                            .foregroundStyle(removeHovering ? DS.Palette.error : DS.Palette.textTertiary)
                            .frame(width: 22, height: 22)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .focusable(false)
                    .onHover { removeHovering = $0 }
                    .help("移除此 Worktree")
                }
            }
            .opacity(hovering ? 1 : 0.6)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous)
            .fill(hovering ? Color.primary.opacity(0.08) : Color.clear))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .help("\(item.branch)\n\(item.path)")
    }
}
