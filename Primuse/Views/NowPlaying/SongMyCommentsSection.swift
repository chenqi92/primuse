import PrimuseKit
import SwiftUI

/// 评论入口在不在、「添加评论服务」去哪儿。播放页自己读 `@AppStorage` 跟着开关变;设置页(播放页按钮、转轮)
/// 只在列选项时问一次。
@MainActor
enum SongCommentsEntry {
    static var ownCommentsEnabled: Bool {
        UserDefaults.standard.bool(forKey: LibraryReviewPreferences.enabledKey)
    }

    /// 设置里列不列「评论」:配了评论服务,或开着「评分与评论」。
    static func isOffered(serverStore: CommentAPIServerStore = .shared) -> Bool {
        SongCommentsPresentationPolicy.offersComments(
            hasEnabledServers: serverStore.hasEnabledServers,
            ownCommentsEnabled: ownCommentsEnabled
        )
    }

    /// 评论页里「添加评论服务」打开的设置:iPhone / iPad 直接进服务列表那一页;Mac 上那一页是「外观」里
    /// 资料库那一组的一行(点开是弹框),停在那一行。
    static var serviceSettingID: String {
        #if os(macOS)
        "comments.servers"
        #else
        SettingsPage.comments.id
        #endif
    }
}

/// 评论入口那颗按钮、那一行(Mac 播放页、「更多」菜单):配了评论服务或开着「评分与评论」,而且这一首能看评论时
/// 才显示。自己读 `@AppStorage`,在设置窗口里一打开「评分与评论」,播放页上的入口当场出现。
struct SongCommentsEntryGate<Content: View>: View {
    let isEligible: Bool
    @ViewBuilder let content: () -> Content

    @State private var serverStore = CommentAPIServerStore.shared
    @AppStorage(LibraryReviewPreferences.enabledKey) private var ownCommentsEnabled = false

    var body: some View {
        if isEligible, SongCommentsPresentationPolicy.offersComments(
            hasEnabledServers: serverStore.hasEnabledServers, ownCommentsEnabled: ownCommentsEnabled
        ) {
            content()
        }
    }
}

/// 评论页最上面的「我的评论」(开着「评分与评论」时):这首歌自己写的评论,添加、编辑用资料库详情页同一个
/// 编辑框;写过歌词评论时还有一行条数,点开是歌词评论列表。
///
/// 自己的评论出现时读一次,评分评论或歌词评论变了再读,不在 body 里读。`libraryReview(for:song:)`
/// 拿的是手上这首歌,不再按 id 去曲库目录找它。
struct SongMyCommentsSection: View {
    let song: Song
    let appearance: NowPlayingAppearance?
    let isCarousel: Bool

    @Environment(MusicLibrary.self) private var library
    @Environment(\.nowPlayingCarouselTapGuard) private var tapGuard
    @State private var lyricStore = LyricLineCommentStore.shared
    @State private var loaded: Loaded?
    @State private var showsEditor = false
    @State private var lyricComments: LyricCommentPresentation?

    private struct ReadKey: Equatable {
        let songID: String
        let reviews: Int
        let lyricComments: UInt
    }

    private struct Loaded: Equatable {
        let key: ReadKey
        let comment: String
        let lyricCommentCount: Int
    }

    private var primaryColor: Color { appearance?.primary ?? .primary }
    private var secondaryColor: Color { appearance?.secondary ?? .secondary }
    private var tertiaryColor: Color { appearance?.tertiary ?? Color.secondary.opacity(0.72) }

