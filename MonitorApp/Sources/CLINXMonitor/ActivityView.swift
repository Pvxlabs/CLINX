import AppKit
import SwiftUI
@preconcurrency import MarkdownUI

struct ActivityView: View, Equatable {
    let task: ObservedTask
    let service: (any ActivityServing)?

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.task.taskRef == rhs.task.taskRef && lhs.task.executionRef == rhs.task.executionRef &&
        lhs.task.hostOperations == rhs.task.hostOperations &&
        lhs.task.hostOperationsHasMore == rhs.task.hostOperationsHasMore &&
        lhs.task.exactResult == rhs.task.exactResult &&
        lhs.task.monitorStatus.rawValue == rhs.task.monitorStatus.rawValue &&
        lhs.task.state == rhs.task.state &&
        lhs.task.executionState == rhs.task.executionState &&
        lhs.task.codexRunning == rhs.task.codexRunning &&
        lhs.task.timestamps.completedAt == rhs.task.timestamps.completedAt &&
        // `observedAt` changes on every snapshot poll but nothing in this tab
        // renders it; including it rebuilt the whole transcript tree every 2 s.
        lhs.task.providerDisplayName == rhs.task.providerDisplayName &&
        lhs.task.executionMode == rhs.task.executionMode
    }

    var body: some View {
        // Cache only parent snapshot inputs. The live feed owns a separate observation
        // boundary so message publications cannot be skipped by this equality check.
        ActivityContentView(task: task, service: service)
    }
}

/// Converts the high-frequency AppKit live-scroll stream into the two states the UI needs.
/// `nil` means the notification was a duplicate and must not invalidate SwiftUI state.
struct ActivityScrollTransition {
    private(set) var last: Bool? = nil

    mutating func update(_ atBottom: Bool) -> Bool? {
        guard last != atBottom else { return nil }
        last = atBottom
        return atBottom
    }
}

private struct ActivityContentView: View {
    let task: ObservedTask
    @StateObject private var feed: ActivityStore
    @State private var following = true
    @State private var newActivity = false
    @State private var loadingEarlier = false
    @State private var scrollScheduled = false
    /// Bumped to ask the AppKit-backed scroll probe to reveal the transcript
    /// bottom. This never asks SwiftUI to resolve a lazy row id at the bottom,
    /// which would measure every preceding variable-height row.
    @State private var bottomScrollSignal = 0

    init(task: ObservedTask, service: (any ActivityServing)?) {
        self.task = task
        _feed = StateObject(wrappedValue: ActivityStore(taskRef: task.taskRef,
            executionRef: task.executionRef ?? "", service: service,
            terminal: Self.isTerminal(task)))
    }

    private static func isTerminal(_ task: ObservedTask) -> Bool {
        let terminalStates = ["COMPLETED", "FAILED", "CANCELLED", "STOPPED"]
        if task.timestamps.completedAt != nil || terminalStates.contains(task.state) ||
            terminalStates.contains(task.executionState) {
            return true
        }
        // A result is terminal only when it carries a terminal outcome. A blocked or
        // retry-required presentation state alone can still represent active work.
        guard let resultStatus = task.exactResult?.status else { return false }
        guard ["completed", "failed", "cancelled"].contains(task.monitorStatus.rawValue) else { return false }
        return ["PASS", "FAILED", "CANCELLED"].contains(resultStatus)
    }

