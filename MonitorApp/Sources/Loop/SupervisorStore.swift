import Foundation
import SwiftUI

/// Manages local Supervisor API keys (`~/.config/loop/supervisor.env`, mode 0600)
/// and live/metered usage snapshots for TypeSafe AI JEV and OpenCode Go.
@MainActor
final class SupervisorStore: ObservableObject {
    struct QuotaWindow: Equatable {
        let status: String
        let usedPercent: Double
        let resetsAt: String?

        var remainingPercent: Double {
            max(0, min(100, 100 - usedPercent))
        }
    }

    struct OpenCodeQuota: Equatable {
        let rolling: QuotaWindow?
        let weekly: QuotaWindow?
        let monthly: QuotaWindow?
    }

    struct JevLocalMeter: Equatable {
        let calls: UInt64
        let inputTokens: UInt64
        let outputTokens: UInt64
        let lastModel: String?
        let lastCallAt: String?

        var totalTokens: UInt64 { inputTokens + outputTokens }
    }

    enum UsagePlan: String, CaseIterable, Identifiable, Equatable {
        case opencode = "opencode"
        case jev = "jev"

        var id: String { rawValue }

        var displayName: String {
            switch self {
            case .opencode: return "OpenCode Go"
            case .jev: return "JEV"
            }
        }

        var detailName: String {
            switch self {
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

    static let defaultJevBudget: UInt64 = 10_000_000
    static let featuredUsagePlanDefaultsKey = "loop.supervisor.featuredUsagePlan"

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
        case .opencode: return hasOpenCodeKey
        case .jev: return hasJevKey
        }
    }

    func usageSummary(for plan: UsagePlan) -> PlanUsageSummary {
        switch plan {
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
                await self?.refreshUsage()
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
        Task { await refreshUsage() }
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
        Task { await refreshUsage() }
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

    func refreshUsage() async {
        loadFromDisk()
        isRefreshing = true
        defer {
            isRefreshing = false
            lastRefreshedAt = Date()
        }

        async let ocTask = fetchOpenCodeUsage(apiKey: opencodeRawKey)
        async let jevTask = checkJevHealth(apiKey: jevRawKey)

        let (ocResult, jevOk) = await (ocTask, jevTask)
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
        loadLocalLedger()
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
