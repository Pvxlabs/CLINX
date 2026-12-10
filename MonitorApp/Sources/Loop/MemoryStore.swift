import Combine
import Foundation

extension Notification.Name {
    static let loopFocusMemorySearch = Notification.Name("loop.memory.focusSearch")
}

// MARK: - Memory Domain Models

enum MemoryBucket: String, CaseIterable, Identifiable, Codable, Hashable, Sendable {
    case decisions
    case research

    var id: String { rawValue }

    var title: String {
        switch self {
        case .decisions: return "Decisions"
        case .research: return "Research"
        }
    }
}

enum MemoryBucketFilter: String, CaseIterable, Identifiable, Hashable, Sendable {
    case all
    case decisions
    case research

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: return "All"
        case .decisions: return "Decisions"
        case .research: return "Research"
        }
    }

    var bucket: MemoryBucket? {
        switch self {
        case .all: return nil
        case .decisions: return .decisions
        case .research: return .research
        }
    }
}

enum MemoryScope: Equatable, Hashable, Identifiable, Sendable {
    case all
    case global
    case project(String)

    var id: String {
        switch self {
        case .all: return "scope::all"
        case .global: return "scope::global"
        case .project(let name): return "scope::project::\(name)"
        }
    }

    var title: String {
        switch self {
        case .all: return "All"
        case .global: return "Global"
        case .project(let name): return name
        }
    }

    var cliProjectArgument: String? {
        switch self {
        case .all, .global: return nil
        case .project(let name): return name
        }
    }
}

enum MemoryNodeFilter: String, CaseIterable, Identifiable, Hashable, Sendable {
    case all
    case p620
    case imac
    case air

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: return "All"
        case .p620: return "p620"
        case .imac: return "imac"
        case .air: return "air"
        }
    }
}

struct MemoryEntryItem: Identifiable, Equatable, Hashable, Sendable {
    let id: String
    let timestamp: String
    let updatedAt: String
    let host: String
    let project: String
    let bucket: MemoryBucket
    let taskRef: String?
    let text: String
    let deleted: Bool
    let isArchived: Bool
    let relativePath: String
    let localFilePath: String

    var effectiveUpdatedAt: String {
        let trimmed = updatedAt.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? timestamp : trimmed
    }

    var createdDate: Date? {
        TimestampParser.date(from: timestamp)
    }

    var effectiveDate: Date? {
        TimestampParser.date(from: effectiveUpdatedAt) ?? createdDate
    }

    var shortDay: String {
        if timestamp.count >= 10 {
            return String(timestamp.prefix(10))
        }
        return "unknown"
    }

    var scopeLabel: String {
        project == "global" ? "global" : project
    }

    func isWithin24Hours(now: Date = Date()) -> Bool {
        guard let date = effectiveDate else { return false }
        return now.timeIntervalSince(date) <= 86_400
    }
}

struct MemoryPromptPreview: Codable, Equatable, Sendable {
    let renderedText: String
    let usedChars: Int
    let maxChars: Int
    let activeCount: Int
    let maxActiveEntries: Int
    let truncatedCount: Int
    let includedIDs: [String]
    let truncatedIDs: [String]

    enum CodingKeys: String, CodingKey {
        case renderedText = "rendered_text"
        case usedChars = "used_chars"
        case maxChars = "max_chars"
        case activeCount = "active_count"
        case maxActiveEntries = "max_active_entries"
        case truncatedCount = "truncated_count"
        case includedIDs = "included_ids"
        case truncatedIDs = "truncated_ids"
    }
}

struct MemorySyncReport: Codable, Equatable, Sendable {
    let peer: String
    let filesMerged: Int
    let entriesTotal: Int
    let pushedToPeer: Bool

    enum CodingKeys: String, CodingKey {
        case peer
        case filesMerged = "files_merged"
        case entriesTotal = "entries_total"
        case pushedToPeer = "pushed_to_peer"
    }
}

enum InstructionMountState: Equatable, Sendable {
    case mounted
    case missingReference
    case fileMissing

    var label: String {
        switch self {
        case .mounted: return "已挂载"
        case .missingReference: return "未引用"
        case .fileMissing: return "文件缺失"
        }
    }
}

struct InstructionMountItem: Identifiable, Equatable, Sendable {
    var id: String { path }
    let filename: String
    let path: String
    let state: InstructionMountState
}