    private var operations: [HostOperation] {
        task.hostOperations.filter { $0.executionRef == task.executionRef }
            .sorted { ($0.startedAt ?? "") < ($1.startedAt ?? "") }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "text.bubble")
                Text("Execution activity").font(DS.Font.metaEmphasis)
                Spacer()
                ActivitySyncLabel(status: feed.syncStatus)
            }
            .foregroundStyle(DS.Palette.textSecondary)
            .padding(.horizontal, 24).padding(.vertical, 12)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 24) {
                        if let notice = feed.notice {
                            Text(notice).font(DS.Font.meta).foregroundStyle(DS.Palette.textSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        if feed.olderCursor != nil {
                            Button("Load earlier feedback") {
                                following = false
                                loadingEarlier = true
                                let anchor = feed.messages.first?.id
                                Task {
                                    await feed.refresh(older: true)
                                    if let anchor { proxy.scrollTo(anchor, anchor: .top) }
                                    DispatchQueue.main.async { loadingEarlier = false }
                                }
                            }
                            .buttonStyle(.plain).foregroundStyle(DS.Palette.accent)
                            .disabled(feed.loading || feed.reachedLimit)
                        }
                        if feed.messages.isEmpty && feed.notice == nil {
                            Text(feed.loading ? "Loading execution feedback…" : "No feedback has been recorded for this execution yet.")
                                .font(DS.Font.meta).foregroundStyle(DS.Palette.textTertiary)
                        }
                        ForEach(feed.messages) { message in
                            ActivityMessageView(message: message,
                                                providerName: task.providerDisplayName)
                                .equatable().id(message.id)
                        }
                        if !operations.isEmpty {
                            DisclosureGroup {
                                VStack(alignment: .leading, spacing: 12) {
                                    ForEach(operations) { operation in
                                        HStack(alignment: .top, spacing: 8) {
                                            Image(systemName: operation.completedAt == nil ? "terminal" :
                                                (operation.exitCode == 0 ? "checkmark.circle" : "exclamationmark.circle"))
                                                .foregroundStyle(DS.Palette.textTertiary)
                                            VStack(alignment: .leading, spacing: 3) {
                                                Text(operation.operation).font(DS.Font.metaEmphasis)
                                                Text("\(operation.resultState) · \(operation.host)" +
                                                     (operation.exitCode.map { " · exit \($0)" } ?? ""))
                                                    .font(DS.Font.micro).foregroundStyle(DS.Palette.textSecondary)
                                            }
                                            Spacer()
                                            Text(RelativeTime.clock(TimestampParser.date(from: operation.startedAt)))
                                                .font(DS.Font.mono(10)).foregroundStyle(DS.Palette.textTertiary)
                                        }
                                    }
                                    if task.hostOperationsHasMore {
                                        Text("Showing the latest 20 tool activities.")
                                            .font(DS.Font.micro).foregroundStyle(DS.Palette.textTertiary)
                                    }
                                }.padding(.top, 8)
                            } label: {
                                Text("Tool activity · \(operations.count)").font(DS.Font.metaEmphasis)
                            }
                        }
                        if let result = task.exactResult {
                            VStack(alignment: .leading, spacing: 8) {
                                Text("Execution result · \(result.status)").font(DS.Font.metaEmphasis)
                                if let summary = result.summary, !summary.isEmpty {
                                    ActivityTextBody(text: summary)
                                }
                            }
                        }
                        Text("Recorded feedback · execution status is shown above")
                            .font(DS.Font.micro).foregroundStyle(DS.Palette.textTertiary)
                        Color.clear.frame(height: 1)
                    }
                    .frame(maxWidth: ActivityMarkdownView.readingWidth, alignment: .leading)
                    .padding(.horizontal, 32).padding(.top, 16).padding(.bottom, 32)
                    .frame(maxWidth: .infinity)
                    .background(ActivityScrollObserver(bottomSignal: bottomScrollSignal) { atBottom in
                        if following != atBottom { following = atBottom }
                        if atBottom { newActivity = false }
                    })
                }
                .overlay(alignment: .bottomTrailing) {
                    if !following {
                        Button {
                            following = true; newActivity = false
                            requestBottomScroll()
                        } label: {
                            Label(newActivity ? "New activity" : "Jump to latest", systemImage: "arrow.down")
                                .font(DS.Font.meta)
                        }
                        .buttonStyle(.bordered).padding(16)
                    }
                }
                .onChange(of: feed.messages) { _ in
                    guard !loadingEarlier else { return }
                    followUpdates()
                }
                .onChange(of: operations.map { "\($0.id):\($0.resultState):\($0.completedAt ?? "")" }) { _ in
                    followUpdates()
                }
                .onChange(of: task.exactResult?.receivedAt) { _ in followUpdates() }
            }
        }
        .task { await feed.run() }
        .onChange(of: task.monitorStatus) { _ in
            feed.updateTerminal(Self.isTerminal(task))
        }
        .onDisappear { feed.stop() }
    }

    private func followUpdates() {
        if following {
            requestBottomScroll()
        } else {
            newActivity = true
        }
    }

    /// Coalesces burst updates into one scroll request per run-loop turn. The
    /// actual scrolling runs in AppKit, so SwiftUI never has to measure the
    /// lazy transcript to resolve a bottom anchor.
    private func requestBottomScroll() {
        guard !scrollScheduled else { return }
        scrollScheduled = true
        DispatchQueue.main.async {
            if following { bottomScrollSignal &+= 1 }
            scrollScheduled = false
        }
    }
}

