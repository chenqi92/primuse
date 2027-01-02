#if os(macOS)
import AppKit
import PrimuseKit
import SwiftUI

struct MacSTMCPView: View {
    @State private var controller = MCPServerController.shared
    @State private var portDraft = String(MCPServerController.shared.port)
    @Environment(\.scenePhase) private var phase
    @State private var revealsToken = false
    @State private var pendingGrant: MCPPermissionTier?
    @State private var asksToRotate = false
    @State private var showsRecentCalls = false
    @State private var copiedBadge: String?

    var body: some View {
        MacSTSection(
            String(localized: "mcp_server_section"),
            help: String(localized: "mcp_server_help") + "\n\n" + String(localized: "mcp_consent_detail")
        ) {
            MacSTGroup {
                MacSTRow(String(localized: "mcp_enable_toggle"), divider: false) {
                    MacSTToggle(isOn: Binding(
                        snapshot: controller.isEnabled,
                        set: { enabled in
                            if enabled { pendingGrant = .read } else { controller.disable() }
                        }
                    ))
                }
                .settingsAnchor("mcp.enabled")

                MacSTRow(String(localized: "mcp_status_label")) {
                    HStack(spacing: 8) {
                        Circle()
                            .fill(statusColor)
                            .frame(width: 8, height: 8)
                        Text(verbatim: statusText)
                            .font(.system(size: 12))
                            .foregroundStyle(PMColor.textMuted)
                            .lineLimit(4)
                    }
                }

                MacSTRow(String(localized: "mcp_endpoint_label"), block: true) {
                    actionRow {
                        Text(verbatim: controller.endpointURL)
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(PMColor.text)
                            .textSelection(.enabled)
                        MacSTButton(title: copyLabel(for: "endpoint", fallback: String(localized: "mcp_copy_endpoint")), systemImage: "doc.on.doc") {
                            copyToPasteboard(controller.endpointURL, tag: "endpoint")
                        }
                    }
                }

                MacSTRow(String(localized: "mcp_port_label")) {
                    HStack(spacing: 8) {
                        MacSTTextField(text: $portDraft, prompt: "18460", width: 96)
                        MacSTButton(title: String(localized: "mcp_port_apply")) {
                            if let parsed = Int(portDraft.trimmingCharacters(in: .whitespacesAndNewlines)) {
                                controller.setPort(parsed)
                                portDraft = String(controller.port)
                            } else {
                                portDraft = String(controller.port)
                            }
                        }
                    }
                }
                .settingsAnchor("mcp.port")
            }
        }
        .alert(
            sensitiveLabel(pendingGrant),
            isPresented: Binding(get: { pendingGrant != nil }, set: { if !$0 { pendingGrant = nil } }),
            presenting: pendingGrant
        ) { tier in
            Button(String(localized: "ai_consent_agree")) {
                if tier == .read { controller.enableWithConsent() } else { controller.setTier(tier, enabled: true) }
            }
            Button(String(localized: "cancel"), role: .cancel) {}
        } message: { tier in
            let scope = tier == .read ? String(localized: "mcp_tier_read_hint") : sensitiveLabel(tier)
            Text(verbatim: scope + "\n\n" + String(localized: "mcp_consent_detail"))
        }

        if controller.isEnabled {
            permissions
            authentication
            activity
        }
    }

    private var permissions: some View {
        MacSTSection(
            String(localized: "mcp_permissions_section"),
            help: String(localized: "mcp_permissions_help")
        ) {
            MacSTGroup {
                MacSTRow(
                    String(localized: "mcp_tier_read_title"),
                    hint: String(localized: "mcp_tier_read_hint"),
                    hintLineLimit: 5,
                    divider: false
                ) {
                    Image(systemName: "checkmark")
                        .foregroundStyle(PMColor.textMuted)
                }
                ForEach([MCPPermissionTier.history, .lyrics, .folders], id: \.self) { tier in
                    MacSTRow(sensitiveLabel(tier)) {
                        MacSTToggle(isOn: Binding(
                            snapshot: controller.allowedTiers.contains(tier),
                            set: { enabled in
                                if enabled { pendingGrant = tier } else { controller.setTier(tier, enabled: false) }
                            }
                        ))
                    }
                }

                MacSTRow(
                    String(localized: "mcp_tier_playback_title"),
                    hint: String(localized: "mcp_tier_playback_hint"), hintLineLimit: 4
                ) {
                    MacSTToggle(isOn: tierBinding(.playback))
                }

                MacSTRow(
                    String(localized: "mcp_tier_curate_title"),
                    hint: String(localized: "mcp_tier_curate_hint"), hintLineLimit: 4
                ) {
                    MacSTToggle(isOn: tierBinding(.curate))
                }

                MacSTRow(
                    String(localized: "mcp_tier_admin_title"),
                    hint: String(localized: "mcp_tier_admin_hint"), hintLineLimit: 4
                ) {
                    MacSTToggle(isOn: tierBinding(.admin))
                }
            }
            .settingsAnchor("mcp.permissions")
        }
    }

