import SwiftUI

struct DevicesSettingsView: View {
    @ObservedObject var monitor: MonitorStore
    @StateObject private var devices = DeviceConnectionStore()
    @StateObject private var nodeService = NodeServiceController()
    @State private var pairing: NearbyDevice?
    @State private var forgetting: NearbyDevice?

    var body: some View {
        LinearSettingsPage(title: "配对设备") {
            LinearPillButton(
                title: devices.scanning ? "扫描中…" : "扫描",
                systemImage: "arrow.clockwise",
                disabled: devices.scanning || devices.busyDeviceID != nil
            ) {
                Task { await devices.scan() }
            }
        } content: {
            if let error = devices.error, pairing == nil {
                Text(error)
                    .font(DS.Font.meta)
                    .foregroundStyle(DS.Palette.error)
            }

            LinearSettingsSection("本机节点") {
                localNodeRow
                if monitor.linkedDeviceID != nil {
                    LinearSettingsDivider(inset: 16)
                    LinearSettingsRow(
                        title: monitor.linkedDeviceName ?? "已连接设备",
                        meta: monitor.runtimeStatus.connection
                    ) {
                        LinearPillButton(title: "断开") {
                            monitor.disconnectPairedDevice()
                        }
                    }
                }
            }

            LinearSettingsSection("已配对") {
                if devices.paired.isEmpty {
                    Text("暂无已配对设备")
                        .font(DS.Font.meta)
                        .foregroundStyle(DS.Palette.textTertiary)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 14)
                } else {
                    ForEach(Array(devices.paired.enumerated()), id: \.element.id) { idx, device in
                        if idx > 0 { LinearSettingsDivider(inset: 16) }
                        deviceRow(device)
                    }
                }
            }

            LinearSettingsSection("局域网发现") {
                if devices.nearby.isEmpty {
                    Text("未发现局域网设备")
                        .font(DS.Font.meta)
                        .foregroundStyle(DS.Palette.textTertiary)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 14)
                } else {
                    ForEach(Array(devices.nearby.enumerated()), id: \.element.id) { idx, device in
                        if idx > 0 { LinearSettingsDivider(inset: 16) }
                        deviceRow(device)
                    }
                }
            }
        }
        .task {
            while !Task.isCancelled {
                nodeService.refresh()
                await devices.scan()
                try? await Task.sleep(nanoseconds: 8_000_000_000)
            }
        }
        .sheet(item: $pairing, onDismiss: { devices.cancel() }) { device in
            PairDeviceSheet(device: device, devices: devices, monitor: monitor)
        }
        .confirmationDialog("移除 \(forgetting?.displayName ?? "设备")？", isPresented: Binding(
            get: { forgetting != nil }, set: { if !$0 { forgetting = nil } }), titleVisibility: .visible) {
            if let device = forgetting {
                Button("移除配对", role: .destructive) {
                    Task { await devices.forget(device, monitor: monitor) }
                }
            }
            Button("取消", role: .cancel) { forgetting = nil }
        }
    }

    private var isManualModeOnly: Bool {
        monitor.linkedDeviceID == nil && !monitor.endpointText.isEmpty
    }

    private var localNodeRow: some View {
        let suppressedInManual: Bool = {
            guard isManualModeOnly else { return false }
            switch nodeService.state {
            case .requiresApproval(_), .failed(_), .notInstalled, .disabled: return true
            default: return false
            }
        }()

        let badgeColor: Color = {
            if suppressedInManual { return DS.Palette.textTertiary }
            switch nodeService.state {
            case .running: return DS.Palette.success
            case .degraded(_): return DS.Palette.warning
            case .failed(_), .requiresApproval(_): return DS.Palette.error
            default: return DS.Palette.textTertiary
            }
        }()

        return LinearSettingsRow(
            title: "此 Mac · Loop 节点服务",
            badge: suppressedInManual ? "手动连接模式" : nodeService.state.label,
            badgeColor: badgeColor
        ) {
            if !suppressedInManual {
                switch nodeService.state {
                case .running:
                    LinearPillButton(title: "停用") { nodeService.disable() }
                case .degraded(_):
                    LinearPillButton(title: "刷新") { nodeService.refresh() }
                case .requiresApproval(_), .failed(_), .disabled, .notInstalled:
                    LinearPillButton(title: nodeService.state == .notInstalled ? "启用" : "重试", style: .primary) {
                        nodeService.installAndEnable()
                    }
                case .starting:
                    ProgressView().controlSize(.small)
                }
            }
        }
    }

    private func deviceRow(_ device: NearbyDevice) -> some View {
        LinearSettingsRow(
            title: device.displayName,
            meta: deviceStatus(device),
            badgeColor: device.identityMismatch ? DS.Palette.error : DS.Palette.textTertiary
        ) {
            HStack(spacing: 8) {
                if devices.busyDeviceID == device.id {
                    ProgressView().controlSize(.small)
                } else if monitor.linkedDeviceID == device.id {
                    Text("当前连接")
                        .font(DS.Font.mono(10.5))
                        .foregroundStyle(DS.Palette.success)
                } else {
                    LinearPillButton(
                        title: device.paired ? "连接" : "配对",
                        style: device.paired ? .secondary : .primary,
                        disabled: !device.online || device.identityMismatch || devices.busyDeviceID != nil || (!device.paired && !devices.backendReady)
                    ) {
                        devices.clearError()
                        if device.paired {
                            devices.connect(device, monitor: monitor)
                        } else {
                            pairing = device
                        }
                    }
                }

                if device.paired {
                    LinearIconButton(
                        systemImage: "trash",
                        destructive: true,
                        disabled: devices.busyDeviceID != nil,
                        help: "移除配对"
                    ) {
                        forgetting = device
                    }
                }
            }
        }
    }

    private func deviceStatus(_ device: NearbyDevice) -> String {
        if device.identityMismatch { return "设备身份已变更" }
        if devices.busyDeviceID == device.id { return devices.phase ?? "连接中…" }
        if monitor.linkedDeviceID == device.id { return monitor.runtimeStatus.connection }
        return device.online ? (device.paired ? "在线" : "可配对") : "离线"
    }
}

