#if os(iOS) || os(macOS)
import PrimuseKit
import SwiftUI

/// Fanart.tv 用户自备 API Key（BYOK）设置区块：iOS 列表页与 macOS 弹窗共用。
struct FanartTvSettingsSections: View {
    @State private var store = FanartTvSettingsStore.shared
    @State private var apiKeyDraft = ""
    @State private var clientKeyDraft = ""
    @State private var saveFailed = false
    @State private var isTesting = false
    @State private var testOutcome: FanartTvSettingsStore.TestOutcome?
    @State private var showsRemoveConfirmation = false

    var body: some View {
        Section {
            header
            if store.isConfigured {
                Toggle(
                    "fanart_tv_enabled",
                    isOn: Binding(
                        get: { store.isEnabled },
                        set: { store.setEnabled($0) }
                    )
                )
                #if os(iOS)
                Toggle(
                    "fanart_tv_show_wordmark",
                    isOn: Binding(
                        get: { store.showsWordmarkLogo },
                        set: { store.setShowsWordmarkLogo($0) }
                    )
                )
                .disabled(!store.isEnabled)
                #endif
            }
        }

        Section {
            SecureField(
                "fanart_tv_api_key",
                text: $apiKeyDraft,
                prompt: Text(store.maskedAPIKey ?? String(localized: "fanart_tv_api_key_prompt"))
            )
            .autocorrectionDisabled()
            #if os(iOS)
            .textInputAutocapitalization(.never)
            .keyboardType(.asciiCapable)
            #endif

            SecureField(
                "fanart_tv_client_key",
                text: $clientKeyDraft,
                prompt: Text(store.maskedClientKey ?? String(localized: "fanart_tv_client_key_prompt"))
            )
            .autocorrectionDisabled()
            #if os(iOS)
            .textInputAutocapitalization(.never)
            .keyboardType(.asciiCapable)
            #endif

            Button("fanart_tv_save") {
                saveFailed = !store.save(apiKey: apiKeyDraft, clientKey: clientKeyDraft)
                if !saveFailed {
                    apiKeyDraft = ""
                    clientKeyDraft = ""
                    testOutcome = nil
                }
            }
            .disabled(!canSave)

            if saveFailed {
                Label("fanart_tv_save_invalid", systemImage: "exclamationmark.triangle")
                    .font(.footnote)
                    .foregroundStyle(.orange)
            }
        } header: {
            Text("fanart_tv_credentials_section")
        } footer: {
            Text("fanart_tv_credentials_footer")
        }

        if store.isConfigured {
            Section {
                Button {
                    runTest()
                } label: {
                    HStack {
                        Text("fanart_tv_test")
                        if isTesting {
                            Spacer()
                            ProgressView()
                                #if os(macOS)
                                .controlSize(.small)
                                #endif
                        }
                    }
                }
                .disabled(isTesting)

                testResult

                if let lastError = store.lastError, testOutcome == nil {
                    Label(lastError, systemImage: "exclamationmark.triangle")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                }

                if store.maskedClientKey != nil {
                    Button("fanart_tv_remove_client_key", role: .destructive) {
                        store.removeClientKey()
                        testOutcome = nil
                    }
                }

                Button("fanart_tv_remove", role: .destructive) {
                    showsRemoveConfirmation = true
                }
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
            } footer: {
                Text("fanart_tv_privacy_footer")
            }
        } else {
            Section {
            } footer: {
                Text("fanart_tv_privacy_footer")
            }
        }
    }

    private var canSave: Bool {
        let hasAPI = !apiKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasClient = !clientKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return hasAPI || (store.isConfigured && hasClient)
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: "sparkles.rectangle.stack")
                .font(.system(size: 19, weight: .semibold))
                .foregroundStyle(Color.accentColor)
                .frame(width: 38, height: 38)
                .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
            VStack(alignment: .leading, spacing: 3) {
                Text("fanart_tv_title")
                    .font(.headline)
                if let masked = store.maskedAPIKey {
                    Text(String(format: String(localized: "fanart_tv_status_ready_format"), masked))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(store.isEnabled ? .green : .secondary)
                } else {
                    Text("fanart_tv_status_not_set")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                Text("fanart_tv_summary")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var testResult: some View {
        switch testOutcome {
        case .success:
            Label("fanart_tv_test_success", systemImage: "checkmark.circle.fill")
                .font(.footnote)
                .foregroundStyle(.green)
        case .failure(let message):
            Label(message, systemImage: "exclamationmark.triangle")
                .font(.footnote)
                .foregroundStyle(.orange)
        case nil:
            EmptyView()
        }
    }

    private func runTest() {
        isTesting = true
        testOutcome = nil
        Task {
            testOutcome = await store.testConnection()
            isTesting = false
        }
    }
}

struct FanartTvSettingsView: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        #if os(iOS)
        Form {
            FanartTvSettingsSections()
        }
        .navigationTitle("fanart_tv_title")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { FanartTvSettingsStore.shared.reload() }
        #else
        VStack(spacing: 0) {
            HStack {
                Text("fanart_tv_title")
                    .font(.headline)
                Spacer()
                Button("done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
            Divider()
            Form {
                FanartTvSettingsSections()
            }
            .formStyle(.grouped)
        }
        .frame(minWidth: 460, minHeight: 460)
        .onAppear { FanartTvSettingsStore.shared.reload() }
        #endif
    }
}

struct FanartTvSettingsRow: View {
    @State private var store = FanartTvSettingsStore.shared

    var body: some View {
        NavigationLink {
            FanartTvSettingsView()
        } label: {
            LabeledContent {
                Text(statusText)
                    .font(.caption)
                    .foregroundStyle(store.isActive ? Color.green : Color.secondary)
            } label: {
                Label("fanart_tv_title", systemImage: "sparkles.rectangle.stack")
            }
        }
        .onAppear { store.reload() }
        .accessibilityIdentifier("scraping.fanartTv")
    }

    private var statusText: LocalizedStringKey {
        if store.isActive { return "fanart_tv_status_ready" }
        if store.isConfigured { return "fanart_tv_status_disabled" }
        return "fanart_tv_status_not_set"
    }
}

#if os(macOS)
struct MacFanartTvSettingsRow: View {
    @State private var store = FanartTvSettingsStore.shared
    @State private var showsSettings = false

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "sparkles.rectangle.stack")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(store.isActive ? Color.accentColor : PMColor.textFaint)
                .frame(width: 18)

            VStack(alignment: .leading, spacing: 2) {
                Text("fanart_tv_title")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(PMColor.text)
                Text(verbatim: subtitleText)
                    .font(.system(size: 11))
                    .foregroundStyle(PMColor.textFaint)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if store.isConfigured {
                Toggle("", isOn: Binding(
                    get: { store.isEnabled },
                    set: { store.setEnabled($0) }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
            }

            Button(store.isConfigured ? String(localized: "fanart_tv_manage") : String(localized: "fanart_tv_set_up")) {
                showsSettings = true
            }
            .controlSize(.small)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(PMColor.card.opacity(0.6), in: RoundedRectangle(cornerRadius: PMRadius.s, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: PMRadius.s, style: .continuous)
                .strokeBorder(PMColor.cardBorder, lineWidth: 0.5)
        }
        .onAppear { store.reload() }
        .sheet(isPresented: $showsSettings) {
            FanartTvSettingsView()
        }
    }

    private var subtitleText: String {
        if let masked = store.maskedAPIKey {
            return String(format: String(localized: "fanart_tv_status_ready_format"), masked)
        }
        return String(localized: "fanart_tv_summary")
    }
}
#endif
#endif
