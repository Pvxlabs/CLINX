import Foundation
import SwiftUI

// MARK: - Managed jobs panel

/// Compact live view of a task's managed child jobs (`stage == "WAITING_JOBS"`).
///
/// Presentation only: every value comes from the canonical `jobs` projection on
/// `GET /v1/tasks/{ref}`. The panel never infers success and never invents progress.
struct ManagedJobsPanelView: View {
    let jobs: [ManagedJob]
    /// Optional host-side cancellation (`loop-job cancel --job <ref>`). `nil` hides
    /// the Stop control; the view stays a pure reader when no action is wired.
    var onCancel: (@MainActor (ManagedJob) async -> String?)?

    @State private var cancelTarget: ManagedJob?
    @State private var cancelling: Set<String> = []
    @State private var cancelError: String?

    init(jobs: [ManagedJob], onCancel: (@MainActor (ManagedJob) async -> String?)? = nil) {
        self.jobs = jobs
        self.onCancel = onCancel
    }

    private var activeJobs: [ManagedJob] { jobs.filter(\.isActive) }

    private var summary: String {
        let active = activeJobs.count
        if active > 0 { return "\(active) running · \(jobs.count) total" }
        let failed = jobs.filter { $0.status == .failed }.count
        if failed > 0 { return "\(failed) failed · \(jobs.count) total" }
        return jobs.count == 1 ? "1 job" : "\(jobs.count) jobs"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            header

            ForEach(jobs) { job in
                ManagedJobCardView(
                    job: job,
                    isCancelling: cancelling.contains(job.jobRef),
                    onStop: (onCancel != nil && job.isActive) ? { cancelTarget = job } : nil
                )
            }

            if let cancelError {
                HStack(spacing: 5) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 10))
                    Text(cancelError)
                        .font(DS.Font.meta)
                        .lineLimit(2)
                    Spacer(minLength: 0)
                    Button {
                        self.cancelError = nil
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 9, weight: .semibold))
                    }
                    .buttonStyle(.plain)
                    .focusable(false)
                    .help("Dismiss")
                }
                .foregroundStyle(DS.Palette.error)
                .padding(.top, 2)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: DS.Metric.blockerRadius)
            .fill(DS.Palette.surfaceSecondary.opacity(0.55)))
        .overlay(RoundedRectangle(cornerRadius: DS.Metric.blockerRadius)
            .strokeBorder(DS.Palette.border, lineWidth: 1))
        .alert("Stop job?",
               isPresented: Binding(get: { cancelTarget != nil },
                                    set: { if !$0 { cancelTarget = nil } }),
               presenting: cancelTarget) { job in
            Button("Stop Job", role: .destructive) { stop(job) }
            Button("Cancel", role: .cancel) { cancelTarget = nil }
        } message: { job in
            Text("Send SIGTERM/SIGKILL to “\(job.name)” (\(job.jobRef)) on the task host? "
                 + "The agent resumes once the job is cancelled.")
        }
    }

    private var header: some View {
        HStack(spacing: 7) {
            Image(systemName: "gearshape.2")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(DS.Palette.textSecondary)
            Text("MANAGED JOBS")
                .font(DS.Font.mono(9, weight: .semibold))
                .tracking(1)
                .foregroundStyle(DS.Palette.textSecondary)
            Text(summary)
                .font(DS.Font.monoMicro)
                .foregroundStyle(DS.Palette.textTertiary)
            Spacer(minLength: 0)
            if !activeJobs.isEmpty {
                HStack(spacing: 4) {
                    LayerSpinner(color: DS.Palette.running)
                        .frame(width: 10, height: 10)
                    Text("Jobs running")
                        .font(DS.Font.micro)
                        .foregroundStyle(DS.Palette.textSecondary)
                }
            }
        }
    }

    private func stop(_ job: ManagedJob) {
        guard let onCancel else { return }
        cancelError = nil
        cancelling.insert(job.jobRef)
        Task { @MainActor in
            let message = await onCancel(job)
            cancelling.remove(job.jobRef)
            cancelError = message
        }
    }
}

// MARK: - One job card

private struct ManagedJobCardView: View {
    let job: ManagedJob
    let isCancelling: Bool
    let onStop: (() -> Void)?

    @State private var paramsOpen = false
    @State private var metricsOpen = false
    @State private var logOpen = false