    private var authentication: some View {
        MacSTSection(
            String(localized: "mcp_auth_section"),
            help: String(localized: "mcp_token_hint")
        ) {
            MacSTGroup {
                MacSTRow(String(localized: "mcp_token_label"), divider: false) {
                    HStack(spacing: 8) {
                        Text(verbatim: "••••••••" + controller.authToken.suffix(6))
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(PMColor.text)
                        Button {
                            revealsToken.toggle()
                        } label: {
                            Image(systemName: revealsToken ? "eye.slash" : "eye")
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel(revealsToken ? Text("password_hide") : Text("password_show"))
                    }
                }
                .onChange(of: phase) { _, phase in
                    if phase != .active { revealsToken = false }
                }
                .onDisappear { revealsToken = false }
                .settingsAnchor("mcp.token")

                VStack(alignment: .leading, spacing: 8) {
                    if revealsToken {
                        Text(verbatim: controller.authToken)
                            .textSelection(.disabled)
                            .font(.system(size: 12, design: .monospaced))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    actionRow {
                        MacSTButton(title: copyLabel(for: "token", fallback: String(localized: "mcp_copy_token")), systemImage: "doc.on.doc") {
                            copyToPasteboard(controller.authToken, tag: "token")
                        }
                        MacSTButton(title: String(localized: "mcp_token_rotate"), systemImage: "arrow.clockwise") {
                            asksToRotate = true
                        }
                    }
                    actionRow {
                        MacSTButton(title: copyLabel(for: "config", fallback: String(localized: "mcp_copy_config")), systemImage: "curlybraces") {
                            copyToPasteboard(controller.clientConfigJSON, tag: "config")
                        }
                        MacSTButton(title: copyLabel(for: "curl", fallback: String(localized: "mcp_copy_curl")), systemImage: "terminal") {
                            copyToPasteboard(controller.curlTestCommand, tag: "curl")
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14)
                .padding(.bottom, 10)
            }
        }
        .alert(String(localized: "mcp_token_rotate"), isPresented: $asksToRotate) {
            Button(String(localized: "mcp_token_rotate"), role: .destructive) {
                revealsToken = false
                controller.rotateToken()
            }
            Button(String(localized: "cancel"), role: .cancel) {}
        } message: {
            Text(String(localized: "mcp_rotate_detail"))
        }
    }

    private func actionRow<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8, content: content).fixedSize()
            VStack(alignment: .leading, spacing: 8, content: content)
        }
    }

    private var activity: some View {
        MacSTSection(
            String(localized: "mcp_activity_section"),
            help: String(localized: "mcp_activity_help")
        ) {
            MacSTGroup {
                MacSTRow(String(localized: "mcp_active_sessions_label"), divider: false, block: true) {
                    actionRow {
                        Text(verbatim: "\(controller.activeSessionCount)")
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(PMColor.text)
                        MacSTButton(
                            title: showsRecentCalls
                                ? String(localized: "mcp_activity_hide")
                                : String(format: String(localized: "mcp_activity_show"), controller.recentInvocations.count),
                            systemImage: showsRecentCalls ? "chevron.up" : "chevron.down"
                        ) {
                            showsRecentCalls.toggle()
                        }
                        if !controller.recentInvocations.isEmpty {
                            MacSTButton(title: String(localized: "mcp_activity_clear"), systemImage: "trash") {
                                controller.clearRecentInvocations()
                            }
                        }
                    }
                }

                if showsRecentCalls {
                    if controller.recentInvocations.isEmpty {
                        Text(String(localized: "mcp_activity_empty"))
                            .font(.system(size: 12))
                            .foregroundStyle(PMColor.textMuted)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                    } else {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(controller.recentInvocations) { record in
                                HStack(spacing: 8) {
                                    Image(systemName: record.succeeded ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                        .font(.system(size: 11))
                                        .foregroundStyle(record.succeeded ? Color.green : Color.orange)
                                    Text(verbatim: record.toolName)
                                        .font(.system(size: 12, weight: .medium, design: .monospaced))
                                        .foregroundStyle(PMColor.text)
                                    if let code = record.errorCode {
                                        Text(verbatim: code)
                                            .font(.system(size: 11, design: .monospaced))
                                            .foregroundStyle(Color.orange)
                                    }
                                    Spacer(minLength: 8)
                                    Text(verbatim: "\(record.durationMilliseconds) ms")
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(PMColor.textMuted)
                                    Text(verbatim: record.timestamp.formatted(date: .omitted, time: .standard))
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(PMColor.textMuted)
                                }
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                    }
                }
            }
        }
    }

    private var statusColor: Color {
        switch controller.serverState {
        case .running: return .green
        case .starting: return .orange
        case .failed: return .red
        case .stopped: return .secondary
        }
    }

    private var statusText: String {
        switch controller.serverState {
        case .stopped:
            return String(localized: "mcp_status_stopped")
        case .starting:
            return String(localized: "mcp_status_starting")
        case .running(let port):
            return String(
                format: String(localized: "mcp_status_running_format"),
                Int(port),
                controller.activeToolCount
            )
        case .failed(let message):
            return String(format: String(localized: "mcp_status_failed_format"), message)
        }
    }

    private func sensitiveLabel(_ tier: MCPPermissionTier?) -> String {
        switch tier {
        case .history: String(localized: "mcp_history")
        case .lyrics: String(localized: "mcp_lyrics")
        case .folders: String(localized: "mcp_folders")
        default: String(localized: "mcp_enable_toggle")
        }
    }

    private func tierBinding(_ tier: MCPPermissionTier) -> Binding<Bool> {
        Binding(
            snapshot: controller.allowedTiers.contains(tier),
            set: { controller.setTier(tier, enabled: $0) }
        )
    }

    private func copyLabel(for tag: String, fallback: String) -> String {
        copiedBadge == tag ? String(localized: "mcp_copied_feedback") : fallback
    }

    private func copyToPasteboard(_ value: String, tag: String) {
        let pasteboard = NSPasteboard.general
        guard !value.isEmpty else { return }
        if tag == "endpoint" {
            pasteboard.clearContents()
        } else {
            pasteboard.prepareForNewContents(with: .currentHostOnly)
            pasteboard.setData(Data(), forType: .init("org.nspasteboard.ConcealedType"))
        }
        guard pasteboard.setString(value, forType: .string) else { return }
        copiedBadge = tag
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.5))
            if copiedBadge == tag { copiedBadge = nil }
        }
    }
}
#endif