    var body: some View {
        let key = ReadKey(songID: song.id, reviews: library.libraryReviewRevision, lyricComments: lyricStore.revision)
        let current = loaded?.key.songID == song.id ? loaded : nil
        let comment = current?.comment ?? ""
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "person.crop.circle")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(Color.accentColor)
                Text("comments_mine_title")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(primaryColor)
                Spacer(minLength: 8)
                Button {
                    tapGuard.perform { showsEditor = true }
                } label: {
                    Text(comment.isEmpty ? LocalizedStringKey("library_review_add_comment")
                         : LocalizedStringKey("library_review_edit_comment"))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(primaryColor)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(primaryColor.opacity(0.1), in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityHint(Text("library_review_comment_hint"))
            }

            if current == nil {
                EmptyView()
            } else if comment.isEmpty {
                Text("comments_mine_empty")
                    .font(.footnote)
                    .foregroundStyle(tertiaryColor)
            } else {
                Text(verbatim: comment)
                    .font(.system(size: 15))
                    .lineSpacing(4)
                    .foregroundStyle(primaryColor)
                    .lineLimit(isCarousel ? 4 : 6)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .onTapGesture { tapGuard.perform { showsEditor = true } }
                    .accessibilityAddTraits(.isButton)
            }

            if let count = current?.lyricCommentCount, count > 0 {
                lyricCommentsRow(count: count)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            RoundedRectangle(cornerRadius: isCarousel ? 16 : 14, style: .continuous)
                .fill(primaryColor.opacity(appearance == nil ? 0.05 : (appearance?.isLight == true ? 0.06 : 0.08)))
                .overlay {
                    RoundedRectangle(cornerRadius: isCarousel ? 16 : 14, style: .continuous)
                        .strokeBorder(primaryColor.opacity(0.08), lineWidth: 0.5)
                }
        }
        // 换歌、改了评论时当场重读(读的是内存里的评分评论和一小份歌词评论文件),第一帧就是读到的样子。
        .onChange(of: key, initial: true) { _, key in read(key) }
        .sheet(isPresented: $showsEditor) {
            LibraryReviewCommentEditor(subject: .song(song.id))
                .playerPresentationColorScheme()
        }
        .sheet(item: $lyricComments) { presentation in
            LyricLineCommentsSheet(presentation: presentation, song: song)
                .playerPresentationColorScheme()
        }
    }

    private func lyricCommentsRow(count: Int) -> some View {
        Button {
            tapGuard.perform { lyricComments = LyricCommentPresentation(songID: song.id) }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "text.quote")
                    .font(.caption.weight(.semibold))
                Text("lyrics_comments_title")
                    .font(.subheadline)
                Spacer(minLength: 8)
                Text(verbatim: "\(count)")
                    .font(.subheadline.monospacedDigit())
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(tertiaryColor)
            }
            .foregroundStyle(secondaryColor)
            .padding(.top, 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text("lyrics_comments_title"))
        .accessibilityValue(Text(verbatim: "\(count)"))
    }

    private func read(_ key: ReadKey) {
        let review = library.libraryReview(for: .song(song.id), song: song)
        let count = (try? lyricStore.comments(songID: song.id).count) ?? 0
        loaded = Loaded(key: key, comment: review?.comment ?? "", lyricCommentCount: count)
    }
}

/// 没配评论服务、只开着「评分与评论」时,评论页里自己那一块下面的提示:配了评论服务还能看到别人的评论。
struct SongCommentsServiceHint: View {
    let appearance: NowPlayingAppearance?
    let onOpenSettings: () -> Void

    @Environment(\.nowPlayingCarouselTapGuard) private var tapGuard

    private var primaryColor: Color { appearance?.primary ?? .primary }
    private var secondaryColor: Color { appearance?.secondary ?? .secondary }

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "bubble.left.and.text.bubble.right")
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(secondaryColor)
            Text("comments_service_hint")
                .font(.footnote)
                .foregroundStyle(secondaryColor)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Button {
                tapGuard.perform(onOpenSettings)
            } label: {
                Label("comments_server_add", systemImage: "plus")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(primaryColor)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(primaryColor.opacity(0.11), in: Capsule())
            }
            .buttonStyle(.plain)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 24)
        .padding(.vertical, 20)
    }
}
