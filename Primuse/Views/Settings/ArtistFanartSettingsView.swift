import SwiftUI
import PrimuseKit

/// Neutral Fanart.tv BYOK settings UI shared across iOS, macOS, and tvOS.
/// Zero developer keys and zero external payment or subscription links.
struct ArtistFanartSettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var apiKey = ""
    @State private var clientKey = ""
    @State private var isTesting = false
    @State private var statusText: String?
    @State private var isConfigured = false
    #if os(iOS)
    @AppStorage(ArtistFanartPolicy.wordmarkEnabledStorageKey)
    private var wordmarkEnabled = ArtistFanartPolicy.defaultWordmarkEnabled
    #endif

    var body: some View {
        #if os(tvOS)
        tvBody
        #elseif os(macOS)
        macBody
        #else
        iosBody
        #endif
    }

    private func loadCurrent() {
        if let creds = FanartCredentialsStore.current() {
            apiKey = creds.apiKey
            clientKey = creds.clientKey ?? ""
            isConfigured = true
        } else {
            apiKey = ""
            clientKey = ""
            isConfigured = false
        }
    }

    private func saveKeys() {
        let saved = FanartCredentialsStore.save(apiKey: apiKey, clientKey: clientKey)
        isConfigured = FanartCredentialsStore.isConfigured
        statusText = saved
            ? String(localized: "fanart_keys_saved")
            : String(localized: "fanart_api_key_required")
    }

    private func removeKeys() {
        FanartCredentialsStore.clear()
        apiKey = ""
        clientKey = ""
        isConfigured = false
        statusText = String(localized: "fanart_keys_removed")
    }

    private func runConnectionTest() {
        guard !isTesting else { return }
        isTesting = true
        statusText = nil
        let key = apiKey
        let client = clientKey
        Task { @MainActor in
            defer { isTesting = false }
            let result = await FanartCredentialsStore.testConnection(apiKey: key, clientKey: client)
            switch result {
            case .connected:
                statusText = String(localized: "fanart_connection_ok")
            case .unauthorized:
                statusText = String(localized: "fanart_connection_unauthorized")
            case .missingKey:
                statusText = String(localized: "fanart_api_key_required")
            case .networkFailed:
                statusText = String(localized: "fanart_connection_failed")
            }
        }
    }

    #if os(iOS)
    private var iosBody: some View {
        Form {
            Section {
                SecureField("fanart_api_key_placeholder", text: $apiKey)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                SecureField("fanart_client_key_placeholder", text: $clientKey)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            } header: {
                Text("fanart_settings_title")
            }

            Section {
                Toggle("fanart_wordmark_toggle_title", isOn: $wordmarkEnabled)
            }

            Section {
                Button("save") { saveKeys() }
                    .disabled(apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button {
                    runConnectionTest()
                } label: {
                    if isTesting {
                        HStack(spacing: 8) {
                            ProgressView()
                            Text("fanart_test_connection")
                        }
                    } else {
                        Text("fanart_test_connection")
                    }
                }
                .disabled(isTesting || apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                if isConfigured {
                    Button("fanart_remove_keys", role: .destructive) { removeKeys() }
                }
            } footer: {
                if let statusText {
                    Text(verbatim: statusText)
                }
            }
        }
        .navigationTitle("fanart_settings_title")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { loadCurrent() }
    }
    #endif

    #if os(macOS)
    private var macBody: some View {
        VStack(spacing: 0) {
            MacSheetHeader(
                Text("fanart_settings_title"),
                systemImage: "photo.on.rectangle.angled",
                onClose: { dismiss() }
            )
            Form {
                SecureField("fanart_api_key_placeholder", text: $apiKey)
                SecureField("fanart_client_key_placeholder", text: $clientKey)
                HStack(spacing: 10) {
                    Button("save") { saveKeys() }
                        .buttonStyle(.macSheetPrimary)
                        .disabled(apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    Button("fanart_test_connection") { runConnectionTest() }
                        .buttonStyle(.macSheet)
                        .disabled(isTesting || apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    if isConfigured {
                        Button("fanart_remove_keys", role: .destructive) { removeKeys() }
                            .buttonStyle(.macSheet)
                    }
                }
                if let statusText {
                    Text(verbatim: statusText)
                        .font(.caption)
                        .foregroundStyle(PMColor.textMuted)
                }
            }
            .formStyle(.grouped)
        }
        .frame(minWidth: 460, idealWidth: 520, minHeight: 280)
        .onAppear { loadCurrent() }
    }
    #endif

    #if os(tvOS)
    private var tvBody: some View {
        ZStack {
            TVColor.bg.ignoresSafeArea()
            VStack(alignment: .leading, spacing: 24) {
                HStack {
                    Text("fanart_settings_title").tvFont(.pageTitle)
                    Spacer()
                    TVPillButton(title: String(localized: "done"), systemImage: "xmark") { dismiss() }
                }
                SecureField("fanart_api_key_placeholder", text: $apiKey)
                SecureField("fanart_client_key_placeholder", text: $clientKey)
                HStack(spacing: 20) {
                    TVPillButton(title: String(localized: "save"), systemImage: "checkmark", style: .solid) {
                        saveKeys()
                    }
                    .disabled(apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    TVPillButton(title: String(localized: "fanart_test_connection"), systemImage: "network") {
                        runConnectionTest()
                    }
                    .disabled(isTesting || apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    if isConfigured {
                        TVPillButton(title: String(localized: "fanart_remove_keys"), systemImage: "trash") {
                            removeKeys()
                        }
                    }
                }
                if let statusText {
                    Text(verbatim: statusText)
                        .tvFont(.caption)
                        .foregroundStyle(TVColor.textMuted)
                }
                Spacer()
            }
            .padding(.horizontal, 80)
            .padding(.vertical, 48)
        }
        .foregroundStyle(TVColor.text)
        .onExitCommand { dismiss() }
        .onAppear { loadCurrent() }
    }
    #endif
}

#if !os(tvOS)
/// Compact row for iOS and macOS Scraping Settings linking to Fanart.tv BYOK configuration.
struct ArtistFanartSettingsRow: View {
    @State private var showsMacSheet = false
    @State private var isConfigured = FanartCredentialsStore.isConfigured

    var body: some View {
        #if os(macOS)
        MacSTRow(String(localized: "fanart_settings_title")) {
            Button(isConfigured ? String(localized: "fanart_status_configured") : String(localized: "fanart_configure_action")) {
                showsMacSheet = true
            }
            .buttonStyle(.macSheet)
        }
        .sheet(isPresented: $showsMacSheet, onDismiss: { isConfigured = FanartCredentialsStore.isConfigured }) {
            ArtistFanartSettingsView()
        }
        .onAppear { isConfigured = FanartCredentialsStore.isConfigured }
        #else
        NavigationLink {
            ArtistFanartSettingsView()
                .onDisappear { isConfigured = FanartCredentialsStore.isConfigured }
        } label: {
            LabeledContent("fanart_settings_title") {
                Text(isConfigured ? "fanart_status_configured" : "not_configured")
                    .foregroundStyle(.secondary)
            }
        }
        .onAppear { isConfigured = FanartCredentialsStore.isConfigured }
        #endif
    }
}
#endif
