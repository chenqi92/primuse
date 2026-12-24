import PrimuseKit
import SwiftUI

extension QueueView {
    static let recordRackKey = "playerQueueRecordRack"

    var supportsRack: Bool {
        #if os(iOS)
        !player.queueEntries.isEmpty && !player.currentItemIsSpokenWord && !player.isLiveRadio
        #else
        false
        #endif
    }

    var showsRack: Bool { prefersRack && supportsRack }

    @ViewBuilder func presentation<Rows: View>(@ViewBuilder rows: () -> Rows) -> some View {
        #if os(iOS)
        VStack(spacing: 0) {
            if isEmbedded && !hasExternalStyleButton && supportsRack {
                QueueStyleButton(showsTitle: true)
                    .buttonStyle(.plain)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .padding(.horizontal, 16)
            }
            if showsRack {
                QueueRecordRack(player: player, isSheet: !isEmbedded)
            } else {
                rows()
            }
        }
        #else
        rows()
        #endif
    }
}

extension EnvironmentValues {
    @Entry var queueRackSheetSize: Binding<CGSize>? = nil
}

extension View {
    @ViewBuilder func queueSheetChrome(_ rack: Bool) -> some View {
        #if os(iOS)
        if rack {
            self
                .tint(.white)
                .environment(\.colorScheme, .dark)
                .preferredColorScheme(.dark)
                .presentationBackground { QueueRackBackdrop() }
                .background { QueueRackSheetSizeReader().ignoresSafeArea() }
        } else { self }
        #else
        self
        #endif
    }
}

#if os(iOS)
private struct QueueRackSheetSizeReader: View {
    @Environment(\.queueRackSheetSize) private var sheetSize
    @Environment(\.pmVerticalBarEdge) private var verticalBarEdge

    var body: some View {
        if let sheetSize, verticalBarEdge != nil {
            Color.clear
                .onGeometryChange(for: CGSize.self) { $0.size } action: { sheetSize.wrappedValue = $0 }
                .onDisappear { sheetSize.wrappedValue = .zero }
        }
    }
}

extension EnvironmentValues {
    @Entry var rackShowsTransport: Bool? = nil
}

struct QueueRackBackdrop: View {
    var body: some View {
        GeometryReader { geo in
            RadialGradient(
                colors: [Color(red: 0.10, green: 0.19, blue: 0.23), Color(red: 0.022, green: 0.046, blue: 0.064), .black],
                center: UnitPoint(x: 0.5, y: 0.17), startRadius: 0, endRadius: max(geo.size.width, geo.size.height) * 0.94
            )
        }
        .allowsHitTesting(false)
    }
}

struct QueueStyleButton: View {
    static let key = QueueView.recordRackKey
    var showsTitle = false
    var inToolColumn = false
    @AppStorage(Self.key) private var rack = false
    @Environment(\.nowPlayingCarouselTapGuard) private var tapGuard

    var body: some View {
        let title: LocalizedStringKey = rack ? "song_list_layout_list" : "queue_record_rack"
        let symbol = rack ? "list.bullet" : "rectangle.stack"
        Button {
            tapGuard.perform {
                rack.toggle()
                // 换样式时整张弹出页重建,这颗键在原处换了一个新的:马上再点一下是切回去。
                FollowUpTapRecognizer.tappedControlStays()
            }
        } label: {
            if showsTitle {
                Label(title, systemImage: symbol)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1).minimumScaleFactor(0.8)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            } else if inToolColumn {
                Image(systemName: symbol)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            } else {
                Label(title, systemImage: symbol).labelStyle(.iconOnly)
            }
        }
        .accessibilityLabel(Text(title))
        .accessibilityIdentifier("queue.style")
    }
}

