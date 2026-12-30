import PrimuseKit
import SwiftUI

struct PlaylistRecordRackWindow: Equatable, Sendable {
    static let defaultLimit = 300

    // crash-pattern: allow library-array-property bounded record-rack sleeve window (<= 300 tracks)
    let songs: [Song]
    let windowOffset: Int
    let totalCount: Int
    let initialIndex: Int

    struct Order: Equatable {
        let ids: [String]
        let start: Int

        func focus(after previous: Self, at slot: Int, fallback: Int) -> Int {
            guard !ids.isEmpty else { return 0 }
            let anchor = min(max(0, fallback), ids.count - 1)
            guard previous.ids.indices.contains(slot) else { return anchor }
            let id = previous.ids[slot]
            let oldIndex = previous.start + slot
            return ids.indices.lazy.filter { ids[$0] == id }.min {
                abs(start + $0 - oldIndex) < abs(start + $1 - oldIndex)
            } ?? anchor
        }
    }

    var order: Order { Order(ids: songs.map(\.id), start: windowOffset) }

    static func slice(
        songs: [Song],
        currentSongID: String?,
        limit: Int = defaultLimit
    ) -> PlaylistRecordRackWindow {
        let total = songs.count
        guard total > 0, limit > 0 else {
            return PlaylistRecordRackWindow(songs: [], windowOffset: 0, totalCount: total, initialIndex: 0)
        }
        let currentIndex = currentSongID.flatMap { id in songs.firstIndex(where: { $0.id == id }) }
        guard total > limit else {
            return PlaylistRecordRackWindow(
                songs: songs,
                windowOffset: 0,
                totalCount: total,
                initialIndex: currentIndex ?? 0
            )
        }
        let anchor = currentIndex ?? 0
        let half = limit / 2
        let start = max(0, min(anchor - half, total - limit))
        let end = min(total, start + limit)
        return PlaylistRecordRackWindow(
            songs: Array(songs[start..<end]),
            windowOffset: start,
            totalCount: total,
            initialIndex: anchor - start
        )
    }
}

#if os(iOS)
struct PlaylistRecordRackView: View {
    let title: String
    let window: PlaylistRecordRackWindow
    let currentSongID: String?
    let isPlaying: Bool
    let coverRevision: Int
    let onPlay: (Song) -> Void
    let onTogglePlayPause: () -> Void
    let onSwitchToList: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @State private var motion: QueueRackMotion

    init(
        title: String,
        window: PlaylistRecordRackWindow,
        currentSongID: String?,
        isPlaying: Bool,
        coverRevision: Int,
        onPlay: @escaping (Song) -> Void,
        onTogglePlayPause: @escaping () -> Void,
        onSwitchToList: @escaping () -> Void
    ) {
        self.title = title
        self.window = window
        self.currentSongID = currentSongID
        self.isPlaying = isPlaying
        self.coverRevision = coverRevision
        self.onPlay = onPlay
        self.onTogglePlayPause = onTogglePlayPause
        self.onSwitchToList = onSwitchToList
        _motion = State(initialValue: QueueRackMotion(at: window.initialIndex))
    }

    var body: some View {
        GeometryReader { geo in
            let size = geo.size
            let layout = QueueRecordRackLayout(
                width: size.width,
                height: size.height,
                reducedMotion: reduceMotion,
                inSheet: false
            )
            let count = window.songs.count
            let turn = QueueRackTurn(layout: layout, count: count)

            ZStack {
                QueueRackBackdrop()
                    .ignoresSafeArea()

                if count > 0 {
                    sleeves(layout: layout, count: count)
                        .frame(width: size.width, height: size.height)
                        .clipped()
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                        .overlay(alignment: .bottom) {
                            footer(layout: layout, turn: turn)
                        }
                        .background {
                            QueueRackScrollSurface(
                                motion: motion,
                                turn: turn,
                                yieldsToPaging: false
                            ) { point, _ in
                                handleTap(point, layout: layout, turn: turn)
                            }
                            .accessibilityHidden(true)
                        }
                        .background(alignment: .leading) {
                            voiceOverSurface(turn: turn)
                                .frame(width: size.width)
                        }
                }
            }
            .onChange(of: window.order) { previous, next in
                let index = next.focus(after: previous, at: motion.focused, fallback: window.initialIndex)
                motion.show(index, on: turn, animated: false)
            }
        }
        .clipped()
        .environment(\.colorScheme, .dark)
        .toolbarColorScheme(.dark, for: .navigationBar)
        .toolbarBackground(.hidden, for: .navigationBar)
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
    }

