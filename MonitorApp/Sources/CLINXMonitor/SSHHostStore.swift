import AppKit
import Foundation
import SwiftUI

// MARK: - Models

enum ExecutionTarget: Hashable, Codable {
    case local
    case ssh(alias: String)

    var displayName: String {
        switch self {
        case .local: return "此计算机"
        case .ssh(let alias): return alias
        }
    }

    var isSSH: Bool {
        if case .ssh = self { return true }
        return false
    }
}

struct CLIProviderOption: Identifiable, Equatable {
    let id: String
    let label: String
    let available: Bool

    static func displayName(for id: String) -> String {
        switch id.lowercased() {
        case "claude": return "Claude Code"
        case "agy": return "AGY"
        default: return id
        }
    }

    static func options(from detected: [String]) -> [CLIProviderOption] {
        let supported = ["claude", "agy"]
        let normalized = Set(detected.map { $0.lowercased() })
        if normalized.isEmpty {
            return supported.map { CLIProviderOption(id: $0, label: displayName(for: $0), available: true) }
        }
        return supported.map { id in
            CLIProviderOption(id: id, label: displayName(for: id), available: normalized.contains(id))
        }
    }
}

struct SSHHostProfile: Identifiable, Codable, Equatable {
    var id: String
    var alias: String
    var hostname: String
    var user: String
    var port: Int
    var identityFile: String
    var workspaceRoot: String
    var recentProjects: [String]
    var availableCLIs: [String]
    var isReachable: Bool?
    var engineReady: Bool?
    var tmuxReady: Bool?
    var lastCheckMessage: String?
    var lastCheckedAt: Date?

    init(
        id: String = UUID().uuidString,
        alias: String,
        hostname: String = "",
        user: String = "",
        port: Int = 22,
        identityFile: String = "~/.ssh/id_ed25519",
        workspaceRoot: String = "/work/dev",
        recentProjects: [String] = [],
        availableCLIs: [String] = ["claude", "agy"],
        isReachable: Bool? = nil,
        engineReady: Bool? = nil,
        tmuxReady: Bool? = nil,
        lastCheckMessage: String? = nil,
        lastCheckedAt: Date? = nil
    ) {
        self.id = id
        self.alias = alias
        self.hostname = hostname
        self.user = user
        self.port = port
        self.identityFile = identityFile
        self.workspaceRoot = workspaceRoot
        self.recentProjects = recentProjects
        self.availableCLIs = availableCLIs
        self.isReachable = isReachable
        self.engineReady = engineReady
        self.tmuxReady = tmuxReady
        self.lastCheckMessage = lastCheckMessage
        self.lastCheckedAt = lastCheckedAt
    }

    var endpointSummary: String {
        let hostPart = hostname.isEmpty ? alias : hostname
        let userPart = user.isEmpty ? "" : "\(user)@"
        let portPart = port == 22 ? "" : ":\(port)"
        return "\(userPart)\(hostPart)\(portPart)"
    }
}

struct HostProbeResult: Sendable {
    let sshReachable: Bool
    let mcpReady: Bool
    let engineReady: Bool
    let tmuxReady: Bool
    let availableCLIs: [String]
    let projects: [String]
    let detail: String
}

// MARK: - Persisted Conversation Turn & Optimistic Bubble Store

struct ConversationTurnMeta: Codable, Equatable, Sendable {
    let taskRef: String
    var prompt: String
    var parentTaskID: String?
    var host: String?
    var createdAt: String?
}

struct PendingFollowUp: Equatable, Identifiable, Sendable {
    let id: String
    let threadIdentity: String
    let parentTaskRef: String
    let prompt: String
    let sentAt: Date
    var assignedTaskRef: String?
}

/// Persists user prompt text and parent-child turn links locally across app launches,
/// holds 0ms optimistic follow-up bubbles while submission is in flight, and lazily
/// backfills verbatim prompts from the target host's read-only SQLite / prompt store
/// for existing or MCP-dispatched tasks.
@MainActor
final class ConversationTurnStore: ObservableObject {
    static let shared = ConversationTurnStore()

    private static let storageKey = "monitor.conversationTurns.v1"
    private static let geminiOriginsKey = "monitor.geminiOrigins.v1"
    private static let maxStoredEntries = 1200

    @Published private(set) var entries: [String: ConversationTurnMeta] = [:]
    @Published private(set) var geminiOrigins: [String: String] = [:]
    @Published private(set) var revision: Int = 0
    @Published var pendingFollowUp: PendingFollowUp?