private struct PairDeviceSheet: View {
    let device: NearbyDevice
    @ObservedObject var devices: DeviceConnectionStore
    @ObservedObject var monitor: MonitorStore
    @Environment(\.dismiss) private var dismiss
    @State private var pin = ""
    @FocusState private var codeFocused: Bool
    private var alreadyPaired: Bool { devices.paired.contains { $0.id == device.id } }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("\(alreadyPaired ? "连接" : "配对") \(device.displayName)")
                .interfaceFont(size: 16, weight: .semibold)
                .foregroundStyle(DS.Palette.textPrimary)

            if !alreadyPaired {
                LinearInlineSecureField(placeholder: "4 位配对码", text: $pin, width: 160) {
                    connect()
                }
                .focused($codeFocused)
                .disabled(devices.busyDeviceID != nil)
                .onChange(of: pin) { value in
                    pin = String(value.filter { $0.isASCII && $0.isNumber }.prefix(4))
                }
            }

            if let phase = devices.phase {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(phase).font(DS.Font.meta).foregroundStyle(DS.Palette.textSecondary)
                }
            }

            if let error = devices.error {
                Text(error)
                    .font(DS.Font.meta)
                    .foregroundStyle(DS.Palette.error)
            }

            HStack(spacing: 8) {
                Spacer()
                LinearPillButton(title: "取消") {
                    pin = ""
                    devices.cancel()
                    dismiss()
                }
                LinearPillButton(
                    title: alreadyPaired ? "连接" : "确认配对",
                    style: .primary,
                    disabled: (!alreadyPaired && pin.count != 4) || devices.busyDeviceID != nil
                ) {
                    connect()
                }
            }
        }
        .padding(24)
        .frame(width: 320)
        .background(DS.Palette.surface)
        .onAppear { codeFocused = true }
        .onChange(of: devices.connectedDeviceID) { id in if id == device.id { dismiss() } }
        .onDisappear { pin = "" }
    }

    private func connect() {
        guard (alreadyPaired || pin.count == 4), devices.busyDeviceID == nil else { return }
        devices.connect(device, pin: alreadyPaired ? nil : pin, monitor: monitor)
        pin = ""
    }
}

