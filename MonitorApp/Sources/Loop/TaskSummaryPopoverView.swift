import AppKit
import SwiftUI

// MARK: - Context Resolution & Activity Invocation Extraction

struct TaskInvocationChip: Equatable, Identifiable, Sendable {
    var id: String { title.lowercased() }
    let title: String
    let fullText: String
    let isInvoked: Bool
    let isMounted: Bool
}

struct TaskSummaryContext: Equatable, Sendable {
    let isBound: Bool
    let capsuleID: String?
    let capsuleTitle: String
    let capsuleIcon: String
    let otherRepos: [String]
    let mcps: [TaskInvocationChip]
    let skills: [TaskInvocationChip]

    static func resolve(
        latest: ObservedTask,
        turns: [ObservedTask],
        capsules: [MemoryCapsule],
        messages: [ActivityMessage],
        currentRepoName: String? = nil
    ) -> TaskSummaryContext {
        let orderedTurns = turns.isEmpty ? [latest] : turns

        let rawCapsuleID = latest.capsuleId?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
            ?? orderedTurns.reversed().compactMap {
                $0.capsuleId?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
            }.first

        let rawCapsuleName = latest.capsuleName?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
            ?? orderedTurns.reversed().compactMap {
                $0.capsuleName?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
            }.first

        let lowerID = rawCapsuleID?.lowercased()
        let isExplicitUnbound = lowerID == "none" || lowerID == "auto"

        let matchedCapsule: MemoryCapsule? = {
            guard let id = rawCapsuleID, !isExplicitUnbound else { return nil }
            return capsules.first { $0.id.caseInsensitiveCompare(id) == .orderedSame }
                ?? MemoryCapsule.builtinDefaults.first { $0.id.caseInsensitiveCompare(id) == .orderedSame }
        }()

        let isBound: Bool
        let capsuleTitle: String
        let capsuleIcon: String

        if let capsule = matchedCapsule {
            isBound = true
            capsuleTitle = capsule.name.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
                ?? rawCapsuleName
                ?? capsule.id
            capsuleIcon = resolvedSymbolName(capsule.icon)
        } else if !isExplicitUnbound, let id = rawCapsuleID {
            isBound = true
            capsuleTitle = rawCapsuleName ?? id
            capsuleIcon = "sparkles"
        } else if lowerID != "none", let name = rawCapsuleName {
            isBound = true
            capsuleTitle = name
            capsuleIcon = "sparkles"
        } else {
            isBound = false
            capsuleTitle = "Auto / 未绑定"
            capsuleIcon = "sparkles"
        }

        let invocations = TaskActivityInvocationExtractor.extract(from: messages)

        let primaryRepo = currentRepoName?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
        let otherRepos: [String] = {
            var seen = Set<String>()
            var result: [String] = []
            for repo in matchedCapsule?.repos ?? [] {
                let trimmed = repo.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                if let primaryRepo, trimmed.caseInsensitiveCompare(primaryRepo) == .orderedSame {
                    continue
                }
                let key = trimmed.lowercased()
                if seen.insert(key).inserted {
                    result.append(trimmed)
                }
            }
            return result
        }()

        let mcps = mergeMCPs(mounted: matchedCapsule?.mcps ?? [], invoked: invocations.mcps)
        let skills = mergeSkills(mounted: matchedCapsule?.skillsAndRunbooks ?? [], invoked: invocations.skills)

        return TaskSummaryContext(
            isBound: isBound,
            capsuleID: matchedCapsule?.id ?? (isExplicitUnbound ? nil : rawCapsuleID),
            capsuleTitle: capsuleTitle,
            capsuleIcon: capsuleIcon,
            otherRepos: otherRepos,
            mcps: mcps,
            skills: skills
        )
    }

