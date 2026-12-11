import AppKit
import Foundation

/// Local-only shortcut from an observed task to its tmux session.
///
/// The Observer stays read-only: this type only builds a shell command and asks
/// Terminal.app to run it on this Mac. It never writes to the engine or the session.
enum TmuxSessionAccess {
    static let templateKey = "monitor.tmuxOpenCommand"
    static let defaultTemplate = "ssh {host} -t {command}"

    /// Stored template, falling back to the documented SSH form. `{host}` and
    /// `{command}` are replaced with shell-quoted values.
    static var template: String {
        let stored = UserDefaults.standard.string(forKey: templateKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return stored.isEmpty ? defaultTemplate : stored
    }

    /// Resolves a task's reported host (e.g. `workstation-p620`) to the best working SSH alias
    /// (preferring a reachable host configured in Loop's SSH settings such as `p620`, rather than
    /// a stale `workstation-p620` entry in `~/.ssh/config`).
    static func resolvedSSHHost(for rawHost: String) -> String {
        let host = rawHost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty, host != "—" else { return "" }
        let lower = host.lowercased()

        // 1. Prefer a configured host in Loop's SSH settings (especially one verified reachable).
        if let data = UserDefaults.standard.data(forKey: "monitor.dispatch.sshHosts.v1"),
           let saved = try? JSONDecoder().decode([SSHHostProfile].self, from: data),
           !saved.isEmpty {
            let matching = saved.filter { profile in
                let a = profile.alias.lowercased()
                let h = profile.hostname.lowercased()
                return a == lower || lower.contains(a) || a.contains(lower) || (!h.isEmpty && (h.contains(lower) || lower.contains(h)))
            }
            if let reachable = matching.first(where: { $0.isReachable == true }) {
                return reachable.alias
            }
            // Prefer shorter canonical alias (e.g. `p620` over `workstation-p620`) if multiple match.
            if let shortest = matching.min(by: { $0.alias.count < $1.alias.count }) {
                return shortest.alias
            }
        }

        // 2. Fallback to ~/.ssh/config: prefer a shorter alias (e.g. `p620`) when the reported
        //    hostname contains it (e.g. `workstation-p620`), else exact match.
        let discovered = SSHConfigManager.discoverHosts()
        let partial = discovered.filter { lower.contains($0.alias.lowercased()) }
        if let shortAlias = partial.min(by: { $0.alias.count < $1.alias.count }) {
            return shortAlias.alias
        }
        if let exact = discovered.first(where: { $0.alias.caseInsensitiveCompare(host) == .orderedSame }) {
            return exact.alias
        }
        return host
    }

    /// Quotes only when needed so clean aliases like `p620` render as `ssh p620` instead of `ssh 'p620'`.
    private static func safeHostArg(_ host: String) -> String {
        let safeChars = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-@"))
        if !host.isEmpty && host.unicodeScalars.allSatisfy({ safeChars.contains($0) }) {
            return host
        }
        return shellQuoted(host)
    }

    static func command(for task: ObservedTask,
                        template: String = TmuxSessionAccess.template) -> String? {
        let host = resolvedSSHHost(for: task.hostText)
        let hasHost = !host.isEmpty
        let hostArg = safeHostArg(host)
        if let attach = task.tmuxAttachCommand {
            let quotedAttach = shellQuoted(attach)
            if template.contains("{host}") && !hasHost {
                return attach
            }
            var command = template
            if hasHost {
                command = command.replacingOccurrences(of: "{host}", with: hostArg)
            }
            if command.contains("{command}") {
                command = command.replacingOccurrences(of: "{command}", with: quotedAttach)
            }
            return command
        }
        // External PTY session without a named tmux session: open an interactive SSH shell in the project dir.
        guard hasHost else { return nil }
        let project = task.projectText.trimmingCharacters(in: .whitespacesAndNewlines)
        if project.hasPrefix("/") {
            return "ssh \(hostArg) -t \(shellQuoted("cd \(shellQuoted(project)) 2>/dev/null; exec $SHELL -l"))"
        }
        return "ssh \(hostArg)"
    }

    static func directoryCommand(target: ExecutionTarget, path: String) -> String {
        let cdCmd = "cd \(shellQuoted(path)) && exec $SHELL -l"
        switch target {
        case .local:
            return cdCmd
        case .ssh(let alias):
            return "ssh \(safeHostArg(alias)) -t \(shellQuoted(cdCmd))"
        }
    }

    /// Single-quote a shell argument so session names cannot inject commands.
    static func shellQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Escape a command for an AppleScript string literal used by `do script`.
    static func appleScriptLiteral(_ value: String) -> String {
        let escaped = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
        return "\"\(escaped)\""
    }

    @MainActor
    static func open(_ task: ObservedTask, title: String? = nil) {
        let label = title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let workspaceTitle = (label?.isEmpty == false) ? label : task.workspaceName

        // Fast path: task already has a live tmux attach command.
        if task.tmuxAttachCommand != nil, let command = command(for: task) {
            openCommand(command, title: workspaceTitle, preferCMUX: true)
            return
        }

        // Non-tmux external session (e.g. started in /dev/pts/3): fetch provider_handle & workspace
        // from the engine and resume the exact conversation inside a persistent tmux session.
        let host = resolvedSSHHost(for: task.hostText)
        let target: ExecutionTarget = host.isEmpty ? .local : .ssh(alias: host)
        let fallbackCmd = command(for: task)
        let taskRef = task.taskRef
        let providerHint = task.providerText.lowercased()

        Task { @MainActor in
            if let info = await DispatchClient.fetchTaskResumeInfo(target: target, taskRef: taskRef),
               let resumed = resumeCommand(info: info, host: host, providerHint: providerHint) {
                openCommand(resumed, title: workspaceTitle, preferCMUX: true)
            } else if let fallbackCmd {
                openCommand(fallbackCmd, title: workspaceTitle, preferCMUX: true)
            }
        }
    }

    private static func resumeCommand(
        info: DispatchClient.TaskResumeInfo,
        host: String,
        providerHint: String
    ) -> String? {
        let hostArg = safeHostArg(host)
        let isRemote = !host.isEmpty

        // 1. Engine reported an active tmux attach command.
        if let attach = info.attachCommand, !attach.isEmpty {
            return isRemote ? "ssh \(hostArg) -t \(shellQuoted(attach))" : attach
        }

        // 2. Resume exact Claude / Agy conversation inside a persistent tmux session.
        let provider = (info.provider ?? providerHint).lowercased()
        let dir = info.workspace ?? "$HOME"
        let dirFlag = info.workspace.map { "-c \(shellQuoted($0))" } ?? ""

        if let handle = info.providerHandle, !handle.isEmpty {
            let shortID = String(handle.prefix(8))
            let sessionName = "loop-\(shortID)"
            let innerCLI: String
            if provider.contains("agy") {
                innerCLI = "agy --resume \(shellQuoted(handle))"
            } else if provider.contains("pi") {
                innerCLI = "pi --session-dir \"$HOME/.local/share/loop/pi-sessions\" --session-id \(shellQuoted(handle))"
            } else {
                innerCLI = "claude --resume \(shellQuoted(handle))"
            }
            let tmuxCmd = "PATH=\"$HOME/.local/bin:$HOME/.nvm/versions/node/$(ls -1 $HOME/.nvm/versions/node 2>/dev/null | tail -n 1)/bin:/opt/homebrew/bin:/usr/local/bin:$PATH\"; tmux new -As \(sessionName) \(dirFlag) \"\(innerCLI); exec \\$SHELL -l\""
            return isRemote ? "ssh \(hostArg) -t \(shellQuoted(tmuxCmd))" : tmuxCmd
        }

        // 3. Fallback: open a persistent tmux shell in the task's workspace directory.
        let sessionName = "loop-\((dir as NSString).lastPathComponent)"
        let tmuxCmd = "PATH=\"/opt/homebrew/bin:/usr/local/bin:$PATH\"; tmux new -As \(shellQuoted(sessionName)) \(dirFlag)"
        return isRemote ? "ssh \(hostArg) -t \(shellQuoted(tmuxCmd))" : tmuxCmd
    }

    @MainActor
    static func openDirectory(target: ExecutionTarget, path: String) {
        let cmd = directoryCommand(target: target, path: path)
        let name = (path as NSString).lastPathComponent
        openCommand(cmd, title: name.isEmpty ? nil : name, preferCMUX: true)
    }

    /// Launches the given shell command in CMUX when installed, falling back gracefully
    /// to Terminal.app if CMUX is not installed.
    @MainActor
    static func openCommand(_ command: String, title: String? = nil, preferCMUX: Bool = true) {
        if preferCMUX, launchInCMUX(command: command, title: title) {
            return
        }
        let script = """
        tell application "Terminal"
            activate
            do script \(appleScriptLiteral(command))
        end tell
        """
        var error: NSDictionary?
        NSAppleScript(source: script)?.executeAndReturnError(&error)
    }

    @MainActor
    private static func launchInCMUX(command: String, title: String?) -> Bool {
        let fm = FileManager.default
        let home = NSHomeDirectory()
        let cliCandidates = [
            "/Applications/cmux.app/Contents/Resources/bin/cmux",
            "/Applications/CMUX.app/Contents/Resources/bin/cmux",
            "\(home)/Applications/cmux.app/Contents/Resources/bin/cmux",
            "/opt/homebrew/bin/cmux",
            "/usr/local/bin/cmux",
            "\(home)/.local/bin/cmux",
        ]
        let appCandidates = [
            "/Applications/cmux.app",
            "/Applications/CMUX.app",
            "\(home)/Applications/cmux.app",
        ]

        let appURL = appCandidates.first(where: { fm.fileExists(atPath: $0) }).map { URL(fileURLWithPath: $0) }
            ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.cmuxterm.app")
            ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: "ai.manaflow.cmux")

        let cliPath = cliCandidates.first(where: { fm.isExecutableFile(atPath: $0) })
        guard appURL != nil || cliPath != nil else { return false }

        // Bring CMUX to the foreground first so the socket is live and the new workspace is visible.
        if let appURL {
            NSWorkspace.shared.openApplication(at: appURL, configuration: NSWorkspace.OpenConfiguration())
        }

        // Always copy command to pasteboard as a zero-friction backup if CMUX socket is in `cmux processes only` mode.
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(command, forType: .string)

        let cleanTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines)

