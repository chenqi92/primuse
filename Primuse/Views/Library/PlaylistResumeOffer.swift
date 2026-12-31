import PrimuseKit
import SwiftUI

enum PlaylistResumePrompt: String {
    case always, lastDay, never

    func allows(_ point: PlaylistResumePoint, now: Date = .now) -> Bool {
        switch self {
        case .always: return true
        case .lastDay: return (0...86_400).contains(now.timeIntervalSince(point.updatedAt))
        case .never: return false
        }
    }
}

/// 定下来要提议接着听的那一首。
struct PlaylistResumeOfferPresentation: Equatable {
    let playlistID: String
    let song: Song
    /// 那一行在眼前这一列里的编号(从 1 数,置灰的占位也算),和行上的编号一致。
    let number: Int
    /// 继续时从第几秒开始,0 是从这首的开头。
    let position: Double

    /// 「上次听到第 N 首」。
    var heading: String {
        String(format: String(localized: "playlist_resume_heading_format"), number)
    }

    func reconciled(with rows: [Song?]) -> Self? {
        guard let index = rows.firstIndex(where: { $0?.id == song.id }), let current = rows[index],
              position > 0 || rows[..<index].contains(where: { $0 != nil }) else { return nil }
        return Self(playlistID: playlistID, song: current, number: index + 1, position: position)
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.playlistID == rhs.playlistID && lhs.song.id == rhs.song.id
            && lhs.number == rhs.number && lhs.position == rhs.position
    }
}

/// 打开歌单时接着上次听到的地方(`PlaylistResumeLedger`):列表定位到那一首、高亮一下;播放器不在那一首上时,
/// 底部浮一条小提示「上次听到第 N 首」,可以继续播放、从头播放或关掉,不理它也不碍事。页面用 `.modifier(...)` 挂上。
///
/// - `revision`:列表内容的版本。打开时列表还空着(曲库、智能歌单的匹配还没出来)就等它变了再看。
/// - `isEnabled`:页面是平常的样子(不在找歌、多选、重排,不是带着要定位的歌进来的)。打开时不是,这次就不提;
///   提示露着时进了这些状态也收起。
/// - `rows`:眼前这一列,按显示的先后;置灰的占位传 nil(编号照数,不参与匹配)。
/// - `toasts`:这一页自己的提示条。它露出来时这条先让开,免得叠在一起。
/// - `onResume` / `onRestart`:页面自己的「点这一首」与「按顺序播放全部」,队列和最近播放照常记成这张歌单。
struct PlaylistResumeOfferModifier<Revision: Equatable>: ViewModifier {
    let playlistID: String
    let revision: Revision
    let isEnabled: Bool
    let location: SongListLocation
    let toasts: PMToastPresenter?
    let rows: () -> [Song?]
    let onResume: (Song) -> Void
    let onRestart: () -> Void

    init(
        playlistID: String, revision: Revision, isEnabled: Bool, location: SongListLocation,
        toasts: PMToastPresenter? = nil, rows: @escaping () -> [Song?],
        onResume: @escaping (Song) -> Void, onRestart: @escaping () -> Void
    ) {
        self.playlistID = playlistID
        self.revision = revision
        self.isEnabled = isEnabled
        self.location = location
        self.toasts = toasts
        self.rows = rows
        self.onResume = onResume
        self.onRestart = onRestart
    }

    @Environment(AudioPlayerService.self) private var player
    #if os(iOS)
    @AppStorage(PlaylistDetailDisplayPreferences.resumePromptKey)
    private var resumePrompt = PlaylistResumePrompt.always
    #else
    private let resumePrompt = PlaylistResumePrompt.always
    #endif
    /// 这一页(这张歌单)已经看过要不要提议了:一次打开只看一次。
    @State private var consideredPlaylistID: String?
    /// 定下来了、等页面推入的动画走完再浮上来。
    @State private var pending: PlaylistResumeOfferPresentation?
    @State private var presented: PlaylistResumeOfferPresentation?

    private struct Trigger: Equatable {
        let playlistID: String
        let revision: Revision
    }