struct MeshNodeStatus: Identifiable, Equatable, Sendable {
    var id: String { node }
    let node: String
    let isLocal: Bool
    let isHub: Bool
    let entryCount: Int
    let lastActivityDate: Date?
}

// MARK: - Node Identity

enum MemoryNodeIdentity {
    static func normalizeHostLabel(_ raw: String) -> String? {
        let short = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .split(separator: ".")
            .first
            .map(String.init)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        guard !short.isEmpty, short != "localhost", short != "localhost6" else {
            return nil
        }
        if short.contains("p620") || short.contains("thinkstation") {
            return "p620"
        }
        if short.contains("imac") {
            return "imac"
        }
        if short.contains("macbook")
            || short.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).contains(where: { $0 == "air" || $0 == "mba" }) {
            return "air"
        }
        let cleaned = String(short.filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") })
        let trimmed = cleaned.trimmingCharacters(in: CharacterSet(charactersIn: "-_"))
        return trimmed.isEmpty ? nil : trimmed
    }

    static func detectLocalNodeLabel(
        envNodeName: String? = ProcessInfo.processInfo.environment["LOOP_NODE_NAME"],
        hostname: String? = Host.current().localizedName ?? ProcessInfo.processInfo.hostName
    ) -> String {
        if let envNodeName, let label = normalizeHostLabel(envNodeName) {
            return label
        }
        if let hostname, let label = normalizeHostLabel(hostname) {
            return label
        }
        return "imac"
    }
}

// MARK: - Markdown Codec & Disk Scanner

enum MemoryMarkdownCodec {
    static let defaultMaxPromptChars = 3200

    static func defaultMemoryRoot(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL {
        if let custom = environment["LOOP_MEMORY_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !custom.isEmpty {
            return URL(fileURLWithPath: custom, isDirectory: true)
        }
        if let xdg = environment["XDG_DATA_HOME"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !xdg.isEmpty {
            return URL(fileURLWithPath: xdg, isDirectory: true)
                .appendingPathComponent("loop/memory", isDirectory: true)
        }
        return homeDirectory
            .appendingPathComponent(".local/share/loop/memory", isDirectory: true)
    }

    static func isSafeRelativeMarkdownPath(_ rel: String) -> Bool {
        guard !rel.isEmpty,
              rel.hasSuffix(".md"),
              !rel.hasPrefix("/"),
              !rel.contains("\\"),
              !rel.contains(".."),
              !rel.contains("\0") else {
            return false
        }
        let parts = rel.split(separator: "/", omittingEmptySubsequences: false)
        guard !parts.isEmpty else { return false }
        return parts.allSatisfy { seg in
            !seg.isEmpty && seg != "." && seg != ".." && !seg.hasPrefix(".")
        }
    }

    static func inferProjectAndBucket(fromRelativePath rel: String) -> (project: String, bucket: MemoryBucket, isArchived: Bool) {
        let parts = rel.split(separator: "/").map(String.init)
        let isArchived = parts.contains("archive")
        let stem = parts.last.map { name -> String in
            name.hasSuffix(".md") ? String(name.dropLast(3)) : name
        }?.lowercased() ?? "decisions"
        let bucket: MemoryBucket = (stem == "research") ? .research : .decisions
        let project = (parts.count >= 3 && parts[0] == "projects") ? parts[1] : "global"
        return (project, bucket, isArchived)
    }

    static func parseMarkdownDocument(
        _ raw: String,
        project: String,
        bucket: MemoryBucket,
        isArchived: Bool,
        relativePath: String,
        localFilePath: String
    ) -> [MemoryEntryItem] {
        let lines = raw.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var entries: [MemoryEntryItem] = []
        var i = 0

        while i < lines.count {
            if let meta = parseMarkerLine(lines[i]) {
                var bodyLines: [String] = []
                i += 1
                while i < lines.count && parseMarkerLine(lines[i]) == nil {
                    let trimmed = lines[i].trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        bodyLines.append(trimmed)
                    }
                    i += 1
                }
                let rawBody = bodyLines.joined(separator: " ")
                let text = stripDisplayPrefix(rawBody)
                if !text.isEmpty || meta.deleted {
                    let resolvedBucket = meta.bucket.flatMap(MemoryBucket.init(rawValue:)) ?? bucket
                    let updatedAt = meta.updatedAt ?? meta.ts
                    entries.append(MemoryEntryItem(
                        id: meta.id,
                        timestamp: meta.ts,
                        updatedAt: updatedAt,
                        host: meta.host,
                        project: project,
                        bucket: resolvedBucket,
                        taskRef: meta.task,
                        text: text,
                        deleted: meta.deleted,
                        isArchived: isArchived,
                        relativePath: relativePath,
                        localFilePath: localFilePath
                    ))
                }
            } else {
                i += 1
            }
        }
        return entries
    }

    static func scanEntries(root: URL) -> [MemoryEntryItem] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: root.path) else { return [] }
        let resolvedRoot = root.resolvingSymlinksInPath()

