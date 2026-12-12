#if os(tvOS)
import Intents
import SwiftUI
import PrimuseKit

/// 设置 › 资料库:显示与在线服务一组,元数据一组,名称与流派整理一组;去资料库 / 歌单 / 音乐源的三行放最后,
/// 嵌在侧栏里时手一滑按到也不至于一进来就被带走。「在歌单列表显示」说的是「不喜欢的歌曲」那个歌单,
/// 标题靠紧挨着「歌单」那一行才看得懂,所以仍跟在它后面。
struct TVSettingsLibraryPane: View, TVSettingsRowBuilding {
    let pageState: TVSettingsPageState
    let navigate: (TVRoot.Tab) -> Void
    @Environment(TVStore.self) private var store
    @AppStorage(LibraryRowNumberPreferences.storageKey)
    private var showsRowNumbers = LibraryRowNumberPreferences.defaultValue
    @AppStorage(LibraryReviewPreferences.enabledKey)
    private var ratingsAndCommentsEnabled = false
    @AppStorage(DislikedSongsPlaylistPolicy.showsInPlaylistListKey)
    private var showsDislikedPlaylist = DislikedSongsPlaylistPolicy.showsInPlaylistListByDefault
    @AppStorage(GenreSplitPreference.storageKey) private var genreSeparatorsRaw = 0
    @State private var artistNameSettings = ArtistNameSettingsStore.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            TVSettingsSection {
                toggleRow(
                    "list.number",
                    String(localized: "library_show_row_numbers"),
                    note: .app("tv_settings_context_row_numbers"),
                    isOn: $showsRowNumbers
                )
                    .accessibilityIdentifier("library.showRowNumbers")
                settingDivider
                toggleRow(
                    "star.bubble",
                    String(localized: "library_review_feature_title"),
                    note: .app("library_review_feature_description"),
                    isOn: $ratingsAndCommentsEnabled
                )
                // 评论 API 服务挨着「评分与评论」:看别人的评论和写自己的评论是同一件事,和手机、Mac 一样放一起。
                settingDivider
                navRow("bubble.left.and.text.bubble.right", String(localized: "comments_service_title"), TVCommentSettingsView.summary,
                       note: .app("comments_server_privacy_footer")) {
                    pageState.showsCommentSettings = true
                }
                .accessibilityIdentifier("tv.settings.comments")
                settingDivider
                // Last.fm / ListenBrainz,和 iPhone、Mac 同一套上报服务。
                navRow("waveform.path.ecg", String(localized: "scrobble_title"), TVScrobbleSettingsView.summary,
                       note: .app("scrobble_overall_footer"), kind: .scrobble) {
                    pageState.showsScrobbleSettings = true
                }
                .accessibilityIdentifier("tv.settings.scrobble")
            }
            TVSettingsSection {
                navRow("arrow.clockwise", String(localized: "metadata"), PMString("tv_metadata_reread"),
                       note: .kit("tv_metadata_reread_body")) {
                    pageState.showsMetadata = true
                }
                settingDivider
                navRow(
                    "wand.and.stars",
                    String(localized: "metadata_scraping"),
                    TVScraperSettingsView.summary(
                        enabledCount: store.scraperSettings.enabledSources.count
                    ),
                    note: .app("metadata_scraping_desc"),
                    kind: .scraper
                ) {
                    pageState.showsScraperSettings = true
                }
            }
            TVSettingsSection {
                infoRow(
                    "person.2",
                    PMString("artist_name_settings_title"),
                    artistRulesValue + " · " + PMString("artist_name_settings_tv_read_only")
                )
                settingDivider
                toggleRow("square.stack", PMString("artist_name_settings_merge_collaborative_albums"),
                          note: .app("tv_settings_context_merge_collab"), isOn: Binding(
                    get: { artistNameSettings.configuration.mergesCollaborativeAlbums },
                    set: { artistNameSettings.setMergesCollaborativeAlbums($0) }
                ))
                settingDivider
                toggleRow("square.stack", String(localized: "artist_name_settings_merge_same_named_albums"),
                          note: .app("tv_settings_context_merge_same_name"), isOn: Binding(
                    get: { artistNameSettings.configuration.mergesSameNamedAlbums },
                    set: { artistNameSettings.setMergesSameNamedAlbums($0) }
                ))
                settingDivider
                toggleRow("guitars", PMString("genre_split_slash"), detail: PMString("genre_split_tv_detail"), isOn: genreSeparatorBinding(.slash))
                settingDivider
                toggleRow("guitars", PMString("genre_split_comma"), note: .app("genre_split_tv_detail"),
                          isOn: genreSeparatorBinding(.comma))
                settingDivider
                toggleRow("guitars", PMString("genre_split_bar"), note: .app("genre_split_tv_detail"),
                          isOn: genreSeparatorBinding(.bar))
            }
            TVSettingsSection {
                navRow("music.note", PMString("ext.tv.settings.library"), store.libraryStatText, kind: .library) {
                    navigate(.library)
                }
                settingDivider
                navRow("music.note.list", PMString("ext.tv.settings.playlists"),
                       PMString("ext.tv.countOnly", store.playlistCount), kind: .library) { navigate(.playlists) }
                settingDivider
                toggleRow("hand.thumbsdown", String(localized: "disliked_playlist_show_in_list"),
                          detail: String(localized: "disliked_playlist_show_in_list_footer"), isOn: $showsDislikedPlaylist)
                settingDivider
                navRow("server.rack", PMString("ext.tv.settings.sources"),
                       PMString("ext.tv.countOnly", store.sourceCount),
                       note: .app("tv_settings_context_sources"), kind: .sources) { navigate(.sources) }
            }
        }
    }

    private func genreSeparatorBinding(_ option: GenreSeparatorOptions) -> Binding<Bool> {
        Binding(
            get: { GenreSeparatorOptions(rawValue: genreSeparatorsRaw).contains(option) },
            set: { isOn in
                var options = GenreSeparatorOptions(rawValue: genreSeparatorsRaw)
                if isOn { options.insert(option) } else { options.remove(option) }
                genreSeparatorsRaw = options.rawValue
            }
        )
    }

    private var artistRulesValue: String {
        PMString(
            "artist_name_settings_tv_summary",
            artistNameSettings.configuration.separators.count,
            artistNameSettings.configuration.protectedNames.count
        )
    }
}