    /// 页面推进来的那一下先走完,提示再浮上来,不和整页一起挤进来。
    private static var entranceDelay: Duration { .milliseconds(450) }

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .bottom) {
                ZStack(alignment: .bottom) {
                    if let presented, presented.playlistID == playlistID, isEnabled, toasts?.current == nil {
                        PlaylistResumeHint(
                            offer: presented,
                            onResume: { resume(presented) },
                            onRestart: { restart(presented) },
                            onClose: dismiss
                        )
                        .padding(.horizontal, 16)
                        .padding(.bottom, 12)
                        .pmToastTransition(edge: .bottom)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                .pmAnimation(.toast, value: presented != nil)
            }
            .task(id: Trigger(playlistID: playlistID, revision: revision)) { consider() }
            .task(id: pending?.playlistID) { await floatInPending() }
            .onChange(of: isEnabled) { _, enabled in
                if !enabled { dismiss() }
            }
            .onChange(of: resumePrompt) { _, prompt in
                guard let point = PlaylistResumeLedger.shared.point(for: playlistID), prompt.allows(point) else {
                    dismiss()
                    return
                }
            }
            .onChange(of: player.currentSong?.id) { _, songID in
                // 别的办法放起了这张歌单里的歌(点了一行、播放全部):不用再问。
                guard pending != nil || presented != nil, let songID,
                      rows().contains(where: { $0?.id == songID }) else { return }
                dismiss()
            }
    }

    private func consider() {
        guard consideredPlaylistID != playlistID else {
            if let offer = pending {
                pending = offer.reconciled(with: rows())
            } else if let offer = presented {
                presented = offer.reconciled(with: rows())
            }
            return
        }
        presented = nil
        pending = nil
        // 提示和自动定位一起关闭，让歌单从头部打开。播放进度仍由记录器保存。
        guard isEnabled, let point = PlaylistResumeLedger.shared.point(for: playlistID), resumePrompt.allows(point) else {
            consideredPlaylistID = playlistID
            return
        }
        let shown = rows()
        guard !shown.isEmpty else { return }
        consideredPlaylistID = playlistID
        guard let offer = PlaylistResumePolicy.offer(
            point: point,
            songIDs: shown.compactMap { $0?.id },
            currentSongID: player.currentSong?.id
        ), let row = shown.firstIndex(where: { $0?.id == offer.songID }), let song = shown[row] else { return }
        location.locate(offer.songID)
        guard offer.prompts else { return }
        pending = PlaylistResumeOfferPresentation(
            playlistID: playlistID, song: song, number: row + 1, position: offer.position
        )
    }

    /// 单独一个任务等:等的时候列表内容变了(上面的任务重开)也不会从头再等。
    private func floatInPending() async {
        guard pending?.playlistID == playlistID else { return }
        try? await Task.sleep(for: Self.entranceDelay)
        guard !Task.isCancelled, let waiting = pending, waiting.playlistID == playlistID else { return }
        pending = nil
        guard player.currentSong?.id != waiting.song.id else { return }
        presented = waiting
        // 浮在底部的提示读屏不会自己读到,说一声。
        if toasts?.current == nil { AccessibilityNotification.Announcement(waiting.heading).post() }
    }

    private func take(_ offer: PlaylistResumeOfferPresentation) -> PlaylistResumeOfferPresentation? {
        guard isEnabled, toasts?.current == nil, offer.playlistID == playlistID,
              presented?.playlistID == playlistID, presented?.song.id == offer.song.id else { return nil }
        dismiss()
        guard player.currentSong?.id != offer.song.id else { return nil }
        return offer.reconciled(with: rows())
    }

    private func restart(_ offer: PlaylistResumeOfferPresentation) {
        guard take(offer) != nil else { return }
        onRestart()
    }

    private func resume(_ offer: PlaylistResumeOfferPresentation) {
        guard let offer = take(offer) else { return }
        PlaylistResumeRecorder.shared.arm(playlistID: offer.playlistID, songID: offer.song.id, position: offer.position)
        onResume(offer.song)
    }

    private func dismiss() {
        pending = nil
        presented = nil
    }
}

/// 底部那条小提示:封面、「上次听到第 N 首」和歌名,右边「继续播放」「从头播放」和关闭。
/// 样子跟底部提示条(`PMToastCapsule`)一套:玻璃底、同样的阴影和进出场;窄屏放不下时先收起「从头播放」的字,
/// 再收起「继续播放」的字,只留图标。
private struct PlaylistResumeHint: View {
    let offer: PlaylistResumeOfferPresentation
    let onResume: () -> Void
    let onRestart: () -> Void
    let onClose: () -> Void

    #if os(macOS)
    private static let artworkSize: CGFloat = 36
    private static let inset: CGFloat = 10
    private static var headingFont: Font { .subheadline }
    private static var titleFont: Font { .body.weight(.semibold) }
    private static var timeFont: Font { .body }
    private static var actionFont: Font { .body.weight(.medium) }
    private static var actionSize: ControlSize { .regular }
    #else
    private static let artworkSize: CGFloat = 40
    private static let inset: CGFloat = 8
    private static var headingFont: Font { .caption }
    private static var titleFont: Font { .subheadline.weight(.semibold) }
    private static var timeFont: Font { .subheadline }
    private static var actionFont: Font { .subheadline.weight(.semibold) }
    private static var actionSize: ControlSize { .small }
    #endif
    private static let artworkRadius: CGFloat = 9
    /// 外框圆角 = 封面圆角 + 留白,两层圆角同心。
    private static var cornerRadius: CGFloat { artworkRadius + inset }
    /// 歌名那一栏至少留这么宽;再窄就先收起按钮上的字。
    private static let minimumSummaryWidth: CGFloat = 88

