import Foundation
import SwiftUI

/// Manages local Supervisor API keys (`~/.config/loop/supervisor.env`, mode 0600)
/// and live/metered usage snapshots for Antigravity CLI (`agy`), TypeSafe AI JEV, and OpenCode Go.
@MainActor
final class SupervisorStore: ObservableObject {
    struct QuotaWindow: Equatable, Sendable {
        let status: String
        let usedPercent: Double
        let resetsAt: String?

        var remainingPercent: Double {
            max(0, min(100, 100 - usedPercent))
        }
    }

    struct OpenCodeQuota: Equatable, Sendable {
        let rolling: QuotaWindow?
        let weekly: QuotaWindow?
        let monthly: QuotaWindow?
    }

    struct AgyQuotaBucket: Equatable, Identifiable, Sendable {
        let id: String
        let name: String
        let window: String
        let remainingPercent: Double
        let resetTime: String?
        let refreshHint: String?
    }

    struct AgyQuotaGroup: Equatable, Identifiable, Sendable {
        let id: String
        let name: String
        let description: String?
        let buckets: [AgyQuotaBucket]
    }

    struct AgyQuota: Equatable, Sendable {
        let sourceLabel: String
        let account: String?
        let groups: [AgyQuotaGroup]
        let fetchedAt: Date
    }

    struct JevLocalMeter: Equatable, Sendable {
        let calls: UInt64
        let inputTokens: UInt64
        let outputTokens: UInt64
        let lastModel: String?
        let lastCallAt: String?

        var totalTokens: UInt64 { inputTokens + outputTokens }
    }

    enum UsagePlan: String, CaseIterable, Identifiable, Equatable {
        case agy = "agy"
        case opencode = "opencode"
        case jev = "jev"

        var id: String { rawValue }

        var displayName: String {
            switch self {
            case .agy: return "Agy"
            case .opencode: return "OpenCode Go"
            case .jev: return "JEV"
            }
        }

        var detailName: String {
            switch self {
            case .agy: return "Antigravity CLI (agy)"
            case .opencode: return "OpenCode Go · DeepSeek"
            case .jev: return "TypeSafe AI JEV"
            }
        }
    }

    struct PlanUsageSummary: Equatable, Identifiable {
        let plan: UsagePlan
        let configured: Bool
        let online: Bool?
        let remainingPercent: Double?
        let valueLabel: String
        let detailLine: String?

        var id: UsagePlan { plan }
    }

    enum AgyFetchOutcome: Sendable {
        case success(AgyQuota)
        case notSignedIn(sourceLabel: String)
        case notInstalled
        case failed(String)
    }

    static let defaultJevBudget: UInt64 = 10_000_000
    static let featuredUsagePlanDefaultsKey = "loop.supervisor.featuredUsagePlan"
    static let agyAutoRefreshInterval: TimeInterval = 300

    /// Optional closure supplying the active primary node's SSH alias (e.g. `p620`)
    /// so clients without a locally signed-in `agy` CLI can still query `agy usage`
    /// non-invasively over the existing SSH host channel.
    var fallbackSSHHostProvider: (() -> String?)?

    @Published private(set) var hasJevKey = false
    @Published private(set) var hasOpenCodeKey = false
    @Published private(set) var jevKeyMask: String?
    @Published private(set) var opencodeKeyMask: String?
    @Published private(set) var jevModel = "jev-latest"
    @Published private(set) var opencodeModel = "deepseek-v4.1-flash"
    @Published private(set) var jevMonthlyBudget: UInt64 = SupervisorStore.defaultJevBudget

    @Published var featuredUsagePlan: UsagePlan {
        didSet {
            guard isInitialized else { return }
            hasExplicitFeaturedPlan = true
            userDefaults.set(featuredUsagePlan.rawValue, forKey: Self.featuredUsagePlanDefaultsKey)
        }
    }

    @Published private(set) var agyQuota: AgyQuota?
    @Published private(set) var agyOnline: Bool?
    @Published private(set) var agyStatusMessage: String?
    @Published private(set) var agyConfigured = false

    @Published private(set) var opencodeQuota: OpenCodeQuota?
    @Published private(set) var opencodeOnline: Bool?
    @Published private(set) var jevOnline: Bool?
    @Published private(set) var jevMeter = JevLocalMeter(
        calls: 0, inputTokens: 0, outputTokens: 0, lastModel: nil, lastCallAt: nil
    )
    @Published private(set) var isRefreshing = false
    @Published private(set) var lastRefreshedAt: Date?

    private let userDefaults: UserDefaults
    private var isInitialized = false
    private var hasExplicitFeaturedPlan = false
    private var jevRawKey: String?
    private var opencodeRawKey: String?
    private var extraVars: [String: String] = [:]
    private var refreshTask: Task<Void, Never>?
    private var lastAgyFetchAt: Date?

