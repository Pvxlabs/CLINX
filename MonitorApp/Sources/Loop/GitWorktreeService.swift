import Foundation

// MARK: - Git & Worktree Models

struct GitWorktreeItem: Identifiable, Equatable, Sendable {
    var id: String { path }
    let path: String
    let branch: String
    let headShort: String
    let isMain: Bool
    let isCurrent: Bool
    let isDetached: Bool
    let dirtyCount: Int

    var displayName: String {
        let name = (path as NSString).lastPathComponent
        return name.isEmpty ? path : name
    }
}

struct RepoGitSnapshot: Equatable, Sendable {
    let isGitRepo: Bool
    let repoName: String
    let repoRoot: String
    let currentBranch: String
    let additions: Int
    let deletions: Int
    let dirtyFiles: Int
    let worktrees: [GitWorktreeItem]
    let errorMessage: String?

    var hasChanges: Bool { additions > 0 || deletions > 0 || dirtyFiles > 0 }

    static func notAGitRepo(path: String, message: String? = nil) -> RepoGitSnapshot {
        RepoGitSnapshot(
            isGitRepo: false,
            repoName: (path as NSString).lastPathComponent,
            repoRoot: path,
            currentBranch: "",
            additions: 0,
            deletions: 0,
            dirtyFiles: 0,
            worktrees: [],
            errorMessage: message
        )
    }
}

// MARK: - Git & Worktree Service (Local + SSH)