    var body: some View {
        HStack(spacing: 10) {
            CachedArtworkView(
                coverRef: offer.song.coverArtFileName,
                songID: offer.song.id,
                size: Self.artworkSize, cornerRadius: Self.artworkRadius,
                sourceID: offer.song.sourceID,
                filePath: offer.song.filePath,
                fileFormat: offer.song.fileFormat
            )
            .tracksScrollVisibility(false)
            .frame(width: Self.artworkSize, height: Self.artworkSize)
            .accessibilityHidden(true)

            summary
                .frame(minWidth: Self.minimumSummaryWidth, maxWidth: .infinity, alignment: .leading)

            ViewThatFits(in: .horizontal) {
                actions(resumeTitled: true, restartTitled: true)
                actions(resumeTitled: true, restartTitled: false)
                actions(resumeTitled: false, restartTitled: false)
            }
            .layoutPriority(1)
        }
        .padding(.leading, Self.inset)
        .padding(.trailing, Self.inset - 2)
        .padding(.vertical, Self.inset)
        .frame(maxWidth: 560)
        .background { PlaylistResumeHintBackground(cornerRadius: Self.cornerRadius) }
        .shadow(color: .black.opacity(0.14), radius: 12, y: 4)
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
        .accessibilityElement(children: .contain)
        .accessibilityAction(.escape, onClose)
        #if os(iOS)
        // 往下一拨也能收起,同底部提示条下沉的方向。
        .gesture(
            DragGesture(minimumDistance: 12).onEnded { value in
                if value.translation.height > 16 { onClose() }
            }
        )
        #endif
    }

    private var summary: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(verbatim: offer.heading)
                .font(Self.headingFont)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            HStack(spacing: 0) {
                Text(verbatim: offer.song.title)
                    .font(Self.titleFont)
                    .lineLimit(1)
                // 秒数不跟着歌名一起被截掉。
                if offer.position > 0 {
                    Text(verbatim: " · " + offer.position.formattedDuration)
                        .font(Self.timeFont)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .fixedSize()
                }
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func actions(resumeTitled: Bool, restartTitled: Bool) -> some View {
        HStack(spacing: 6) {
            Button(action: onResume) {
                Label("playlist_resume_continue", systemImage: "play.fill")
                    .labelStyle(PlaylistResumeHintLabelStyle(showsTitle: resumeTitled))
                    .font(Self.actionFont)
            }
            .buttonStyle(.borderedProminent)
            .prominentLabelOnAccent()
            .buttonBorderShape(resumeTitled ? .capsule : .circle)
            .controlSize(Self.actionSize)
            .fixedSize()
            .accessibilityLabel(Text("playlist_resume_continue"))

            // 从头播放比继续播放安静:灰底、正文色。
            Button(action: onRestart) {
                Label("playlist_resume_restart", systemImage: "arrow.counterclockwise")
                    .labelStyle(PlaylistResumeHintLabelStyle(showsTitle: restartTitled))
                    .font(Self.actionFont)
            }
            .buttonStyle(.bordered)
            .tint(.primary)
            .buttonBorderShape(restartTitled ? .capsule : .circle)
            .controlSize(Self.actionSize)
            .fixedSize()
            .accessibilityLabel(Text("playlist_resume_restart"))

            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("close"))
        }
    }
}

/// 按钮上要不要写字:放得下时图标加字,放不下只留图标(读屏照样读按钮名)。
private struct PlaylistResumeHintLabelStyle: LabelStyle {
    let showsTitle: Bool

    @ViewBuilder
    func makeBody(configuration: Configuration) -> some View {
        if showsTitle {
            HStack(spacing: 4) {
                configuration.icon.imageScale(.small)
                configuration.title.lineLimit(1)
            }
        } else {
            configuration.icon.imageScale(.small)
        }
    }
}

/// 与底部提示条同一种底:系统 26 起是玻璃,之前是常规材质加一圈细边。
private struct PlaylistResumeHintBackground: View {
    let cornerRadius: CGFloat

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        #if os(iOS) || os(macOS)
        if #available(iOS 26.0, macOS 26.0, *) {
            shape.fill(.clear).glassEffect(.regular, in: shape)
        } else {
            shape.fill(.regularMaterial)
                .overlay { shape.strokeBorder(.quaternary, lineWidth: 0.5) }
        }
        #else
        shape.fill(.regularMaterial)
        #endif
    }
}
