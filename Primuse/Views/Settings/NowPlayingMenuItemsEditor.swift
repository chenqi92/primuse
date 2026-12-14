#if os(iOS)
import PrimuseKit
import SwiftUI

/// 音乐播放页「更多」菜单里的显示项目。
struct NowPlayingMenuItemsEditor: View {
    @Binding var storage: String

    private var layout: NowPlayingControlLayout { .decode(storage) }

    static let groups: [(LocalizedStringKey, [NowPlayingMenuItem])] = [
        ("player_menu_group_quick", [.like, .fullScreen, .immersiveFaceToggle, .share, .addToPlaylist, .delete]),
        ("player_menu_group_modes", [.shuffle, .shufflePreference, .repeatMode, .karaoke, .singAlong, .medley, .continueMedley]),
        ("player_menu_group_song", [
            .scrape, .reloadLyrics, .songRadio, .similarSongs, .comments, .dislike,
            .playbackRange, .clipExport, .savedTransition, .shuffleLink,
            .editTags, .editLyrics, .exportText,
        ]),
        ("player_menu_group_go", [.showInLibrary, .songInfo, .goToAlbum, .goToArtist, .openInAppleMusic]),
        ("player_menu_group_playback", [
            .lyrics, .queue, .cast, .miniPlayerLyrics, .floatingLyrics, .lyricsFontSize, .lyricsFont, .lyricsWeight,
            .lyricsScrollMotion, .translationFontSize, .lyricsTranslation, .lyricsTiming, .lyricsMotion, .fullScreenEffect,
            .lockControls, .orientation, .sleepTimer, .equalizer, .playbackRate, .pitch,
        ]),
    ]

    var body: some View {
        NowPlayingMenuItemsForm(
            groups: Self.groups,
            footerKey: "player_menu_items_footer",
            hiddenCount: layout.hiddenMenuItems.count,
            shows: { layout.showsMenuItem($0) },
            setShown: { storage = layout.settingMenuItem($0, visible: $1).encoded() },
            showAll: { storage = layout.showingAllMenuItems().encoded() }
        )
    }
}

/// 有声书或播客播放页「更多」菜单里的显示项目。
struct SpokenWordMenuItemsEditor: View {
    let kind: SpokenWordPlayerKind
    @Binding var storage: String

    private var layout: SpokenWordControlLayout { .decode(storage, kind: kind) }

    private static let playbackItems: [NowPlayingMenuItem] = [
        .spokenWordVideo, .transcript, .cast, .lyricsFontSize, .lyricsFont, .lyricsWeight, .lyricsScrollMotion,
        .translationFontSize, .transcriptOffset, .lyricsTranslation, .lockControls, .orientation, .sleepTimer, .equalizer,
        .playbackRate,
    ]

    static let audiobookGroups: [(LocalizedStringKey, [NowPlayingMenuItem])] = [
        ("player_menu_group_quick", [.like, .share, .addToPlaylist, .delete]),
        ("player_menu_group_book", [
            .bookmark, .chaptersAndBookmarks, .goToBook, .generateTranscript, .importTranscripts, .exportText, .songInfo,
            .editTags, .editLyrics, .reloadLyrics, .openInAppleMusic,
        ]),
        ("player_menu_group_spoken_playback", [.repeatChapter] + playbackItems),
    ]

    /// 资料库里的播客(自己下载、标成播客的歌)走的也是播客这一份配置,菜单里有加歌单、
    /// 改标签这些曲库项,所以播客这边把它们也列出来。
    static let podcastGroups: [(LocalizedStringKey, [NowPlayingMenuItem])] = [
        ("player_menu_group_quick", [.like, .share, .addToPlaylist, .delete]),
        ("player_menu_group_episode", [
            .podcastMarkPlayed, .podcastDownload, .podcastEpisodeDetails, .podcastGoToShow, .upNext,
            .chaptersAndBookmarks, .generateTranscript, .exportText,
        ]),
        ("podcast_local_shows", [
            .goToBook, .songInfo, .editTags, .editLyrics, .importTranscripts, .reloadLyrics, .openInAppleMusic,
        ]),
        ("player_menu_group_spoken_playback", playbackItems),
    ]

    var body: some View {
        NowPlayingMenuItemsForm(
            groups: kind == .podcast ? Self.podcastGroups : Self.audiobookGroups,
            footerKey: "player_menu_items_spoken_footer",
            displayItem: { kind == .podcast && $0 == .goToBook ? .podcastGoToShow : $0 },
            titleOverride: { $0 == .exportText ? "transcript_export_menu" : nil },
            hiddenCount: layout.hiddenMenuItems.count,
            shows: { layout.showsMenuItem($0) },
            setShown: { storage = layout.settingMenuItem($0, visible: $1).encoded() },
            showAll: { storage = layout.showingAllMenuItems().encoded() }
        )
    }
}

