import SwiftUI
import PrimuseKit

#if !os(tvOS)
struct OpenSubsonicScraperSettingsView: View {
    var onClose: (() -> Void)? = nil

    @State private var store = OpenSubsonicScraperStore.shared
    @State private var editingDraft: ServerDraft?
    @State private var isAdding = false

    struct ServerDraft: Identifiable, Equatable {
        let id: String?
        var name: String = ""
        var address: String = ""
        var username: String = ""
        var password: String = ""
    }

    static func activeEditorDraft(isAdding: Bool, editingDraft: ServerDraft?) -> ServerDraft? {
        if let editingDraft { return editingDraft }
        return isAdding ? ServerDraft(id: nil) : nil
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
    private func closeMacEditor() {
        isAdding = false
        editingDraft = nil
    }

    private var macBody: some View {
        Group {
            if let draft = Self.activeEditorDraft(isAdding: isAdding, editingDraft: editingDraft) {
                OpenSubsonicServerEditorView(
                    draft: draft,
                    store: store,
                    onDismiss: closeMacEditor,
                    onCloseSheet: onClose
                )
                .id(draft.id ?? "__add__")
            } else {
                macServerList
            }
        }
        .frame(minWidth: 500, idealWidth: 520, minHeight: 340, idealHeight: 380)
        .background(PMColor.bg)
    }

    private var macServerList: some View {
        VStack(spacing: 0) {
            MacSheetHeader(
                Text(verbatim: "OpenSubsonic / Navidrome"),
                systemImage: "server.rack",
                onClose: onClose
            )

            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 14) {
                    MacSTGroup {
                        MacSTRow(String(localized: "scraper_opensubsonic_reuse_sources"), divider: false) {
                            MacSTToggle(isOn: $store.reusesMusicSources)
                        }
                    }

                    if !store.servers.isEmpty {
                        MacSTGroup {
                            ForEach(Array(store.servers.enumerated()), id: \.element.id) { index, server in
                                MacSTRow(
                                    server.name.isEmpty ? server.address : server.name,
                                    hint: "\(server.username) · \(server.address)",
                                    divider: index != 0
                                ) {
                                    MacSTButton(title: String(localized: "edit")) {
                                        isAdding = false
                                        editingDraft = ServerDraft(
                                            id: server.id,
                                            name: server.name,
                                            address: server.address,
                                            username: server.username,
                                            password: server.password ?? ""
                                        )
                                    }
                                    MacSTButton(title: String(localized: "delete"), destructive: true) {
                                        store.remove(id: server.id)
                                    }
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, MacSheetMetrics.horizontalPadding)
                .padding(.vertical, 14)
            }
            .frame(maxHeight: .infinity)

            MacSheetFooter {
                Button {
                    editingDraft = nil
                    isAdding = true
                } label: {
                    Label("scraper_opensubsonic_add_server", systemImage: "plus")
                }
                .buttonStyle(.macSheet)
            } trailing: {
                if let onClose {
                    Button("done", action: onClose)
                        .buttonStyle(.macSheetPrimary)
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
    }
    #endif
}

private struct OpenSubsonicServerEditorView: View {
    @State var draft: OpenSubsonicScraperSettingsView.ServerDraft
    let store: OpenSubsonicScraperStore
    let onDismiss: () -> Void
    var onCloseSheet: (() -> Void)? = nil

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
        VStack(spacing: 0) {
            MacSheetHeader(
                Text(verbatim: "OpenSubsonic / Navidrome"),
                systemImage: "server.rack",
                onBack: onDismiss,
                onClose: onCloseSheet
            )

            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 12) {
                    MacSTGroup {
                        MacSTRow(String(localized: "source_name"), divider: false) {
                            macTextField("source_name", text: $draft.name, monospaced: false)
                        }
                        MacSTRow(String(localized: "lyrics_server_address")) {
                            macTextField("lyrics_server_address", text: $draft.address, monospaced: true)
                        }
                        MacSTRow(String(localized: "username")) {
                            macTextField("username", text: $draft.username, monospaced: true)
                        }
                        MacSTRow(String(localized: "password")) {
                            SecureField("password", text: $draft.password)
                                .textFieldStyle(.plain)
                                .font(.system(size: 12, design: .monospaced))
                                .padding(.horizontal, 9)
                                .frame(width: 240, height: 24)
                                .background(PMColor.bg, in: .rect(cornerRadius: 5))
                                .overlay {
                                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                                        .strokeBorder(PMColor.dividerStrong, lineWidth: 0.5)
                                }
                        }
                    }

                    if let probeStatus {
                        Text(verbatim: probeStatus)
                            .font(.system(size: 11.5))
                            .foregroundStyle(probeSucceeded ? PMColor.ok : PMColor.bad)
                            .padding(.horizontal, 4)
                    }
                }
                .padding(.horizontal, MacSheetMetrics.horizontalPadding)
                .padding(.vertical, 14)
            }
            .frame(maxHeight: .infinity)

            MacSheetFooter {
                Button {
                    runProbe()
                } label: {
                    HStack(spacing: 6) {
                        if isTesting { ProgressView().controlSize(.small) }
                        Text("test_connection")
                    }
                }
                .buttonStyle(.macSheet)
                .disabled(isTesting || !canSave)
            } trailing: {
                Button("cancel", action: onDismiss)
                    .buttonStyle(.macSheet)
                Button("save", action: save)
                    .buttonStyle(.macSheetPrimary)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSave)
            }
        }
    }

    private func macTextField(_ prompt: LocalizedStringKey, text: Binding<String>, monospaced: Bool) -> some View {
        TextField(prompt, text: text)
            .textFieldStyle(.plain)
            .font(.system(size: 12, design: monospaced ? .monospaced : .default))
            .autocorrectionDisabled()
            .padding(.horizontal, 9)
            .frame(width: 240, height: 24)
            .background(PMColor.bg, in: .rect(cornerRadius: 5))
            .overlay {
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(PMColor.dividerStrong, lineWidth: 0.5)
            }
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