private struct QueueRecordRack: View {
    let player: AudioPlayerService
    let isSheet: Bool
    @Environment(\.pmVerticalBarEdge) private var verticalBarEdge
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let managed = player.usesManagedShuffleOrder
        let order = QueueRackOrder(
            queueCount: player.queueEntries.count, currentIndex: player.currentIndex,
            shuffled: managed ? player.shuffledIndices : [], anchor: managed ? player.shuffleAnchorPosition : nil,
            nextRound: {
                player.queueListOrder.previewsNextRound && player.repeatMode == .all
                    ? player.preparedNextShuffleRound() : []
            }
        )
        if let current = order.occurrence(at: order.current) {
            let entry = player.queueEntries[current.queueIndex]
            GeometryReader { geo in
                let size = geo.size
                let sideBySide = isSheet && verticalBarEdge != nil && !typeSize.isAccessibilitySize
                    && size.width >= 326 && size.height >= 216 && size.height <= size.width * 1.1
                let shelf = CGSize(width: sideBySide ? size.width * 0.58 : size.width, height: size.height)
                let layout = QueueRecordRackLayout(
                    width: shelf.width, height: shelf.height, reducedMotion: reduceMotion,
                    inSheet: isSheet && order.count > 1
                )
                QueueRackBrowser(player: player, order: order, current: entry, layout: layout, size: shelf,
                                 isSheet: isSheet, sideBySide: sideBySide)
            }
            .clipped()
            .toolbarBackground(isSheet ? .hidden : .automatic, for: .navigationBar)
        }
    }
}

/// 嵌在播放页里时向播放页的收起手势登记。收起手势和滚动同时收到拖动:不登记的话往下拉一张,整页也跟着下来,
/// 拉过一截就收起了。只有一张时没有可翻的,往下拉照旧收起;转轮里没停在「接下来」那一面时也不登记,免得挡住停着的那一页。
private struct QueueRackDragRegion: View {
    let count: Int
    @Environment(\.nowPlayingEdgeSwipeZone) private var zone
    @Environment(\.queueParksAtCurrent) private var parks

    var body: some View {
        if count > 1, !parks, let zone { NowPlayingRecordRackRegion(minimizeDrag: zone.minimizeDrag) }
    }
}

/// 空白滚动区域只收手势、给位置，封套按可见深度独立排布。松手停到哪一张、换歌时定位都交给 `ScrollSettler`。
private struct QueueRackBrowser: View {
    let player: AudioPlayerService
    let order: QueueRackOrder
    let current: QueueEntry
    let layout: QueueRecordRackLayout
    let size: CGSize
    let isSheet: Bool
    let sideBySide: Bool
    @Environment(\.nowPlayingCarouselTapGuard) private var tapGuard
    @Environment(\.queueParksAtCurrent) private var parks
    @Environment(\.layoutDirection) private var direction
    @Environment(\.rackShowsTransport) private var showsTransport
    @State private var scroll = ScrollPosition()
    @State private var settler = ScrollSettler(.queueRack)
    @State private var position: Double?
    @State private var scrolling = false

    /// 手还在拨时可以略过头,见 `QueueRecordRackLayout.give`。
    private var location: Double {
        let give = scrolling ? QueueRecordRackLayout.give : 0
        return min(Double(order.count - 1) + give, max(-give, position ?? Double(order.current)))
    }

    private var focused: Int { max(0, min(order.count - 1, Int(location.rounded()))) }

    var body: some View {
        HStack(spacing: 0) {
            scrollSurface
                .overlay {
                    sleeves.allowsHitTesting(false).accessibilityHidden(true)
                }
                .frame(width: size.width, height: size.height)
                .clipped()
                .overlay(alignment: .bottom) { if !sideBySide { footer } }
            if sideBySide { sheetDetails }
        }
        .background {
            if !isSheet {
                if showsTransport == nil { QueueRackBackdrop() }
                QueueRackDragRegion(count: order.count)
            }
        }
        .environment(\.colorScheme, .dark)
        .onChange(of: current.id, initial: true) { _, _ in center(order.current, animated: false) }
        .onChange(of: order.current) { _, _ in center(order.current, animated: false) }
        .onChange(of: order.count) { _, _ in center(focused, animated: false) }
        .onChange(of: size) { _, _ in
            if !scrolling { center(focused, animated: false) }
        }
        .onChange(of: parks, initial: true) { wasParked, parks in
            guard !wasParked else { return }
            // 刚出现时和列表一样(`QueueParkingReposition`):紧跟着落在队列键原处的那一下不切歌。
            if parks { center(order.current, animated: false) } else { TapTargetReplacement.note() }
        }
    }

