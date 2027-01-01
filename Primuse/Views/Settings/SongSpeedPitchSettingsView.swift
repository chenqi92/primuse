import PrimuseKit
import SwiftUI

/// 设置 › 播放 › 播放速度那一块的「单独设过的速度」(REQ-495、#743)。两个设置页都只挂这一行:iPhone、iPad 上是一行
/// 导航进列表;Mac 上是一行带「编辑」,点开弹框列表。高保真直通时照样能进来看、能去掉。
struct SongSpeedPitchSettingsRow: View {
    #if os(macOS)
    @State private var showsList = false
    #endif

    private var countText: String {
        "\(SongSpeedPitchStore.shared.listed.count + SongSpeedPitchStore.shared.listedCollections.count)"
    }

    var body: some View {
        #if os(macOS)
        MacSTRow(String(localized: "song_speed_pitch_list"), help: String(localized: "song_speed_pitch_list_footer")) {
            Text(verbatim: countText)
                .foregroundStyle(.secondary)
                .monospacedDigit()
            MacSTButton(title: String(localized: "edit")) { showsList = true }
        }
        .settingsAnchor("playback.songSpeedPitch")
        .sheet(isPresented: $showsList) {
            SongSpeedPitchList()
                .frame(minWidth: 460, idealWidth: 500, minHeight: 380, idealHeight: 480)
        }
        #else
        NavigationLink {
            SongSpeedPitchList()
        } label: {
            HStack {
                Text("song_speed_pitch_list")
                Spacer()
                Text(verbatim: countText)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        }
        .settingsAnchor("playback.songSpeedPitch")
        #endif
    }
}

/// 单独设过速度与升降调的歌单、专辑和歌:每行名字、艺人和它的值,左滑或长按(Mac 上右键、行尾按钮)改回通用设置。
/// 只列存档里那至多 `SongSpeedPitchSyncPolicy.capacity` 条,不碰曲库;歌已经不在曲库里也照样列出、照样能去掉。
struct SongSpeedPitchList: View {
    @Environment(\.dismiss) private var dismiss

    private var store: SongSpeedPitchStore { .shared }

    var body: some View {
        let listings = store.listed
        let collections = store.listedCollections
        #if os(macOS)
        VStack(spacing: 0) {
            MacSheetHeader(
                Text("song_speed_pitch_list"),
                systemImage: SongSpeedPitchText.symbol,
                onClose: { dismiss() }
            )
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if listings.isEmpty, collections.isEmpty { emptyNote }
                    if !collections.isEmpty {
                        MacSTGroup {
                            ForEach(EnumeratedRows(collections), id: \.element.id) { index, listing in
                                MacSTRow(listing.record.title, hint: Self.detail(of: listing), divider: index > 0) {
                                    MacSTButton(title: String(localized: "song_speed_pitch_use_general")) {
                                        store.set(nil, for: listing.collection)
                                    }
                                }
                            }
                        }
                    }
                    if !listings.isEmpty {
                        MacSTGroup(lazyRows: true) {
                            ForEach(EnumeratedRows(listings), id: \.element.id) { index, listing in
                                MacSTRow(Self.title(of: listing), hint: Self.detail(of: listing), divider: index > 0) {
                                    MacSTButton(title: String(localized: "song_speed_pitch_use_general")) { store.remove(listing) }
                                }
                                .contextMenu { removeButton(listing) }
                            }
                        }
                    }
                    footnote
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            MacSheetFooter {
                Button(String(localized: "done")) { dismiss() }
                    .buttonStyle(.macSheetPrimary)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .background(PMColor.bg)
        .tint(PMColor.brand)
        #else
        List {
            if !collections.isEmpty {
                Section {
                    ForEach(collections) { listing in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(verbatim: listing.record.title)
                                .lineLimit(2)
                            Text(verbatim: Self.detail(of: listing))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .swipeActions(edge: .trailing, allowsFullSwipe: true) { removeButton(listing).tint(.red) }
                        .contextMenu { removeButton(listing) }
                    }
                }
            }
            Section {
                if listings.isEmpty, collections.isEmpty { emptyNote }
                ForEach(listings) { listing in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: Self.title(of: listing))
                            .lineLimit(2)
                        Text(verbatim: Self.detail(of: listing))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    .swipeActions(edge: .trailing, allowsFullSwipe: true) { removeButton(listing).tint(.red) }
                    .contextMenu { removeButton(listing) }
                }
            } footer: {
                footnote
            }
        }
        .navigationTitle(Text("song_speed_pitch_list"))
        #endif
    }

    private var emptyNote: some View {
        Text("song_speed_pitch_list_empty")
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var footnote: some View {
        Text(String(format: String(localized: "song_speed_pitch_list_limit_format"), SongSpeedPitchSyncPolicy.capacity))
            .font(.footnote)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func removeButton(_ listing: SongSpeedPitchSyncPolicy.Listing) -> some View {
        Button {
            store.remove(listing)
        } label: {
            Label(String(localized: "song_speed_pitch_use_general"), systemImage: "arrow.uturn.backward")
        }
    }

    private func removeButton(_ listing: SongSpeedPitchSyncPolicy.CollectionListing) -> some View {
        Button {
            store.set(nil, for: listing.collection)
        } label: {
            Label(String(localized: "song_speed_pitch_use_general"), systemImage: "arrow.uturn.backward")
        }
    }

    /// 是歌单还是专辑,和它的速度、升降调。
    private static func detail(of listing: SongSpeedPitchSyncPolicy.CollectionListing) -> String {
        ([SongSpeedPitchText.kindName(listing.collection)] + [listing.record.value.map(SongSpeedPitchText.summary)].compactMap { $0 })
            .joined(separator: " · ")
    }

    private static func title(of listing: SongSpeedPitchSyncPolicy.Listing) -> String {
        listing.record.title
    }

    /// 艺人(有的话)和它的速度、升降调。
    private static func detail(of listing: SongSpeedPitchSyncPolicy.Listing) -> String {
        var parts: [String] = []
        if !listing.record.artist.isEmpty { parts.append(listing.record.artist) }
        if let value = listing.record.value { parts.append(SongSpeedPitchText.summary(value)) }
        return parts.joined(separator: " · ")
    }
}
