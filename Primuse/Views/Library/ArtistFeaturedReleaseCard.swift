import SwiftUI
import PrimuseKit
import MusicKit

/// 只记用户为艺人页补过月日的专辑，按专辑 id 区分不同艺人和版本。
/// 日期带原发行年份，后续标签换了年份就不再使用旧的月日。
enum ArtistReleaseDates {
    static let storageKey = "artistPage.releaseDates"

    private static func saved(_ data: Data) -> [String: Int] {
        (try? JSONDecoder().decode([String: Int].self, from: data)) ?? [:]
    }

    static func setting(_ date: ArtistReleaseDate?, for id: String, in data: Data) -> Data {
        var values = saved(data)
        if let date, let month = date.month {
            values[id] = date.year * 10_000 + month * 100 + (date.day ?? 0)
        } else {
            values[id] = nil
        }
        return (try? JSONEncoder().encode(values)) ?? data
    }

    @MainActor
    static func resolve(
        albums: [PrimuseKit.Album], songs: [PrimuseKit.Song], preferences: Data,
        cachedDate: (PrimuseKit.Song) -> Date?
    ) -> [String: ArtistReleaseDate] {
        let overrides = saved(preferences)
        var dates: [String: ArtistReleaseDate] = [:]
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone.gmt
        for song in songs where song.sourceID == AppleMusicLibraryService.systemSourceID {
            guard let id = song.albumID, let date = cachedDate(song) else { continue }
            let parts = calendar.dateComponents([.year, .month, .day], from: date)
            guard let year = parts.year, let value = ArtistReleaseDate(year: year, month: parts.month, day: parts.day)
            else { continue }
            if let known = dates[id], known < value { continue }
            dates[id] = value
        }
        for album in albums {
            guard let tag = ArtistReleaseDate(tag: album.year) else { continue }
            if let value = overrides[album.id], value / 10_000 == tag.year,
               let date = ArtistReleaseDate(year: tag.year, month: value / 100 % 100, day: value % 100 == 0 ? nil : value % 100) {
                dates[album.id] = date
            } else if tag.month != nil {
                dates[album.id] = tag
            } else if dates[album.id]?.year != tag.year {
                dates[album.id] = nil
            }
        }
        return dates
    }

    @MainActor
    static func cachedAlbumDate(_ song: PrimuseKit.Song) -> Date? {
        guard let title = song.albumTitle,
              let album = AppServices.shared.appleMusicLibrary.cachedMusicKitSong(amID: song.filePath)?.albums?.first,
              album.title.caseInsensitiveCompare(title) == .orderedSame else { return nil }
        return album.releaseDate
    }
}

struct ArtistAlbumActions: View {
    let album: PrimuseKit.Album
    let library: MusicLibrary
    var editDate: ((PrimuseKit.Album) -> Void)?

    var body: some View {
        AlbumReleaseCategoryMenu(album: album, library: library)
        if let editDate, ArtistReleaseDate(tag: album.year) != nil {
            Button("library_release_date_title", systemImage: "calendar") { editDate(album) }
                .accessibilityIdentifier("artist.album.releaseDate")
        }
    }
}

struct ArtistReleaseDateEditor: View {
    let album: PrimuseKit.Album
    let date: ArtistReleaseDate
    let save: (ArtistReleaseDate?) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var month: Int
    @State private var day: Int

    init(album: PrimuseKit.Album, date: ArtistReleaseDate, save: @escaping (ArtistReleaseDate?) -> Void) {
        self.album = album
        self.date = date
        self.save = save
        _month = State(initialValue: date.month ?? 0)
        _day = State(initialValue: date.day ?? 0)
    }

    private var monthSelection: Binding<Int> {
        Binding(snapshot: month, set: { selected in
            if selected == 0 || day > ArtistReleaseDate.days(in: selected, year: date.year) { day = 0 }
            month = selected
        })
    }

    var body: some View {
        let lastDay = ArtistReleaseDate.days(in: month, year: date.year)
        let value = ArtistReleaseDate(year: date.year, month: month, day: day == 0 ? nil : day)
        VStack(spacing: 18) {
            Text("library_release_date_title").font(.headline)
            Text(verbatim: album.displayTitle).lineLimit(2)
            HStack {
                Text(verbatim: String(date.year))
                Picker("library_release_date_title", selection: monthSelection) {
                    Text(verbatim: "—").tag(0)
                    ForEach(1...12, id: \.self) { Text(verbatim: String(format: "%02d", $0)).tag($0) }
                }
                Picker("library_release_date_title", selection: $day) {
                    Text(verbatim: "—").tag(0)
                    ForEach(1...lastDay, id: \.self) { Text(verbatim: String(format: "%02d", $0)).tag($0) }
                }
                .disabled(month == 0)
            }
            .pickerStyle(.menu)
            .labelsHidden()
            .monospacedDigit()
            HStack {
                Button("reset") { save(nil); dismiss() }
                Spacer()
                Button("cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("save") { save(value); dismiss() }.keyboardShortcut(.defaultAction).disabled(value == nil)
            }
        }
        .padding(24)
        #if os(iOS)
        .presentationDetents([.medium])
        #else
        .frame(width: 360)
        #endif
    }
}

#if os(iOS)
/// 艺人页里曲库已有的最新发行。选择与排序由页面复用发行货架的缓存，
/// 这里不另查目录，也不把入库时间当作发行日期。
@MainActor
struct ArtistFeaturedReleaseCard: View {
    let album: PrimuseKit.Album
    var releaseDate: ArtistReleaseDate?

    @Environment(\.libraryDetailTint) private var tint
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        albumLink(stacked: dynamicTypeSize.isAccessibilitySize)
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .libraryDetailSection(tint: tint, cornerRadius: 24)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("artistFeaturedRelease")
    }

    private func albumLink(stacked: Bool) -> some View {
        NavigationLink(value: album) {
            Group {
                if stacked {
                    VStack(alignment: .leading, spacing: 12) {
                        artwork
                        metadata(expanded: true)
                    }
                } else {
                    HStack(spacing: 12) {
                        artwork
                        metadata(expanded: false)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .layoutPriority(1)
        .accessibilityIdentifier("artistFeaturedRelease.open")
    }

    private var artwork: some View {
        AlbumArtworkView(album: album, size: 96, cornerRadius: 12)
            .frame(width: 96, height: 96)
            .mediaZoomSource(.album, id: album.id, shape: .roundedRect(12))
            .accessibilityHidden(true)
    }

    private func metadata(expanded: Bool) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            if let date = releaseDate ?? ArtistReleaseDate(tag: album.year) {
                Text(verbatim: date.text)
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.72))
            }
            Text(verbatim: album.displayTitle)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white)
                .lineLimit(expanded ? nil : 2)
                .fixedSize(horizontal: false, vertical: true)
            Text(verbatim: "\(max(0, album.songCount)) \(String(localized: "songs_count"))")
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.72))
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}
#endif