    private let defaults: UserDefaults
    private var attemptedBackfillRefs: Set<String> = []
    private var inFlightRefs: Set<String> = []

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.storageKey),
           let decoded = try? JSONDecoder().decode([String: ConversationTurnMeta].self, from: data) {
            self.entries = decoded
        }
        if let originData = defaults.data(forKey: Self.geminiOriginsKey),
           let decodedOrigins = try? JSONDecoder().decode([String: String].self, from: originData) {
            self.geminiOrigins = decodedOrigins
        }
    }

    func geminiOrigin(for threadIdentity: String) -> String? {
        guard let title = geminiOrigins[threadIdentity]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !title.isEmpty else { return nil }
        return title
    }

    func setGeminiOrigin(_ title: String?, for threadIdentity: String) {
        let trimmed = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmed.isEmpty {
            guard geminiOrigins[threadIdentity] != nil else { return }
            geminiOrigins.removeValue(forKey: threadIdentity)
        } else {
            guard geminiOrigins[threadIdentity] != trimmed else { return }
            geminiOrigins[threadIdentity] = trimmed
        }
        revision &+= 1
        if let data = try? JSONEncoder().encode(geminiOrigins) {
            defaults.set(data, forKey: Self.geminiOriginsKey)
        }
    }

    func prompt(for taskRef: String) -> String? {
        guard let text = entries[taskRef]?.prompt.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else { return nil }
        return text
    }

    func parentTaskID(for taskRef: String) -> String? {
        guard let parent = entries[taskRef]?.parentTaskID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !parent.isEmpty else { return nil }
        return parent
    }

    func hasAttemptedBackfill(for taskRef: String) -> Bool {
        attemptedBackfillRefs.contains(taskRef)
    }

    func record(
        taskRef: String,
        prompt: String,
        parentTaskID: String?,
        host: String?,
        createdAt: String? = nil
    ) {
        let cleanRef = taskRef.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanRef.isEmpty else { return }

        var current = entries[cleanRef] ?? ConversationTurnMeta(
            taskRef: cleanRef,
            prompt: cleanPrompt,
            parentTaskID: parentTaskID,
            host: host,
            createdAt: createdAt
        )
        if !cleanPrompt.isEmpty { current.prompt = cleanPrompt }
        if let parentTaskID, !parentTaskID.isEmpty { current.parentTaskID = parentTaskID }
        if let host, !host.isEmpty { current.host = host }
        if let createdAt, !createdAt.isEmpty { current.createdAt = createdAt }

        guard entries[cleanRef] != current else { return }
        entries[cleanRef] = current
        revision &+= 1
        persist()
    }

    func clearPendingFollowUpIfAppeared(in tasks: [ObservedTask]) {
        guard let pending = pendingFollowUp,
              let assigned = pending.assignedTaskRef,
              tasks.contains(where: { $0.taskRef == assigned }) else { return }
        pendingFollowUp = nil
    }

    func resolveTarget(for task: ObservedTask, configuredHosts: [SSHHostProfile] = []) -> ExecutionTarget {
        let host = task.hostText.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidates = configuredHosts.isEmpty ? SSHConfigManager.discoverHosts() : configuredHosts
        if let matched = candidates.first(where: { $0.alias.caseInsensitiveCompare(host) == .orderedSame }) {
            return .ssh(alias: matched.alias)
        }
        let localName = Host.current().localizedName?.lowercased() ?? ""
        if host.isEmpty || host == "—" || host.lowercased().contains("imac") ||
            (!localName.isEmpty && localName.contains(host.lowercased())) {
            return .local
        }
        return .ssh(alias: host)
    }

    func backfillTurnsIfNeeded(_ tasks: [ObservedTask], configuredHosts: [SSHHostProfile] = []) {
        let candidates = tasks.filter { task in
            !task.isExternalSession &&
            task.observationId == nil &&
            Self.isValidManagedTaskRef(task.taskRef) &&
            prompt(for: task.taskRef) == nil &&
            !attemptedBackfillRefs.contains(task.taskRef) &&
            !inFlightRefs.contains(task.taskRef)
        }
        guard !candidates.isEmpty else { return }

        let allSSH = configuredHosts.isEmpty ? SSHConfigManager.discoverHosts() : configuredHosts
        var byTarget: [ExecutionTarget: [ObservedTask]] = [:]
        for task in candidates {
            let target = resolveTarget(for: task, configuredHosts: allSSH)
            byTarget[target, default: []].append(task)
        }

        for (target, group) in byTarget {
            let batch = Array(group.prefix(40))
            let refs = batch.map(\.taskRef)
            let hostByRef = Dictionary(uniqueKeysWithValues: batch.map { ($0.taskRef, $0.hostText) })
            inFlightRefs.formUnion(refs)

            Task { [weak self] in
                let fetched = await DispatchClient.fetchTaskTurnMetadata(target: target, taskRefs: refs)
                guard let self else { return }
                self.inFlightRefs.subtract(refs)
                self.attemptedBackfillRefs.formUnion(refs)

                var changed = false
                for (ref, item) in fetched {
                    var merged = item
                    if merged.host == nil { merged.host = hostByRef[ref] }
                    if self.entries[ref] != merged {
                        self.entries[ref] = merged
                        changed = true
                    }
                }
                if changed {
                    self.revision &+= 1
                    self.persist()
                }
            }
        }
    }

    fileprivate static func isValidManagedTaskRef(_ ref: String) -> Bool {
        guard ref.hasPrefix("tsk_"), !ref.hasPrefix("tsk_ext_"), ref.count <= 64 else { return false }
        return ref.utf8.allSatisfy { byte in
            (byte >= 0x30 && byte <= 0x39) ||
            (byte >= 0x41 && byte <= 0x5A) ||
            (byte >= 0x61 && byte <= 0x7A) ||
            byte == 0x5F || byte == 0x2D
        }
    }

    private func persist() {
        if entries.count > Self.maxStoredEntries {
            let sortedKeys = entries.values
                .sorted { ($0.createdAt ?? "") < ($1.createdAt ?? "") }
                .prefix(entries.count - Self.maxStoredEntries)
                .map(\.taskRef)
            for key in sortedKeys { entries.removeValue(forKey: key) }
        }
        if let data = try? JSONEncoder().encode(entries) {
            defaults.set(data, forKey: Self.storageKey)
        }
    }
}

// MARK: - ~/.ssh/config parser & writer