    init(userDefaults: UserDefaults = .standard) {
        self.userDefaults = userDefaults
        if let raw = userDefaults.string(forKey: Self.featuredUsagePlanDefaultsKey),
           let saved = UsagePlan(rawValue: raw) {
            self.featuredUsagePlan = saved
            self.hasExplicitFeaturedPlan = true
        } else {
            self.featuredUsagePlan = .opencode
            self.hasExplicitFeaturedPlan = false
        }
        self.isInitialized = true
    }

    var envFilePath: String {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/loop/supervisor.env")
            .path
    }

    var ledgerFilePath: String {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".local/share/loop/supervisor-usage.json")
            .path
    }

    var jevUsedPercent: Double {
        let budget = max(1, Double(jevMonthlyBudget))
        return max(0, min(100, (Double(jevMeter.totalTokens) / budget) * 100.0))
    }

    var jevRemainingPercent: Double {
        max(0, min(100, 100.0 - jevUsedPercent))
    }

    var opencodeMonthlyUsedPercent: Double? {
        opencodeQuota?.monthly?.usedPercent
    }

    var opencodeMonthlyRemainingPercent: Double? {
        opencodeQuota?.monthly?.remainingPercent
    }

    var agyHeadlineRemainingPercent: Double? {
        guard let quota = agyQuota else { return nil }
        if let gemini = quota.groups.first(where: { $0.name.lowercased().contains("gemini") }) {
            let values = gemini.buckets.map(\.remainingPercent)
            if let minVal = values.min() { return minVal }
        }
        return quota.groups.flatMap(\.buckets).map(\.remainingPercent).min()
    }

    var resolvedFeaturedUsagePlan: UsagePlan {
        if isConfigured(featuredUsagePlan) {
            return featuredUsagePlan
        }
        if !hasExplicitFeaturedPlan {
            if let configured = UsagePlan.allCases.first(where: { isConfigured($0) }) {
                return configured
            }
        }
        return featuredUsagePlan
    }

    var featuredUsageSummary: PlanUsageSummary {
        usageSummary(for: resolvedFeaturedUsagePlan)
    }

    var allUsageSummaries: [PlanUsageSummary] {
        UsagePlan.allCases.map { usageSummary(for: $0) }
    }

    func isConfigured(_ plan: UsagePlan) -> Bool {
        switch plan {
        case .agy: return agyConfigured
        case .opencode: return hasOpenCodeKey
        case .jev: return hasJevKey
        }
    }

    func usageSummary(for plan: UsagePlan) -> PlanUsageSummary {
        switch plan {
        case .agy:
            let label: String
            if let rem = agyHeadlineRemainingPercent {
                label = "\(Int(rem.rounded()))%"
            } else if agyOnline == false {
                label = agyStatusMessage ?? "未登录"
            } else {
                label = agyConfigured ? "…" : "未登录"
            }

            let detail: String?
            if let quota = agyQuota {
                var parts: [String] = []
                if let gemini = quota.groups.first(where: { $0.name.lowercased().contains("gemini") }) {
                    let h5 = gemini.buckets.first(where: { $0.window == "5h" })
                    let wk = gemini.buckets.first(where: { $0.window == "weekly" })
                    var gParts: [String] = []
                    if let h5 { gParts.append("5h \(Int(h5.remainingPercent.rounded()))%") }
                    if let wk { gParts.append("周 \(Int(wk.remainingPercent.rounded()))%") }
                    if !gParts.isEmpty {
                        parts.append("Gemini " + gParts.joined(separator: " · "))
                    }
                }
                if let claude = quota.groups.first(where: {
                    let n = $0.name.lowercased()
                    return n.contains("claude") || n.contains("gpt")
                }) {
                    if let wk = claude.buckets.first(where: { $0.window == "weekly" }) {
                        parts.append("Claude 周 \(Int(wk.remainingPercent.rounded()))%")
                    } else if let h5 = claude.buckets.first(where: { $0.window == "5h" }) {
                        parts.append("Claude 5h \(Int(h5.remainingPercent.rounded()))%")
                    }
                }
                detail = parts.isEmpty ? quota.sourceLabel : parts.joined(separator: " · ")
            } else {
                detail = agyStatusMessage ?? "正在通过 agy CLI 查询用量…"
            }

            return PlanUsageSummary(
                plan: .agy,
                configured: agyConfigured,
                online: agyOnline,
                remainingPercent: agyHeadlineRemainingPercent,
                valueLabel: label,
                detailLine: detail
            )

        case .opencode:
            let label: String
            if !hasOpenCodeKey {
                label = "未配置"
            } else if let rem = opencodeMonthlyRemainingPercent {
                label = "\(Int(rem.rounded()))%"
            } else {
                label = opencodeOnline == false ? "离线" : "…"
            }

            let detail: String?
            if !hasOpenCodeKey {
                detail = "未配置 API Key"
            } else if let q = opencodeQuota {
                var parts: [String] = []
                if let r = q.rolling { parts.append("5h \(Int(r.remainingPercent.rounded()))%") }
                if let w = q.weekly { parts.append("周 \(Int(w.remainingPercent.rounded()))%") }
                if let m = q.monthly { parts.append("月 \(Int(m.remainingPercent.rounded()))%") }
                detail = parts.isEmpty ? nil : parts.joined(separator: " · ")
            } else {
                detail = opencodeOnline == false ? "鉴权失败或网络不可达" : "正在获取用量…"
            }

            return PlanUsageSummary(
                plan: .opencode,
                configured: hasOpenCodeKey,
                online: opencodeOnline,
                remainingPercent: hasOpenCodeKey ? opencodeMonthlyRemainingPercent : nil,
                valueLabel: label,
                detailLine: detail
            )

        case .jev:
            let label = hasJevKey ? "\(Int(jevRemainingPercent.rounded()))%" : "未配置"
            let detail: String
            if hasJevKey {
                let used = Self.formatTokenCount(jevMeter.totalTokens)
                let budget = Self.formatTokenCount(jevMonthlyBudget)
                detail = "本月已用 \(used) / \(budget) · \(jevMeter.calls) 次决策"
            } else {
                detail = "未配置 API Key"
            }
            return PlanUsageSummary(
                plan: .jev,
                configured: hasJevKey,
                online: jevOnline,
                remainingPercent: hasJevKey ? jevRemainingPercent : nil,
                valueLabel: label,
                detailLine: detail
            )
        }
    }

    func start() {
        loadFromDisk()
        guard refreshTask == nil else { return }
        refreshTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refreshUsage(forceAgy: false)
                try? await Task.sleep(nanoseconds: 60_000_000_000)
            }
        }
    }

    deinit {
        refreshTask?.cancel()
    }

    // MARK: - Key CRUD (`~/.config/loop/supervisor.env`, chmod 0600)

    func loadFromDisk() {
        let url = URL(fileURLWithPath: envFilePath)
        var vars: [String: String] = [:]
        if let raw = try? String(contentsOf: url, encoding: .utf8) {
            for line in raw.components(separatedBy: .newlines) {
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty, !trimmed.hasPrefix("#"),
                      let eq = trimmed.firstIndex(of: "=") else { continue }
                let key = String(trimmed[..<eq]).trimmingCharacters(in: .whitespaces)
                var val = String(trimmed[trimmed.index(after: eq)...])
                    .trimmingCharacters(in: .whitespaces)
                if (val.hasPrefix("\"") && val.hasSuffix("\""))
                    || (val.hasPrefix("'") && val.hasSuffix("'"))
                {
                    val = String(val.dropFirst().dropLast())
                }
                if !key.isEmpty && !val.isEmpty {
                    vars[key] = val
                }
            }
        }

        jevRawKey = vars.removeValue(forKey: "TYPESAFE_API_KEY")
        opencodeRawKey = vars.removeValue(forKey: "OPENCODE_GO_API_KEY")
        jevModel = vars.removeValue(forKey: "LOOP_JEV_MODEL") ?? "jev-latest"
        opencodeModel = vars.removeValue(forKey: "LOOP_OPENCODE_MODEL") ?? "deepseek-v4.1-flash"
        if let budgetStr = vars.removeValue(forKey: "LOOP_JEV_MONTHLY_BUDGET"),
           let parsed = UInt64(budgetStr), parsed > 0
        {
            jevMonthlyBudget = parsed
        } else {
            jevMonthlyBudget = Self.defaultJevBudget
        }
        extraVars = vars

        hasJevKey = jevRawKey != nil
        hasOpenCodeKey = opencodeRawKey != nil
        jevKeyMask = jevRawKey.map(Self.maskSecret)
        opencodeKeyMask = opencodeRawKey.map(Self.maskSecret)

        loadLocalLedger()
    }

    func saveJevKey(_ key: String) throws {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        jevRawKey = trimmed
        try persistEnvFile()
        loadFromDisk()
        Task { await refreshUsage(forceAgy: false) }
    }

    func deleteJevKey() throws {
        jevRawKey = nil
        jevOnline = nil
        try persistEnvFile()
        loadFromDisk()
    }

    func saveOpenCodeKey(_ key: String) throws {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        opencodeRawKey = trimmed
        try persistEnvFile()
        loadFromDisk()
        Task { await refreshUsage(forceAgy: false) }
    }

    func deleteOpenCodeKey() throws {
        opencodeRawKey = nil
        opencodeOnline = nil
        opencodeQuota = nil
        try persistEnvFile()
        loadFromDisk()
    }

    func saveJevMonthlyBudget(_ tokens: UInt64) throws {
        jevMonthlyBudget = max(100_000, tokens)
        try persistEnvFile()
        loadFromDisk()
    }

    private func persistEnvFile() throws {
        let url = URL(fileURLWithPath: envFilePath)
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)

        var lines: [String] = []
        if let jevRawKey, !jevRawKey.isEmpty {
            lines.append("TYPESAFE_API_KEY=\(jevRawKey)")
        }
        if let opencodeRawKey, !opencodeRawKey.isEmpty {
            lines.append("OPENCODE_GO_API_KEY=\(opencodeRawKey)")
        }
        if jevModel != "jev-latest" {
            lines.append("LOOP_JEV_MODEL=\(jevModel)")
        }
        if opencodeModel != "deepseek-v4.1-flash" {
            lines.append("LOOP_OPENCODE_MODEL=\(opencodeModel)")
        }
        if jevMonthlyBudget != Self.defaultJevBudget {
            lines.append("LOOP_JEV_MONTHLY_BUDGET=\(jevMonthlyBudget)")
        }
        for key in extraVars.keys.sorted() {
            if let val = extraVars[key] {
                lines.append("\(key)=\(val)")
            }
        }

        let content = lines.joined(separator: "\n") + (lines.isEmpty ? "" : "\n")
        let tmp = url.appendingPathExtension("tmp")
        try content.write(to: tmp, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tmp.path)
        _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    // MARK: - Live Usage & Health

    func refreshUsage(forceAgy: Bool = false) async {
        loadFromDisk()
        isRefreshing = true
        defer {
            isRefreshing = false
            lastRefreshedAt = Date()
        }

        let shouldRefreshAgy: Bool = {
            if forceAgy { return true }
            guard let last = lastAgyFetchAt else { return true }
            return Date().timeIntervalSince(last) >= Self.agyAutoRefreshInterval
        }()
        let fallbackHost = fallbackSSHHostProvider?()

        async let ocTask = fetchOpenCodeUsage(apiKey: opencodeRawKey)
        async let jevTask = checkJevHealth(apiKey: jevRawKey)
        async let agyTask: AgyFetchOutcome? = shouldRefreshAgy
            ? await Self.runAgyUsageCommand(fallbackSSHHost: fallbackHost)
            : nil

        let (ocResult, jevOk, agyOutcome) = await (ocTask, jevTask, agyTask)
        if let ocResult {
            opencodeOnline = true
            opencodeQuota = ocResult
        } else if hasOpenCodeKey {
            opencodeOnline = false
        } else {
            opencodeOnline = nil
            opencodeQuota = nil
        }

        jevOnline = jevOk
        if let agyOutcome {
            lastAgyFetchAt = Date()
            applyAgyOutcome(agyOutcome)
        }
        loadLocalLedger()
    }

    func applyAgyOutcome(_ outcome: AgyFetchOutcome) {
        switch outcome {
        case .success(let quota):
            agyQuota = quota
            agyOnline = true
            agyConfigured = true
            agyStatusMessage = nil
        case .notSignedIn(let sourceLabel):
            agyOnline = false
            if agyQuota == nil { agyConfigured = false }
            agyStatusMessage = "\(sourceLabel) 未登录"
        case .notInstalled:
            agyOnline = false
            if agyQuota == nil { agyConfigured = false }
            agyStatusMessage = "未检测到 agy CLI"
        case .failed(let message):
            agyOnline = false
            agyStatusMessage = message
        }
    }

    func testJevConnection() async -> Result<String, Error> {
        guard let key = jevRawKey else {
            return .failure(NSError(domain: "Supervisor", code: 1, userInfo: [NSLocalizedDescriptionKey: "未配置 JEV API Key"]))
        }
        let ok = await checkJevHealth(apiKey: key) ?? false
        jevOnline = ok
        if ok {
            return .success("JEV 连通正常 (jev-latest)")
        }
        return .failure(NSError(domain: "Supervisor", code: 2, userInfo: [NSLocalizedDescriptionKey: "JEV 鉴权失败或网络不可达"]))
    }

    func testOpenCodeConnection() async -> Result<String, Error> {
        guard let key = opencodeRawKey else {
            return .failure(NSError(domain: "Supervisor", code: 1, userInfo: [NSLocalizedDescriptionKey: "未配置 OpenCode Go API Key"]))
        }
        if let quota = await fetchOpenCodeUsage(apiKey: key) {
            opencodeOnline = true
            opencodeQuota = quota
            let rem = Int((quota.monthly?.remainingPercent ?? 0).rounded())
            return .success("OpenCode Go 正常 · 本月剩余 \(rem)%")
        }
        opencodeOnline = false
        return .failure(NSError(domain: "Supervisor", code: 2, userInfo: [NSLocalizedDescriptionKey: "OpenCode Go 鉴权失败或网络不可达"]))
    }

    // MARK: - Non-invasive Antigravity CLI (`agy usage` / `/usage`) Query

    nonisolated static func runAgyUsageCommand(fallbackSSHHost: String?) async -> AgyFetchOutcome {
        await Task.detached(priority: .utility) {
            let localScript = """
            export PATH="$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:$PATH"
            command -v agy >/dev/null 2>&1 || exit 127
            agy usage --json < /dev/null
            """
            let localResult = runStreamingUntilAgyJSON(
                executable: "/bin/sh",
                arguments: ["-lc", localScript],
                sourceLabel: "本机 agy",
                timeoutSeconds: 10
            )
            if let quota = localResult.quota {
                return .success(quota)
            }

            let localCombined = (localResult.stdout + "\n" + localResult.stderr).lowercased()
            let localMissing = localResult.exitStatus == 127
            var localNotSignedIn = localCombined.contains("not signed in") || localCombined.contains("select login method")

            // Fallback for older local `agy` builds (e.g. 1.5.21) that support interactive `/usage`
            // but predate the `agy usage` subcommand.
            if !localMissing && !localNotSignedIn && localCombined.contains("unexpected argument \"usage\"") {
                let ptyOutcome = runLocalAgyPTYUsage(timeoutSeconds: 12)
                switch ptyOutcome {
                case .success(let quota):
                    return .success(quota)
                case .notSignedIn:
                    localNotSignedIn = true
                default:
                    break
                }
            }

            // If local `agy` is missing or not signed in (e.g. lightweight office Air),
            // query `agy usage --json` non-invasively on the active node over SSH.
            if let host = fallbackSSHHost?.trimmingCharacters(in: .whitespacesAndNewlines),
               !host.isEmpty,
               host.lowercased() != "local" {
                let remoteCmd = """
                export PATH="$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:$PATH"
                command -v agy >/dev/null 2>&1 || exit 127
                agy usage --json < /dev/null
                """
                let remoteResult = runStreamingUntilAgyJSON(
                    executable: "/usr/bin/ssh",
                    arguments: [
                        "-o", "BatchMode=yes",
                        "-o", "ConnectTimeout=5",
                        "-o", "ControlMaster=auto",
                        "-o", "ControlPath=~/.ssh/cm-loop-%C",
                        "-o", "ControlPersist=120",
                        "-T", host,
                        remoteCmd,
                    ],
                    sourceLabel: "\(host) · agy",
                    timeoutSeconds: 10
                )
                if let quota = remoteResult.quota {
                    return .success(quota)
                }
            }

            if localNotSignedIn {
                return .notSignedIn(sourceLabel: "本机 agy")
            }
            if localMissing {
                return .notInstalled
            }
            return .failed("agy 用量查询超时或失败")
        }.value
    }

    /// Runs `agy usage --json` and terminates the child as soon as a complete JSON quota payload
    /// is observed on stdout (preventing hangs when `agy` keeps background sockets open on exit).
    private nonisolated static func runStreamingUntilAgyJSON(
        executable: String,
        arguments: [String],
        sourceLabel: String,
        timeoutSeconds: TimeInterval
    ) -> (quota: AgyQuota?, stdout: String, stderr: String, exitStatus: Int32) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = arguments
        proc.standardInput = FileHandle.nullDevice
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        let lock = NSLock()
        var outData = Data()
        var errData = Data()
        var parsedQuota: AgyQuota?
        let done = DispatchSemaphore(value: 0)
        var didSignal = false

        func signalOnce() {
            lock.lock()
            let shouldSignal = !didSignal
            didSignal = true
            lock.unlock()
            if shouldSignal { done.signal() }
        }

        outPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            lock.lock()
            outData.append(chunk)
            let snapshot = String(data: outData, encoding: .utf8) ?? ""
            lock.unlock()

            if let quota = parseAgyUsageJSON(snapshot, sourceLabel: sourceLabel) {
                lock.lock()
                parsedQuota = quota
                lock.unlock()
                handle.readabilityHandler = nil
                if proc.isRunning { proc.terminate() }
                signalOnce()
            }
        }

        errPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            lock.lock()
            errData.append(chunk)
            lock.unlock()
        }

        proc.terminationHandler = { _ in
            signalOnce()
        }

        do {
            try proc.run()
        } catch {
            outPipe.fileHandleForReading.readabilityHandler = nil
            errPipe.fileHandleForReading.readabilityHandler = nil
            return (nil, "", error.localizedDescription, -1)
        }

        _ = done.wait(timeout: .now() + timeoutSeconds)
        outPipe.fileHandleForReading.readabilityHandler = nil
        errPipe.fileHandleForReading.readabilityHandler = nil

        if proc.isRunning {
            proc.terminate()
            usleep(120_000)
            if proc.isRunning {
                kill(proc.processIdentifier, SIGKILL)
            }
        }

        let remainingOut = outPipe.fileHandleForReading.availableData
        let remainingErr = errPipe.fileHandleForReading.availableData
        lock.lock()
        if !remainingOut.isEmpty { outData.append(remainingOut) }
        if !remainingErr.isEmpty { errData.append(remainingErr) }
        let finalOut = String(data: outData, encoding: .utf8) ?? ""
        let finalErr = String(data: errData, encoding: .utf8) ?? ""
        let finalQuota = parsedQuota ?? parseAgyUsageJSON(finalOut, sourceLabel: sourceLabel)
        lock.unlock()

        let exitCode: Int32 = proc.isRunning ? -1 : proc.terminationStatus
        return (finalQuota, finalOut, finalErr, exitCode)
    }

    /// Invokes local `agy` in a pseudo-terminal and types `/usage` (same as a user querying
    /// quota interactively), exiting immediately once the quota panel renders or if not signed in.
    private nonisolated static func runLocalAgyPTYUsage(timeoutSeconds: TimeInterval) -> AgyFetchOutcome {
        let pyScript = #"""
        import os, pty, select, subprocess, sys, time

        master, slave = pty.openpty()
        env = os.environ.copy()
        env["PATH"] = os.path.expanduser("~/.local/bin") + ":/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:" + env.get("PATH", "")
        env["TERM"] = "xterm-256color"
        env["COLUMNS"] = "120"
        env["LINES"] = "40"

        try:
            proc = subprocess.Popen(
                ["agy"],
                stdin=slave,
                stdout=slave,
                stderr=slave,
                env=env,
                close_fds=True,
            )
        except Exception as e:
            os.close(slave)
            os.close(master)
            sys.stderr.write(str(e))
            sys.exit(127)
        os.close(slave)

        buf = bytearray()
        def read_until(max_secs, markers):
            end = time.time() + max_secs
            while time.time() < end:
                r, _, _ = select.select([master], [], [], 0.1)
                if r:
                    try:
                        chunk = os.read(master, 4096)
                        if not chunk:
                            break
                        buf.extend(chunk)
                        for m in markers:
                            if m in buf:
                                return m
                    except OSError:
                        break
            return None

        hit = read_until(4.0, [b"? for shortcuts", b"Select login method", b"currently not signed in"])
        if hit in (b"Select login method", b"currently not signed in"):
            proc.terminate()
            try:
                proc.wait(timeout=1)
            except Exception:
                proc.kill()
            os.close(master)
            sys.stdout.write("AGY_NOT_SIGNED_IN\n")
            sys.exit(2)

        os.write(master, b"/usage\r")
        read_until(6.0, [b"CLAUDE AND GPT MODELS"])
        time.sleep(0.4)
        read_until(0.5, [])
        os.write(master, b"\x1b")
        time.sleep(0.15)
        os.write(master, b"/exit\r")
        read_until(0.8, [])
        proc.terminate()
        try:
            proc.wait(timeout=1)
        except Exception:
            proc.kill()
        os.close(master)
        sys.stdout.write(buf.decode("utf-8", errors="replace"))
        """#

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        proc.arguments = ["-c", pyScript]
        proc.standardInput = FileHandle.nullDevice
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        let done = DispatchSemaphore(value: 0)
        proc.terminationHandler = { _ in done.signal() }
        do {
            try proc.run()
        } catch {
            return .failed(error.localizedDescription)
        }

        _ = done.wait(timeout: .now() + timeoutSeconds)
        if proc.isRunning {
            proc.terminate()
            usleep(120_000)
            if proc.isRunning { kill(proc.processIdentifier, SIGKILL) }
        }

        let stdout = String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        if stdout.contains("AGY_NOT_SIGNED_IN") || stdout.contains("Select login method") {
            return .notSignedIn(sourceLabel: "本机 agy")
        }
        if let quota = parseAgyUsagePTY(stdout, sourceLabel: "本机 agy") {
            return .success(quota)
        }
        return .failed("无法解析本机 agy /usage 输出")
    }

    nonisolated static func parseAgyUsageJSON(_ raw: String, sourceLabel: String) -> AgyQuota? {
        for line in raw.components(separatedBy: .newlines).reversed() {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix("{"), trimmed.hasSuffix("}"),
                  let data = trimmed.data(using: .utf8),
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let command = root["command"] as? [String: Any],
                  (command["name"] as? String) == "usage",
                  let payload = command["data"] as? [String: Any],
                  let rawGroups = payload["groups"] as? [[String: Any]]
            else { continue }

            let now = Date()
            var groups: [AgyQuotaGroup] = []
            for (gIdx, g) in rawGroups.enumerated() {
                guard let name = g["name"] as? String,
                      let rawBuckets = g["buckets"] as? [[String: Any]] else { continue }
                let desc = g["description"] as? String
                var buckets: [AgyQuotaBucket] = []
                for (bIdx, b) in rawBuckets.enumerated() {
                    guard let fraction = (b["remaining_fraction"] as? NSNumber)?.doubleValue else { continue }
                    let bid = (b["id"] as? String) ?? "bucket-\(gIdx)-\(bIdx)"
                    let bName = (b["name"] as? String) ?? bid
                    let window = (b["window"] as? String) ?? (bName.lowercased().contains("week") ? "weekly" : "5h")
                    let resetTime = b["reset_time"] as? String
                    let refreshHint = formatResetCountdown(iso8601: resetTime, now: now)
                    buckets.append(AgyQuotaBucket(
                        id: bid,
                        name: bName,
                        window: window,
                        remainingPercent: max(0, min(100, fraction * 100.0)),
                        resetTime: resetTime,
                        refreshHint: refreshHint
                    ))
                }
                if !buckets.isEmpty {
                    groups.append(AgyQuotaGroup(
                        id: name.lowercased().replacingOccurrences(of: " ", with: "-"),
                        name: name,
                        description: desc,
                        buckets: buckets
                    ))
                }
            }
            if !groups.isEmpty {
                return AgyQuota(
                    sourceLabel: sourceLabel,
                    account: nil,
                    groups: groups,
                    fetchedAt: now
                )
            }
        }
        return nil
    }

    nonisolated static func parseAgyUsagePTY(_ raw: String, sourceLabel: String) -> AgyQuota? {
        guard !raw.isEmpty else { return nil }
        // Strip ANSI CSI and OSC escape sequences
        var clean = raw
        if let csi = try? NSRegularExpression(pattern: #"\x1B\[[0-9;?]*[A-Za-z]"#) {
            clean = csi.stringByReplacingMatches(in: clean, range: NSRange(clean.startIndex..., in: clean), withTemplate: "")
        }
        if let osc = try? NSRegularExpression(pattern: #"\x1B\][^\x07\x1B]*(?:\x07|\x1B\\)"#) {
            clean = osc.stringByReplacingMatches(in: clean, range: NSRange(clean.startIndex..., in: clean), withTemplate: "")
        }

        var account: String?
        if let accRegex = try? NSRegularExpression(pattern: #"Account:\s*([^\s\r\n]+)"#),
           let match = accRegex.firstMatch(in: clean, range: NSRange(clean.startIndex..., in: clean)),
           let range = Range(match.range(at: 1), in: clean) {
            account = String(clean[range])
        }

        func extractBuckets(in sectionText: String, prefix: String) -> [AgyQuotaBucket] {
            var buckets: [AgyQuotaBucket] = []
            let specs: [(label: String, window: String, id: String, display: String)] = [
                ("Weekly Limit Remaining", "weekly", "\(prefix)-weekly", "Weekly Limit Remaining"),
                ("Five Hour Limit Remaining", "5h", "\(prefix)-5h", "Five Hour Limit Remaining"),
            ]
            for spec in specs {
                let pattern = NSRegularExpression.escapedPattern(for: spec.label)
                    + #"[\s\S]{0,180}?(\d+(?:\.\d+)?)%(?:[\s\S]{0,80}?Refreshes in\s+([^\r\n]+))?"#
                guard let regex = try? NSRegularExpression(pattern: pattern),
                      let match = regex.firstMatch(in: sectionText, range: NSRange(sectionText.startIndex..., in: sectionText)),
                      let pctRange = Range(match.range(at: 1), in: sectionText),
                      let pct = Double(sectionText[pctRange])
                else { continue }
                var hint: String?
                if match.range(at: 2).location != NSNotFound,
                   let hintRange = Range(match.range(at: 2), in: sectionText) {
                    hint = String(sectionText[hintRange]).trimmingCharacters(in: .whitespacesAndNewlines)
                }
                buckets.append(AgyQuotaBucket(
                    id: spec.id,
                    name: spec.display,
                    window: spec.window,
                    remainingPercent: max(0, min(100, pct)),
                    resetTime: nil,
                    refreshHint: hint
                ))
            }
            return buckets
        }

        let geminiRange = clean.range(of: "GEMINI MODELS")
        let claudeRange = clean.range(of: "CLAUDE AND GPT MODELS")
        var groups: [AgyQuotaGroup] = []

        if let gStart = geminiRange?.lowerBound {
            let gEnd = claudeRange?.lowerBound ?? clean.endIndex
            if gStart < gEnd {
                let slice = String(clean[gStart..<gEnd])
                let buckets = extractBuckets(in: slice, prefix: "gemini")
                if !buckets.isEmpty {
                    groups.append(AgyQuotaGroup(
                        id: "gemini-models",
                        name: "Gemini Models",
                        description: nil,
                        buckets: buckets
                    ))
                }
            }
        }
        if let cStart = claudeRange?.lowerBound {
            let slice = String(clean[cStart..<clean.endIndex])
            let buckets = extractBuckets(in: slice, prefix: "3p")
            if !buckets.isEmpty {
                groups.append(AgyQuotaGroup(
                    id: "claude-and-gpt-models",
                    name: "Claude and GPT models",
                    description: nil,
                    buckets: buckets
                ))
            }
        }

        guard !groups.isEmpty else { return nil }
        return AgyQuota(
            sourceLabel: sourceLabel,
            account: account,
            groups: groups,
            fetchedAt: Date()
        )
    }

    nonisolated static func formatResetCountdown(iso8601: String?, now: Date = Date()) -> String? {
        guard let iso8601, !iso8601.isEmpty else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        var date = formatter.date(from: iso8601)
        if date == nil {
            formatter.formatOptions = [.withInternetDateTime]
            date = formatter.date(from: iso8601)
        }
        guard let target = date else { return nil }
        let remaining = Int(target.timeIntervalSince(now))
        guard remaining > 60 else { return "即将刷新" }
        let days = remaining / 86_400
        let hours = (remaining % 86_400) / 3_600
        let minutes = (remaining % 3_600) / 60
        if days > 0 {
            return "\(days)d \(hours)h"
        }
        if hours > 0 {
            return "\(hours)h \(minutes)m"
        }
        return "\(minutes)m"
    }

    private func loadLocalLedger() {
        let url = URL(fileURLWithPath: ledgerFilePath)
        guard let data = try? Data(contentsOf: url),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let jevMap = json["jev"] as? [String: Any]
        else {
            jevMeter = JevLocalMeter(calls: 0, inputTokens: 0, outputTokens: 0, lastModel: nil, lastCallAt: nil)
            return
        }
        let monthKey = Self.currentMonthKey()
        guard let entry = jevMap[monthKey] as? [String: Any] else {
            jevMeter = JevLocalMeter(calls: 0, inputTokens: 0, outputTokens: 0, lastModel: nil, lastCallAt: nil)
            return
        }
        jevMeter = JevLocalMeter(
            calls: (entry["calls"] as? NSNumber)?.uint64Value ?? 0,
            inputTokens: (entry["input_tokens"] as? NSNumber)?.uint64Value ?? 0,
            outputTokens: (entry["output_tokens"] as? NSNumber)?.uint64Value ?? 0,
            lastModel: entry["last_model"] as? String,
            lastCallAt: entry["last_call_at"] as? String
        )
    }

    private func fetchOpenCodeUsage(apiKey: String?) async -> OpenCodeQuota? {
        guard let apiKey, !apiKey.isEmpty,
              let url = URL(string: "https://opencode.ai/zen/go/v1/usage")
        else { return nil }

        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.timeoutInterval = 8
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        req.setValue("loop-supervisor/0.1", forHTTPHeaderField: "User-Agent")

        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let usage = root["usage"] as? [String: Any]
        else { return nil }

        return OpenCodeQuota(
            rolling: Self.parseWindow(usage["rolling"]),
            weekly: Self.parseWindow(usage["weekly"]),
            monthly: Self.parseWindow(usage["monthly"])
        )
    }

    private func checkJevHealth(apiKey: String?) async -> Bool? {
        guard let apiKey, !apiKey.isEmpty else { return nil }
        guard let url = URL(string: "https://api.typesafe.ai/v1/models") else { return false }

        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.timeoutInterval = 8
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")

        guard let (_, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse
        else { return false }
        return (200..<300).contains(http.statusCode)
    }

    private static func parseWindow(_ raw: Any?) -> QuotaWindow? {
        guard let dict = raw as? [String: Any] else { return nil }
        let status = dict["status"] as? String ?? "ok"
        let percent = (dict["percent"] as? NSNumber)?.doubleValue ?? 0
        let resetsAt = dict["resetsAt"] as? String
        return QuotaWindow(status: status, usedPercent: percent, resetsAt: resetsAt)
    }

    private static func currentMonthKey() -> String {
        let fmt = DateFormatter()
        fmt.calendar = Calendar(identifier: .gregorian)
        fmt.timeZone = TimeZone(secondsFromGMT: 0)
        fmt.dateFormat = "yyyy-MM"
        return fmt.string(from: Date())
    }

    static func maskSecret(_ secret: String) -> String {
        if secret.count <= 10 { return "••••••••" }
        return "\(secret.prefix(8))…\(secret.suffix(4))"
    }

    static func formatTokenCount(_ count: UInt64) -> String {
        if count >= 1_000_000 {
            return String(format: "%.1fM", Double(count) / 1_000_000.0)
        }
        if count >= 1_000 {
            return String(format: "%.1fK", Double(count) / 1_000.0)
        }
        return "\(count)"
    }
}
