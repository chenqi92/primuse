import SwiftUI
import PrimuseKit

/// DLNA Renderer 模式的设置面 ── 开关 + 实时状态与信号链路透视 + 高频柔化调音 + 控制端设备。
struct DLNARendererSettingsView: View {
    @Environment(DLNARendererService.self) private var renderer
    @AppStorage("dlna.rendererEnabled") private var enabled: Bool = false
    @AppStorage("dlna.keepAlive") private var keepAlive: Bool = false
    @AppStorage(DLNAReceiverTrebleRollOff.storageKey)
    private var trebleRollOffRaw: String = DLNAReceiverTrebleRollOff.off.rawValue
    @State private var isRenaming = false
    @State private var receiverName = ""
    @State private var showsSignalPath = true

    private var selectedRollOff: Binding<DLNAReceiverTrebleRollOff> {
        Binding(
            snapshot: DLNAReceiverTrebleRollOff(rawValue: trebleRollOffRaw) ?? .off,
            set: { newValue in
                trebleRollOffRaw = newValue.rawValue
                renderer.setTrebleRollOff(newValue)
            }
        )
    }

    var body: some View {
        Form {
            Section {
                Button {
                    receiverName = renderer.friendlyName
                    isRenaming = true
                } label: {
                    LabeledContent("source_name") {
                        Text(renderer.friendlyName)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .foregroundStyle(.primary)
                }
                Toggle(isOn: $enabled) {
                    SettingsInfoLabel("settings_dlna_enable") {
                        Text("settings_dlna_footer")
                    }
                }
                .settingsAnchor("dlna.enabled")
                .onChange(of: enabled) { _, new in
                    if new { renderer.start() } else { renderer.stop() }
                }

                if enabled, let song = renderer.activeReceivingSong {
                    Button {
                        withAnimation(.snappy(duration: 0.2)) {
                            showsSignalPath.toggle()
                        }
                    } label: {
                        receivingSongRow(song)
                    }
                    .buttonStyle(.plain)

                    if showsSignalPath {
                        signalPathRows(renderer.signalPathSnapshot, hasActiveStream: true)
                    }
                } else if enabled {
                    if !renderer.statusText.isEmpty {
                        HStack {
                            Image(systemName: "dot.radiowaves.left.and.right")
                                .foregroundStyle(.green)
                            Text(renderer.statusText)
                                .font(.subheadline)
                                .lineLimit(2)
                        }
                    }
                    signalPathRows(renderer.signalPathSnapshot, hasActiveStream: false)
                }
            }

            Section {
                Picker(selection: selectedRollOff) {
                    Text("settings_dlna_rolloff_off").tag(DLNAReceiverTrebleRollOff.off)
                    Text("settings_dlna_rolloff_gentle").tag(DLNAReceiverTrebleRollOff.gentle)
                    Text("settings_dlna_rolloff_warm").tag(DLNAReceiverTrebleRollOff.warm)
                } label: {
                    SettingsInfoLabel("settings_dlna_treble_rolloff") {
                        Text("settings_dlna_treble_rolloff_info")
                        Text("settings_dlna_treble_rolloff_tip")
                    }
                }
                .settingsAnchor("dlna.trebleRollOff")
                .disabled(!enabled)

                Toggle(isOn: $keepAlive) {
                    SettingsInfoLabel("settings_dlna_keepalive") {
                        Text("settings_dlna_keepalive_footer")
                    }
                }
                .settingsAnchor("dlna.keepAlive")
                .disabled(!enabled)
                .onChange(of: keepAlive) { _, new in
                    renderer.setKeepAliveInBackground(new)
                }
            }

            if renderer.isRunning {
                Section(String(localized: "settings_dlna_devices_section")) {
                    if renderer.connectedDevices.isEmpty {
                        Text(String(localized: "settings_dlna_devices_empty"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(renderer.connectedDevices) { device in
                            deviceRow(device)
                        }
                    }
                }
                .settingsAnchor("dlna.devices")
            }
        }
        .navigationTitle("settings_dlna_section")
        .navigationBarTitleDisplayMode(.inline)
        .alert("source_name", isPresented: $isRenaming) {
            TextField("source_name", text: $receiverName)
            Button("cancel", role: .cancel) { }
            Button("save") { renderer.setFriendlyName(receiverName) }
        }
        .task {
            if enabled && !renderer.isRunning { renderer.start() }
            renderer.setKeepAliveInBackground(keepAlive)
            renderer.setTrebleRollOff(DLNAReceiverTrebleRollOff(rawValue: trebleRollOffRaw) ?? .off)
        }
    }

    private func receivingSongRow(_ song: Song) -> some View {
        let subtitle = [song.artistName, song.albumTitle]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
        return HStack(spacing: 10) {
            CachedArtworkView(
                coverRef: song.coverArtFileName,
                songID: song.id,
                size: 42,
                cornerRadius: 8,
                sourceID: song.sourceID,
                loadsHighResolution: false,
                revisionToken: song.coverArtFileName == nil ? 0 : 1
            )
            .id("\(song.id)-\(song.coverArtFileName ?? "")")
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(song.title)
                        .font(.subheadline)
                        .fontWeight(.medium)
                        .lineLimit(1)
                        .layoutPriority(1)
                    if let badge = renderer.activeProtocolBadge {
                        let label = renderer.openHomeQueueCount > 1
                            ? "\(badge) · \(renderer.openHomeQueueCount)"
                            : badge
                        Text(label)
                            .font(.caption2)
                            .fontWeight(.semibold)
                            .monospacedDigit()
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.accentColor.opacity(0.14))
                            .foregroundStyle(.tint)
                            .clipShape(Capsule())
                    }
                }
                if !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                if let spec = renderer.activeAudioSpecText {
                    Text(spec)
                        .font(.caption2)
                        .monospacedDigit()
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            Image(systemName: showsSignalPath ? "chevron.up" : "point.3.connected.trianglepath.dotted")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .contentShape(Rectangle())
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private func signalPathRows(_ path: DLNAReceiverSignalPathSnapshot, hasActiveStream: Bool) -> some View {
        if hasActiveStream, let spec = path.sourceSpecText {
            let sourceValue = [path.transportProtocol, spec]
                .compactMap { $0 }
                .joined(separator: " · ")
            signalStageRow(
                icon: "waveform",
                tint: path.isSourceLossless ? .green : .orange,
                titleKey: "settings_dlna_path_source",
                value: sourceValue
            )
        }

        signalStageRow(
            icon: path.isBitPerfect ? "checkmark.seal.fill" : "slider.horizontal.3",
            tint: path.isBitPerfect ? .green : .cyan,
            titleKey: "settings_dlna_path_processing",
            value: processingStageLabel(path.processing)
        )

        signalStageRow(
            icon: "hifispeaker.fill",
            tint: hasActiveStream && path.isSampleRateMatched ? .green : .secondary,
            titleKey: "settings_dlna_path_output",
            value: outputStageLabel(path)
        )
    }

    private func signalStageRow(
        icon: String,
        tint: Color,
        titleKey: LocalizedStringKey,
        value: String
    ) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .font(.caption)
                .foregroundStyle(tint)
                .frame(width: 18)
            Text(titleKey)
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Text(value)
                .font(.caption)
                .monospacedDigit()
                .foregroundStyle(.primary)
                .lineLimit(1)
        }
    }

    private func processingStageLabel(_ stage: DLNAReceiverSignalPathSnapshot.ProcessingStage) -> String {
        switch stage {
        case .bitPerfectPCM:
            return String(localized: "settings_dlna_path_bit_perfect")
        case .bitPerfectDoP:
            return String(localized: "settings_dlna_path_dop")
        case .directTrebleRollOff(let rollOff):
            switch rollOff {
            case .gentle:
                return String(localized: "settings_dlna_path_direct_gentle")
            case .warm:
                return String(localized: "settings_dlna_path_direct_warm")
            case .off:
                return String(localized: "settings_dlna_path_bit_perfect")
            }
        case .effectsChain(let matched, let eqEnabled, let rollOff):
            var parts = [
                String(localized: matched ? "settings_dlna_path_effects_matched" : "settings_dlna_path_effects")
            ]
            if eqEnabled {
                parts.append("EQ")
            }
            if rollOff != .off {
                parts.append(String(format: "%.1f dB", rollOff.gainDB))
            }
            return parts.joined(separator: " · ")
        }
    }

    private func outputStageLabel(_ path: DLNAReceiverSignalPathSnapshot) -> String {
        let device = path.outputDeviceName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedDevice = (device?.isEmpty == false)
            ? device!
            : String(localized: "settings_dlna_path_system_output")
        if let hz = path.hardwareSampleRateHz {
            return "\(resolvedDevice) · \(DLNAReceiverSignalPathSnapshot.formatSampleRate(hz))"
        }
        return resolvedDevice
    }

    private func deviceRow(_ device: DLNARendererService.ConnectedDevice) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: device.isCasting ? "play.circle.fill" : "network")
                .font(.body)
                .foregroundStyle(device.isCasting ? .green : .secondary)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(device.name)
                        .font(.subheadline)
                        .fontWeight(.medium)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                        .layoutPriority(1)
                    if device.isCasting {
                        Text(String(localized: "dlna_device_casting"))
                            .font(.caption2)
                            .fontWeight(.semibold)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.green.opacity(0.14))
                            .foregroundStyle(.green)
                            .clipShape(Capsule())
                    }
                }
                Text(device.address)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                if let detail = device.clientDescription {
                    Text(detail)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
                Text(device.lastSeen.formatted(date: .omitted, time: .shortened))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
    }
}