enum SSHConfigManager {
    static var configURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".ssh", isDirectory: true)
            .appendingPathComponent("config")
    }

    static func discoverHosts() -> [SSHHostProfile] {
        guard let content = try? String(contentsOf: configURL, encoding: .utf8) else { return [] }
        var result: [SSHHostProfile] = []
        var currentAliases: [String] = []
        var hostname = ""
        var user = ""
        var port = 22
        var identity = ""

        func flush() {
            for alias in currentAliases {
                let clean = alias.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !clean.isEmpty,
                      !clean.contains("*"),
                      !clean.contains("?"),
                      !clean.hasPrefix("!") else { continue }
                let defaultRoot = clean.lowercased().contains("p620") ? "/work/dev" : ""
                result.append(SSHHostProfile(
                    id: "ssh:\(clean.lowercased())",
                    alias: clean,
                    hostname: hostname,
                    user: user,
                    port: port,
                    identityFile: identity.isEmpty ? "~/.ssh/id_ed25519" : identity,
                    workspaceRoot: defaultRoot
                ))
            }
            currentAliases = []
            hostname = ""
            user = ""
            port = 22
            identity = ""
        }

        for rawLine in content.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            let parts = line.split(maxSplits: 1, whereSeparator: { $0 == " " || $0 == "\t" || $0 == "=" })
            guard parts.count == 2 else { continue }
            let key = parts[0].lowercased()
            let value = parts[1].trimmingCharacters(in: .whitespaces)
            switch key {
            case "host":
                flush()
                currentAliases = value.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            case "hostname":
                hostname = value
            case "user":
                user = value
            case "port":
                port = Int(value) ?? 22
            case "identityfile":
                identity = value
            default:
                break
            }
        }
        flush()
        return result
    }

    static func upsertHost(_ profile: SSHHostProfile) throws {
        let alias = profile.alias.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !alias.isEmpty else { throw DispatchError.invalidArgument("SSH 主机别名不能为空") }
        let sshDir = configURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: sshDir, withIntermediateDirectories: true)
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: sshDir.path)

        let existing = (try? String(contentsOf: configURL, encoding: .utf8)) ?? ""
        let startMarker = "# >>> CLINX SSH: \(alias) >>>"
        let endMarker = "# <<< CLINX SSH: \(alias) <<<"

        var blockLines = [startMarker, "Host \(alias)"]
        if !profile.hostname.trimmingCharacters(in: .whitespaces).isEmpty {
            blockLines.append("    HostName \(profile.hostname.trimmingCharacters(in: .whitespaces))")
        }
        if !profile.user.trimmingCharacters(in: .whitespaces).isEmpty {
            blockLines.append("    User \(profile.user.trimmingCharacters(in: .whitespaces))")
        }
        if profile.port != 22 && profile.port > 0 {
            blockLines.append("    Port \(profile.port)")
        }
        if !profile.identityFile.trimmingCharacters(in: .whitespaces).isEmpty {
            blockLines.append("    IdentityFile \(profile.identityFile.trimmingCharacters(in: .whitespaces))")
        }
        blockLines.append("    ServerAliveInterval 30")
        blockLines.append(endMarker)
        let block = blockLines.joined(separator: "\n")

        let updated: String
        if let startRange = existing.range(of: startMarker),
           let endRange = existing.range(of: endMarker, range: startRange.upperBound..<existing.endIndex) {
            updated = existing.replacingCharacters(in: startRange.lowerBound..<endRange.upperBound, with: block)
        } else if existing.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            updated = block + "\n"
        } else {
            let separator = existing.hasSuffix("\n\n") ? "" : (existing.hasSuffix("\n") ? "\n" : "\n\n")
            updated = existing + separator + block + "\n"
        }

        try updated.write(to: configURL, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: configURL.path)
    }
}

// MARK: - Process / SSH Dispatch Client

enum DispatchError: LocalizedError {
    case invalidArgument(String)
    case processFailed(String)
    case engineError(String)

    var errorDescription: String? {
        switch self {
        case .invalidArgument(let msg): return msg
        case .processFailed(let msg): return msg
        case .engineError(let msg): return msg
        }
    }
}

