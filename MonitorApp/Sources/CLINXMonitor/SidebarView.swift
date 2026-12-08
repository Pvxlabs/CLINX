import SwiftUI

/// Level 1 navigation: New Task + All Conversations rail.
struct SidebarView: View {
    @ObservedObject var store: MonitorStore
    let rail: Bool
    var onNavigate: () -> Void = {}

    var body: some View {
        let counts = store.counts
        VStack(alignment: rail ? .center : .leading, spacing: 4) {
            if rail {
                Spacer().frame(height: 6)
                NewTaskRailButton(active: store.selectedRef == nil) {
                    store.clearSelection()
                }
                SidebarItemView(store: store, view: .recent, rail: true, count: counts[.recent] ?? 0, onNavigate: onNavigate)
                Spacer()
            } else {
                Text("对话")
                    .interfaceFont(size: 11.5, weight: .medium)
                    .foregroundStyle(DS.Palette.textTertiary)
                    .padding(.horizontal, 8)
                    .padding(.top, 4)
                    .padding(.bottom, 4)

                SidebarItemView(store: store, view: .recent, rail: false, count: counts[.recent] ?? 0, onNavigate: onNavigate)

                if !store.hostOptions.isEmpty {
                    Text("Hosts")
                        .interfaceFont(size: 11.5, weight: .medium)
                        .foregroundStyle(DS.Palette.textTertiary)
                        .padding(.horizontal, 8)
                        .padding(.top, 16)
                        .padding(.bottom, 4)

                    ForEach(store.hostOptions) { host in
                        HostRow(store: store, host: host, onNavigate: onNavigate)
                    }
                }

                Spacer(minLength: 12)
            }
        }
        .padding(.horizontal, rail ? 6 : 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: rail ? .top : .topLeading)
    }
}

private struct NewTaskRailButton: View {
    let active: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "square.and.pencil")
                .font(.system(size: 15, weight: .medium))
                .frame(width: 36, height: 34)
                .foregroundStyle(active ? DS.Palette.textPrimary : DS.Palette.textSecondary)
                .background(RoundedRectangle(cornerRadius: 8)
                    .fill(active ? DS.Palette.selection : (hovering ? DS.Palette.hover : .clear)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help("新建任务")
        .accessibilityLabel("新建任务")
    }
}

private struct SidebarItemView: View {
    @ObservedObject var store: MonitorStore
    let view: MonitorView
    let rail: Bool
    let count: Int
    let onNavigate: () -> Void

    @State private var hovering = false

    private var active: Bool {
        if rail && view == .recent {
            return store.selectedRef != nil
        }
        return store.view == view
    }

    var body: some View {
        Button {
            store.view = view
            store.timeWindow = .all
            onNavigate()
        } label: {
            if rail {
                glyph(size: 15)
                    .frame(width: 36, height: 34)
                    .foregroundStyle(active ? DS.Palette.textPrimary : DS.Palette.textSecondary)
                    .background(RoundedRectangle(cornerRadius: 8)
                        .fill(active ? DS.Palette.selection : (hovering ? DS.Palette.hover : .clear)))
                    .contentShape(Rectangle())
            } else {
                HStack(spacing: 10) {
                    glyph(size: 14)
                        .frame(width: 16)
                        .foregroundStyle(active ? DS.Palette.textPrimary : DS.Palette.textSecondary)
                    Text(view.navigationTitle)
                        .interfaceFont(size: 13, weight: .medium)
                        .foregroundStyle(active ? DS.Palette.textPrimary : DS.Palette.textSecondary)
                    Spacer(minLength: 6)
                    Text("\(count)")
                        .font(DS.Font.metaEmphasis)
                        .monospacedDigit()
                        .foregroundStyle(DS.Palette.textTertiary)
                }
                .padding(.leading, 8)
                .padding(.trailing, DS.Metric.sidebarCountTrailingInset)
                .frame(height: DS.Metric.sidebarItemHeight)
                .background(RoundedRectangle(cornerRadius: 6)
                    .fill(active ? DS.Palette.selection : (hovering ? DS.Palette.hover : .clear)))
                .contentShape(Rectangle())
            }
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(rail ? "\(view.navigationTitle) (\(count))" : "⌘\(view.shortcutIndex)")
        .accessibilityLabel("\(view.navigationTitle), \(count) conversations")
    }

    @ViewBuilder private func glyph(size: CGFloat) -> some View {
        switch view {
        case .blocked: Image(systemName: "minus.circle").font(.system(size: size, weight: .medium))
        case .failed: Image(systemName: "xmark.square").font(.system(size: size, weight: .medium))
        case .completed: Image(systemName: "checkmark.circle").font(.system(size: size, weight: .medium))
        case .active: Image(systemName: "waveform.path.ecg").font(.system(size: size, weight: .medium))
        case .recent: Image(systemName: "bubble.left.and.bubble.right").font(.system(size: size, weight: .medium))
        }
    }
}

private struct HostRow: View {
    @ObservedObject var store: MonitorStore
    let host: FilterOption
    let onNavigate: () -> Void

    private var active: Bool { store.hostFilter == host.name }

    var body: some View {
        Button {
            store.hostFilter = active ? nil : host.name
            onNavigate()
        } label: {
            HStack(spacing: 8) {
                Circle().fill(DS.Palette.success).frame(width: 6, height: 6)
                Text(host.name)
                    .font(DS.Font.mono(11))
                    .foregroundStyle(DS.Palette.textSecondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text("\(host.count)")
                    .font(DS.Font.micro)
                    .monospacedDigit()
                    .foregroundStyle(DS.Palette.textTertiary)
            }
            .padding(.horizontal, 8)
            .frame(height: 24)
            .background(RoundedRectangle(cornerRadius: 5)
                .fill(active ? DS.Palette.selection : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(active ? "Clear host filter" : "Filter by host \(host.name)")
    }
}