    private func sleeves(layout: QueueRecordRackLayout, count: Int) -> some View {
        let visible = layout.visible(at: Double(motion.front), count: count)
        let discs = QueueRecordRackLayout.discs(around: motion.focused, count: count)
        return ZStack(alignment: .top) {
            ForEach(visible, id: \.self) { index in
                if window.songs.indices.contains(index) {
                    let song = window.songs[index]
                    PlaylistRackSleeve(
                        song: song,
                        index: index,
                        layout: layout,
                        motion: motion,
                        revision: song.id == currentSongID ? coverRevision : 0
                    )
                    .zIndex(-Double(index))
                }
            }
            ForEach(discs, id: \.self) { index in
                if window.songs.indices.contains(index) {
                    let song = window.songs[index]
                    PlaylistRackDisc(
                        song: song,
                        index: index,
                        layout: layout,
                        motion: motion,
                        isCurrent: song.id == currentSongID,
                        isPlaying: isPlaying,
                        revision: song.id == currentSongID ? coverRevision : 0
                    )
                    .zIndex(-Double(index) - 0.5)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .mask {
            LinearGradient(
                stops: [
                    .init(color: .clear, location: 0),
                    .init(color: .black, location: 0.09),
                    .init(color: .black, location: 0.74),
                    .init(color: .clear, location: 1),
                ],
                startPoint: .top,
                endPoint: .bottom
            )
        }
    }

    private func footer(layout: QueueRecordRackLayout, turn: QueueRackTurn) -> some View {
        let focused = min(max(0, motion.focused), max(0, window.songs.count - 1))
        let song = window.songs.indices.contains(focused) ? window.songs[focused] : nil
        let isFocusedCurrent = song?.id == currentSongID
        let focusedPlaying = isFocusedCurrent && isPlaying
        let displayIndex = window.windowOffset + focused + 1

        return VStack(spacing: 8) {
            Text(verbatim: "\(displayIndex) / \(window.totalCount)")
                .monospacedDigit()
                .font(.caption.weight(.medium))
                .foregroundStyle(.white.opacity(0.65))
                .allowsHitTesting(false)

            VStack(spacing: 3) {
                Text(verbatim: song?.title ?? "")
                    .font(layout.compact ? .headline : .title3.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                if let artist = song?.artistName, !artist.isEmpty {
                    Text(verbatim: artist)
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.75))
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity)
            .allowsHitTesting(false)

            HStack(spacing: 14) {
                Button {
                    guard !motion.swallowsTap else { return }
                    onSwitchToList()
                } label: {
                    Image(systemName: "list.bullet")
                        .font(.subheadline.weight(.semibold))
                        .frame(width: 44, height: 44)
                        .background(.white.opacity(0.14), in: Circle())
                }
                .accessibilityLabel(Text("song_list_layout_list"))
                .accessibilityIdentifier("playlist.rack.toList")

                Button {
                    guard !motion.swallowsTap else { return }
                    playIndex(motion.destination)
                } label: {
                    Label(
                        focusedPlaying ? LocalizedStringKey("pause") : "play",
                        systemImage: focusedPlaying ? "pause.fill" : "play.fill"
                    )
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 22)
                    .frame(minWidth: 112, minHeight: 44)
                    .foregroundStyle(.black)
                    .background(.white, in: Capsule())
                }
                .accessibilityIdentifier("playlist.rack.play")

                if let currentSongID,
                   let currentIdx = window.songs.firstIndex(where: { $0.id == currentSongID }),
                   currentIdx != focused {
                    Button {
                        guard !motion.swallowsTap else { return }
                        show(currentIdx, on: turn)
                    } label: {
                        Image(systemName: "scope")
                            .font(.subheadline.weight(.semibold))
                            .frame(width: 44, height: 44)
                            .background(.white.opacity(0.14), in: Circle())
                    }
                    .accessibilityLabel(Text("locate_current_song"))
                } else {
                    Color.clear.frame(width: 44, height: 44)
                }
            }
            .buttonStyle(.plain)
            .foregroundStyle(.white)
            .gesture(QueueRackButtonDrag(motion: motion, isEnabled: window.songs.count > 1))
        }
        .padding(.horizontal, 16)
        .padding(.bottom, layout.compact ? 12 : 22)
        .shadow(color: .black.opacity(0.8), radius: 6)
    }

    private func voiceOverSurface(turn: QueueRackTurn) -> some View {
        let focused = min(max(0, motion.focused), max(0, window.songs.count - 1))
        let song = window.songs.indices.contains(focused) ? window.songs[focused] : nil
        let labelText = [song?.title, song?.artistName].compactMap { $0 }.joined(separator: ", ")
        return Color.clear
            .accessibilityElement(children: .ignore)
            .accessibilityIdentifier("playlist.rack")
            .accessibilityLabel(Text("queue_record_rack"))
            .accessibilityValue(Text(verbatim: labelText))
            .accessibilityAddTraits(.isButton)
            .accessibilityAdjustableAction { change in
                show(motion.destination + (change == .increment ? 1 : -1), on: turn)
            }
            .accessibilityAction { playIndex(motion.focused) }
    }

    private func show(_ index: Int, on turn: QueueRackTurn) {
        motion.show(index, on: turn, animated: !reduceMotion && !voiceOver)
    }

    private func handleTap(_ point: CGPoint, layout: QueueRecordRackLayout, turn: QueueRackTurn) {
        switch layout.tap(x: point.x, y: point.y, focused: motion.focused, count: window.songs.count) {
        case .play: playIndex(motion.focused)
        case .browse(let index): show(index, on: turn)
        case nil: break
        }
    }

    private func playIndex(_ index: Int) {
        guard window.songs.indices.contains(index) else { return }
        let song = window.songs[index]
        if song.id == currentSongID {
            onTogglePlayPause()
        } else {
            onPlay(song)
        }
    }
}

private struct PlaylistRackSleeve: View {
    let song: Song
    let index: Int
    let layout: QueueRecordRackLayout
    let motion: QueueRackMotion
    let revision: Int
    @Environment(\.displayScale) private var scale

    var body: some View {
        let side = layout.side
        let shape = RoundedRectangle(cornerRadius: layout.corner, style: .continuous)
        let maxPixels: CGFloat = motion.isSharp(index) ? 768 : 384
        CachedArtworkView(
            coverRef: song.coverArtFileName,
            songID: song.id,
            size: min(side, maxPixels / max(1, scale)),
            cornerRadius: layout.corner,
            sourceID: song.sourceID,
            filePath: song.filePath,
            fileFormat: song.fileFormat,
            fillsProposedSize: true,
            revisionToken: revision
        )
        .frame(width: side, height: side)
        .background { shape.fill(Color(white: 0.13)) }
        .overlay {
            shape.fill(Color.black)
                .opacity(min(0.56, abs(Double(index) - motion.position) * 0.065))
        }
        .overlay {
            shape.strokeBorder(
                LinearGradient(
                    colors: [.white.opacity(0.68), .white.opacity(0.16), .black.opacity(0.25)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                ),
                lineWidth: 0.9
            )
        }
        .modifier(PlaylistRackPlacement(index: index, layout: layout, motion: motion, isDisc: false))
    }
}

private struct PlaylistRackDisc: View {
    let song: Song
    let index: Int
    let layout: QueueRecordRackLayout
    let motion: QueueRackMotion
    let isCurrent: Bool
    let isPlaying: Bool
    let revision: Int
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.displayScale) private var scale

    var body: some View {
        let spin = isCurrent && isPlaying && scenePhase == .active
            && (index == motion.front || (motion.isTurning && index == motion.front + 1))
        ImmersiveVinylRecord(
            palette: .init(primary: .black, secondary: .black),
            isSpinning: spin,
            reduceMotion: !spin || reduceMotion || ProcessInfo.processInfo.isLowPowerModeEnabled,
            diameter: layout.side * 0.70,
            spinPeriod: 12,
            face: nil
        ) { size in
            CachedArtworkView(
                coverRef: song.coverArtFileName,
                songID: song.id,
                size: min(size, 384 / max(1, scale)),
                cornerRadius: 0,
                sourceID: song.sourceID,
                filePath: song.filePath,
                fileFormat: song.fileFormat,
                fillsProposedSize: true,
                revisionToken: revision
            )
            .frame(width: size, height: size)
        }
        .modifier(PlaylistRackPlacement(index: index, layout: layout, motion: motion, isDisc: true))
    }
}

private struct PlaylistRackPlacement: ViewModifier {
    let index: Int
    let layout: QueueRecordRackLayout
    let motion: QueueRackMotion
    let isDisc: Bool

    func body(content: Content) -> some View {
        let distance = Double(index) - motion.position
        let pose = layout.sleeve(distance: distance)
        let side = layout.side
        let rise = isDisc ? -side * 0.235 * (layout.reducedMotion ? 1 : pose.focus) : 0
        content
            .rotation3DEffect(
                .degrees(isDisc ? -47 : pose.angle),
                axis: (x: 1, y: 0, z: 0),
                anchor: .top,
                perspective: isDisc ? 0.05 : 0.32
            )
            .offset(y: rise)
            .opacity(isDisc ? pose.focus : 1)
            .frame(width: side, height: side, alignment: .top)
            .rotationEffect(.degrees(layout.reducedMotion ? 0 : min(0, distance + 1) * 2.8), anchor: .top)
            .scaleEffect(pose.width / side, anchor: .top)
            .opacity(pose.opacity)
            .offset(y: pose.top)
    }
}
#endif