/// 「更多」菜单项开关的表单,音乐与有声内容共用:按分组列开关,底下一键全部显示。
private struct NowPlayingMenuItemsForm: View {
    let groups: [(LocalizedStringKey, [NowPlayingMenuItem])]
    let footerKey: LocalizedStringKey
    var displayItem: (NowPlayingMenuItem) -> NowPlayingMenuItem = { $0 }
    var titleOverride: (NowPlayingMenuItem) -> LocalizedStringKey? = { _ in nil }
    let hiddenCount: Int
    let shows: (NowPlayingMenuItem) -> Bool
    let setShown: (NowPlayingMenuItem, Bool) -> Void
    let showAll: () -> Void

    var body: some View {
        Form {
            ForEach(Array(groups.enumerated()), id: \.offset) { offset, group in
                Section {
                    ForEach(group.1.filter(\.isOfferedInEditor)) { item in
                        Toggle(isOn: Binding(
                            get: { shows(item) },
                            set: { setShown(item, $0) }
                        )) {
                            let resolved = displayItem(item)
                            Label {
                                Text(titleOverride(item) ?? resolved.editorTitleKey)
                            } icon: {
                                Image(systemName: resolved.editorSymbol)
                            }
                        }
                    }
                } header: {
                    if offset == 0 {
                        SettingsInfoHeader(group.0) { Text(footerKey) }
                    } else {
                        Text(group.0)
                    }
                }
            }

            Section {
                Button("player_menu_items_show_all", action: showAll)
                    .disabled(hiddenCount == 0)
            }
        }
        .navigationTitle("player_menu_items_title")
        .navigationBarTitleDisplayMode(.inline)
    }
}

extension NowPlayingMenuItem {
    /// 和「更多」菜单里那一项同一个图标。
    var editorSymbol: String {
        switch self {
        case .like: LikeSymbolStyle.current.outline
        case .fullScreen: "viewfinder.rectangular"
        case .share: "square.and.arrow.up"
        case .addToPlaylist: "text.badge.plus"
        case .delete: "trash"
        case .karaoke: "music.mic.circle"
        case .medley: "rectangle.stack.badge.play"
        case .scrape: "wand.and.stars"
        case .reloadLyrics: "arrow.clockwise.circle"
        case .similarSongs: "sparkles"
        case .dislike: "hand.thumbsdown"
        case .playbackRange: "selection.pin.in.out"
        case .editTags: "tag"
        case .editLyrics: "quote.bubble"
        case .songInfo: "info.circle"
        case .goToAlbum: "square.stack"
        case .goToArtist: "music.mic"
        case .openInAppleMusic: "arrow.up.right.square"
        case .cast: "airplayaudio"
        case .lyrics: "quote.bubble"
        case .queue: "list.bullet"
        case .shuffle: "shuffle"
        case .shufflePreference: "dice"
        case .repeatMode: "repeat"
        case .showInLibrary: "music.note.list"
        case .fullScreenEffect: "viewfinder.rectangular"
        case .lockControls: "lock"
        case .continueMedley: "music.note"
        case .lyricsFontSize: "textformat.size"
        case .lyricsFont: "textformat"
        case .lyricsScrollMotion: "arrow.up.and.down.text.horizontal"
        case .translationFontSize: "character.textbox"
        case .lyricsTranslation: "character.bubble"
        case .transcript: "text.bubble"
        case .bookmark: "bookmark"
        case .upNext: "list.bullet"
        case .spokenWordVideo: "play.rectangle"
        case .transcriptOffset: "arrow.left.arrow.right"
        case .pitch: PlaybackPitchText.symbol
        case .lyricsWeight: "bold"
        case .miniPlayerLyrics: "captions.bubble"
        case .floatingLyrics: "pip"
        case .lyricsMotion: "text.line.first.and.arrowtriangle.forward"
        case .sleepTimer: "moon.zzz"
        case .equalizer: "slider.vertical.3"
        case .playbackRate: "speedometer"
        case .goToBook: "books.vertical"
        case .chaptersAndBookmarks: "list.bullet.indent"
        case .podcastEpisodeDetails: "info.circle"
        case .podcastGoToShow: "rectangle.stack"
        case .podcastMarkPlayed: "checkmark.circle"
        case .podcastDownload: "arrow.down.circle"
        case .clipExport: SongPlaybackRangeEditor.clipSymbol
        case .generateTranscript: "waveform.and.mic"
        case .importTranscripts: "square.and.arrow.down.on.square"
        case .immersiveFaceToggle: "photo"
        case .shuffleLink: "link"
        case .exportText: "doc.text"
        case .lyricsTiming: "ruler"
        case .singAlong: KaraokeSingAlongText.symbol
        case .orientation: "rectangle.landscape.rotate"
        case .repeatChapter: "repeat.1"
        case .comments: "bubble.left.and.text.bubble.right"
        case .songRadio: "dot.radiowaves.left.and.right"
        case .savedTransition: SavedTransitionEditor.symbol
        }
    }