enum GitWorktreeService {
    private static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\"'\"'") + "'"
    }

    /// Resolves a task's host + workspace into an `ExecutionTarget` and candidate repo path,
    /// then inspects branch, diff stats, and every worktree in a single local or SSH roundtrip.
    static func inspect(target: ExecutionTarget, workspace: String, workspaceRoot: String = "/work/dev") async -> RepoGitSnapshot {
        let cleanWorkspace = workspace.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanWorkspace.isEmpty, cleanWorkspace != "unassigned" else {
            return .notAGitRepo(path: cleanWorkspace, message: "当前会话未绑定代码仓库")
        }

        let pyScript = """
        import json, os, subprocess, sys

        raw = sys.argv[1].strip()
        ws_root = sys.argv[2].strip() if len(sys.argv) > 2 else "/work/dev"
        candidates = []
        if raw.startswith("/") or raw.startswith("~"):
            candidates.append(os.path.expanduser(raw))
        else:
            if ws_root:
                candidates.append(os.path.join(os.path.expanduser(ws_root), raw))
            candidates.append(os.path.expanduser(os.path.join("~", raw)))
            candidates.append(os.path.expanduser(os.path.join("~/github", raw)))
            candidates.append(os.path.expanduser(os.path.join("~/Developer", raw)))

        target_dir = None
        for c in candidates:
            if os.path.isdir(c):
                target_dir = os.path.realpath(c)
                break

        if not target_dir:
            print(json.dumps({"is_git": False, "repo_root": raw, "error": "目录不存在：" + raw}, ensure_ascii=False))
            sys.exit(0)

        def run_git(path, *args):
            p = subprocess.run(["git", "-C", path, *args], capture_output=True, text=True, timeout=6)
            return p.returncode, p.stdout, p.stderr

        rc, top, _ = run_git(target_dir, "rev-parse", "--show-toplevel")
        if rc != 0 or not top.strip():
            print(json.dumps({"is_git": False, "repo_root": target_dir, "error": "当前目录不是 Git 仓库"}, ensure_ascii=False))
            sys.exit(0)

        repo_root = os.path.realpath(top.strip())
        _, br, _ = run_git(repo_root, "branch", "--show-current")
        branch = br.strip()
        if not branch:
            _, sha, _ = run_git(repo_root, "rev-parse", "--short", "HEAD")
            branch = sha.strip() or "HEAD"

        adds = 0
        dels = 0
        for extra in ([], ["--cached"]):
            rc_d, diff_out, _ = run_git(repo_root, "diff", "--numstat", *extra)
            if rc_d == 0:
                for line in diff_out.splitlines():
                    parts = line.split("\\t")
                    if len(parts) >= 2:
                        if parts[0].isdigit():
                            adds += int(parts[0])
                        if parts[1].isdigit():
                            dels += int(parts[1])

        rc_s, st_out, _ = run_git(repo_root, "status", "--porcelain")
        dirty_files = len([l for l in st_out.splitlines() if l.strip()]) if rc_s == 0 else 0

        rc_w, wt_out, _ = run_git(repo_root, "worktree", "list", "--porcelain")
        worktrees = []
        if rc_w == 0:
            cur = {}
            blocks = []
            for line in wt_out.splitlines():
                if not line.strip():
                    if cur:
                        blocks.append(cur)
                        cur = {}
                    continue
                if line.startswith("worktree "):
                    cur["path"] = line[9:].strip()
                elif line.startswith("HEAD "):
                    cur["head"] = line[5:].strip()[:7]
                elif line.startswith("branch "):
                    ref = line[7:].strip()
                    if ref.startswith("refs/heads/"):
                        ref = ref[len("refs/heads/"):]
                    cur["branch"] = ref
                elif line == "detached":
                    cur["detached"] = True
            if cur:
                blocks.append(cur)

            for idx, b in enumerate(blocks):
                wp = b.get("path", "")
                if not wp:
                    continue
                real_wp = os.path.realpath(wp) if os.path.exists(wp) else wp
                w_dirty = 0
                if os.path.isdir(wp):
                    rc_ws, ws_out, _ = run_git(wp, "status", "--porcelain")
                    if rc_ws == 0:
                        w_dirty = len([l for l in ws_out.splitlines() if l.strip()])
                worktrees.append({
                    "path": wp,
                    "branch": b.get("branch") or b.get("head") or "detached",
                    "head": b.get("head", ""),
                    "is_main": idx == 0,
                    "is_current": real_wp == repo_root,
                    "is_detached": bool(b.get("detached", False)),
                    "dirty_count": w_dirty,
                })

        print(json.dumps({
            "is_git": True,
            "repo_name": os.path.basename(repo_root),
            "repo_root": repo_root,
            "branch": branch,
            "additions": adds,
            "deletions": dels,
            "dirty_files": dirty_files,
            "worktrees": worktrees,
        }, ensure_ascii=False))
        """

        let cmd = "PATH=\"/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:$PATH\" python3 - \(shellQuote(cleanWorkspace)) \(shellQuote(workspaceRoot))"
        let stdinPayload = Data(pyScript.utf8)

        return await Task.detached(priority: .userInitiated) {
            let output = runRemoteOrLocal(target: target, command: cmd, stdinData: stdinPayload)
            guard output.status == 0 else {
                let err = output.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                return .notAGitRepo(path: cleanWorkspace, message: err.isEmpty ? "无法读取仓库信息" : err)
            }
            for line in output.stdout.components(separatedBy: .newlines).reversed() {
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                guard trimmed.hasPrefix("{"),
                      let data = trimmed.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    continue
                }
                let isGit = (obj["is_git"] as? Bool) ?? false
                let root = (obj["repo_root"] as? String) ?? cleanWorkspace
                if !isGit {
                    let err = obj["error"] as? String
                    return .notAGitRepo(path: root, message: err)
                }
                let rawWT = (obj["worktrees"] as? [[String: Any]]) ?? []
                let items: [GitWorktreeItem] = rawWT.compactMap { dict in
                    guard let path = dict["path"] as? String, !path.isEmpty else { return nil }
                    return GitWorktreeItem(
                        path: path,
                        branch: (dict["branch"] as? String) ?? "HEAD",
                        headShort: (dict["head"] as? String) ?? "",
                        isMain: (dict["is_main"] as? Bool) ?? false,
                        isCurrent: (dict["is_current"] as? Bool) ?? false,
                        isDetached: (dict["is_detached"] as? Bool) ?? false,
                        dirtyCount: (dict["dirty_count"] as? Int) ?? 0
                    )
                }
                return RepoGitSnapshot(
                    isGitRepo: true,
                    repoName: (obj["repo_name"] as? String) ?? (root as NSString).lastPathComponent,
                    repoRoot: root,
                    currentBranch: (obj["branch"] as? String) ?? "HEAD",
                    additions: (obj["additions"] as? Int) ?? 0,
                    deletions: (obj["deletions"] as? Int) ?? 0,
                    dirtyFiles: (obj["dirty_files"] as? Int) ?? 0,
                    worktrees: items,
                    errorMessage: nil
                )
            }
            return .notAGitRepo(path: cleanWorkspace, message: "未能解析 Git 状态")
        }.value
    }

    /// Creates a new worktree with a new or existing branch in `<parent>/<repo>-<slug>`.
    static func addWorktree(
        target: ExecutionTarget,
        repoRoot: String,
        branchName: String
    ) async -> Result<String, DispatchError> {
        let cleanBranch = branchName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanBranch.isEmpty else {
            return .failure(.invalidArgument("分支名不能为空"))
        }
        let slug = cleanBranch
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: " ", with: "-")
        let parentDir = (repoRoot as NSString).deletingLastPathComponent
        let repoName = (repoRoot as NSString).lastPathComponent
        let destPath = (parentDir as NSString).appendingPathComponent("\(repoName)-\(slug)")

        let cmd = """
        if git -C \(shellQuote(repoRoot)) show-ref --verify --quiet refs/heads/\(shellQuote(cleanBranch)); then
            git -C \(shellQuote(repoRoot)) worktree add \(shellQuote(destPath)) \(shellQuote(cleanBranch))
        else
            git -C \(shellQuote(repoRoot)) worktree add -b \(shellQuote(cleanBranch)) \(shellQuote(destPath))
        fi
        """

        return await Task.detached(priority: .userInitiated) {
            let out = runRemoteOrLocal(target: target, command: cmd, stdinData: nil)
            if out.status == 0 {
                return .success(destPath)
            }
            let err = out.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            return .failure(.processFailed(err.isEmpty ? "创建 worktree 失败" : err))
        }.value
    }

    /// Safely removes a clean non-main worktree (`git worktree remove`).
    static func removeWorktree(
        target: ExecutionTarget,
        repoRoot: String,
        worktreePath: String
    ) async -> Result<Void, DispatchError> {
        let cmd = "git -C \(shellQuote(repoRoot)) worktree remove \(shellQuote(worktreePath))"
        return await Task.detached(priority: .userInitiated) {
            let out = runRemoteOrLocal(target: target, command: cmd, stdinData: nil)
            if out.status == 0 {
                return .success(())
            }
            let err = out.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            return .failure(.processFailed(err.isEmpty ? "移除 worktree 失败" : err))
        }.value
    }

    private static func runRemoteOrLocal(
        target: ExecutionTarget,
        command: String,
        stdinData: Data?
    ) -> (status: Int32, stdout: String, stderr: String) {
        switch target {
        case .local:
            return DispatchClient.runProcess(executable: "/bin/sh", arguments: ["-lc", command], stdinData: stdinData)
        case .ssh(let alias):
            return DispatchClient.runProcess(
                executable: "/usr/bin/ssh",
                arguments: ["-o", "BatchMode=yes", "-o", "ConnectTimeout=6", "-T", alias, command],
                stdinData: stdinData
            )
        }
    }
}
