#if os(tvOS)
import SwiftUI
import XCTest
import PrimuseKit
@testable import PrimuseTV

/// 歌单页拼贴海报的样子：用带封面的虚构曲库把一级页、详情页和「查看全部」各画一遍，每一页都要有焦点。
@MainActor
final class TVPlaylistPagesTests: XCTestCase {
    func testPosterPagesShowTheCoverWallAndHaveFocus() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let suite = directory.lastPathComponent
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        var resumeIDs: [String] = []
        defer {
            for id in resumeIDs { PlaylistResumeLedger.shared.remove(playlistID: id) }
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let sources = SourcesStore(storageDirectoryURL: directory)
        try sources.addDurably(MusicSource(id: "posters", name: "Posters", type: .local))
        let library = MusicLibrary(storageDirectory: directory)
        await library.whenReady()
        let store = TVStore(sourcesStore: sources, library: library, defaults: defaults,
                            sessionStore: PlaybackSessionStore(url: directory.appendingPathComponent("session.json")))
        let artDirectory = MetadataAssetStore.shared.artworkDirectoryURL
        try FileManager.default.createDirectory(at: artDirectory, withIntermediateDirectories: true)
        let albums = ["潮汐手记", "离岸灯火", "河畔旅馆", "松针与雪", "无人海峡", "晨雾码头",
                      "纸船夜航", "北岸来信", "山谷回声", "灯塔日记", "午夜邮差", "晴空计划"]
        let titles = ["折纸信封", "慢车", "晚风", "旧唱片", "回声"]
        var songs: [Song] = []
        for (index, album) in albums.enumerated() {
            let file = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased() + ".jpg"
            let url = artDirectory.appendingPathComponent(file)
            let art = try XCTUnwrap(ImageRenderer(content: Self.cover(index)).uiImage?.jpegData(compressionQuality: 0.88))
            try art.write(to: url, options: .withoutOverwriting)
            addTeardownBlock { try? FileManager.default.removeItem(at: url) }
            for track in 0..<3 {
                var song = Song(id: "poster-\(index)-\(track)", title: titles[(index + track) % titles.count] + " \(index + 1)",
                                albumTitle: album, artistName: index % 2 == 0 ? "远湾乐团" : "纸船乐队",
                                trackNumber: track + 1, duration: 200 + Double(index * 7 + track * 13),
                                fileFormat: .flac, filePath: "/posters/\(index)-\(track).flac", sourceID: "posters")
                song.coverArtFileName = file
                songs.append(song)
            }
        }
        library.addSongs(songs)
        await library.waitForPendingIndex()
        let commute = library.createPlaylist(name: "通勤路上", songIDs: songs.map(\.id)).id
        let jazz = library.createPlaylist(name: "午后爵士", songIDs: songs.prefix(15).map(\.id)).id
        _ = library.createPlaylist(name: "深夜写字", songIDs: songs.suffix(20).map(\.id))
        _ = library.createPlaylist(name: "雨天慢车", songIDs: songs.enumerated().filter { $0.offset % 3 == 0 }.map(\.element.id))
        for song in songs.prefix(9) { library.toggleLiked(songID: song.id) }
        defaults.set(true, forKey: LibraryReviewPreferences.enabledKey)
        for (offset, song) in songs.prefix(6).enumerated() {
            library.updateLibraryReview(for: .song(song.id), rating: 5 - offset % 3, comment: "")
        }
        resumeIDs = [commute, jazz]
        PlaylistResumeLedger.shared.save(PlaylistResumePoint(playlistID: jazz, songID: songs[8].id, position: 40,
                                                             duration: 240, updatedAt: Date(timeIntervalSinceNow: -60)))
        PlaylistResumeLedger.shared.save(PlaylistResumePoint(playlistID: commute, songID: songs[11].id, position: 133,
                                                             duration: 240))

        try await checkPage(TVPlaylistsView(focusRequest: 1), named: "PosterIndex", store: store, defaults: defaults)
        let playlist = try XCTUnwrap(store.normalPlaylists.first { $0.id == commute })
        try await checkPage(TVPlaylistDetailView(playlist: playlist, openPlayer: {}), named: "PosterDetail",
                            store: store, defaults: defaults)
        try await checkPage(TVPrivatePlaylistsView(), named: "PosterAll", store: store, defaults: defaults)
    }

    /// 一张虚构专辑的封面：两种取色的渐变、一个圆，隔几张加斜条纹。
    private static func cover(_ index: Int) -> some View {
        let hues: [Double] = [0.97, 0.47, 0.12, 0.75, 0.58, 0.04, 0.33, 0.86, 0.52, 0.08, 0.66, 0.2]
        let hue = hues[index % hues.count]
        return ZStack {
            LinearGradient(colors: [Color(hue: hue, saturation: 0.62, brightness: 0.82),
                                    Color(hue: (hue + 0.18).truncatingRemainder(dividingBy: 1), saturation: 0.55, brightness: 0.32)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            if index % 3 == 1 {
                HStack(spacing: 28) {
                    ForEach(0..<14, id: \.self) { _ in Rectangle().fill(.white.opacity(0.14)).frame(width: 26) }
                }
                .rotationEffect(.degrees(45))
            }
            Circle()
                .fill(Color(hue: (hue + 0.5).truncatingRemainder(dividingBy: 1), saturation: 0.45, brightness: 0.95))
                .frame(width: 200 + CGFloat(index % 4) * 30)
                .offset(x: index % 2 == 0 ? -110 : 120, y: index % 3 == 0 ? -120 : 90)
        }
        .frame(width: 600, height: 600)
        .clipped()
    }

    private func checkPage<Page: View>(_ page: Page, named name: String, store: TVStore,
                                       defaults: UserDefaults) async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        let host = UIHostingController(rootView: page
            .defaultAppStorage(defaults)
            .environment(store).environment(TVThemeState.shared)
            .environment(TVAppearanceState()).environment(MusicIntelligenceService())
            .preferredColorScheme(.dark))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKeyAndVisible()
        }
        // 封面要从磁盘解图、取色：多等一会儿再拍（编译机负载高时解图更慢）。
        try await Task.sleep(for: .seconds(6))
        host.view.layoutIfNeeded()
        for _ in 0..<40 {
            if UIFocusSystem.focusSystem(for: host.view)?.focusedItem != nil { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertNotNil(UIFocusSystem.focusSystem(for: host.view)?.focusedItem, name)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 0.65
        let image = UIGraphicsImageRenderer(bounds: host.view.bounds, format: format).image { _ in
            host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
        }
        let attachment = XCTAttachment(image: image)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
#endif