enum DispatchClient {
    private static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\"'\"'") + "'"
    }

    private static func probeScript(workspaceRoot: String) -> String {
        let quotedRoot = shellQuote(workspaceRoot)
        return """
        PATH="$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"
        echo "SSH=OK"
        command -v clinx-mcp >/dev/null 2>&1 && echo "MCP=OK" || echo "MCP=MISSING"
        command -v clinx-engine >/dev/null 2>&1 && echo "ENGINE=OK" || echo "ENGINE=MISSING"
        command -v tmux >/dev/null 2>&1 && echo "TMUX=OK" || echo "TMUX=MISSING"
        clis=""
        if command -v claude >/dev/null 2>&1 || command -v claude-go >/dev/null 2>&1; then clis="claude"; fi
        if command -v agy >/dev/null 2>&1; then clis="${clis:+$clis,}agy"; fi
        echo "CLIS=$clis"
        root=\(quotedRoot)
        if [ -z "$root" ]; then root="$HOME"; fi
        case "$root" in "~"|"~"/*) root="$HOME${root#\\~}" ;; esac
        if [ -d "$root" ]; then
          find "$root" -mindepth 1 -maxdepth 1 -type d ! -name '.*' 2>/dev/null | sort | head -n 40 | while IFS= read -r d; do echo "PROJECT=$d"; done
        fi
        """
    }

    static func probe(target: ExecutionTarget, workspaceRoot: String) async -> HostProbeResult {
        await Task.detached(priority: .userInitiated) {
            let script = probeScript(workspaceRoot: workspaceRoot)
            let output: (status: Int32, stdout: String, stderr: String)
            switch target {
            case .local:
                output = runProcess(executable: "/bin/sh", arguments: ["-lc", script], stdinData: nil)
            case .ssh(let alias):
                output = runProcess(
                    executable: "/usr/bin/ssh",
                    arguments: ["-o", "BatchMode=yes", "-o", "ConnectTimeout=6", "-T", alias, script],
                    stdinData: nil
                )
            }
            if output.status != 0 && !output.stdout.contains("SSH=OK") {
                let err = output.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                return HostProbeResult(
                    sshReachable: false,
                    mcpReady: false,
                    engineReady: false,
                    tmuxReady: false,
                    availableCLIs: [],
                    projects: [],
                    detail: err.isEmpty ? "无法连接到主机（exit \(output.status)）" : err
                )
            }

            var mcpReady = false
            var engineReady = false
            var tmuxReady = false
            var clis: [String] = []
            var projects: [String] = []
            for line in output.stdout.components(separatedBy: .newlines) {
                if line == "MCP=OK" { mcpReady = true }
                else if line == "ENGINE=OK" { engineReady = true }
                else if line == "TMUX=OK" { tmuxReady = true }
                else if line.hasPrefix("CLIS=") {
                    let raw = String(line.dropFirst(5))
                    clis = raw.split(separator: ",").map(String.init).filter { !$0.isEmpty }
                } else if line.hasPrefix("PROJECT=") {
                    let path = String(line.dropFirst(8)).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !path.isEmpty { projects.append(path) }
                }
            }
            let summaryParts = [
                mcpReady && engineReady ? "CLINX 引擎就绪" : "缺少 clinx-mcp / clinx-engine",
                tmuxReady ? "tmux 就绪" : "缺少 tmux",
                clis.isEmpty ? "未检测到 CLI" : "CLI: \(clis.map(CLIProviderOption.displayName(for:)).joined(separator: " / "))",
                projects.isEmpty ? nil : "\(projects.count) 个项目目录",
            ].compactMap { $0 }

            return HostProbeResult(
                sshReachable: true,
                mcpReady: mcpReady,
                engineReady: engineReady,
                tmuxReady: tmuxReady,
                availableCLIs: clis,
                projects: projects,
                detail: summaryParts.joined(separator: " · ")
            )
        }.value
    }

    /// Read-only backfill of verbatim user prompt text and `parent_task_id` for existing
    /// CLINX tasks from `engine.sqlite3` (opened `?mode=ro`) or `~/.local/share/clinx/prompts/`.
    static func fetchTaskTurnMetadata(
        target: ExecutionTarget,
        taskRefs: [String]
    ) async -> [String: ConversationTurnMeta] {
        let validRefs = Array(Set(taskRefs.filter { ref in
            guard ref.hasPrefix("tsk_"), !ref.hasPrefix("tsk_ext_"), ref.count <= 64 else { return false }
            return ref.utf8.allSatisfy { b in
                (b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x5A) ||
                (b >= 0x61 && b <= 0x7A) || b == 0x5F || b == 0x2D
            }
        }))
        guard !validRefs.isEmpty else { return [:] }

        let pyScript = """
        import json, os, sqlite3, sys
        refs = [r for r in sys.argv[1:] if r.startswith("tsk_")]
        base = os.environ.get("CLINX_ENGINE_DATA_DIR") or os.path.join(
            os.environ.get("XDG_DATA_HOME") or os.path.expanduser("~/.local/share"), "clinx"
        )
        db = os.environ.get("CLINX_ENGINE_DB") or os.path.join(base, "engine.sqlite3")
        pdir = os.path.join(base, "prompts")
        out = {}
        if os.path.exists(db) and refs:
            try:
                conn = sqlite3.connect("file:" + db + "?mode=ro", uri=True, timeout=3.0)
                q = ",".join("?" for _ in refs)
                sql = "SELECT task_ref, prompt, parent_task_id, created_at FROM tasks WHERE task_ref IN (" + q + ")"
                for ref, prompt, parent, created in conn.execute(sql, refs):
                    out[ref] = {"prompt": prompt or "", "parent": parent, "created_at": created}
                conn.close()
            except Exception:
                pass
        for ref in refs:
            if ref not in out or not out[ref].get("prompt"):
                pf = os.path.join(pdir, ref + ".prompt")
                if os.path.exists(pf):
                    try:
                        with open(pf, "r", encoding="utf-8", errors="replace") as f:
                            prev = out.get(ref, {})
                            out[ref] = {
                                "prompt": f.read().strip(),
                                "parent": prev.get("parent"),
                                "created_at": prev.get("created_at"),
                            }
                    except Exception:
                        pass
        print(json.dumps(out, ensure_ascii=False))
        """

        let argsText = validRefs.map(shellQuote).joined(separator: " ")
        let command = "PATH=\"/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:$PATH\" python3 - \(argsText)"
        let stdinPayload = Data(pyScript.utf8)

        return await Task.detached(priority: .utility) {
            let output: (status: Int32, stdout: String, stderr: String)
            switch target {
            case .local:
                output = runProcess(executable: "/bin/sh", arguments: ["-lc", command], stdinData: stdinPayload)
            case .ssh(let alias):
                output = runProcess(
                    executable: "/usr/bin/ssh",
                    arguments: ["-o", "BatchMode=yes", "-o", "ConnectTimeout=6", "-T", alias, command],
                    stdinData: stdinPayload
                )
            }
            guard output.status == 0 else { return [:] }
            for line in output.stdout.components(separatedBy: .newlines).reversed() {
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                guard trimmed.hasPrefix("{"),
                      let data = trimmed.data(using: .utf8),
                      let raw = try? JSONSerialization.jsonObject(with: data) as? [String: [String: Any]] else {
                    continue
                }
                var parsed: [String: ConversationTurnMeta] = [:]
                for (ref, dict) in raw {
                    let prompt = (dict["prompt"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    let parent = (dict["parent"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let created = (dict["created_at"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !prompt.isEmpty || (parent?.isEmpty == false) {
                        parsed[ref] = ConversationTurnMeta(
                            taskRef: ref,
                            prompt: prompt,
                            parentTaskID: parent?.isEmpty == false ? parent : nil,
                            host: nil,
                            createdAt: created?.isEmpty == false ? created : nil
                        )
                    }
                }
                return parsed
            }
            return [:]
        }.value
    }

    static func fetchTaskWorkspace(
        target: ExecutionTarget,
        taskRef: String
    ) async throws -> String {
        let rpc: [String: Any] = [
            "jsonrpc": "2.0",
            "id": 1,
            "method": "tools/call",
            "params": [
                "name": "clinx_get_task",
                "arguments": ["task_ref": taskRef],
            ],
        ]
        var payload = try JSONSerialization.data(withJSONObject: rpc)
        payload.append(0x0A)

        return try await Task.detached(priority: .userInitiated) {
            let cmd = "PATH=\"$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:$PATH\" exec clinx-mcp --stdio"
            let output: (status: Int32, stdout: String, stderr: String)
            switch target {
            case .local:
                output = runProcess(executable: "/bin/sh", arguments: ["-lc", cmd], stdinData: payload)
            case .ssh(let alias):
                output = runProcess(
                    executable: "/usr/bin/ssh",
                    arguments: ["-o", "BatchMode=yes", "-o", "ConnectTimeout=8", "-T", alias, cmd],
                    stdinData: payload
                )
            }
            for line in output.stdout.components(separatedBy: .newlines) {
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                guard trimmed.hasPrefix("{"),
                      let data = trimmed.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let result = obj["result"] as? [String: Any],
                      let structured = result["structuredContent"] as? [String: Any],
                      let ws = structured["workspace"] as? String,
                      ws.hasPrefix("/") else { continue }
                return ws
            }
            throw DispatchError.engineError("无法解析父任务的工作目录绝对路径（\(taskRef)）")
        }.value
    }

    static func submitTask(
        target: ExecutionTarget,
        workspace: String,
        provider: String,
        prompt: String,
        title: String?,
        project: String?,
        parentTaskID: String?,
        continueSession: Bool
    ) async throws -> String {
        var resolvedWorkspace = workspace.trimmingCharacters(in: .whitespacesAndNewlines)
        if !resolvedWorkspace.hasPrefix("/"),
           let parentTaskID,
           !parentTaskID.isEmpty {
            resolvedWorkspace = try await fetchTaskWorkspace(target: target, taskRef: parentTaskID)
        }

        var arguments: [String: Any] = [
            "provider": provider,
            "workspace": resolvedWorkspace,
            "prompt": prompt,
        ]
        if let title, !title.isEmpty { arguments["title"] = title }
        if let project, !project.isEmpty { arguments["project"] = project }
        if let parentTaskID, !parentTaskID.isEmpty { arguments["parent_task_id"] = parentTaskID }
        if continueSession { arguments["continue_session"] = true }

        let rpc: [String: Any] = [
            "jsonrpc": "2.0",
            "id": 1,
            "method": "tools/call",
            "params": [
                "name": "clinx_submit_task",
                "arguments": arguments,
            ],
        ]
        var payload = try JSONSerialization.data(withJSONObject: rpc)
        payload.append(0x0A)

        return try await Task.detached(priority: .userInitiated) {
            let cmd = "PATH=\"$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:$PATH\" exec clinx-mcp --stdio"
            let output: (status: Int32, stdout: String, stderr: String)
            switch target {
            case .local:
                output = runProcess(executable: "/bin/sh", arguments: ["-lc", cmd], stdinData: payload)
            case .ssh(let alias):
                output = runProcess(
                    executable: "/usr/bin/ssh",
                    arguments: ["-o", "BatchMode=yes", "-o", "ConnectTimeout=8", "-T", alias, cmd],
                    stdinData: payload
                )
            }
            if output.status != 0 && output.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let err = output.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                throw DispatchError.processFailed(err.isEmpty ? "提交失败（exit \(output.status)）" : err)
            }

            for line in output.stdout.components(separatedBy: .newlines) {
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                guard trimmed.hasPrefix("{"),
                      let data = trimmed.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
                if let errorObj = obj["error"] as? [String: Any],
                   let message = errorObj["message"] as? String {
                    throw DispatchError.engineError(message)
                }
                if let result = obj["result"] as? [String: Any] {
                    let isError = (result["isError"] as? Bool) ?? false
                    let structured = result["structuredContent"] as? [String: Any]
                    if isError {
                        let code = structured?["error_code"] as? String ?? "ENGINE_REJECTED"
                        throw DispatchError.engineError("引擎拒绝提交：\(code)")
                    }
                    if let taskRef = structured?["task_ref"] as? String, !taskRef.isEmpty {
                        return taskRef
                    }
                }
            }
            let err = output.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            throw DispatchError.processFailed(err.isEmpty ? "未收到引擎返回的 task_ref" : err)
        }.value
    }

    private static func runProcess(executable: String, arguments: [String], stdinData: Data?) -> (Int32, String, String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        let stdinPipe = Pipe()
        process.standardInput = stdinPipe

        do {
            try process.run()
        } catch {
            return (-1, "", error.localizedDescription)
        }

        if let stdinData {
            stdinPipe.fileHandleForWriting.write(stdinData)
        }
        try? stdinPipe.fileHandleForWriting.close()

        let outData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        let out = String(data: outData, encoding: .utf8) ?? ""
        let err = String(data: errData, encoding: .utf8) ?? ""
        return (process.terminationStatus, out, err)
    }
}

// MARK: - Dispatch Store

@MainActor
final class DispatchStore: ObservableObject {
    private static let hostsKey = "monitor.dispatch.sshHosts.v1"
    private static let localRootKey = "monitor.dispatch.localRoot.v1"
    private static let localProjectsKey = "monitor.dispatch.localProjects.v1"
    private static let localCLIsKey = "monitor.dispatch.localCLIs.v1"
    private static let selectedTargetKey = "monitor.dispatch.selectedTarget.v1"
    private static let selectedProjectKey = "monitor.dispatch.selectedProject.v1"
    private static let selectedCLIKey = "monitor.dispatch.selectedCLI.v1"

    @Published var hosts: [SSHHostProfile] = []
    @Published var localWorkspaceRoot: String
    @Published var localProjects: [String] = []
    @Published var localCLIs: [String] = ["claude", "agy"]
    @Published var localProbeDetail: String?

    @Published var selectedTarget: ExecutionTarget = .local {
        didSet {
            saveSelection()
            syncProjectAndCLIForSelectedTarget()
        }
    }
    @Published var selectedProject: String = "" {
        didSet { saveSelection() }
    }
    @Published var selectedCLI: String = "claude" {
        didSet { saveSelection() }
    }

    @Published var isSubmitting = false
    @Published var submitError: String?
    @Published var probingHostID: String?
    @Published var probingLocal = false

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let defaultDev = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Developer").path
        self.localWorkspaceRoot = defaults.string(forKey: Self.localRootKey) ?? defaultDev
        self.localProjects = defaults.stringArray(forKey: Self.localProjectsKey) ?? []
        self.localCLIs = defaults.stringArray(forKey: Self.localCLIsKey) ?? ["claude", "agy"]

        if let data = defaults.data(forKey: Self.hostsKey),
           let decoded = try? JSONDecoder().decode([SSHHostProfile].self, from: data) {
            self.hosts = decoded
        }
        mergeDiscoveredSSHConfig()

        if let data = defaults.data(forKey: Self.selectedTargetKey),
           let decoded = try? JSONDecoder().decode(ExecutionTarget.self, from: data) {
            self.selectedTarget = decoded
        }
        self.selectedProject = defaults.string(forKey: Self.selectedProjectKey) ?? ""
        self.selectedCLI = defaults.string(forKey: Self.selectedCLIKey) ?? "claude"
        syncProjectAndCLIForSelectedTarget()
    }

    func mergeDiscoveredSSHConfig() {
        let discovered = SSHConfigManager.discoverHosts()
        var existingByAlias = Dictionary(uniqueKeysWithValues: hosts.map { ($0.alias.lowercased(), $0) })
        var changed = false
        for item in discovered {
            let key = item.alias.lowercased()
            if existingByAlias[key] == nil {
                hosts.append(item)
                existingByAlias[key] = item
                changed = true
            }
        }
        if changed { persistHosts() }
    }

    var currentHostProfile: SSHHostProfile? {
        guard case .ssh(let alias) = selectedTarget else { return nil }
        return hosts.first { $0.alias.caseInsensitiveCompare(alias) == .orderedSame }
    }

    var currentProjectOptions: [String] {
        switch selectedTarget {
        case .local:
            return localProjects
        case .ssh:
            return currentHostProfile?.recentProjects ?? []
        }
    }

    var currentCLIOptions: [CLIProviderOption] {
        switch selectedTarget {
        case .local:
            return CLIProviderOption.options(from: localCLIs)
        case .ssh:
            return CLIProviderOption.options(from: currentHostProfile?.availableCLIs ?? [])
        }
    }

    var selectedProjectDisplayName: String {
        guard !selectedProject.isEmpty else { return "选择项目" }
        return (selectedProject as NSString).lastPathComponent
    }

    func selectLocalFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "选择项目目录"
        if panel.runModal() == .OK, let url = panel.url {
            selectedTarget = .local
            selectedProject = url.path
            rememberProject(url.path, for: .local)
        }
    }

    func rememberProject(_ path: String, for target: ExecutionTarget) {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        switch target {
        case .local:
            localProjects.removeAll { $0 == trimmed }
            localProjects.insert(trimmed, at: 0)
            if localProjects.count > 40 { localProjects = Array(localProjects.prefix(40)) }
            defaults.set(localProjects, forKey: Self.localProjectsKey)
        case .ssh(let alias):
            if let idx = hosts.firstIndex(where: { $0.alias.caseInsensitiveCompare(alias) == .orderedSame }) {
                hosts[idx].recentProjects.removeAll { $0 == trimmed }
                hosts[idx].recentProjects.insert(trimmed, at: 0)
                if hosts[idx].recentProjects.count > 40 {
                    hosts[idx].recentProjects = Array(hosts[idx].recentProjects.prefix(40))
                }
                persistHosts()
            }
        }
    }

    func saveHost(_ profile: SSHHostProfile, writeToSSHConfig: Bool) throws {
        let cleanAlias = profile.alias.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanAlias.isEmpty else { throw DispatchError.invalidArgument("请输入主机别名（例如 p620）") }
        var normalized = profile
        normalized.alias = cleanAlias
        normalized.hostname = profile.hostname.trimmingCharacters(in: .whitespacesAndNewlines)
        normalized.user = profile.user.trimmingCharacters(in: .whitespacesAndNewlines)
        normalized.identityFile = profile.identityFile.trimmingCharacters(in: .whitespacesAndNewlines)
        normalized.workspaceRoot = profile.workspaceRoot.trimmingCharacters(in: .whitespacesAndNewlines)

        if writeToSSHConfig {
            try SSHConfigManager.upsertHost(normalized)
        }

        if let idx = hosts.firstIndex(where: { $0.id == normalized.id || $0.alias.caseInsensitiveCompare(cleanAlias) == .orderedSame }) {
            let priorProjects = hosts[idx].recentProjects
            let priorCLIs = hosts[idx].availableCLIs
            if normalized.recentProjects.isEmpty { normalized.recentProjects = priorProjects }
            if normalized.availableCLIs.isEmpty { normalized.availableCLIs = priorCLIs }
            hosts[idx] = normalized
        } else {
            hosts.append(normalized)
        }
        persistHosts()
    }

    func removeHost(id: String) {
        if let host = hosts.first(where: { $0.id == id }),
           case .ssh(let selectedAlias) = selectedTarget,
           selectedAlias.caseInsensitiveCompare(host.alias) == .orderedSame {
            selectedTarget = .local
        }
        hosts.removeAll { $0.id == id }
        persistHosts()
    }

    func probeHost(_ profile: SSHHostProfile) async -> HostProbeResult {
        probingHostID = profile.id
        defer { probingHostID = nil }
        let result = await DispatchClient.probe(target: .ssh(alias: profile.alias), workspaceRoot: profile.workspaceRoot)
        if let idx = hosts.firstIndex(where: { $0.id == profile.id || $0.alias.caseInsensitiveCompare(profile.alias) == .orderedSame }) {
            hosts[idx].isReachable = result.sshReachable
            hosts[idx].engineReady = result.mcpReady && result.engineReady
            hosts[idx].tmuxReady = result.tmuxReady
            hosts[idx].lastCheckMessage = result.detail
            hosts[idx].lastCheckedAt = Date()
            if !result.availableCLIs.isEmpty {
                hosts[idx].availableCLIs = result.availableCLIs
            }
            if !result.projects.isEmpty {
                let merged = result.projects + hosts[idx].recentProjects.filter { !result.projects.contains($0) }
                hosts[idx].recentProjects = Array(merged.prefix(40))
            }
            persistHosts()
        }
        syncProjectAndCLIForSelectedTarget()
        return result
    }

    func probeLocal() async {
        probingLocal = true
        defer { probingLocal = false }
        let result = await DispatchClient.probe(target: .local, workspaceRoot: localWorkspaceRoot)
        localProbeDetail = result.detail
        if !result.availableCLIs.isEmpty {
            localCLIs = result.availableCLIs
            defaults.set(localCLIs, forKey: Self.localCLIsKey)
        }
        if !result.projects.isEmpty {
            let merged = result.projects + localProjects.filter { !result.projects.contains($0) }
            localProjects = Array(merged.prefix(40))
            defaults.set(localProjects, forKey: Self.localProjectsKey)
        }
        syncProjectAndCLIForSelectedTarget()
    }

    func probeSelectedTargetIfNeeded() async {
        switch selectedTarget {
        case .local:
            if localProjects.isEmpty { await probeLocal() }
        case .ssh(let alias):
            if let host = hosts.first(where: { $0.alias.caseInsensitiveCompare(alias) == .orderedSame }),
               host.lastCheckedAt == nil {
                _ = await probeHost(host)
            }
        }
    }

    func submitNewTask(prompt: String, monitor: MonitorStore) async -> Bool {
        await submitNewTaskReference(prompt: prompt, monitor: monitor) != nil
    }

    /// Same submission path as `submitNewTask`, returning the accepted task reference so
    /// a workspace pane can follow the freshly created turn.
    func submitNewTaskReference(prompt: String, monitor: MonitorStore) async -> String? {
        let trimmedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPrompt.isEmpty else { return nil }
        let workspace = selectedProject.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !workspace.isEmpty else {
            submitError = "请先选择一个项目目录"
            return nil
        }

        isSubmitting = true
        submitError = nil
        defer { isSubmitting = false }

        let projectName = (workspace as NSString).lastPathComponent
        let titleLine = trimmedPrompt.components(separatedBy: .newlines).first ?? trimmedPrompt
        let shortTitle = String(titleLine.prefix(48))
        let structuredTitle = "\(projectName)「\(shortTitle)」"
        let nowISO = ISO8601DateFormatter().string(from: Date())

        do {
            let taskRef = try await DispatchClient.submitTask(
                target: selectedTarget,
                workspace: workspace,
                provider: selectedCLI,
                prompt: trimmedPrompt,
                title: structuredTitle,
                project: projectName,
                parentTaskID: nil,
                continueSession: false
            )
            ConversationTurnStore.shared.record(
                taskRef: taskRef,
                prompt: trimmedPrompt,
                parentTaskID: nil,
                host: selectedTarget.isSSH ? selectedTarget.displayName : "imac",
                createdAt: nowISO
            )
            rememberProject(workspace, for: selectedTarget)
            if monitor.view != .recent && monitor.view != .active {
                monitor.view = .recent
            }
            await monitor.refresh()
            monitor.beginSelection(taskRef)
            if !monitor.allTasks.contains(where: { $0.taskRef == taskRef }) {
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 700_000_000)
                    await monitor.refresh()
                    if monitor.selected == nil || monitor.selectedRef == taskRef {
                        monitor.beginSelection(taskRef)
                    }
                }
            }
            return taskRef
        } catch {
            submitError = error.localizedDescription
            return nil
        }
    }

    func submitFollowUp(
        task: ObservedTask,
        threadIdentity: String? = nil,
        prompt: String,
        monitor: MonitorStore
    ) async -> Bool {
        await submitFollowUpReference(
            task: task,
            threadIdentity: threadIdentity,
            prompt: prompt,
            monitor: monitor
        ) != nil
    }

    /// Same follow-up path, returning the created turn reference.
    func submitFollowUpReference(
        task: ObservedTask,
        threadIdentity: String? = nil,
        prompt: String,
        monitor: MonitorStore
    ) async -> String? {
        let trimmedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPrompt.isEmpty else { return nil }

        let resolvedThreadID = threadIdentity ?? monitor.threadIdentity(for: task)
        let target = targetForTask(task)
        let provider = normalizedProvider(for: task)
        let sentAt = Date()
        let pendingID = UUID().uuidString

        // 0ms optimistic user bubble in the continuous conversation stream
        ConversationTurnStore.shared.pendingFollowUp = PendingFollowUp(
            id: pendingID,
            threadIdentity: resolvedThreadID,
            parentTaskRef: task.taskRef,
            prompt: trimmedPrompt,
            sentAt: sentAt,
            assignedTaskRef: nil
        )

        isSubmitting = true
        submitError = nil
        defer { isSubmitting = false }

        do {
            let rootTitle = monitor.threadTitle(for: task)
            let taskRef: String
            do {
                taskRef = try await DispatchClient.submitTask(
                    target: target,
                    workspace: task.projectText,
                    provider: provider,
                    prompt: trimmedPrompt,
                    title: rootTitle,
                    project: task.workspaceName,
                    parentTaskID: task.taskRef,
                    continueSession: true
                )
            } catch {
                // Handle brief 1s race where ActivityStore saw terminal output right before TaskPage marked parent COMPLETED
                if error.localizedDescription.contains("PARENT_TASK_NOT_TERMINAL") {
                    try? await Task.sleep(nanoseconds: 1_200_000_000)
                    await monitor.refresh()
                    let latest = monitor.conversationTurns(for: task).last ?? task
                    taskRef = try await DispatchClient.submitTask(
                        target: target,
                        workspace: latest.projectText,
                        provider: provider,
                        prompt: trimmedPrompt,
                        title: rootTitle,
                        project: latest.workspaceName,
                        parentTaskID: latest.taskRef,
                        continueSession: true
                    )
                } else {
                    throw error
                }
            }

            ConversationTurnStore.shared.record(
                taskRef: taskRef,
                prompt: trimmedPrompt,
                parentTaskID: task.taskRef,
                host: task.hostText,
                createdAt: ISO8601DateFormatter().string(from: sentAt)
            )
            if ConversationTurnStore.shared.pendingFollowUp?.id == pendingID {
                ConversationTurnStore.shared.pendingFollowUp?.assignedTaskRef = taskRef
            }

            if monitor.view != .recent && monitor.view != .active {
                monitor.view = .recent
            }
            await monitor.refresh()
            monitor.advanceSelectionWithinThread(to: taskRef, expectedThreadIdentity: resolvedThreadID)
            ConversationTurnStore.shared.clearPendingFollowUpIfAppeared(in: monitor.allTasks)

            // Keep optimistic bubble seamless until Observer returns the new turn row
            if ConversationTurnStore.shared.pendingFollowUp?.id == pendingID {
                Task { @MainActor in
                    for _ in 0..<6 {
                        try? await Task.sleep(nanoseconds: 650_000_000)
                        await monitor.refresh()
                        monitor.advanceSelectionWithinThread(to: taskRef, expectedThreadIdentity: resolvedThreadID)
                        ConversationTurnStore.shared.clearPendingFollowUpIfAppeared(in: monitor.allTasks)
                        if ConversationTurnStore.shared.pendingFollowUp?.id != pendingID {
                            break
                        }
                    }
                    if ConversationTurnStore.shared.pendingFollowUp?.id == pendingID {
                        ConversationTurnStore.shared.pendingFollowUp = nil
                    }
                }
            }
            return taskRef
        } catch {
            if ConversationTurnStore.shared.pendingFollowUp?.id == pendingID {
                ConversationTurnStore.shared.pendingFollowUp = nil
            }
            submitError = error.localizedDescription
            return nil
        }
    }

    func targetForTask(_ task: ObservedTask) -> ExecutionTarget {
        ConversationTurnStore.shared.resolveTarget(for: task, configuredHosts: hosts)
    }

    private func normalizedProvider(for task: ObservedTask) -> String {
        let raw = task.providerText.lowercased()
        if raw.contains("agy") || raw.contains("gemini") { return "agy" }
        return "claude"
    }

    private func syncProjectAndCLIForSelectedTarget() {
        let options = currentProjectOptions
        if !options.contains(selectedProject) {
            selectedProject = options.first ?? ""
        }
        let clis = currentCLIOptions.filter(\.available)
        if !clis.isEmpty && !clis.contains(where: { $0.id == selectedCLI }) {
            selectedCLI = clis.first?.id ?? "claude"
        }
    }

    private func persistHosts() {
        if let data = try? JSONEncoder().encode(hosts) {
            defaults.set(data, forKey: Self.hostsKey)
        }
    }

    private func saveSelection() {
        if let data = try? JSONEncoder().encode(selectedTarget) {
            defaults.set(data, forKey: Self.selectedTargetKey)
        }
        defaults.set(selectedProject, forKey: Self.selectedProjectKey)
        defaults.set(selectedCLI, forKey: Self.selectedCLIKey)
    }
}