/// 设置 › 搜索:搜索媒体服务器、智能功能(语义搜索、推荐和智能翻译用的智能服务,按现在的条件出现),
/// Apple Music 与 Siri 的授权。前两行有条件,分隔线跟在它们自己后面,两行都没有时不会顶着一条线。
struct TVSettingsSearchPane: View, TVSettingsRowBuilding {
    let pageState: TVSettingsPageState
    @Environment(TVStore.self) private var store
    @Environment(MusicIntelligenceService.self) private var intelligence
    @AppStorage(ServerSearchFeatureSettings.enabledKey)
    private var serverSearchEnabled = false
    @State private var appleMusic = TVAppleMusicCatalog()
    @State private var siriAuthorization = TVSiriAuthorizationRuntime.status

    var body: some View {
        TVSettingsSection {
            if ServerSearchAvailabilityPolicy.hasSearchableSource(in: store.sourcesStore.sources) {
                toggleRow(
                    "server.rack",
                    PMString("ext.tv.settings.serverSearch"),
                    isOn: $serverSearchEnabled
                )
                .accessibilityIdentifier("tv.settings.serverSearch")
                settingDivider
            }
            if intelligence.shouldExposeRemoteConfiguration {
                navRow(
                    "sparkles",
                    PMString("ext.tv.settings.intelligence"),
                    PMString(
                        intelligence.isSemanticSearchConfigured
                            ? "ext.tv.settings.intelligence.ready"
                            : "ext.tv.settings.intelligence.setup"
                    ),
                    note: .app("tv_settings_context_intelligence"),
                    action: { pageState.showsAISettings = true }
                )
                settingDivider
            }
            appleMusicRow
            settingDivider
            siriRow
        }
        // 用户可能刚在搜索页或 tvOS 设置里改过授权,切到这一类时显示最新状态。
        .onAppear { appleMusic.refreshAuthorization() }
    }

    /// Apple Music 授权入口。搜索页只在输入关键词后才会出现授权行,
    /// 这里给一个常驻位置,并显示当前授权状态。
    @ViewBuilder
    private var appleMusicRow: some View {
        let title = PMString("ext.tv.settings.appleMusic")
        let note = TVSettingsContextNote.app("tv_settings_context_apple_music")
        switch appleMusic.authorization {
        case .authorized:
            infoRow("music.note", title, PMString("ext.tv.settings.appleMusic.authorized"), note: note)
        case .restricted:
            infoRow("music.note", title, PMString("ext.tv.settings.appleMusic.restricted"), note: note)
        case .denied:
            infoRow("music.note", title, PMString("ext.tv.settings.appleMusic.denied"), note: note)
        case .notDetermined:
            navRow("music.note", title, PMString("ext.tv.settings.appleMusic.authorize"),
                   note: note,
                   action: authorizeAppleMusic)
        }
    }

    private func authorizeAppleMusic() {
        Task { @MainActor in await appleMusic.requestAuthorization() }
    }

    /// Siri 授权入口。电台、有声书和播客的名字要授权后才登记给 Siri,
    /// 「播放 某某」才听得懂;第一次播电台时也会问一次。
    @ViewBuilder
    private var siriRow: some View {
        let title = PMString("ext.tv.settings.siri")
        let note = TVSettingsContextNote.app("tv_settings_context_siri")
        switch siriAuthorization {
        case .authorized:
            infoRow("mic.fill", title, PMString("ext.tv.settings.siri.authorized"), note: note)
        case .denied:
            infoRow("mic.fill", title, PMString("ext.tv.settings.siri.denied"), note: note)
        case .notDetermined:
            navRow("mic.fill", title, PMString("ext.tv.settings.siri.authorize"),
                   note: note, action: authorizeSiri)
        case .restricted:
            infoRow("mic.fill", title, PMString("ext.tv.settings.siri.restricted"), note: note)
        @unknown default:
            infoRow("mic.fill", title, PMString("ext.tv.settings.siri.restricted"), note: note)
        }
    }

    private func authorizeSiri() {
        TVSiriAuthorizationRuntime.request { status in
            siriAuthorization = status
            if status == .authorized {
                NotificationCenter.default.post(name: .primuseTVSiriRadioCatalogDidChange, object: nil)
            }
        }
    }
}
#endif
