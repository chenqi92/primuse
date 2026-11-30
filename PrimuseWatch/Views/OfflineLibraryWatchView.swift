import SwiftUI

struct OfflineLibraryWatchView: View {
    @Environment(WatchPlayerStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var pendingDeletion: WatchOfflineFile?

    var body: some View {
        List {
            if store.isOfflinePlayback {
                Button {
                    store.returnToPhone()
                    dismiss()
                } label: { Label(WatchString("ext.watch.offline.phone"), systemImage: "iphone") }
            }
            if store.offlineFiles.isEmpty {
                Text(WatchString("ext.watch.offline.empty"))
                    .font(.footnote).foregroundStyle(.secondary)
            } else {
                let audioFiles = store.offlineFiles.filter(\.isAudio)
                let companionFiles = store.offlineFiles.filter { !$0.isAudio }
                Section {
                    ForEach(Array(audioFiles.enumerated()), id: \.element.id) { index, file in
                        Button {
                            store.playOffline(file)
                            dismiss()
                        } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(alignment: .firstTextBaseline, spacing: 4) {
                                    Text(index + 1, format: .number.grouping(.never))
                                        .font(.caption2).foregroundStyle(.secondary)
                                    Text(verbatim: file.title).lineLimit(2)
                                }
                                Text([file.artist, ByteCountFormatter.string(fromByteCount: file.size, countStyle: .file)]
                                    .filter { !$0.isEmpty }.joined(separator: " · "))
                                    .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                        .swipeActions { deleteButton(file) }
                    }
                } footer: {
                    Text(ByteCountFormatter.string(fromByteCount: store.offlineFiles.reduce(0) { $0 + $1.size }, countStyle: .file))
                }
                if !companionFiles.isEmpty {
                    Section(WatchString("ext.watch.offline.companions")) {
                        ForEach(companionFiles) { file in
                            NavigationLink {
                                OfflineFilePreview(file: file)
                            } label: {
                                Label((file.displayPath as NSString).lastPathComponent,
                                      systemImage: file.path.hasSuffix(".watchlyrics") ? "text.alignleft" : "photo")
                                    .font(.footnote).lineLimit(2)
                            }
                            .swipeActions { deleteButton(file) }
                        }
                    }
                }
            }
        }
        .navigationTitle(WatchString("ext.watch.offline.title"))
        .onAppear { store.reloadOfflineFiles() }
        .confirmationDialog(WatchString("ext.watch.offline.delete"), isPresented: Binding(
            get: { pendingDeletion != nil }, set: { if !$0 { pendingDeletion = nil } }
        ), presenting: pendingDeletion) { file in
            Button(WatchString("ext.watch.offline.delete"), role: .destructive) { store.removeOffline(file); pendingDeletion = nil }
            Button(WatchString("ext.watch.offline.cancel"), role: .cancel) { pendingDeletion = nil }
        } message: { file in Text((file.displayPath as NSString).lastPathComponent) }
    }

    private func deleteButton(_ file: WatchOfflineFile) -> some View {
        Button(role: .destructive) { pendingDeletion = file } label: {
            Label(WatchString("ext.watch.offline.delete"), systemImage: "trash")
        }
    }
}

private struct OfflineFilePreview: View {
    @Environment(WatchPlayerStore.self) private var store
    let file: WatchOfflineFile
    @State private var image: UIImage?
    @State private var lyrics: [WatchOfflineLyric] = []

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 8) {
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                        .accessibilityLabel(file.displayPath)
                }
                ForEach(Array(lyrics.enumerated()), id: \.offset) { _, line in
                    Text(line.text).font(.body)
                }
                Text(file.displayPath).font(.caption2).foregroundStyle(.secondary)
                Text(ByteCountFormatter.string(fromByteCount: file.size, countStyle: .file))
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
        .navigationTitle(WatchString("ext.watch.offline.companions"))
        .task(id: file.id) {
            let storage = store.offlineStorage
            let path = file.path
            let loaded = await Task.detached(priority: .userInitiated) { () -> (UIImage?, [WatchOfflineLyric]) in
                guard let url = try? storage?.resolve(path) else { return (nil, []) }
                if path.hasSuffix(".watchlyrics") {
                    guard let data = try? Data(contentsOf: url, options: .mappedIfSafe),
                          data.count <= 8 * 1024 * 1024,
                          let decoded = try? JSONDecoder().decode([WatchOfflineLyric].self, from: data) else {
                        return (nil, [])
                    }
                    return (nil, decoded)
                }
                return (WatchOfflinePlayer.thumbnail(at: url), [])
            }.value
            guard !Task.isCancelled else { return }
            image = loaded.0
            lyrics = loaded.1
        }
    }
}
