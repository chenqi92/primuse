#if os(macOS)
import AppKit
import PrimuseKit
import SwiftUI

struct MacSTMCPView: View {
    @State private var controller = MCPServerController.shared
    @State private var portDraft = String(MCPServerController.shared.port)
    @State private var revealsToken = false
    @State private var showsRecentCalls = false
    @State private var copiedBadge: String?

    var body: some View {
        MacSTSection(
            String(localized: "mcp_server_section"),
            help: String(localized: "mcp_server_help")
        ) {
            MacSTGroup {
                MacSTRow(String(localized: "mcp_enable_toggle")) {
                    MacSTToggle(isOn: Binding(
                        get: { controller.isEnabled },
                        set: { controller.setEnabled($0) }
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
                            .lineLimit(2)
                    }
                }

                MacSTRow(String(localized: "mcp_endpoint_label")) {
                    HStack(spacing: 8) {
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

        MacSTSection(
            String(localized: "mcp_permissions_section"),
            help: String(localized: "mcp_permissions_help")
        ) {
            MacSTGroup {
                MacSTRow(
                    String(localized: "mcp_tier_read_title"),
                    hint: String(localized: "mcp_tier_read_hint")
                ) {
                    MacSTToggle(isOn: .constant(true))
                        .disabled(true)
                }

                MacSTRow(
                    String(localized: "mcp_tier_playback_title"),
                    hint: String(localized: "mcp_tier_playback_hint")
                ) {
                    MacSTToggle(isOn: tierBinding(.playback))
                }

                MacSTRow(
                    String(localized: "mcp_tier_curate_title"),
                    hint: String(localized: "mcp_tier_curate_hint")
                ) {
                    MacSTToggle(isOn: tierBinding(.curate))
                }

                MacSTRow(
                    String(localized: "mcp_tier_admin_title"),
                    hint: String(localized: "mcp_tier_admin_hint")
                ) {
                    MacSTToggle(isOn: tierBinding(.admin))
                }
            }
            .settingsAnchor("mcp.permissions")
        }

        MacSTSection(
            String(localized: "mcp_auth_section"),
            help: String(localized: "mcp_token_hint")
        ) {
            MacSTGroup {
                MacSTRow(String(localized: "mcp_token_label")) {
                    HStack(spacing: 8) {
                        Text(verbatim: displayedToken)
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(PMColor.text)
                            .lineLimit(1)
                        MacSTButton(title: "", systemImage: revealsToken ? "eye.slash" : "eye") {
                            revealsToken.toggle()
                        }
                        MacSTButton(title: copyLabel(for: "token", fallback: String(localized: "mcp_copy_token")), systemImage: "doc.on.doc") {
                            copyToPasteboard(controller.authToken, tag: "token")
                        }
                        MacSTButton(title: String(localized: "mcp_token_rotate"), systemImage: "arrow.clockwise") {
                            controller.rotateToken()
                        }
                    }
                }
                .settingsAnchor("mcp.token")

                MacSTRow(String(localized: "mcp_copy_config")) {
                    HStack(spacing: 8) {
                        MacSTButton(
                            title: copyLabel(for: "config", fallback: String(localized: "mcp_copy_config")),
                            systemImage: "curlybraces"
                        ) {
                            copyToPasteboard(controller.clientConfigJSON, tag: "config")
                        }
                        MacSTButton(
                            title: copyLabel(for: "curl", fallback: String(localized: "mcp_copy_curl")),
                            systemImage: "terminal"
                        ) {
                            copyToPasteboard(controller.curlTestCommand, tag: "curl")
                        }
                    }
                }
            }
        }

        MacSTSection(
            String(localized: "mcp_activity_section"),
            help: String(localized: "mcp_activity_help")
        ) {
            MacSTGroup {
                MacSTRow(String(localized: "mcp_active_sessions_label")) {
                    HStack(spacing: 8) {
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
                            ForEach(controller.recentInvocations.prefix(20)) { record in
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
        .onAppear {
            portDraft = String(controller.port)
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

    private var displayedToken: String {
        if revealsToken { return controller.authToken }
        let suffix = String(controller.authToken.suffix(6))
        return "••••••••••••\(suffix)"
    }

    private func tierBinding(_ tier: MCPPermissionTier) -> Binding<Bool> {
        Binding(
            get: { controller.isTierEnabled(tier) },
            set: { controller.setTier(tier, enabled: $0) }
        )
    }

    private func copyLabel(for tag: String, fallback: String) -> String {
        copiedBadge == tag ? String(localized: "mcp_copied_feedback") : fallback
    }

    private func copyToPasteboard(_ value: String, tag: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(value, forType: .string)
        copiedBadge = tag
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.5))
            if copiedBadge == tag { copiedBadge = nil }
        }
    }
}
#endif