    static func shortSkillTitle(from raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if let range = trimmed.range(of: "：") {
            let prefix = String(trimmed[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !prefix.isEmpty { return prefix }
        }
        if let range = trimmed.range(of: ": ") {
            let prefix = String(trimmed[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !prefix.isEmpty { return prefix }
        }
        return trimmed
    }

    private static func mergeMCPs(mounted: [String], invoked: [String]) -> [TaskInvocationChip] {
        let invokedKeys = Set(invoked.map { $0.lowercased() })
        var seen = Set<String>()
        var combined: [TaskInvocationChip] = []

        for raw in mounted {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let key = trimmed.lowercased()
            guard seen.insert(key).inserted else { continue }
            combined.append(TaskInvocationChip(
                title: trimmed,
                fullText: invokedKeys.contains(key) ? "\(trimmed) · 本次任务已调用" : "\(trimmed) · 记忆体挂载",
                isInvoked: invokedKeys.contains(key),
                isMounted: true
            ))
        }

        for raw in invoked {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let key = trimmed.lowercased()
            guard seen.insert(key).inserted else { continue }
            combined.append(TaskInvocationChip(
                title: trimmed,
                fullText: "\(trimmed) · 本次任务已调用",
                isInvoked: true,
                isMounted: false
            ))
        }

        return combined.filter(\.isInvoked) + combined.filter { !$0.isInvoked }
    }

    private static func mergeSkills(mounted: [String], invoked: [String]) -> [TaskInvocationChip] {
        let invokedPairs = invoked.map { ($0.trimmingCharacters(in: .whitespacesAndNewlines), $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) }
            .filter { !$0.0.isEmpty }

        var matchedInvokedKeys = Set<String>()
        var seenTitles = Set<String>()
        var combined: [TaskInvocationChip] = []

        for raw in mounted {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let title = shortSkillTitle(from: trimmed)
            let titleKey = title.lowercased()
            guard seenTitles.insert(titleKey).inserted else { continue }

            let rawLower = trimmed.lowercased()
            var isInvoked = false
            for (_, invKey) in invokedPairs {
                if titleKey == invKey || titleKey.contains(invKey) || rawLower.contains(invKey) {
                    isInvoked = true
                    matchedInvokedKeys.insert(invKey)
                }
            }

            combined.append(TaskInvocationChip(
                title: title,
                fullText: trimmed,
                isInvoked: isInvoked,
                isMounted: true
            ))
        }

        for (raw, key) in invokedPairs where !matchedInvokedKeys.contains(key) {
            guard seenTitles.insert(key).inserted else { continue }
            combined.append(TaskInvocationChip(
                title: raw,
                fullText: "本次任务调用的 Skill：\(raw)",
                isInvoked: true,
                isMounted: false
            ))
        }

        return combined.filter(\.isInvoked) + combined.filter { !$0.isInvoked }
    }

    private static func resolvedSymbolName(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              NSImage(systemSymbolName: trimmed, accessibilityDescription: nil) != nil else {
            return "sparkles"
        }
        return trimmed
    }
}

enum TaskActivityInvocationExtractor {
    static func extract(from messages: [ActivityMessage]) -> (mcps: [String], skills: [String]) {
        var mcps: [String] = []
        var mcpSeen = Set<String>()
        var skills: [String] = []
        var skillSeen = Set<String>()

        func appendMCP(_ raw: String) {
            let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty else { return }
            if mcpSeen.insert(clean.lowercased()).inserted {
                mcps.append(clean)
            }
        }

        func appendSkill(_ raw: String) {
            let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty else { return }
            if skillSeen.insert(clean.lowercased()).inserted {
                skills.append(clean)
            }
        }

        for msg in messages {
            if let toolName = msg.toolName {
                if let server = mcpServer(fromToolName: toolName) {
                    appendMCP(server)
                }
                if isSkillToolName(toolName), let skill = skillName(fromSkillToolText: msg.text) {
                    appendSkill(skill)
                }
            }

            let isToolMessage = msg.itemType == "tool_call"
                || msg.itemType == "tool_result"
                || msg.toolOutput?.kind == .toolCall
                || looksLikeToolCallHeader(msg.text)

            guard isToolMessage else { continue }

            for server in mcpServers(inToolText: msg.text) {
                appendMCP(server)
            }
            if containsSkillToolHeader(msg.text), let skill = skillName(fromSkillToolText: msg.text) {
                appendSkill(skill)
            }
            for skill in skillNames(fromSkillMarkdownPathsIn: msg.text) {
                appendSkill(skill)
            }
        }

        return (mcps, skills)
    }

    static func mcpServer(fromToolName name: String) -> String? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        if lower.hasPrefix("mcp__") {
            let rest = trimmed.dropFirst(5)
            if let sep = rest.range(of: "__") {
                let server = String(rest[..<sep.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                return server.isEmpty ? nil : server
            }
            let server = String(rest).trimmingCharacters(in: .whitespacesAndNewlines)
            return server.isEmpty ? nil : server
        }
        if lower.hasPrefix("mcp:") {
            let rest = trimmed.dropFirst(4)
            let server = rest.split(whereSeparator: { $0 == "/" || $0 == ":" }).first.map(String.init) ?? ""
            return server.isEmpty ? nil : server
        }
        return nil
    }

    private static func mcpServers(inToolText text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: #"mcp__([A-Za-z0-9][A-Za-z0-9_.-]*)__[A-Za-z0-9_.-]+"#, options: [.caseInsensitive]) else {
            return []
        }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.matches(in: text, range: range).compactMap { match in
            guard match.numberOfRanges >= 2,
                  let r = Range(match.range(at: 1), in: text) else { return nil }
            return String(text[r])
        }
    }

    private static func isSkillToolName(_ name: String) -> Bool {
        let lower = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lower == "skill" || lower == "use_skill" || lower == "load_skill"
    }

    private static func containsSkillToolHeader(_ text: String) -> Bool {
        let firstLine = text.components(separatedBy: .newlines).first?.lowercased() ?? ""
        return firstLine.contains("tool · skill") || firstLine.contains("tool: skill")
            || firstLine.contains("tool · use_skill") || firstLine.contains("tool · load_skill")
    }

    private static func looksLikeToolCallHeader(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let firstLine = trimmed.components(separatedBy: .newlines).first?
            .replacingOccurrences(of: "**", with: "")
            .trimmingCharacters(in: .whitespaces)
            .lowercased() ?? ""
        return firstLine.hasPrefix("tool ·")
            || firstLine.hasPrefix("tool:")
            || firstLine.hasPrefix("read ")
            || firstLine.hasPrefix("read`")
    }

    private static func skillName(fromSkillToolText text: String) -> String? {
        guard let regex = try? NSRegularExpression(
            pattern: #""(?:skill|name)"\s*:\s*"([^"\n]+)""#,
            options: [.caseInsensitive]
        ) else {
            return nil
        }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, range: range),
              match.numberOfRanges >= 2,
              let r = Range(match.range(at: 1), in: text) else {
            return nil
        }
        let value = String(text[r]).trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    private static func skillNames(fromSkillMarkdownPathsIn text: String) -> [String] {
        guard let regex = try? NSRegularExpression(
            pattern: #"([A-Za-z0-9_.-]+)/SKILL\.md"#,
            options: []
        ) else {
            return []
        }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.matches(in: text, range: range).compactMap { match in
            guard match.numberOfRanges >= 2,
                  let r = Range(match.range(at: 1), in: text) else { return nil }
            let dir = String(text[r]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !dir.isEmpty, dir != ".", dir != "..", dir.lowercased() != "skills" else {
                return nil
            }
            return dir
        }
    }
}

// MARK: - Task Summary Popover

/// Linear-minimalist task context popover:
/// - 记忆体 header (matched capsule icon + name or `Auto / 未绑定`, plus lightweight refresh)
/// - 关联仓库 (current primary repo + branch + diff counts, plus capsule-linked repo chips)
/// - MCP (capsule-mounted + actually invoked MCP chips, merged & highlighted)
/// - Skills / Runbooks (short titles + actually invoked skill tags)
/// - 任务信息 (always-visible single-line TASK ID + copy button; zero collapse/clipping)
struct TaskSummaryPopoverView: View {
    @ObservedObject var store: MonitorStore
    let latest: ObservedTask
    let turns: [ObservedTask]
    let onCopy: (String) -> Void

    @State private var gitSnapshot: RepoGitSnapshot?
    @State private var isLoadingGit = true
    @State private var isRefreshing = false
    @State private var fetchedActivityMessages: [ActivityMessage] = []
    @State private var copiedTaskID = false
    @State private var copyFeedbackGeneration = 0

    init(
        store: MonitorStore,
        latest: ObservedTask,
        turns: [ObservedTask]? = nil,
        onCopy: @escaping (String) -> Void
    ) {
        _store = ObservedObject(wrappedValue: store)
        self.latest = latest
        self.turns = turns ?? store.conversationTurns(for: latest)
        self.onCopy = onCopy
    }

    private var executionTarget: ExecutionTarget {
        ConversationTurnStore.shared.resolveTarget(for: latest)
    }

    private var allActivityMessages: [ActivityMessage] {
        let effectiveTurns = turns.isEmpty ? [latest] : turns
        var seen = Set<String>()
        var combined: [ActivityMessage] = []
        for turn in effectiveTurns {
            for msg in ActivityStore.cachedMessages(
                taskRef: turn.taskRef,
                executionRef: turn.executionRef,
                service: store.activityService
            ) where seen.insert("\(turn.taskRef)::\(msg.id)").inserted {
                combined.append(msg)
            }
        }
        for msg in fetchedActivityMessages where seen.insert("fetched::\(msg.id)").inserted {
            combined.append(msg)
        }
        return combined
    }

    private var resolvedContext: TaskSummaryContext {
        TaskSummaryContext.resolve(
            latest: latest,
            turns: turns,
            capsules: store.capsules,
            messages: allActivityMessages,
            currentRepoName: gitSnapshot?.isGitRepo == true ? gitSnapshot?.repoName : nil
        )
    }

    var body: some View {
        let context = resolvedContext

        VStack(alignment: .leading, spacing: 12) {
            capsuleHeaderSection(context: context)

            hairlineDivider

            reposSection(context: context)

            mcpSection(context: context)

            skillsSection(context: context)

            hairlineDivider

            taskIDFooterSection
        }
        .padding(16)
        .frame(width: 376, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .task(id: latest.executionIdentity) {
            await reloadAll(refreshCapsules: false)
        }
    }

    private var hairlineDivider: some View {
        Rectangle()
            .fill(Color.primary.opacity(0.08))
            .frame(height: 1)
    }

    // MARK: - Section 1: 记忆体

    private func capsuleHeaderSection(context: TaskSummaryContext) -> some View {
        HStack(spacing: 8) {
            Image(systemName: context.capsuleIcon)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(context.isBound ? DS.Palette.accent : DS.Palette.textTertiary)
                .frame(width: 24, height: 24)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(context.isBound ? DS.Palette.accent.opacity(0.12) : Color.primary.opacity(0.055))
                )

            VStack(alignment: .leading, spacing: 1) {
                Text("记忆体")
                    .font(DS.Font.micro)
                    .foregroundStyle(DS.Palette.textTertiary)
                Text(context.capsuleTitle)
                    .interfaceFont(size: 13.5, weight: .semibold)
                    .foregroundStyle(context.isBound ? DS.Palette.textPrimary : DS.Palette.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            Spacer(minLength: 8)

            Button {
                Task { await reloadAll(refreshCapsules: true) }
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(DS.Palette.textTertiary)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusable(false)
            .disabled(isLoadingGit || isRefreshing)
            .help("刷新记忆体与仓库上下文")
        }
    }

    // MARK: - Section 2: 关联仓库

    private func reposSection(context: TaskSummaryContext) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("关联仓库")
                .font(DS.Font.sectionLabel)
                .foregroundStyle(DS.Palette.textSecondary)

            if isLoadingGit && gitSnapshot == nil {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.mini)
                        .scaleEffect(0.75)
                    Text("正在读取仓库状态…")
                        .font(DS.Font.meta)
                        .foregroundStyle(DS.Palette.textTertiary)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 10)
                .frame(height: 34)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.primary.opacity(0.04))
                )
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
                        .font(.system(size: 11.5))
                        .foregroundStyle(DS.Palette.textTertiary)
                    Text(gitSnapshot?.errorMessage ?? "当前目录不是 Git 仓库")
                        .font(DS.Font.meta)
                        .foregroundStyle(DS.Palette.textTertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 10)
                .frame(height: 34)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.primary.opacity(0.04))
                )
            }

            if !context.otherRepos.isEmpty {
                PopoverFlowLayout(spacing: 5) {
                    ForEach(context.otherRepos, id: \.self) { repo in
                        HStack(spacing: 4) {
                            Image(systemName: "folder")
                                .font(.system(size: 9.5, weight: .medium))
                                .foregroundStyle(DS.Palette.textTertiary)
                            Text(repo)
                                .font(DS.Font.mono(10.5))
                                .foregroundStyle(DS.Palette.textSecondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        .padding(.horizontal, 7)
                        .frame(height: 20)
                        .background(
                            Capsule()
                                .fill(Color.primary.opacity(0.045))
                        )
                        .overlay(
                            Capsule()
                                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
                        )
                        .help("记忆体关联仓库：\(repo)")
                    }
                }
            }
        }
    }

    // MARK: - Section 3: MCP

    private func mcpSection(context: TaskSummaryContext) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("MCP")
                .font(DS.Font.sectionLabel)
                .foregroundStyle(DS.Palette.textSecondary)

            if context.mcps.isEmpty {
                Text("未挂载或调用")
                    .font(DS.Font.micro)
                    .foregroundStyle(DS.Palette.textTertiary)
            } else {
                PopoverFlowLayout(spacing: 5) {
                    ForEach(context.mcps) { chip in
                        HStack(spacing: 4) {
                            if chip.isInvoked {
                                Circle()
                                    .fill(DS.Palette.accent)
                                    .frame(width: 5, height: 5)
                            }
                            Text(chip.title)
                                .font(DS.Font.mono(10.5, weight: chip.isInvoked ? .semibold : .regular))
                                .foregroundStyle(chip.isInvoked ? DS.Palette.accent : DS.Palette.textSecondary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                        .padding(.horizontal, 8)
                        .frame(height: 21)
                        .background(
                            Capsule()
                                .fill(chip.isInvoked ? DS.Palette.accent.opacity(0.12) : Color.primary.opacity(0.045))
                        )
                        .overlay(
                            Capsule()
                                .strokeBorder(
                                    chip.isInvoked ? DS.Palette.accent.opacity(0.32) : Color.primary.opacity(0.08),
                                    lineWidth: 1
                                )
                        )
                        .help(chip.fullText)
                    }
                }
            }
        }
    }

    // MARK: - Section 4: Skills / Runbooks

    private func skillsSection(context: TaskSummaryContext) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Skills / Runbooks")
                .font(DS.Font.sectionLabel)
                .foregroundStyle(DS.Palette.textSecondary)

            if context.skills.isEmpty {
                Text("暂无")
                    .font(DS.Font.micro)
                    .foregroundStyle(DS.Palette.textTertiary)
            } else {
                PopoverFlowLayout(spacing: 5) {
                    ForEach(context.skills) { skill in
                        HStack(spacing: 4) {
                            if skill.isInvoked {
                                Image(systemName: "bolt.fill")
                                    .font(.system(size: 8.5, weight: .semibold))
                                    .foregroundStyle(DS.Palette.accent)
                            }
                            Text(skill.title)
                                .font(DS.Font.micro)
                                .foregroundStyle(skill.isInvoked ? DS.Palette.accent : DS.Palette.textSecondary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3.5)
                        .background(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill(skill.isInvoked ? DS.Palette.accent.opacity(0.11) : Color.primary.opacity(0.045))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .strokeBorder(
                                    skill.isInvoked ? DS.Palette.accent.opacity(0.30) : Color.primary.opacity(0.08),
                                    lineWidth: 1
                                )
                        )
                        .help(skill.fullText)
                    }
                }
            }
        }
    }

    // MARK: - Section 5: 极简任务信息 (TASK ID)

    private var taskIDFooterSection: some View {
        HStack(spacing: 8) {
            Text("TASK ID")
                .font(DS.Font.mono(10, weight: .semibold))
                .foregroundStyle(DS.Palette.textTertiary)
                .fixedSize()

            Text(latest.taskRef)
                .font(DS.Font.mono(11.5))
                .foregroundStyle(DS.Palette.textPrimary)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .help(latest.taskRef)

            Button {
                copyTaskID()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: copiedTaskID ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 10, weight: .medium))
                    Text(copiedTaskID ? "已复制" : "复制")
                        .font(DS.Font.micro)
                }
                .foregroundStyle(copiedTaskID ? DS.Palette.success : DS.Palette.textSecondary)
                .padding(.horizontal, 7)
                .frame(height: 22)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(copiedTaskID ? DS.Palette.success.opacity(0.12) : Color.primary.opacity(0.055))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .strokeBorder(
                            copiedTaskID ? DS.Palette.success.opacity(0.30) : Color.primary.opacity(0.08),
                            lineWidth: 1
                        )
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusable(false)
            .fixedSize()
            .help("复制 Task ID（方便贴给 Gemini Desktop 关联）")
        }
    }

    // MARK: - Actions

    private func copyTaskID() {
        onCopy(latest.taskRef)
        copiedTaskID = true
        copyFeedbackGeneration &+= 1
        let gen = copyFeedbackGeneration
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_400_000_000)
            if copyFeedbackGeneration == gen {
                copiedTaskID = false
            }
        }
    }

    private func reloadAll(refreshCapsules: Bool) async {
        isRefreshing = true
        defer { isRefreshing = false }
        async let gitTask: Void = loadGitSnapshot()
        async let activityTask: Void = loadMissingActivityInvocations()
        if refreshCapsules {
            await store.refreshCapsules()
        }
        _ = await (gitTask, activityTask)
    }

    private func loadGitSnapshot() async {
        isLoadingGit = true
        let target = executionTarget
        let ws = latest.projectText
        let snapshot = await GitWorktreeService.inspect(target: target, workspace: ws)
        gitSnapshot = snapshot
        isLoadingGit = false
    }

    private func loadMissingActivityInvocations() async {
        guard let activityService = store.activityService else { return }
        let effectiveTurns = turns.isEmpty ? [latest] : turns
        let candidates = effectiveTurns.reversed().filter { turn in
            guard let exec = turn.executionRef?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !exec.isEmpty else { return false }
            return ActivityStore.cachedMessages(
                taskRef: turn.taskRef,
                executionRef: exec,
                service: activityService
            ).isEmpty
        }.prefix(3)

        guard !candidates.isEmpty else { return }
        var loaded: [ActivityMessage] = []
        for turn in candidates {
            guard !Task.isCancelled, let exec = turn.executionRef else { break }
            if let page = try? await activityService.activity(turn.taskRef, execution: exec, after: nil, before: nil) {
                loaded.append(contentsOf: page.items)
            }
        }
        if !loaded.isEmpty {
            fetchedActivityMessages = loaded
        }
    }
}

