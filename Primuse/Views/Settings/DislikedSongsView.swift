import PrimuseKit
import SwiftUI

/// 「不喜欢的歌曲」清单(#193):看标过哪些,撤销点错的。iPhone 从「设置 › 播放」进,
/// Mac 从设置「播放」页的「管理」以弹窗打开。这里撤销等于在歌曲菜单里点「取消不喜欢」。
struct DislikedSongsView: View {
    @Environment(MusicLibrary.self) private var library
    @Environment(\.dismiss) private var dismiss
    #if os(iOS)
    @Environment(\.openLibraryDestination) private var openLibraryDestination
    #endif
    /// Mac 以弹窗打开时给一个「完成」。
    var showsDoneButton = false

    var body: some View {
        #if os(macOS)
        if showsDoneButton {
            // Mac 设置里弹出的那一张: 和其他弹框同一种标题行, 右上角关闭(不是系统蓝的「完成」)。
            list
                .macSheetPage(
                    title: Text("playlist_disliked_name"),
                    systemImage: "hand.thumbsdown",
                    onClose: { dismiss() }
                )
                .frame(minWidth: 520, idealWidth: 560, minHeight: 480, idealHeight: 560)
        } else {
            list
        }
        #else
        list
        #endif
    }

    private var list: some View {
        let songs = library.dislikedSongs
        return List {
            Section {
                DislikedPlaylistShowToggle()
                if library.dislikedPlaylistEntryCount > 0, canOpenInPlaylists {
                    Button("disliked_playlist_open_in_playlists", systemImage: "music.note.list") {
                        openInPlaylists()
                    }
                }
            }
            if !songs.isEmpty {
                Section {
                    ForEach(Array(songs.enumerated()), id: \.element.id) { index, song in
                        DislikedSongRow(
                            song: song,
                            ordinal: index + 1,
                            totalCount: songs.count,
                            artistName: library.artistDisplayName(for: song) ?? song.artistName
                        ) {
                            library.setDisliked(songID: song.id, isDisliked: false)
                        }
                    }
                } header: {
                    SettingsInfoHeader("playlist_disliked_name") {
                        Text("disliked_songs_footer")
                    }
                }
            } else {
                // 上面有开关那一节,空态放进列表里,不再盖在整页上。
                Section {
                    ContentUnavailableView {
                        Label("disliked_songs_empty", systemImage: "hand.thumbsdown")
                    } description: {
                        Text("disliked_songs_footer")
                    }
                }
            }
        }
        .navigationTitle("playlist_disliked_name")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if showsDoneButton {
                ToolbarItem(placement: .confirmationAction) {
                    Button("done") { dismiss() }
                }
            }
        }
        #endif
    }
}

extension DislikedSongsView {
    /// iPhone / iPad 从资料库那一栏推进去;Mac 换到主窗口侧栏里的这一项。
    private var canOpenInPlaylists: Bool {
        #if os(iOS)
        openLibraryDestination != nil
        #else
        true
        #endif
    }

    private func openInPlaylists() {
        let playlist = library.dislikedPlaylistForDisplay
        #if os(iOS)
        openLibraryDestination?(.playlist(playlist))
        #elseif os(macOS)
        dismiss()
        PrimuseAppDelegate.shared?.openMainWindow()
        NotificationCenter.default.post(name: .primuseSelectRoute, object: MacRoute.playlist(playlist))
        #endif
    }
}

private struct DislikedSongRow: View {
    let song: Song
    let ordinal: Int
    let totalCount: Int
    let artistName: String?
    let onRemove: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            CachedArtworkView(
                coverRef: song.coverArtFileName,
                songID: song.id,
                size: 40,
                cornerRadius: 6,
                sourceID: song.sourceID,
                filePath: song.filePath
            )
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    SongRowTrackNumber(number: ordinal, largestNumber: totalCount)
                    Text(verbatim: song.title)
                        .lineLimit(1)
                }
                if let artistName, !artistName.isEmpty {
                    Text(verbatim: artistName)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button(action: onRemove) {
                Text("song_undislike")
            }
            #if os(macOS)
            .buttonStyle(.macSheet)
            #else
            .buttonStyle(.bordered)
            #endif
            .fixedSize()
            .accessibilityLabel(Text(verbatim: String(localized: "song_undislike") + " " + song.title))
        }
        .padding(.vertical, 2)
        .swipeActions(edge: .trailing) {
            Button(action: onRemove) {
                Label(String(localized: "song_undislike"), systemImage: "arrow.uturn.backward")
            }
            .tint(.accentColor)
        }
    }
}

/// 「设置 › 播放」里的入口:不喜欢了几首,点进去看清单。
struct DislikedSongsSettingsSection: View {
    @Environment(MusicLibrary.self) private var library

    var body: some View {
        Section {
            NavigationLink {
                DislikedSongsView()
            } label: {
                LabeledContent {
                    Text(verbatim: "\(library.dislikedSongs.count)")
                        .monospacedDigit()
                } label: {
                    Label {
                        SettingsInfoLabel("playlist_disliked_name") {
                            Text("disliked_songs_footer")
                        }
                    } icon: {
                        Image(systemName: "hand.thumbsdown")
                    }
                }
            }
        }
    }
}

#if os(macOS)
/// 不喜欢的歌曲(#193):几首、点「管理」弹出清单撤销,以及要不要列在歌单里。和 iPhone「设置 › 播放」里那一项对应。
struct MacDislikedSongsSettings: View {
    @Environment(MusicLibrary.self) private var library
    @AppStorage(DislikedSongsPlaylistPolicy.showsInPlaylistListKey)
    private var showsInPlaylistList = DislikedSongsPlaylistPolicy.showsInPlaylistListByDefault
    @State private var showsList = false

    var body: some View {
        MacSTSection {
            MacSTGroup {
                MacSTRow(
                    String(localized: "playlist_disliked_name"),
                    help: String(localized: "disliked_songs_footer"),
                    divider: false
                ) {
                    Text(verbatim: "\(library.dislikedSongs.count)")
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                    MacSTButton(title: String(localized: "disliked_songs_manage")) {
                        showsList = true
                    }
                }
                .settingsAnchor("playback.dislikedSongs")
                MacSTRow(
                    String(localized: "disliked_playlist_show_in_list"),
                    help: String(localized: "disliked_playlist_show_in_list_footer")
                ) {
                    MacSTToggle(isOn: $showsInPlaylistList)
                }
                .settingsAnchor("playback.dislikedPlaylistShowInList")
            }
        }
        .sheet(isPresented: $showsList) {
            DislikedSongsView(showsDoneButton: true)
        }
    }
}
#endif