    private var scrollSurface: some View {
        ScrollView(.vertical) {
            Color.clear
                .frame(height: size.height + layout.scrollOffset(index: 0, count: order.count))
                .contentShape(Rectangle())
        }
        .contentMargins(.vertical, 0, for: .scrollContent)
        .defaultScrollAnchor(.bottom, for: .initialOffset)
        .scrollBounceBehavior(.basedOnSize)
        .scrollIndicators(.hidden)
        .scrollPosition($scroll)
        .onScrollGeometryChange(for: Double.self) { geometry in
            layout.location(offset: geometry.contentOffset.y + geometry.contentInsets.top, count: order.count)
        } action: { _, value in
            // 弹窗从整屏过渡到半屏时也会改变 contentOffset，只有手势或定位动画才在翻唱片。
            if scrolling { position = value }
        }
        // 点状态栏、键盘或读屏翻页会停进 `QueueRecordRackLayout.lead` 那一段空的里,也由它摆回最近的一张。
        .settlesOnSlots(settler, layout.rests(count: order.count), axis: .vertical, cards: false) { move in
            scroll.scrollTo(y: CGFloat(move.offset))
        } report: { change in
            switch change {
            case .moving:
                scrolling = true
            case .passing:
                break
            case .settled(let slot, _):
                guard scrolling else { return }
                if let slot { position = Double(order.count - 1 - slot) }
                scrolling = false
            }
        }
        .onTapGesture { point in tap(point) }
        .accessibilityElement(children: .ignore)
        .accessibilityIdentifier("queue.rack")
        .accessibilityLabel(Text("queue_record_rack"))
        .accessibilityValue(Text(verbatim: focusedTitle))
        .accessibilityAddTraits(.isButton)
        .accessibilityAdjustableAction { change in
            center(focused + (change == .increment ? 1 : -1))
        }
        .accessibilityAction { play(focused) }
    }

    private var focusedTitle: String {
        guard let entry = entry(at: focused) else { return "" }
        return [entry.song.title, entry.song.artistName].compactMap { $0 }.joined(separator: ", ")
    }

    private func entry(at index: Int) -> QueueEntry? {
        guard let slot = order.occurrence(at: index), player.queueEntries.indices.contains(slot.queueIndex) else { return nil }
        return player.queueEntries[slot.queueIndex]
    }