    private var status: ManagedJobStatus { job.status }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            header
            if job.progressFraction != nil || status.isActive {
                progress
            }
            if !job.paramRows.isEmpty {
                disclosure("Parameters", isOpen: $paramsOpen) {
                    keyValueGrid(job.paramRows)
                }
            }
            if !job.metricRows.isEmpty {
                disclosure("Metrics", isOpen: $metricsOpen) {
                    metricBadges(job.metricRows)
                }
            }
            if !job.expectedArtifacts.isEmpty {
                artifacts
            }
            if !job.logTail.isEmpty {
                disclosure("Log tail", isOpen: $logOpen) {
                    logTail
                }
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(DS.Palette.surface))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
            .strokeBorder(DS.Palette.border.opacity(0.9), lineWidth: 1))
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 7) {
            StatusGlyphView(glyph: status.glyph, color: status.color, size: 9)
            Text(status.label)
                .font(DS.Font.mono(9, weight: .semibold))
                .tracking(0.6)
                .foregroundStyle(status.color)
            Text(job.name)
                .font(DS.Font.bodyEmphasis)
                .foregroundStyle(DS.Palette.textPrimary)
                .lineLimit(1)
                .help(job.name)
            Spacer(minLength: 8)
            meta
        }
    }

    @ViewBuilder
    private var meta: some View {
        HStack(spacing: 8) {
            if let elapsed = job.elapsedText {
                metaText(elapsed, icon: "clock")
            }
            if status.isActive, let cpu = job.cpuText {
                metaText(cpu, icon: "cpu")
            }
            if status.isActive, let rss = job.rssText {
                metaText(rss, icon: "memorychip")
            }
            if status.isTerminal, let exit = job.exitCode {
                Text("exit \(exit)")
                    .font(DS.Font.mono(9.5, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(exit == 0 ? DS.Palette.success : DS.Palette.error)
            }
            if let onStop {
                stopButton(onStop)
            }
        }
    }

    private func metaText(_ text: String, icon: String) -> some View {
        HStack(spacing: 3) {
            Image(systemName: icon)
                .font(.system(size: 8.5))
            Text(text)
                .font(DS.Font.mono(9.5))
                .monospacedDigit()
        }
        .foregroundStyle(DS.Palette.textTertiary)
    }

    private func stopButton(_ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 3) {
                Image(systemName: "stop.circle")
                    .font(.system(size: 9.5))
                Text("Stop")
                    .font(DS.Font.mono(9, weight: .medium))
            }
            .foregroundStyle(DS.Palette.error)
            .padding(.horizontal, 6)
            .frame(height: 19)
            .background(RoundedRectangle(cornerRadius: 4)
                .fill(DS.Palette.error.opacity(0.10)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .disabled(isCancelling)
        .opacity(isCancelling ? 0.55 : 1)
        .help("Run loop-job cancel --job \(job.jobRef)")
    }

    // MARK: Progress

    @ViewBuilder
    private var progress: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                if status.isActive, job.progressFraction == nil {
                    ProgressView()
                        .controlSize(.mini)
                        .scaleEffect(0.7)
                        .frame(width: 12, height: 12)
                }
                Text(job.progressText ?? (status.isActive ? "Running…" : status.label))
                    .font(DS.Font.mono(9.5))
                    .foregroundStyle(DS.Palette.textSecondary)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            if let fraction = job.progressFraction {
                GeometryReader { geometry in
                    ZStack(alignment: .leading) {
                        Capsule().fill(DS.Palette.surfaceSecondary)
                        Capsule()
                            .fill(fraction >= 1 ? DS.Palette.success : DS.Palette.running)
                            .frame(width: max(0, geometry.size.width * fraction))
                    }
                }
                .frame(height: 4)
            }
        }
    }

    // MARK: Collapsible sections

    private func disclosure<Content: View>(_ title: String,
                                           isOpen: Binding<Bool>,
                                           @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                isOpen.wrappedValue.toggle()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 8, weight: .semibold))
                        .rotationEffect(.degrees(isOpen.wrappedValue ? 90 : 0))
                    Text(title.uppercased())
                        .font(DS.Font.mono(9, weight: .semibold))
                        .tracking(0.6)
                    Spacer(minLength: 0)
                }
                .foregroundStyle(DS.Palette.textTertiary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusable(false)
            .help(isOpen.wrappedValue ? "Collapse \(title)" : "Expand \(title)")

            if isOpen.wrappedValue { content() }
        }
    }

    private func keyValueGrid(_ rows: [ManagedJobDisplayRow]) -> some View {
        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 3) {
            ForEach(rows) { row in
                GridRow(alignment: .firstTextBaseline) {
                    Text(row.key)
                        .font(DS.Font.mono(9.5))
                        .foregroundStyle(DS.Palette.textTertiary)
                        .lineLimit(1)
                        .frame(minWidth: 92, alignment: .leading)
                    Text(row.value)
                        .font(DS.Font.mono(9.5))
                        .foregroundStyle(DS.Palette.textSecondary)
                        .textSelection(.enabled)
                        .lineLimit(3)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(7)
        .background(RoundedRectangle(cornerRadius: 5).fill(DS.Palette.surfaceSecondary.opacity(0.7)))
    }

    private func metricBadges(_ rows: [ManagedJobDisplayRow]) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 112), spacing: 6)],
                  alignment: .leading,
                  spacing: 6) {
            ForEach(rows) { row in
                VStack(alignment: .leading, spacing: 1) {
                    Text(row.key)
                        .font(DS.Font.mono(8.5))
                        .foregroundStyle(DS.Palette.textTertiary)
                        .lineLimit(1)
                    Text(row.value)
                        .font(DS.Font.mono(10, weight: .medium))
                        .foregroundStyle(DS.Palette.textPrimary)
                        .lineLimit(1)
                        .help(row.value)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
                .background(RoundedRectangle(cornerRadius: 5).fill(DS.Palette.surfaceSecondary))
            }
        }
    }

    // MARK: Artifacts

    private var artifacts: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("ARTIFACTS")
                .font(DS.Font.mono(9, weight: .semibold))
                .tracking(0.6)
                .foregroundStyle(DS.Palette.textTertiary)
            ForEach(job.expectedArtifacts) { artifact in
                HStack(spacing: 5) {
                    Image(systemName: artifact.ok ? "checkmark.circle.fill" : "circle.dashed")
                        .font(.system(size: 9))
                        .foregroundStyle(artifact.ok ? DS.Palette.success : DS.Palette.warning)
                    Text(artifact.displayName)
                        .font(DS.Font.mono(9.5))
                        .foregroundStyle(DS.Palette.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(artifact.path)
                    Spacer(minLength: 4)
                    if let bytes = artifact.bytesText {
                        Text(bytes)
                            .font(DS.Font.mono(9))
                            .monospacedDigit()
                            .foregroundStyle(DS.Palette.textTertiary)
                    } else {
                        Text(artifact.exists ? "empty" : "pending")
                            .font(DS.Font.mono(9))
                            .foregroundStyle(DS.Palette.textTertiary)
                    }
                }
            }
        }
    }

    // MARK: Log tail

    private var logTail: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                if let path = job.logPath, !path.isEmpty {
                    Text(path)
                        .font(DS.Font.mono(9))
                        .foregroundStyle(DS.Palette.textTertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(path)
                    CopyButton(text: path, label: "Copy path")
                }
                Spacer(minLength: 0)
                CopyButton(text: job.logTail, label: "Copy log")
            }
            ScrollView(.vertical) {
                Text(job.logTail)
                    .font(DS.Font.mono(9.5))
                    .foregroundStyle(DS.Palette.codeLogText)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 150)
            .padding(6)
            .background(RoundedRectangle(cornerRadius: 4).fill(DS.Palette.surfaceSecondary))
            .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(DS.Palette.divider, lineWidth: 1))
        }
    }
}