        guard let enumerator = fm.enumerator(
            at: resolvedRoot,
            includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        var byKey: [String: MemoryEntryItem] = [:]
        for case let fileURL as URL in enumerator {
            let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey])
            guard values?.isRegularFile == true, fileURL.pathExtension.lowercased() == "md" else {
                continue
            }
            let filePath = fileURL.resolvingSymlinksInPath().path
            let rootPrefix = resolvedRoot.path.hasSuffix("/") ? resolvedRoot.path : resolvedRoot.path + "/"
            guard filePath.hasPrefix(rootPrefix) else { continue }
            let rel = String(filePath.dropFirst(rootPrefix.count)).replacingOccurrences(of: "\\", with: "/")
            guard isSafeRelativeMarkdownPath(rel),
                  let raw = try? String(contentsOf: fileURL, encoding: .utf8) else {
                continue
            }

            let info = inferProjectAndBucket(fromRelativePath: rel)
            let parsed = parseMarkdownDocument(
                raw,
                project: info.project,
                bucket: info.bucket,
                isArchived: info.isArchived,
                relativePath: rel,
                localFilePath: fileURL.path
            )
            for item in parsed {
                if let existing = byKey[item.id] {
                    if compareLWW(item, existing) == .orderedDescending {
                        byKey[item.id] = item
                    }
                } else {
                    byKey[item.id] = item
                }
            }
        }

        return byKey.values.sorted { lhs, rhs in
            let ld = lhs.effectiveDate ?? .distantPast
            let rd = rhs.effectiveDate ?? .distantPast
            if ld != rd { return ld > rd }
            if lhs.effectiveUpdatedAt != rhs.effectiveUpdatedAt {
                return lhs.effectiveUpdatedAt > rhs.effectiveUpdatedAt
            }
            return lhs.id < rhs.id
        }
    }

    static func collectLocalMarkdownMap(root: URL) -> [String: String] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: root.path) else { return [:] }
        let resolvedRoot = root.resolvingSymlinksInPath()
        let rootPrefix = resolvedRoot.path.hasSuffix("/") ? resolvedRoot.path : resolvedRoot.path + "/"
        guard let enumerator = fm.enumerator(
            at: resolvedRoot,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return [:]
        }

        var map: [String: String] = [:]
        for case let fileURL as URL in enumerator {
            let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey])
            guard values?.isRegularFile == true, fileURL.pathExtension.lowercased() == "md" else {
                continue
            }
            let filePath = fileURL.resolvingSymlinksInPath().path
            guard filePath.hasPrefix(rootPrefix) else { continue }
            let rel = String(filePath.dropFirst(rootPrefix.count)).replacingOccurrences(of: "\\", with: "/")
            guard isSafeRelativeMarkdownPath(rel),
                  let raw = try? String(contentsOf: fileURL, encoding: .utf8) else {
                continue
            }
            map[rel] = raw
        }
        return map
    }

    static func writeLocalMarkdownMap(_ map: [String: String], root: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        for (rel, content) in map {
            guard isSafeRelativeMarkdownPath(rel) else { continue }
            let dest = root.appendingPathComponent(rel, isDirectory: false)
            try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            let tmp = dest.deletingLastPathComponent()
                .appendingPathComponent(".\(dest.lastPathComponent).tmp.\(UUID().uuidString)")
            try content.write(to: tmp, atomically: false, encoding: .utf8)
            _ = try fm.replaceItemAt(dest, withItemAt: tmp)
        }
    }

    // MARK: - Private Parsing Helpers

    private struct MarkerMeta {
        let id: String
        let ts: String
        let updatedAt: String?
        let host: String
        let task: String?
        let bucket: String?
        let deleted: Bool
    }

    private static func parseMarkerLine(_ line: String) -> MarkerMeta? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("<!-- loop-mem:"),
              trimmed.hasSuffix("-->") else {
            return nil
        }
        let startIdx = trimmed.index(trimmed.startIndex, offsetBy: "<!-- loop-mem:".count)
        let endIdx = trimmed.index(trimmed.endIndex, offsetBy: -"-->".count)
        let inner = trimmed[startIdx..<endIdx].trimmingCharacters(in: .whitespacesAndNewlines)

        var id = ""
        var ts = ""
        var updatedAt: String? = nil
        var host = "local"
        var task: String? = nil
        var bucket: String? = nil
        var deleted = false

        for part in inner.split(whereSeparator: \.isWhitespace) {
            guard let eqIdx = part.firstIndex(of: "=") else { continue }
            let key = String(part[..<eqIdx])
            let val = String(part[part.index(after: eqIdx)...])
            switch key {
            case "id":
                id = val
            case "ts":
                ts = val
            case "updated_at":
                if !val.isEmpty && val != "-" { updatedAt = val }
            case "host":
                if !val.isEmpty { host = val }
            case "task":
                if !val.isEmpty && val != "-" { task = val }
            case "bucket":
                if !val.isEmpty && val != "-" { bucket = val }
            case "deleted":
                deleted = (val == "1" || val == "true" || val == "yes")
            default:
                break
            }
        }
        guard !id.isEmpty else { return nil }
        if ts.isEmpty, let updatedAt { ts = updatedAt }
        return MarkerMeta(id: id, ts: ts, updatedAt: updatedAt, host: host, task: task, bucket: bucket, deleted: deleted)
    }

    private static func stripDisplayPrefix(_ line: String) -> String {
        var s = line.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasPrefix("-") {
            s.removeFirst()
            s = s.trimmingCharacters(in: .whitespaces)
        }
        if s.hasPrefix("**["), let range = s.range(of: "]**") {
            return String(s[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return s
    }

    private static func compareLWW(_ lhs: MemoryEntryItem, _ rhs: MemoryEntryItem) -> ComparisonResult {
        let ld = lhs.effectiveDate
        let rd = rhs.effectiveDate
        if let ld, let rd, ld != rd {
            return ld < rd ? .orderedAscending : .orderedDescending
        }
        if lhs.effectiveUpdatedAt != rhs.effectiveUpdatedAt {
            return lhs.effectiveUpdatedAt < rhs.effectiveUpdatedAt ? .orderedAscending : .orderedDescending
        }
        if lhs.deleted != rhs.deleted {
            return lhs.deleted ? .orderedDescending : .orderedAscending
        }
        if lhs.isArchived != rhs.isArchived {
            return lhs.isArchived ? .orderedAscending : .orderedDescending
        }
        return .orderedSame
    }
}

// MARK: - Instruction Mount Service (~/AGENTS.md & ~/CLAUDE.md)

enum MemoryInstructionMountService {
    static let startMarker = "<!-- loop-shared-memory:start -->"
    static let endMarker = "<!-- loop-shared-memory:end -->"
    static let filenames = ["AGENTS.md", "CLAUDE.md"]

    static let managedBlock = """
    <!-- loop-shared-memory:start -->
    ## Loop Shared Memory

    - Canonical cross-host Markdown memory lives at `~/.local/share/loop/memory/` (synced bidirectionally with the `p620` hub via `loop-supervisor memory-sync`).
    - Read relevant prior decisions and research before non-trivial tasks: `loop-supervisor memory-read --project <project>` (or inspect `~/.local/share/loop/memory/global/decisions.md` and `~/.local/share/loop/memory/projects/<project>/`).
    - Record durable cross-host decisions or research findings via `loop-supervisor memory-write --project <project> --bucket <decisions|research> "<note>"`.
    <!-- loop-shared-memory:end -->
    """

    static func checkMounts(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> [InstructionMountItem] {
        let fm = FileManager.default
        return filenames.map { name in
            let url = homeDirectory.appendingPathComponent(name, isDirectory: false)
            guard fm.fileExists(atPath: url.path) else {
                return InstructionMountItem(filename: name, path: url.path, state: .fileMissing)
            }
            let content = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
            let isMounted = content.contains(startMarker)
                || content.contains(".local/share/loop/memory")
                || content.contains("Loop Shared Memory")
            return InstructionMountItem(
                filename: name,
                path: url.path,
                state: isMounted ? .mounted : .missingReference
            )
        }
    }

    @discardableResult
    static func repairMounts(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) throws -> [InstructionMountItem] {
        let fm = FileManager.default
        for name in filenames {
            let url = homeDirectory.appendingPathComponent(name, isDirectory: false)
            let existing = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
            let updated: String
            if let startRange = existing.range(of: startMarker),
               let endRange = existing.range(of: endMarker),
               startRange.lowerBound <= endRange.lowerBound {
                var copy = existing
                copy.replaceSubrange(startRange.lowerBound..<endRange.upperBound, with: managedBlock)
                updated = copy.hasSuffix("\n") ? copy : copy + "\n"
            } else if existing.contains(".local/share/loop/memory") || existing.contains("Loop Shared Memory") {
                continue
            } else if existing.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                updated = managedBlock + "\n"
            } else {
                let trimmed = existing.replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression)
                updated = trimmed + "\n\n" + managedBlock + "\n"
            }

            let tmp = homeDirectory.appendingPathComponent(".\(name).tmp.\(UUID().uuidString)")
            try updated.write(to: tmp, atomically: false, encoding: .utf8)
            if fm.fileExists(atPath: url.path) {
                _ = try fm.replaceItemAt(url, withItemAt: tmp)
            } else {
                try fm.moveItem(at: tmp, to: url)
            }
        }
        return checkMounts(homeDirectory: homeDirectory)
    }
}

// MARK: - Memory Store

@MainActor
final class MemoryStore: ObservableObject {
    static let shared = MemoryStore()

    @Published private(set) var entries: [MemoryEntryItem] = []
    @Published private(set) var promptPreview: MemoryPromptPreview?
    @Published private(set) var lastSyncReport: MemorySyncReport?
    @Published private(set) var lastSyncDate: Date?
    @Published private(set) var isSyncing = false
    @Published private(set) var isMutating = false
    @Published private(set) var isLoadingPreview = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var mountItems: [InstructionMountItem] = []
    @Published private(set) var localBinaryPath: String?
    @Published private(set) var localNodeLabel: String
    @Published private(set) var pendingUndoEntry: MemoryEntryItem?

    private var pollTask: Task<Void, Never>?
    private var undoClearTask: Task<Void, Never>?

    init() {
        self.localNodeLabel = MemoryNodeIdentity.detectLocalNodeLabel()
        self.localBinaryPath = Self.resolveLocalSupervisorBinary()
        self.mountItems = MemoryInstructionMountService.checkMounts()
        self.entries = MemoryMarkdownCodec.scanEntries(root: MemoryMarkdownCodec.defaultMemoryRoot())
    }

    var memoryRootURL: URL {
        MemoryMarkdownCodec.defaultMemoryRoot()
    }

    var hasLocalSupervisor: Bool {
        localBinaryPath != nil
    }

    var allMountsHealthy: Bool {
        !mountItems.isEmpty && mountItems.allSatisfy { $0.state == .mounted }
    }

    var activeEntries: [MemoryEntryItem] {
        entries.filter { !$0.deleted && !$0.isArchived }
    }

    var totalActiveCount: Int {
        activeEntries.count
    }

    var globalActiveCount: Int {
        activeEntries.filter { $0.project == "global" }.count
    }

    var projectsWithActiveCounts: [(name: String, count: Int)] {
        var counts: [String: Int] = [:]
        for entry in activeEntries where entry.project != "global" {
            counts[entry.project, default: 0] += 1
        }
        return counts
            .map { (name: $0.key, count: $0.value) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    var availableProjects: [String] {
        var names = Set<String>()
        for entry in entries where entry.project != "global" {
            names.insert(entry.project)
        }
        return names.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    var meshNodeStatuses: [MeshNodeStatus] {
        let active = activeEntries
        return ["p620", "imac", "air"].map { node in
            let nodeEntries = active.filter { $0.host.lowercased() == node }
            let latestDate = nodeEntries.compactMap(\.effectiveDate).max()
            return MeshNodeStatus(
                node: node,
                isLocal: localNodeLabel == node,
                isHub: node == "p620",
                entryCount: nodeEntries.count,
                lastActivityDate: latestDate
            )
        }
    }

    // MARK: - Lifecycle & Polling

    func startPolling(sshAlias: String, scope: MemoryScope, query: String) {
        stopPolling()
        reloadFromDisk()
        pollTask = Task { [weak self] in
            guard let self else { return }
            await self.syncNow(sshAlias: sshAlias, scope: scope, query: query)
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 30_000_000_000)
                if Task.isCancelled { break }
                await self.syncNow(sshAlias: sshAlias, scope: scope, query: query, silent: true)
            }
        }
    }

    func stopPolling() {
        pollTask?.cancel()
        pollTask = nil
    }

    func reloadFromDisk() {
        localBinaryPath = Self.resolveLocalSupervisorBinary()
        mountItems = MemoryInstructionMountService.checkMounts()
        entries = MemoryMarkdownCodec.scanEntries(root: memoryRootURL)
    }

    func repairInstructionMounts() {
        do {
            mountItems = try MemoryInstructionMountService.repairMounts()
            errorMessage = nil
        } catch {
            errorMessage = "挂载指令文件失败：\(error.localizedDescription)"
        }
    }

    func dismissUndoBanner() {
        undoClearTask?.cancel()
        undoClearTask = nil
        pendingUndoEntry = nil
    }

    // MARK: - Sync & Preview

    func syncNow(sshAlias: String, scope: MemoryScope, query: String, silent: Bool = false) async {
        guard !isSyncing else { return }
        if !silent { isSyncing = true }
        defer { if !silent { isSyncing = false } }

        localBinaryPath = Self.resolveLocalSupervisorBinary()
        let peer = sshAlias.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "p620" : sshAlias

        do {
            if let bin = localBinaryPath {
                let output = await Task.detached(priority: .userInitiated) {
                    DispatchClient.runProcess(
                        executable: bin,
                        arguments: ["memory-sync", "--peer", peer],
                        stdinData: nil
                    )
                }.value
                guard output.status == 0 else {
                    throw MemoryStoreError.commandFailed(output.stderr, output.status)
                }
                if let data = output.stdout.data(using: .utf8),
                   let report = try? JSONDecoder().decode(MemorySyncReport.self, from: data) {
                    lastSyncReport = report
                }
            } else {
                let report = try await syncViaMergeStdin(sshAlias: peer)
                lastSyncReport = report
            }
            lastSyncDate = Date()
            errorMessage = nil
            reloadFromDisk()
            await refreshPromptPreview(scope: scope, query: query, sshAlias: peer)
        } catch {
            if !silent || lastSyncDate == nil {
                errorMessage = error.localizedDescription
            }
            reloadFromDisk()
        }
    }

    func refreshPromptPreview(scope: MemoryScope, query: String, sshAlias: String) async {
        isLoadingPreview = true
        defer { isLoadingPreview = false }

        let peer = sshAlias.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "p620" : sshAlias
        var args = ["memory-prompt-preview", "--max-chars", "\(MemoryMarkdownCodec.defaultMaxPromptChars)"]
        if let proj = scope.cliProjectArgument {
            args.append(contentsOf: ["--project", proj])
        }
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedQuery.isEmpty {
            args.append(contentsOf: ["--text", trimmedQuery])
        }

        do {
            let output = try await runSupervisorCommand(args, sshAlias: peer)
            guard let data = output.data(using: .utf8) else { return }
            promptPreview = try JSONDecoder().decode(MemoryPromptPreview.self, from: data)
        } catch {
            // Keep existing preview if transient error occurs during background refresh.
            if promptPreview == nil {
                errorMessage = error.localizedDescription
            }
        }
    }

    // MARK: - Mutations (Local Binary or Air SSH Hub Fallback)

    @discardableResult
    func writeEntry(
        project: String?,
        bucket: MemoryBucket,
        text: String,
        sshAlias: String,
        activeScope: MemoryScope,
        query: String
    ) async -> Bool {
        let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedText.isEmpty else { return false }

        isMutating = true
        defer { isMutating = false }

        let peer = sshAlias.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "p620" : sshAlias
        let normalizedProj = project?.trimmingCharacters(in: .whitespacesAndNewlines)
        var args = ["memory-write", "--bucket", bucket.rawValue, "--host", localNodeLabel]
        if let normalizedProj, !normalizedProj.isEmpty, normalizedProj.lowercased() != "global" {
            args.append(contentsOf: ["--project", normalizedProj])
        }

        do {
            if let bin = localBinaryPath {
                args.append(contentsOf: ["--peer", peer, "--text", trimmedText])
                let result = await Task.detached(priority: .userInitiated) {
                    DispatchClient.runProcess(executable: bin, arguments: args, stdinData: nil)
                }.value
                guard result.status == 0 else {
                    throw MemoryStoreError.commandFailed(result.stderr, result.status)
                }
            } else {
                args.append(contentsOf: ["--no-sync", "--text", trimmedText])
                _ = try await runRemoteSupervisor(args, sshAlias: peer)
                lastSyncReport = try await syncViaMergeStdin(sshAlias: peer)
            }
            lastSyncDate = Date()
            errorMessage = nil
            reloadFromDisk()
            await refreshPromptPreview(scope: activeScope, query: query, sshAlias: peer)
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    @discardableResult
    func editEntry(
        _ entry: MemoryEntryItem,
        newText: String,
        sshAlias: String,
        activeScope: MemoryScope,
        query: String
    ) async -> Bool {
        let trimmedText = newText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedText.isEmpty else { return false }

        isMutating = true
        defer { isMutating = false }

        let peer = sshAlias.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "p620" : sshAlias
        var args = ["memory-edit", "--id", entry.id, "--host", localNodeLabel]

        do {
            if let bin = localBinaryPath {
                args.append(contentsOf: ["--peer", peer, "--text", trimmedText])
                let result = await Task.detached(priority: .userInitiated) {
                    DispatchClient.runProcess(executable: bin, arguments: args, stdinData: nil)
                }.value
                guard result.status == 0 else {
                    throw MemoryStoreError.commandFailed(result.stderr, result.status)
                }
            } else {
                args.append(contentsOf: ["--no-sync", "--text", trimmedText])
                _ = try await runRemoteSupervisor(args, sshAlias: peer)
                lastSyncReport = try await syncViaMergeStdin(sshAlias: peer)
            }
            lastSyncDate = Date()
            errorMessage = nil
            reloadFromDisk()
            await refreshPromptPreview(scope: activeScope, query: query, sshAlias: peer)
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    @discardableResult
    func deleteEntry(
        _ entry: MemoryEntryItem,
        sshAlias: String,
        activeScope: MemoryScope,
        query: String
    ) async -> Bool {
        isMutating = true
        defer { isMutating = false }

        let peer = sshAlias.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "p620" : sshAlias
        var args = ["memory-delete", "--id", entry.id]

        do {
            if let bin = localBinaryPath {
                args.append(contentsOf: ["--peer", peer])
                let result = await Task.detached(priority: .userInitiated) {
                    DispatchClient.runProcess(executable: bin, arguments: args, stdinData: nil)
                }.value
                guard result.status == 0 else {
                    throw MemoryStoreError.commandFailed(result.stderr, result.status)
                }
            } else {
                args.append("--no-sync")
                _ = try await runRemoteSupervisor(args, sshAlias: peer)
                lastSyncReport = try await syncViaMergeStdin(sshAlias: peer)
            }
            lastSyncDate = Date()
            errorMessage = nil
            scheduleUndoBanner(for: entry)
            reloadFromDisk()
            await refreshPromptPreview(scope: activeScope, query: query, sshAlias: peer)
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    @discardableResult
    func restoreEntry(
        _ entry: MemoryEntryItem,
        sshAlias: String,
        activeScope: MemoryScope,
        query: String
    ) async -> Bool {
        isMutating = true
        defer { isMutating = false }

        let peer = sshAlias.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "p620" : sshAlias
        var args = ["memory-restore", "--id", entry.id]

        do {
            if let bin = localBinaryPath {
                args.append(contentsOf: ["--peer", peer])
                let result = await Task.detached(priority: .userInitiated) {
                    DispatchClient.runProcess(executable: bin, arguments: args, stdinData: nil)
                }.value
                guard result.status == 0 else {
                    throw MemoryStoreError.commandFailed(result.stderr, result.status)
                }
            } else {
                args.append("--no-sync")
                _ = try await runRemoteSupervisor(args, sshAlias: peer)
                lastSyncReport = try await syncViaMergeStdin(sshAlias: peer)
            }
            if pendingUndoEntry?.id == entry.id {
                dismissUndoBanner()
            }
            lastSyncDate = Date()
            errorMessage = nil
            reloadFromDisk()
            await refreshPromptPreview(scope: activeScope, query: query, sshAlias: peer)
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    // MARK: - Subprocess & SSH Plumbing

    private func scheduleUndoBanner(for entry: MemoryEntryItem) {
        undoClearTask?.cancel()
        pendingUndoEntry = entry
        undoClearTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard !Task.isCancelled else { return }
            if self?.pendingUndoEntry?.id == entry.id {
                self?.pendingUndoEntry = nil
            }
        }
    }

    private func runSupervisorCommand(_ args: [String], sshAlias: String) async throws -> String {
        if let bin = localBinaryPath {
            let output = await Task.detached(priority: .userInitiated) {
                DispatchClient.runProcess(executable: bin, arguments: args, stdinData: nil)
            }.value
            guard output.status == 0 else {
                throw MemoryStoreError.commandFailed(output.stderr, output.status)
            }
            return output.stdout
        }
        return try await runRemoteSupervisor(args, sshAlias: sshAlias)
    }

    private func runRemoteSupervisor(_ args: [String], sshAlias: String, stdinData: Data? = nil) async throws -> String {
        let quotedArgs = args.map(Self.shellQuote).joined(separator: " ")
        let remoteCmd = "PATH=\"$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:$PATH\" loop-supervisor \(quotedArgs)"
        let sshArgs = Self.sshBaseArguments(alias: sshAlias) + [remoteCmd]
        let output = await Task.detached(priority: .userInitiated) {
            DispatchClient.runProcess(
                executable: "/usr/bin/ssh",
                arguments: sshArgs,
                stdinData: stdinData
            )
        }.value
        guard output.status == 0 else {
            throw MemoryStoreError.commandFailed(output.stderr, output.status)
        }
        return output.stdout
    }

    private func syncViaMergeStdin(sshAlias: String) async throws -> MemorySyncReport {
        let root = memoryRootURL
        let localSnapshot = MemoryMarkdownCodec.collectLocalMarkdownMap(root: root)
        let payload = try JSONEncoder().encode(localSnapshot)
        let stdout = try await runRemoteSupervisor(["memory-merge-stdin"], sshAlias: sshAlias, stdinData: payload)
        guard let data = stdout.data(using: .utf8) else {
            throw MemoryStoreError.invalidResponse("memory-merge-stdin 返回空输出")
        }
        let mergedMap = try JSONDecoder().decode([String: String].self, from: data)
        try MemoryMarkdownCodec.writeLocalMarkdownMap(mergedMap, root: root)
        let activeCount = MemoryMarkdownCodec.scanEntries(root: root)
            .filter { !$0.deleted && !$0.isArchived }
            .count
        return MemorySyncReport(
            peer: sshAlias,
            filesMerged: mergedMap.count,
            entriesTotal: activeCount,
            pushedToPeer: true
        )
    }

    static func resolveLocalSupervisorBinary(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> String? {
        let fm = FileManager.default
        var candidates: [String] = []
        if let custom = environment["LOOP_SUPERVISOR_BIN"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !custom.isEmpty {
            candidates.append(custom)
        }
        candidates.append(homeDirectory.appendingPathComponent(".local/bin/loop-supervisor").path)
        candidates.append("/opt/homebrew/bin/loop-supervisor")
        candidates.append("/usr/local/bin/loop-supervisor")
        return candidates.first { fm.isExecutableFile(atPath: $0) }
    }

    private static func sshBaseArguments(alias: String) -> [String] {
        [
            "-o", "BatchMode=yes",
            "-o", "ConnectTimeout=5",
            "-o", "ControlMaster=auto",
            "-o", "ControlPath=~/.ssh/cm-loop-%C",
            "-o", "ControlPersist=120",
            "-T", alias
        ]
    }

    private static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\"'\"'") + "'"
    }
}

enum MemoryStoreError: LocalizedError {
    case commandFailed(String, Int32)
    case invalidResponse(String)

    var errorDescription: String? {
        switch self {
        case .commandFailed(let stderr, let code):
            let trimmed = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? "loop-supervisor 执行失败（exit \(code)）" : trimmed
        case .invalidResponse(let detail):
            return detail
        }
    }
}