private struct ActivityMessageView: View, Equatable {
    let message: ActivityMessage
    let providerName: String
    private var preferences = TypographyPreferences()
    @State private var toolExpanded = false

    init(message: ActivityMessage, providerName: String) {
        self.message = message
        self.providerName = providerName
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.message == rhs.message && lhs.providerName == rhs.providerName &&
        lhs.preferences.style == rhs.preferences.style
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Rectangle().fill(DS.Palette.border).frame(height: 1)
            HStack(spacing: 8) {
                Text(message.kind == "result"
                     ? "\(providerName) · Final response"
                     : providerName)
                    .font(DS.Font.metaEmphasis)
                Text(RelativeTime.clock(message.date))
                    .font(DS.Font.mono(10)).foregroundStyle(DS.Palette.textTertiary)
            }
            if let tool = message.toolOutput {
                ActivityCollapsibleBodyView(summary: tool, expanded: $toolExpanded,
                                            text: message.text)
            } else if let prepared = message.formattedText {
                ActivityMarkdownView(text: message.text, prepared: prepared).equatable()
            } else {
                // Defensive: a body that was not prepared must never construct
                // MarkdownContent inside this row's body.
                ActivityTextBody(text: message.text)
            }
            if message.truncated {
                Text("Message shortened to 16 KB").font(DS.Font.micro).foregroundStyle(DS.Palette.textTertiary)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Thinking, large tool calls and tool returns are evidence, not reading
/// material. They stay collapsed to a one-line summary until the user asks for
/// the full body; the collapsed row never touches MarkdownUI.
private struct ActivityCollapsibleBodyView: View {
    let summary: ToolOutputSummary
    @Binding var expanded: Bool
    let text: String

    private var tint: Color {
        summary.kind.isError ? DS.Palette.error : DS.Palette.textSecondary
    }

    private var symbol: String {
        switch summary.kind {
        case .thinking: return "brain"
        case .toolCall: return "wrench.and.screwdriver"
        case .longText: return "text.alignleft"
        case .error: return "exclamationmark.triangle"
        case .result, .output: return "terminal"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                expanded.toggle()
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: symbol)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(tint)
                    Text(summary.title)
                        .font(DS.Font.metaEmphasis)
                        .foregroundStyle(tint)
                    Text(summary.preview)
                        .font(DS.Font.mono(11))
                        .foregroundStyle(DS.Palette.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 8)
                    Text(summary.sizeText)
                        .font(DS.Font.micro)
                        .monospacedDigit()
                        .foregroundStyle(DS.Palette.textTertiary)
                        .fixedSize()
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(DS.Palette.textTertiary)
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                }
                .padding(.horizontal, 10)
                .frame(height: 30)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(expanded ? "Collapse this block" : "Show the complete block")
            .accessibilityLabel("\(summary.title). \(summary.preview). \(summary.sizeText)")
            .accessibilityValue(expanded ? "Expanded" : "Collapsed")

            if expanded {
                // The full body is parsed only after the user expands the card.
                // Tool parameters and oversized bodies stay plain monospaced
                // text: a 16 KB return must never become a MarkdownUI tree.
                Group {
                    if summary.kind == .toolCall || summary.kind == .longText ||
                        text.utf8.count > ActivityContentPolicy.plainTextRenderLimit {
                        ActivityPlainTextView(text: text,
                                              monospaced: summary.kind.prefersMonospacedBody)
                    } else {
                        DeferredActivityMarkdownView(
                            text: text, monospaced: summary.kind.prefersMonospacedBody)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 10)
                .overlay(alignment: .top) {
                    Rectangle().fill(DS.Palette.divider).frame(height: 1)
                }
            }
        }
        .background(RoundedRectangle(cornerRadius: 6).fill(DS.Palette.surfaceSecondary))
        .overlay(RoundedRectangle(cornerRadius: 6)
            .strokeBorder(summary.kind.isError ? DS.Palette.error.opacity(0.35) : DS.Palette.border,
                          lineWidth: 1))
    }
}

private struct ActivitySyncLabel: View {
    @ObservedObject var status: ActivitySyncStatus
    var body: some View {
        Text(status.lastFetch.map { "Synced \(RelativeTime.clock($0)) · ~2s" } ?? "Waiting for activity")
            .font(DS.Font.micro).foregroundStyle(DS.Palette.textTertiary)
    }
}

/// Observe user scrolling without changing NSScrollView's delegate or handling input.
/// Publish only a bottom/not-bottom transition, never every pixel of scrolling.
///
/// The same probe performs "follow the latest" scrolling. Doing it through
/// AppKit keeps `ScrollViewProxy.scrollTo` away from the bottom of a lazy
/// transcript, where it forces SwiftUI to measure every preceding row.
private struct ActivityScrollObserver: NSViewRepresentable {
    var bottomSignal: Int
    let changed: (Bool) -> Void

    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ nsView: Probe, context: Context) {
        nsView.changed = changed
        nsView.applyBottomSignal(bottomSignal)
    }
    static func dismantleNSView(_ nsView: Probe, coordinator: ()) { nsView.disconnect() }

    final class Probe: NSView {
        var changed: ((Bool) -> Void)?
        private var observer: NSObjectProtocol?
        private var transition = ActivityScrollTransition()
        private var lastBottomSignal: Int?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            disconnect()
            guard window != nil else { return }
            DispatchQueue.main.async { [weak self] in self?.connect() }
        }
        private func connect() {
            guard observer == nil, let scroll = enclosingScrollView else { return }
            observer = NotificationCenter.default.addObserver(forName: NSScrollView.didLiveScrollNotification,
                object: scroll, queue: .main) { [weak self, weak scroll] _ in
                    guard let self, let scroll, let document = scroll.documentView else { return }
                    let bottom = document.bounds.maxY - scroll.contentView.bounds.maxY < 40
                    if let value = self.transition.update(bottom) { self.changed?(value) }
                }
            // The first signal can arrive before the probe is in a scroll view.
            if lastBottomSignal != nil { scrollToBottom(attempts: 3) }
        }

        func applyBottomSignal(_ signal: Int) {
            guard lastBottomSignal != signal else { return }
            lastBottomSignal = signal
            DispatchQueue.main.async { [weak self] in self?.scrollToBottom(attempts: 3) }
        }

        /// A lazy stack may only know the height of the rows it has realised, so
        /// two follow-up passes let the scroll view extend to the true bottom as
        /// more rows materialise. Each pass is O(viewport), not O(messages).
        private func scrollToBottom(attempts: Int) {
            guard let scroll = enclosingScrollView, let document = scroll.documentView else { return }
            let clip = scroll.contentView
            // SwiftUI's document view is flipped; keep a guard for AppKit hosts.
            let target = document.isFlipped
                ? max(0, document.bounds.maxY - clip.bounds.height) : 0
            clip.setBoundsOrigin(NSPoint(x: clip.bounds.origin.x, y: target))
            scroll.reflectScrolledClipView(clip)
            guard attempts > 1 else { return }
            DispatchQueue.main.async { [weak self] in
                self?.scrollToBottom(attempts: attempts - 1)
            }
        }

        func disconnect() {
            if let observer { NotificationCenter.default.removeObserver(observer) }
            observer = nil
            transition = ActivityScrollTransition()
        }
        deinit { disconnect() }
    }
}
