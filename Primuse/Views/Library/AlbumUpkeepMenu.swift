import PrimuseKit
import SwiftUI

/// 菜单里的「补全缺失元数据」:和多选歌曲时的四种一样。自己不读环境,摆在工具栏菜单、长按菜单里都行。
struct ScrapePartsMenu: View {
    let start: (_ parts: ScrapeParts, _ replacing: Bool) -> Void

    var body: some View {
        Menu {
            Button("scrape_parts_all", systemImage: "wand.and.stars") { start(.all, false) }
            Button("scrape_parts_lyrics_only", systemImage: "text.quote") { start(.lyrics, false) }
            Button("scrape_parts_cover_only", systemImage: "photo") { start(.cover, false) }
            Button("scrape_replace_covers", systemImage: "arrow.triangle.2.circlepath") { start(.cover, true) }
        } label: {
            Label("scrape_missing_metadata", systemImage: "wand.and.stars")
        }
        .accessibilityIdentifier("album.scrape")
    }
}

/// 资料库里一张专辑卡片的长按菜单:发行类别,整张专辑的刮削和重读标签。
struct AlbumUpkeepMenuItems: View {
    let album: Album
    let library: MusicLibrary

    var body: some View {
        AlbumReleaseCategoryMenu(album: album, library: library)
        ScrapePartsMenu { AlbumScrape.run(album, parts: $0, replacing: $1) }
        TagRereadMenuButton(target: .album(album))
    }
}

/// 从专辑卡片上刮削整张专辑。卡片没有页面可以挂提示,要问的用系统提示框;专辑页有自己的(`scrapeStartAlert`),话是同一套。
@MainActor
enum AlbumScrape {
    static func run(_ album: Album, parts: ScrapeParts, replacing: Bool) {
        let services = AppServices.shared
        let library = services.musicLibrary
        let scraper = services.scraperService
        Task {
            // 等长按菜单收完再弹,不和它抢。
            try? await Task.sleep(for: .milliseconds(250))
            guard services.scraperSettingsStore.hasEnabledSource(for: parts) else { return askForSource() }
            guard let songs = await library.albumSongsOffTheMain(album.id) else { return LibraryReadFailureNotice.show() }
            guard !songs.isEmpty else { return }
            guard replacing else {
                ScrapeStartFeedback.began(scraper.scrapeMissingMetadata(songs: songs, in: library, parts: parts))
                return
            }
            let request = CoverReplacementRequest(selected: songs, in: services.sourcesStore)
            var actions = [SystemPrompt.Action(title: String(localized: "cancel"), role: .cancel)]
            if !request.songs.isEmpty {
                actions.insert(SystemPrompt.Action(title: String(localized: "scrape_replace_covers_confirm"), role: .destructive) {
                    ScrapeStartFeedback.began(scraper.replaceCovers(songs: request.songs, in: library))
                }, at: 0)
            }
            SystemPrompt.present(title: String(localized: "scrape_replace_covers"), message: request.message, actions: actions)
        }
    }

    private static func askForSource() {
        SystemPrompt.present(
            title: String(localized: "scraper_no_source_title"), message: String(localized: "scraper_no_source_message"),
            actions: [
                SystemPrompt.Action(title: String(localized: "scraper_no_source_open_settings")) {
                    SettingsNavigation.shared.open(SettingsPage.scraping.id)
                },
                SystemPrompt.Action(title: String(localized: "cancel"), role: .cancel),
            ]
        )
    }
}