    /// 这台设备的编辑页里列不列出来:横竖屏切换只在手机上列;评论在配了评论源或开着「评分与评论」时列。
    @MainActor
    var isOfferedInEditor: Bool {
        switch self {
        case .orientation: NowPlayingControlsEditorView.offersOrientationControl
        case .comments: SongCommentsEntry.isOffered()
        default: true
        }
    }

    var editorTitleKey: LocalizedStringKey {
        switch self {
        case .like: "player_controls_action_like"
        case .fullScreen: "full_screen_player"
        case .share: "share"
        case .addToPlaylist: "add_to_playlist"
        case .delete: "delete"
        case .karaoke: "karaoke_title"
        case .medley: "player_menu_item_medley"
        case .scrape: "scrape_song"
        case .reloadLyrics: "lyrics_reload_from_source"
        case .similarSongs: "similar_songs"
        case .dislike: "song_dislike"
        case .playbackRange: "playback_range_title"
        case .editTags: "tag_editor_menu"
        case .editLyrics: "lyrics_editor_menu"
        case .songInfo: "song_info"
        case .goToAlbum: "go_to_album"
        case .goToArtist: "go_to_artist"
        case .openInAppleMusic: "apple_music_open_in_app"
        case .cast: "cast_to_device"
        case .lyrics: "lyrics_title"
        case .queue: "a11y_queue"
        case .shuffle: "shuffle"
        case .shufflePreference: "shuffle_preference_title"
        case .repeatMode: "repeat"
        case .showInLibrary: "show_in_library"
        case .fullScreenEffect: "fullscreen_effect_settings_title"
        case .lockControls: "immersive_lock_controls"
        case .continueMedley: "medley_continue_full"
        case .lyricsFontSize: "lyrics_font_size"
        case .lyricsFont: "transcript_font"
        case .lyricsScrollMotion: "player_lyrics_motion"
        case .translationFontSize: "lyrics_translation_font_size"
        case .lyricsTranslation: "lyrics_translation_title"
        case .transcript: "spoken_word_text_tab"
        case .bookmark: "spoken_word_add_bookmark"
        case .upNext: "up_next"
        case .spokenWordVideo: "spoken_word_video_show"
        case .transcriptOffset: "transcript_offset_title"
        case .pitch: "karaoke_key"
        case .lyricsWeight: "lyrics_weight"
        case .miniPlayerLyrics: "mini_player_show_lyrics"
        case .floatingLyrics: "lyrics_pip_title"
        case .lyricsMotion: "immersive_lyrics_motion_title"
        case .sleepTimer: "sleep_timer"
        case .equalizer: "equalizer"
        case .playbackRate: "playback_rate"
        case .goToBook: "spoken_word_go_to_book"
        case .chaptersAndBookmarks: "spoken_word_chapters_and_bookmarks"
        case .podcastEpisodeDetails: "podcast_player_episode_details"
        case .podcastGoToShow: "podcast_go_to_show"
        case .podcastMarkPlayed: "podcast_mark_played"
        case .podcastDownload: "podcast_download"
        case .clipExport: "clip_export_tab"
        case .generateTranscript: "transcript_generation_title"
        case .importTranscripts: "transcript_import_title"
        case .immersiveFaceToggle: "player_menu_item_immersive_face"
        case .shuffleLink: "shuffle_link_menu"
        case .exportText: "lyrics_export_menu"
        case .lyricsTiming: "lyrics_timing_title"
        case .singAlong: "sing_along_title"
        case .orientation: "player_controls_action_orientation"
        case .repeatChapter: "spoken_word_repeat_chapter"
        case .comments: "comments_view_action"
        case .songRadio: "start_song_radio"
        case .savedTransition: "saved_transition_menu"
        }
    }
}
#endif
