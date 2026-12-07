import SwiftUI
import PrimuseKit

#if !os(tvOS)
struct OpenSubsonicScraperSettingsView: View {
    var onClose: (() -> Void)? = nil

    @State private var store = OpenSubsonicScraperStore.shared
    @State private var editingDraft: ServerDraft?
    @State private var isAdding = false

    struct ServerDraft: Identifiable {
        let id: String?
        var name: String = ""
        var address: String = ""
        var username: String = ""
        var password: String = ""
    }

    var body: some View {
        #if os(macOS)
        macBody
        #else
        iosBody
        #endif
    }

    #if os(iOS)
    private var iosBody: some View {
        List {
            Section {
                Toggle("scraper_opensubsonic_reuse_sources", isOn: $store.reusesMusicSources)
            }

            Section {
                ForEach(store.servers) { server in
                    Button {
                        editingDraft = ServerDraft(
                            id: server.id,
                            name: server.name,
                            address: server.address,
                            username: server.username,
                            password: server.password ?? ""
                        )
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(verbatim: server.name.isEmpty ? server.address : server.name)
                                .foregroundStyle(.primary)
                            Text(verbatim: "\(server.username) · \(server.address)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button(role: .destructive) { // crash-pattern: allow swipe-destructive-deferred 当场删
                            store.remove(id: server.id)
                        } label: {
                            Label("delete", systemImage: "trash")
                        }
                    }
                }

                Button {
                    isAdding = true
                } label: {
                    Label("scraper_opensubsonic_add_server", systemImage: "plus")
                }
            }
        }
        .navigationTitle("OpenSubsonic / Navidrome")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $isAdding) {
            NavigationStack {
                OpenSubsonicServerEditorView(draft: ServerDraft(id: nil), store: store) {
                    isAdding = false
                }
            }
        }
        .sheet(item: $editingDraft) { draft in
            NavigationStack {
                OpenSubsonicServerEditorView(draft: draft, store: store) {
                    editingDraft = nil
                }
            }
        }
    }
    #endif

    #if os(macOS)
    private var macBody: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(verbatim: "OpenSubsonic / Navidrome")
                    .font(.headline)
                Spacer()
                if let onClose {
                    Button("done", action: onClose)
                        .keyboardShortcut(.defaultAction)
                }
            }

            Toggle("scraper_opensubsonic_reuse_sources", isOn: $store.reusesMusicSources)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(store.servers) { server in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: server.name.isEmpty ? server.address : server.name)
                                    .font(.system(size: 13, weight: .medium))
                                Text(verbatim: "\(server.username) · \(server.address)")
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            Button("edit") {
                                editingDraft = ServerDraft(
                                    id: server.id,
                                    name: server.name,
                                    address: server.address,
                                    username: server.username,
                                    password: server.password ?? ""
                                )
                            }
                            Button("delete", role: .destructive) {
                                store.remove(id: server.id)
                            }
                        }
                        .padding(8)
                        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                    }
                }
            }
            .frame(minHeight: 140, maxHeight: 240)

            HStack {
                Button {
                    isAdding = true
                } label: {
                    Label("scraper_opensubsonic_add_server", systemImage: "plus")
                }
                Spacer()
            }
        }
        .padding(20)
        .frame(width: 460)
        .sheet(isPresented: $isAdding) {
            OpenSubsonicServerEditorView(draft: ServerDraft(id: nil), store: store) {
                isAdding = false
            }
        }
        .sheet(item: $editingDraft) { draft in
            OpenSubsonicServerEditorView(draft: draft, store: store) {
                editingDraft = nil
            }
        }
    }
    #endif
}

private struct OpenSubsonicServerEditorView: View {
    @State var draft: OpenSubsonicScraperSettingsView.ServerDraft
    let store: OpenSubsonicScraperStore
    let onDismiss: () -> Void

    @State private var isTesting = false
    @State private var probeStatus: String?
    @State private var probeSucceeded = false

    private var canSave: Bool {
        OpenSubsonicScraperSettings.normalizedBaseURL(from: draft.address) != nil
            && !draft.username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && (!draft.password.isEmpty || draft.id != nil)
    }

    var body: some View {
        #if os(macOS)
        macForm
        #else
        iosForm
        #endif
    }

    #if os(iOS)
    private var iosForm: some View {
        Form {
            fields
            probeSection
        }
        .navigationTitle("OpenSubsonic / Navidrome")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("cancel", action: onDismiss)
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("save", action: save)
                    .disabled(!canSave)
            }
        }
    }
    #endif

    #if os(macOS)
    private var macForm: some View {
        VStack(alignment: .leading, spacing: 14) {
            Form {
                fields
                probeSection
            }
            HStack {
                Button("cancel", action: onDismiss)
                Spacer()
                Button("save", action: save)
                    .buttonStyle(.borderedProminent)
                    .disabled(!canSave)
            }
        }
        .padding(20)
        .frame(width: 400)
    }
    #endif

    @ViewBuilder
    private var fields: some View {
        TextField("source_name", text: $draft.name)
        TextField("lyrics_server_address", text: $draft.address)
            .autocorrectionDisabled()
            #if os(iOS)
            .textInputAutocapitalization(.never)
            .keyboardType(.URL)
            #endif
        TextField("username", text: $draft.username)
            .autocorrectionDisabled()
            #if os(iOS)
            .textInputAutocapitalization(.never)
            #endif
        SecureField("password", text: $draft.password)
    }

    @ViewBuilder
    private var probeSection: some View {
        Section {
            Button {
                runProbe()
            } label: {
                HStack(spacing: 8) {
                    if isTesting { ProgressView().controlSize(.small) }
                    Text("test_connection")
                }
            }
            .disabled(isTesting || !canSave)

            if let probeStatus {
                Text(verbatim: probeStatus)
                    .font(.caption)
                    .foregroundStyle(probeSucceeded ? Color.green : Color.red)
            }
        }
    }

    private func runProbe() {
        let resolvedPassword: String
        if !draft.password.isEmpty {
            resolvedPassword = draft.password
        } else if let id = draft.id {
            resolvedPassword = OpenSubsonicScraperCredentialStore.password(for: id) ?? ""
        } else {
            resolvedPassword = ""
        }
        isTesting = true
        probeStatus = nil
        Task { @MainActor in
            let outcome = await OpenSubsonicScraper.probe(
                address: draft.address,
                username: draft.username,
                password: resolvedPassword
            )
            isTesting = false
            switch outcome {
            case .ok(let serverType, _):
                probeSucceeded = true
                let suffix = serverType.map { " (\($0))" } ?? ""
                probeStatus = String(localized: "scraper_opensubsonic_connected") + suffix
            case .failed(let message):
                probeSucceeded = false
                probeStatus = message
            }
        }
    }

    private func save() {
        if let id = draft.id {
            _ = store.update(
                id: id,
                name: draft.name,
                address: draft.address,
                username: draft.username,
                password: draft.password.isEmpty ? nil : draft.password
            )
        } else {
            _ = store.add(
                name: draft.name,
                address: draft.address,
                username: draft.username,
                password: draft.password
            )
        }
        onDismiss()
    }
}
#endif

enum OpenSubsonicScraperStatusSummary {
    static func subtitle() -> String {
        let settings = OpenSubsonicScraperSettings.load()
        let standalone = settings.servers.count
        let reused = settings.reusesMusicSources ? OpenSubsonicScraperTargetResolver.activeSubsonicMusicSourceCount() : 0
        let total = standalone + reused
        guard total > 0 else { return String(localized: "lyrics_server_none") }
        return String(format: String(localized: "lyrics_server_count_format"), total)
    }
}