    private var sleeves: some View {
        let location = location
        return ZStack {
            ForEach(layout.visible(at: location, count: order.count), id: \.self) { index in
                if let entry = entry(at: index) {
                    let distance = Double(index) - location
                    let isCurrent = index == order.current
                    QueueRackSleeve(
                        song: isCurrent ? (player.currentSong ?? entry.song) : entry.song,
                        layout: layout, distance: distance, isCurrent: isCurrent, player: player
                    )
                    .zIndex(-Double(index))
                    .onChange(of: !parks && distance < 5 ? entry.id : nil, initial: true) { _, id in
                        if let id, index > order.current, order.occurrence(at: index)?.roundOffset == 0 {
                            player.noteUpNextEntryShown(id)
                        }
                    }
                }
            }
        }
        .mask {
            LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.09),
                                   .init(color: .black, location: 0.72), .init(color: .clear, location: 1)],
                           startPoint: .top, endPoint: .bottom)
        }
    }

    private var focusedSong: Song? {
        focused == order.current ? player.currentSong ?? current.song : entry(at: focused)?.song
    }

    private var sheetDetails: some View {
        let song = focusedSong
        let isCurrent = focused == order.current
        let playing = isCurrent && player.isPlaying
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 5) {
                Text((focused + 1).formatted())
                Text(verbatim: "/").opacity(0.45)
                Text(order.count.formatted()).opacity(0.65)
            }
            .monospacedDigit()
            .font(.subheadline.weight(.medium))
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .minimumScaleFactor(0.75)
            .accessibilityElement(children: .combine)
            .accessibilityLabel(Text("queue_title"))
            .accessibilityValue(Text(verbatim: "\(focused + 1) / \(order.count)"))
            .padding(.bottom, 14)
            Text(verbatim: song?.title ?? "")
                .font(.title2.weight(.semibold))
                .lineLimit(2).minimumScaleFactor(0.8)
                .accessibilityHidden(true)
            if let artist = song?.artistName {
                Text(verbatim: artist)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .padding(.top, 5)
                    .accessibilityHidden(true)
            }
            Button {
                guard !scrolling else { return }
                if isCurrent { player.togglePlayPause() } else { play(focused) }
            } label: {
                Label(playing ? LocalizedStringKey("pause") : "play", systemImage: playing ? "pause.fill" : "play.fill")
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1).minimumScaleFactor(0.75)
                    .padding(.horizontal, 18)
                    .frame(minWidth: 96, minHeight: 44)
                    .foregroundStyle(.black)
                    .background(.white, in: Capsule())
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityValue(Text(verbatim: focusedTitle))
            .accessibilityIdentifier("queue.rack.play")
            .padding(.top, 20)
            // 留出固定行高，翻回正在播放的唱片时，播放键保持原位。
            Color.clear.frame(height: 48).overlay(alignment: .leading) {
                if !isCurrent {
                    Button { center(order.current) } label: {
                        Label("locate_current_song", systemImage: "arrow.uturn.backward")
                            .font(.footnote.weight(.medium))
                            .lineLimit(2).minimumScaleFactor(0.8)
                            .frame(minHeight: 44, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.white.opacity(0.85))
                    .accessibilityIdentifier("queue.rack.current")
                    .accessibilityValue(Text(verbatim: player.currentSong?.title ?? current.song.title))
                }
            }
        }
        .padding(.top, min(48, max(0, size.height - 246)))
        .foregroundStyle(.white)
        .padding(.leading, 12)
        .padding(.trailing, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var footer: some View {
        let song = focusedSong
        let transport = showsTransport == true && !layout.compact
        return VStack(spacing: 0) {
            HStack(spacing: 0) {
                if !transport { locateButton }
                VStack(spacing: 3) {
                    Text(verbatim: song?.title ?? "")
                        .font(layout.compact ? .headline : .title3.weight(.medium))
                    if let artist = song?.artistName {
                        Text(verbatim: artist).font(.subheadline).foregroundStyle(.secondary)
                    }
                }
                .lineLimit(1)
                .frame(maxWidth: .infinity)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
                if !transport { Color.clear.frame(width: 44, height: 1).allowsHitTesting(false) }
            }
            if transport {
                HStack(spacing: 10) {
                    locateButton
                    Button { tapGuard.perform { player.togglePlayPause() } } label: {
                        Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                            .font(.title3).frame(width: 44, height: 44).contentShape(Rectangle())
                    }
                    .accessibilityLabel(Text(player.isPlaying ? LocalizedStringKey("pause") : "play"))
                    Button { tapGuard.perform { Task { await player.next() } } } label: {
                        Image(systemName: "forward.fill").frame(width: 44, height: 44).contentShape(Rectangle())
                    }
                    .accessibilityLabel(Text("a11y_next_track"))
                }
            }
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 12)
        .padding(.bottom, layout.compact ? 5 : 10)
        .foregroundStyle(.white)
        .shadow(color: .black, radius: 5)
    }

    private var locateButton: some View {
        Button { tapGuard.perform { center(order.current) } } label: {
            Image(systemName: focused == order.current ? "waveform" : "scope")
                .frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .accessibilityIdentifier("queue.rack.current")
        .accessibilityLabel(Text("now_playing"))
        .accessibilityValue(Text(verbatim: player.currentSong?.title ?? current.song.title))
    }

    private func center(_ index: Int, animated: Bool = true) {
        let index = max(0, min(order.count - 1, index))
        let animation: Animation? = animated && !layout.reducedMotion ? .snappy(duration: 0.3) : nil
        if animation == nil { withAnimation(nil) { position = Double(index) } }
        settler.place(order.count - 1 - index, on: layout.rests(count: order.count), animation: animation) { move in
            scroll.scrollTo(y: CGFloat(move.offset))
        }
    }

    private func tap(_ point: CGPoint) {
        guard !scrolling, !parks, tapGuard?.swallowsTap != true else { return }
        let x = direction == .rightToLeft ? size.width - point.x : point.x
        switch layout.tap(x: x, y: point.y, focused: focused, count: order.count) {
        case .play: play(focused)
        case .browse(let index): center(index)
        case nil: break
        }
    }

    private func play(_ index: Int) {
        guard !parks, tapGuard?.swallowsTap != true,
              let slot = order.occurrence(at: index), let selected = entry(at: index) else { return }
        let id = selected.id
        Task { @MainActor [player] in
            let raw = slot.queueIndex
            if player.queueEntries.indices.contains(raw), player.queueEntries[raw].id == id {
                await player.playFromQueue(at: raw)
            } else if let moved = player.queueEntries.firstIndex(where: { $0.id == id }) {
                await player.playFromQueue(at: moved)
            }
        }
    }
}

private struct QueueRackSleeve: View {
    let song: Song
    let layout: QueueRecordRackLayout
    let distance: Double
    let isCurrent: Bool
    let player: AudioPlayerService

    var body: some View {
        let pose = layout.sleeve(distance: distance)
        let side = layout.side
        let shape = RoundedRectangle(cornerRadius: max(2, side * 0.016), style: .continuous)
        ZStack(alignment: .top) {
            if pose.focus > 0 {
                QueueRackDisc(song: song, diameter: side * 0.70, player: player, isCurrent: isCurrent)
                    .rotation3DEffect(.degrees(-47), axis: (x: 1, y: 0, z: 0), anchor: .top, perspective: 0.05)
                    .offset(y: -side * 0.235 * (layout.reducedMotion ? 1 : pose.focus))
                    .opacity(pose.focus)
            }
            QueueRackArtwork(song: song, size: side,
                             maxPixels: abs(distance) <= 1.5 ? 768 : distance > 5 ? 192 : 384,
                             revision: isCurrent ? player.coverRevision : 0)
                .overlay(Color.black.opacity(min(0.56, abs(distance) * 0.065)))
                .clipShape(shape)
                .overlay {
                    shape.strokeBorder(
                        LinearGradient(colors: [.white.opacity(0.68), .white.opacity(0.16), .black.opacity(0.25)],
                                       startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 0.9
                    )
                }
                .shadow(color: .black.opacity(0.6), radius: 6, y: 2)
                .rotation3DEffect(.degrees(pose.angle), axis: (x: 1, y: 0, z: 0), anchor: .top, perspective: 0.32)
        }
        .frame(width: side, height: side, alignment: .top)
        .rotationEffect(.degrees(layout.reducedMotion ? 0 : min(0, distance + 1) * 2.8), anchor: .top)
        .scaleEffect(pose.width / side, anchor: .top)
        .opacity(pose.opacity)
        .position(x: layout.centerX, y: pose.top + side / 2)
    }
}

private struct QueueRackDisc: View {
    let song: Song
    let diameter: CGFloat
    let player: AudioPlayerService
    let isCurrent: Bool
    @Environment(\.queueParksAtCurrent) private var parks
    @Environment(\.playerSurfaceIsAwake) private var awake
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let spin = isCurrent && !parks && awake && scenePhase == .active && player.isPlaying
        ImmersiveVinylRecord(
            palette: .init(primary: .black, secondary: .black),
            isSpinning: spin, reduceMotion: !spin || reduceMotion || ProcessInfo.processInfo.isLowPowerModeEnabled,
            diameter: diameter, spinPeriod: 12, face: nil
        ) { size in
            QueueRackArtwork(song: song, size: size, revision: isCurrent ? player.coverRevision : 0)
        }
    }
}

private struct QueueRackArtwork: View {
    let song: Song
    let size: CGFloat
    var maxPixels: CGFloat = 384
    var revision: Int = 0
    @Environment(\.displayScale) private var scale

    var body: some View {
        CachedArtworkView(
            coverRef: song.coverArtFileName, songID: song.id,
            size: min(size, maxPixels / max(1, scale)), cornerRadius: 0,
            sourceID: song.sourceID, filePath: song.filePath, fileFormat: song.fileFormat,
            fillsProposedSize: true, revisionToken: revision
        )
        .frame(width: size, height: size)
    }
}
#endif