// MARK: - Host-side cancellation

/// Runs the documented agent-side `loop-job cancel` on the task's host.
/// Returns a human-readable error, or `nil` on success.
enum ManagedJobCancellation {
    static func cancel(_ job: ManagedJob, on target: ExecutionTarget) async -> String? {
        let ref = job.jobRef.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !ref.isEmpty else { return "This job has no job reference." }
        let escaped = ref.replacingOccurrences(of: "'", with: "'\\''")
        let script = "PATH=\"$HOME/.local/bin:/usr/local/bin:/usr/bin:/bin:$PATH\"; "
            + "loop-job cancel --job '\(escaped)'"

        let executable: String
        let arguments: [String]
        switch target {
        case .local:
            executable = "/bin/sh"
            arguments = ["-lc", script]
        case .ssh(let alias):
            executable = "/usr/bin/ssh"
            arguments = ["-o", "BatchMode=yes", "-o", "ConnectTimeout=6", "-T", alias, script]
        }

        let output = await Task.detached(priority: .userInitiated) {
            DispatchClient.runProcess(executable: executable, arguments: arguments, stdinData: nil)
        }.value

        if output.status == 0 { return nil }
        let error = output.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        return error.isEmpty ? "loop-job cancel exited \(output.status)" : error
    }
}