        Task.detached(priority: .userInitiated) {
            // Give CMUX a brief moment to finish launching if it wasn't already running.
            if let cliPath {
                if tryCreateCMUXWorkspace(cliPath: cliPath, command: command, title: cleanTitle) {
                    return
                }
                try? await Task.sleep(nanoseconds: 700_000_000)
                if tryCreateCMUXWorkspace(cliPath: cliPath, command: command, title: cleanTitle) {
                    return
                }
            }

            // Fallback when CMUX socket blocks external processes (`cmux processes only`):
            // open a new workspace in CMUX via System Events (⌘N -> ⌘V -> Return).
            try? await Task.sleep(nanoseconds: 350_000_000)
            await MainActor.run {
                let script = """
                tell application "cmux" to activate
                delay 0.25
                tell application "System Events"
                    keystroke "n" using command down
                    delay 0.35
                    keystroke "v" using command down
                    delay 0.1
                    key code 36
                end tell
                """
                var err: NSDictionary?
                NSAppleScript(source: script)?.executeAndReturnError(&err)
            }
        }
        return true
    }

    private static func tryCreateCMUXWorkspace(cliPath: String, command: String, title: String?) -> Bool {
        // 1. Try `cmux new-workspace [--name <title>] --command <command>`
        var args = ["new-workspace"]
        if let title, !title.isEmpty {
            args.append(contentsOf: ["--name", title])
        }
        args.append(contentsOf: ["--command", command])

        var res = DispatchClient.runProcess(executable: cliPath, arguments: args, stdinData: nil)
        if res.0 != 0 {
            // Retry without `--name` / `--command` for older cmux builds, then `cmux send`
            res = DispatchClient.runProcess(executable: cliPath, arguments: ["new-workspace"], stdinData: nil)
            guard res.0 == 0 else { return false }
            let wsRef = extractWorkspaceRef(from: res.1)
            if let wsRef {
                _ = DispatchClient.runProcess(executable: cliPath, arguments: ["select-workspace", "--workspace", wsRef], stdinData: nil)
                _ = DispatchClient.runProcess(executable: cliPath, arguments: ["send", "--workspace", wsRef, command + "\n"], stdinData: nil)
                _ = DispatchClient.runProcess(executable: cliPath, arguments: ["send-key", "--workspace", wsRef, "enter"], stdinData: nil)
            } else {
                _ = DispatchClient.runProcess(executable: cliPath, arguments: ["send", command + "\n"], stdinData: nil)
                _ = DispatchClient.runProcess(executable: cliPath, arguments: ["send-key", "enter"], stdinData: nil)
            }
            return true
        }

        // Ensure CMUX switches focus to the newly created workspace.
        if let wsRef = extractWorkspaceRef(from: res.1) {
            _ = DispatchClient.runProcess(executable: cliPath, arguments: ["select-workspace", "--workspace", wsRef], stdinData: nil)
        }
        return true
    }

    private static func extractWorkspaceRef(from output: String) -> String? {
        for token in output.components(separatedBy: CharacterSet.whitespacesAndNewlines) {
            if token.hasPrefix("workspace:") {
                return token.trimmingCharacters(in: CharacterSet(charactersIn: ".,;\"'{}[]()"))
            }
        }
        return nil
    }
}
