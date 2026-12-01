#if os(tvOS)
import PrimuseKit
import SwiftUI

/// Apple TV 的 Fanart.tv 密钥与开关设置页：支持显示经 iCloud 钥匙串同步的密钥，也可使用遥控器/手机键盘直接录入。
struct TVFanartTvSettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var store = FanartTvSettingsStore.shared
    @State private var apiKeyDraft = ""
    @State private var clientKeyDraft = ""
    @State private var saveFailed = false
    @State private var isTesting = false
    @State private var testOutcome: FanartTvSettingsStore.TestOutcome?
    @State private var showsRemoveConfirmation = false

    var body: some View {
        ZStack {
            TVColor.bg.ignoresSafeArea()
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 28) {
                    header
                    HStack(alignment: .top, spacing: 40) {
                        VStack(alignment: .leading, spacing: 24) {
                            statusSection
                            credentialsSection
                            if store.isConfigured {
                                actionsSection
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)

                        notesPanel
                            .frame(width: 440, alignment: .leading)
                    }
                }
                .padding(.horizontal, 80)
                .padding(.vertical, 48)
            }
        }
        .foregroundStyle(TVColor.text)
        .onAppear { store.reload() }
        .onExitCommand { dismiss() }
        .confirmationDialog(
            "fanart_tv_remove_confirm",
            isPresented: $showsRemoveConfirmation,
            titleVisibility: .visible
        ) {
            Button("fanart_tv_remove", role: .destructive) {
                store.remove()
                testOutcome = nil
            }
            Button("cancel", role: .cancel) {}
        }
        .accessibilityIdentifier("tv.scraper.fanartTv")
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 24) {
            Text(String(localized: "fanart_tv_title")).tvFont(.pageTitle)
            Spacer(minLength: 0)
            TVPillButton(title: String(localized: "done"), systemImage: "xmark") { dismiss() }
        }
        .focusSection()
    }

    @ViewBuilder
    private var statusSection: some View {
        if store.isConfigured {
            TVAISection(title: String(localized: "scraper_options")) {
                TVAIToggleRow(
                    icon: "sparkles.rectangle.stack",
                    title: String(localized: "fanart_tv_enabled"),
                    isOn: Binding(
                        get: { store.isEnabled },
                        set: { store.setEnabled($0) }
                    )
                )
            }
        }
    }

    private var credentialsSection: some View {
        TVAISection(title: String(localized: "fanart_tv_credentials_section")) {
            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(String(localized: "fanart_tv_api_key"))
                        .tvFont(.caption)
                        .foregroundStyle(TVColor.textMuted)
                    TVTextFieldBox(mono: true) {
                        SecureField(
                            store.maskedAPIKey ?? String(localized: "fanart_tv_api_key_prompt"),
                            text: $apiKeyDraft
                        )
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    }
                }

                VStack(alignment: .leading, spacing: 8) {
                    Text(String(localized: "fanart_tv_client_key"))
                        .tvFont(.caption)
                        .foregroundStyle(TVColor.textMuted)
                    TVTextFieldBox(mono: true) {
                        SecureField(
                            store.maskedClientKey ?? String(localized: "fanart_tv_client_key_prompt"),
                            text: $clientKeyDraft
                        )
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    }
                }

                if saveFailed {
                    Label(String(localized: "fanart_tv_save_invalid"), systemImage: "exclamationmark.triangle.fill")
                        .tvFont(.caption)
                        .foregroundStyle(TVColor.warn)
                }

                HStack(spacing: 16) {
                    TVPillButton(title: String(localized: "fanart_tv_save"), systemImage: "checkmark") {
                        saveFailed = !store.save(apiKey: apiKeyDraft, clientKey: clientKeyDraft)
                        if !saveFailed {
                            apiKeyDraft = ""
                            clientKeyDraft = ""
                            testOutcome = nil
                        }
                    }
                    .disabled(!canSave)
                }
            }
            .padding(24)
        }
    }

    private var actionsSection: some View {
        TVAISection(title: String(localized: "fanart_tv_title")) {
            TVAIActionRow(
                icon: isTesting ? "hourglass" : "network",
                title: String(localized: "fanart_tv_test"),
                subtitle: testStatusSubtitle
            ) {
                guard !isTesting else { return }
                isTesting = true
                testOutcome = nil
                Task {
                    testOutcome = await store.testConnection()
                    isTesting = false
                }
            }
            if store.maskedClientKey != nil {
                TVAIDivider()
                TVAIActionRow(
                    icon: "key.slash",
                    title: String(localized: "fanart_tv_remove_client_key")
                ) {
                    store.removeClientKey()
                    testOutcome = nil
                }
            }
            TVAIDivider()
            TVAIActionRow(
                icon: "trash",
                title: String(localized: "fanart_tv_remove")
            ) {
                showsRemoveConfirmation = true
            }
        }
    }

    private var notesPanel: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(spacing: 16) {
                Image(systemName: "sparkles.rectangle.stack")
                    .font(.system(size: 30, weight: .semibold))
                    .foregroundStyle(TVColor.brand)
                    .frame(width: 60, height: 60)
                    .background(TVColor.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                VStack(alignment: .leading, spacing: 4) {
                    Text(String(localized: "fanart_tv_title")).tvFont(.cardTitle)
                    Text(verbatim: statusHeadline)
                        .tvFont(.meta)
                        .foregroundStyle(TVColor.textMuted)
                }
            }
            TVAIDivider()
            Text(String(localized: "fanart_tv_credentials_footer"))
                .tvFont(.meta)
                .foregroundStyle(TVColor.textFaint)
            Text(String(localized: "fanart_tv_privacy_footer"))
                .tvFont(.meta)
                .foregroundStyle(TVColor.textFaint)
        }
        .padding(28)
        .frame(maxWidth: .infinity, alignment: .leading)
        .tvPanel(radius: 20)
    }

    private var canSave: Bool {
        let hasAPI = !apiKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasClient = !clientKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return hasAPI || (store.isConfigured && hasClient)
    }

    private var statusHeadline: String {
        if let masked = store.maskedAPIKey {
            return String(format: String(localized: "fanart_tv_status_ready_format"), masked)
        }
        return String(localized: "fanart_tv_status_not_set")
    }

    private var testStatusSubtitle: String? {
        switch testOutcome {
        case .success:
            return String(localized: "fanart_tv_test_success")
        case .failure(let message):
            return message
        case nil:
            return store.lastError
        }
    }
}
#endif