extension Notification.Name {
    static let clinxOpenSSHSettings = Notification.Name("com.pvxlabs.clinx.openSSHSettings")
}

// MARK: - Gemini Desktop Handoff Bridge

@MainActor
enum GeminiDesktopBridge {
    /// Copies structured CLINX handoff context to the clipboard and brings
    /// Gemini Desktop to the foreground so the user can press Cmd+V directly.
    @discardableResult
    static func handoff(
        rootTitle: String,
        latestTurn: ObservedTask,
        threadIdentity: String,
        turnCount: Int,
        replyText: String? = nil
    ) -> Bool {
        let originTitle = ConversationTurnStore.shared.geminiOrigin(for: threadIdentity)
        let payload = buildHandoffPrompt(
            rootTitle: rootTitle,
            latestTurn: latestTurn,
            originTitle: originTitle,
            turnCount: turnCount,
            replyText: replyText
        )
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(payload, forType: .string)
        return activateGeminiDesktop()
    }

    static func buildHandoffPrompt(
        rootTitle: String,
        latestTurn: ObservedTask,
        originTitle: String?,
        turnCount: Int,
        replyText: String?
    ) -> String {
        var lines: [String] = []
        lines.append("请接手并继续编排以下 CLINX 对话：")
        if let originTitle, !originTitle.isEmpty {
            lines.append("- 源头 Gemini 对话：\(originTitle)")
        }
        lines.append("- 会话标题：\(rootTitle)（共 \(turnCount) 轮，当前状态：\(latestTurn.statusLabel)）")
        lines.append("- 节点与执行器：\(latestTurn.hostText) · \(latestTurn.providerDisplayName) · \(latestTurn.projectText)")
        lines.append("- 最新轮次 task_ref：`\(latestTurn.taskRef)`（如需继续追问，请直接传 `continue_session: true` 与 `parent_task_id: \"\(latestTurn.taskRef)\"`）")
        if let attach = latestTurn.tmuxAttachCommand {
            lines.append("- tmux 会话：`\(attach)`")
        }

        let body = (replyText?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? replyText!.trimmingCharacters(in: .whitespacesAndNewlines)
            : latestTurn.exactResult?.summary?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let body, !body.isEmpty {
            lines.append("")
            lines.append("### 最新一轮回复")
            lines.append(body)
        }
        return lines.joined(separator: "\n")
    }

    @discardableResult
    static func activateGeminiDesktop() -> Bool {
        let selfPID = ProcessInfo.processInfo.processIdentifier
        let running = NSWorkspace.shared.runningApplications.first { app in
            guard app.processIdentifier != selfPID,
                  app.activationPolicy == .regular else { return false }
            let name = app.localizedName?.lowercased() ?? ""
            let bundle = app.bundleIdentifier?.lowercased() ?? ""
            return name.contains("gemini") || bundle.contains("gemini")
        }
        if let running {
            return running.activate(options: [.activateIgnoringOtherApps])
        }

        let candidatePaths = [
            "/Applications/Gemini.app",
            "/Applications/Google Gemini.app",
            (NSHomeDirectory() as NSString).appendingPathComponent("Applications/Gemini.app"),
        ]
        for path in candidatePaths where FileManager.default.fileExists(atPath: path) {
            let url = URL(fileURLWithPath: path)
            NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
            return true
        }
        return false
    }
}