// MARK: - Subviews

private struct PopoverFlowLayout: Layout {
    var spacing: CGFloat = 5

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        guard !subviews.isEmpty else {
            return CGSize(width: maxWidth.isFinite ? maxWidth : 0, height: 0)
        }
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var maxRowWidth: CGFloat = 0
        for subview in subviews {
            var size = subview.sizeThatFits(.unspecified)
            if maxWidth.isFinite, size.width > maxWidth {
                size = subview.sizeThatFits(ProposedViewSize(width: maxWidth, height: nil))
                size.width = min(size.width, maxWidth)
            }
            if x > 0, x + size.width > maxWidth {
                maxRowWidth = max(maxRowWidth, max(0, x - spacing))
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
        maxRowWidth = max(maxRowWidth, max(0, x - spacing))
        return CGSize(
            width: maxWidth.isFinite ? maxWidth : maxRowWidth,
            height: y + rowHeight
        )
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let maxWidth = bounds.width
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0
        for subview in subviews {
            var size = subview.sizeThatFits(.unspecified)
            if maxWidth > 0, size.width > maxWidth {
                size = subview.sizeThatFits(ProposedViewSize(width: maxWidth, height: nil))
                size.width = min(size.width, maxWidth)
            }
            if x > bounds.minX, x + size.width > bounds.maxX {
                x = bounds.minX
                y += rowHeight + spacing
                rowHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}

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
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(DS.Palette.textSecondary)
                Text("\(snapshot.repoName) · \(snapshot.currentBranch)")
                    .interfaceFont(size: 12.5, weight: .medium)
                    .foregroundStyle(DS.Palette.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 8)
                if snapshot.additions > 0 || snapshot.deletions > 0 {
                    HStack(spacing: 5) {
                        if snapshot.additions > 0 {
                            Text("+\(snapshot.additions)")
                                .font(DS.Font.mono(11))
                                .monospacedDigit()
                                .foregroundStyle(DS.Palette.success)
                        }
                        if snapshot.deletions > 0 {
                            Text("-\(snapshot.deletions)")
                                .font(DS.Font.mono(11))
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
            .frame(height: 34)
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

private extension String {
    var nonEmpty: String? {
        isEmpty ? nil : self
    }
}
