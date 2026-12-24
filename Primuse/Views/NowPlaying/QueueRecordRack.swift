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

/// Duo 外屏弹出的唱片架此刻多大，播放页照它把大封面摆在弹出页上方。拉高、收起时逐点在变：放在对象里，
/// 只有摆封面的那一层跟着算，不带着整个播放页重建。
@MainActor
@Observable
final class QueueRackSheetFrame {
    var size: CGSize = .zero
}

extension EnvironmentValues {
    @Entry var queueRackSheetFrame: QueueRackSheetFrame? = nil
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
    @Environment(\.queueRackSheetFrame) private var sheetFrame
    @Environment(\.pmVerticalBarEdge) private var verticalBarEdge

    var body: some View {
        if let sheetFrame, verticalBarEdge != nil {
            Color.clear
                .onGeometryChange(for: CGSize.self) { $0.size } action: { sheetFrame.size = $0 }
                .onDisappear { sheetFrame.size = .zero }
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
    /// 和随机、循环几颗排在同一个胶囊里时给出，画得和它们一样大、一样粗。
    var toolColumnAppearance: NowPlayingAppearance? = nil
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
            } else if let toolColumnAppearance {
                NowPlayingBarColumnIcon(symbol: symbol, appearance: toolColumnAppearance, size: 44)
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
                QueueRackBrowser(records: .init(player: player, order: order, current: entry), layout: layout, size: shelf,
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

/// 架子上的第几张是哪首、点了怎么放。封套、歌名、按钮、读屏共用。
@MainActor
private struct QueueRackRecords {
    let player: AudioPlayerService
    let order: QueueRackOrder
    let current: QueueEntry

    func entry(at index: Int) -> QueueEntry? {
        guard let slot = order.occurrence(at: index), player.queueEntries.indices.contains(slot.queueIndex) else { return nil }
        return player.queueEntries[slot.queueIndex]
    }

    func song(at index: Int) -> Song? {
        index == order.current ? player.currentSong ?? current.song : entry(at: index)?.song
    }

    func title(at index: Int) -> String {
        guard let entry = entry(at: index) else { return "" }
        return [player.spokenWordQueueTitle(for: entry.song), entry.song.artistName].compactMap { $0 }.joined(separator: ", ")
    }

    func play(_ index: Int) {
        guard let slot = order.occurrence(at: index), let selected = entry(at: index) else { return }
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

/// 手势在最底下那层系统滚动视图里(`QueueRackScrollSurface`),松手以后由 `QueueRackScroller` 接着滑,翻到哪儿记在
/// `QueueRackMotion`。封套逐帧跟着走;歌名、按钮、读屏换了一张才变,各自是单独的视图,翻动途中这一层不重算。
private struct QueueRackBrowser: View {
    let records: QueueRackRecords
    let layout: QueueRecordRackLayout
    /// 架子占的那一块。左右分开时旁边还有歌名和按钮。
    let size: CGSize
    let isSheet: Bool
    let sideBySide: Bool
    @Environment(\.nowPlayingCarouselTapGuard) private var tapGuard
    @Environment(\.queueParksAtCurrent) private var parks
    @Environment(\.layoutDirection) private var direction
    @Environment(\.rackShowsTransport) private var showsTransport
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @State private var motion: QueueRackMotion

    init(records: QueueRackRecords, layout: QueueRecordRackLayout, size: CGSize, isSheet: Bool, sideBySide: Bool) {
        self.records = records
        self.layout = layout
        self.size = size
        self.isSheet = isSheet
        self.sideBySide = sideBySide
        _motion = State(initialValue: QueueRackMotion(at: records.order.current))
    }

    private var order: QueueRackOrder { records.order }
    private var turn: QueueRackTurn { QueueRackTurn(layout: layout, count: order.count) }

    var body: some View {
        HStack(spacing: 0) {
            QueueRackSleeves(records: records, layout: layout, motion: motion)
                .frame(width: size.width, height: size.height)
                .clipped()
                .allowsHitTesting(false)
                .accessibilityHidden(true)
                .overlay(alignment: .bottom) {
                    if !sideBySide {
                        QueueRackFooter(records: records, motion: motion, compact: layout.compact,
                                        transport: showsTransport == true && !layout.compact) { show(order.current) }
                    }
                }
            if sideBySide {
                QueueRackDetails(records: records, motion: motion, height: size.height,
                                 play: play, locate: { show(order.current) })
            }
        }
        // 整块都能拨,连歌名那一栏:原先 Duo 外屏上右边四成是空的,拇指正好落在那里,一拨动的是整张弹出页。
        .background {
            QueueRackScrollSurface(motion: motion, turn: turn, yieldsToPaging: tapGuard != nil, onTap: tap)
                .accessibilityHidden(true)
        }
        .background(alignment: .leading) {
            QueueRackVoice(records: records, motion: motion, show: { show($0) }, play: play)
                .frame(width: size.width)
        }
        .background {
            if !isSheet {
                if showsTransport == nil { QueueRackBackdrop() }
                QueueRackDragRegion(count: order.count)
            }
        }
        .environment(\.colorScheme, .dark)
        .onChange(of: records.current.id, initial: true) { _, _ in show(order.current, animated: false) }
        .onChange(of: order.current) { _, _ in show(order.current, animated: false) }
        .onChange(of: order.count) { _, _ in show(motion.focused, animated: false) }
        .onChange(of: parks, initial: true) { wasParked, parks in
            guard !wasParked else { return }
            // 刚出现时和列表一样(`QueueParkingReposition`):紧跟着落在队列键原处的那一下不切歌。
            if parks { show(order.current, animated: false) } else { TapTargetReplacement.note() }
        }
    }

    /// 读屏时直接摆过去:紧接着念的就是新的那一张。
    private func show(_ index: Int, animated: Bool = true) {
        motion.show(index, on: turn, animated: animated && !layout.reducedMotion && !voiceOver)
    }

    private func tap(_ point: CGPoint, in surface: CGSize) {
        guard !parks, tapGuard?.swallowsTap != true else { return }
        // 左右分开时架子只占一侧,从右往左排版时在右边。
        let x = direction == .rightToLeft ? point.x - (surface.width - size.width) : point.x
        guard x >= 0, x <= size.width else { return }
        switch layout.tap(x: x, y: point.y, focused: motion.focused, count: order.count) {
        case .play: play(motion.focused)
        case .browse(let index): show(index)
        case nil: break
        }
    }

    private func play(_ index: Int) {
        guard !parks, tapGuard?.swallowsTap != true else { return }
        records.play(index)
    }
}

/// 读屏看到的唱片架:一个可以上下调的控件,念面前这一张。
private struct QueueRackVoice: View {
    let records: QueueRackRecords
    let motion: QueueRackMotion
    let show: (Int) -> Void
    let play: (Int) -> Void

    var body: some View {
        Color.clear
            .accessibilityElement(children: .ignore)
            .accessibilityIdentifier("queue.rack")
            .accessibilityLabel(Text("queue_record_rack"))
            .accessibilityValue(Text(verbatim: records.title(at: motion.focused)))
            .accessibilityAddTraits(.isButton)
            .accessibilityAdjustableAction { change in
                show(motion.destination + (change == .increment ? 1 : -1))
            }
            // 三指上下划和在架子上拨一个方向:往下是后面的歌。
            .accessibilityScrollAction { edge in
                switch edge {
                case .top: show(motion.destination + 5)
                case .bottom: show(motion.destination - 5)
                default: break
                }
            }
            .accessibilityAction { play(motion.focused) }
    }
}

/// Duo 外屏弹出时架子旁边的那一栏:第几张、歌名、播放、定位当前歌曲。
private struct QueueRackDetails: View {
    let records: QueueRackRecords
    let motion: QueueRackMotion
    let height: CGFloat
    let play: (Int) -> Void
    let locate: () -> Void

    var body: some View {
        let player = records.player
        let current = records.order.current
        let focused = motion.focused
        let song = records.song(at: focused)
        let isCurrent = focused == current
        let playing = isCurrent && player.isPlaying
        VStack(alignment: .leading, spacing: 0) {
            // 字上也能起手拨,不挡住底下的滚动视图。
            Group {
                HStack(spacing: 5) {
                    Text((focused + 1).formatted())
                    Text(verbatim: "/").opacity(0.45)
                    Text(records.order.count.formatted()).opacity(0.65)
                }
                .monospacedDigit()
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .accessibilityElement(children: .combine)
                .accessibilityLabel(Text("queue_title"))
                .accessibilityValue(Text(verbatim: "\(focused + 1) / \(records.order.count)"))
                .padding(.bottom, 14)
                Text(verbatim: song.map { player.spokenWordQueueTitle(for: $0) } ?? "")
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
            }
            .allowsHitTesting(false)
            // 两个按钮上也能起手拨:拇指搭着的正好是这儿。
            VStack(alignment: .leading, spacing: 0) {
                Button {
                    guard !motion.swallowsTap else { return }
                    // 还在翻时按下,放的是它要停的那一张。
                    let index = motion.destination
                    if index == current { player.togglePlayPause() } else { play(index) }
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
                .accessibilityValue(Text(verbatim: records.title(at: focused)))
                .accessibilityIdentifier("queue.rack.play")
                .padding(.top, 20)
                // 留出固定行高，翻回正在播放的唱片时，播放键保持原位。
                Color.clear.frame(height: 48).overlay(alignment: .leading) {
                    if !isCurrent {
                        Button { if !motion.swallowsTap { locate() } } label: {
                            Label("locate_current_song", systemImage: "arrow.uturn.backward")
                                .font(.footnote.weight(.medium))
                                .lineLimit(2).minimumScaleFactor(0.8)
                                .frame(minHeight: 44, alignment: .leading)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.white.opacity(0.85))
                        .accessibilityIdentifier("queue.rack.current")
                        .accessibilityValue(Text(verbatim: player.spokenWordQueueTitle(for: player.currentSong ?? records.current.song)))
                    }
                }
            }
            .gesture(QueueRackButtonDrag(motion: motion, isEnabled: records.order.count > 1))
        }
        .padding(.top, min(48, max(0, height - 246)))
        .foregroundStyle(.white)
        .padding(.leading, 12)
        .padding(.trailing, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// 压在架子底边的歌名和按钮。
private struct QueueRackFooter: View {
    let records: QueueRackRecords
    let motion: QueueRackMotion
    let compact: Bool
    let transport: Bool
    let locate: () -> Void
    @Environment(\.nowPlayingCarouselTapGuard) private var tapGuard

    var body: some View {
        let player = records.player
        let song = records.song(at: motion.focused)
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                if !transport { locateButton }
                VStack(spacing: 3) {
                    Text(verbatim: song.map { player.spokenWordQueueTitle(for: $0) } ?? "")
                        .font(compact ? .headline : .title3.weight(.medium))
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
                    Button { perform { player.togglePlayPause() } } label: {
                        Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                            .font(.title3).frame(width: 44, height: 44).contentShape(Rectangle())
                    }
                    .accessibilityLabel(Text(player.isPlaying ? LocalizedStringKey("pause") : "play"))
                    Button { perform { Task { await player.next() } } } label: {
                        Image(systemName: "forward.fill").frame(width: 44, height: 44).contentShape(Rectangle())
                    }
                    .accessibilityLabel(Text("a11y_next_track"))
                }
            }
        }
        .gesture(QueueRackButtonDrag(motion: motion, isEnabled: records.order.count > 1))
        .buttonStyle(.plain)
        .padding(.horizontal, 12)
        .padding(.bottom, compact ? 5 : 10)
        .foregroundStyle(.white)
        .shadow(color: .black, radius: 5)
    }

    /// 横着翻页、上下拨架子带出来的松手都不算点。
    private func perform(_ action: () -> Void) {
        if !motion.swallowsTap { tapGuard.perform(action) }
    }

    private var locateButton: some View {
        Button { perform(locate) } label: {
            Image(systemName: motion.focused == records.order.current ? "waveform" : "scope")
                .frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .accessibilityIdentifier("queue.rack.current")
        .accessibilityLabel(Text("now_playing"))
        .accessibilityValue(Text(verbatim: records.player.spokenWordQueueTitle(for: records.player.currentSong ?? records.current.song)))
    }
}

// MARK: - 封套和黑胶

/// 露出来的那几张。翻动时每一帧只改各张的倾角、大小、位移和明暗,封面、描边、黑胶里的内容不动。
/// 翻过一张也不拆了重建:封套和黑胶各按几个格子轮着用,走远的那一格换上新露出来的一张。
private struct QueueRackSleeves: View {
    let records: QueueRackRecords
    let layout: QueueRecordRackLayout
    let motion: QueueRackMotion
    @Environment(\.queueParksAtCurrent) private var parks
    @Environment(\.displayScale) private var displayScale
    @State private var edge: QueueRackEdge?

    var body: some View {
        let count = records.order.count
        let current = records.order.current
        let sleeves = layout.visible(at: Double(motion.front), count: count)
        let discs = QueueRecordRackLayout.discs(around: motion.focused, count: count)
        let revision = records.player.coverRevision
        ZStack(alignment: .top) {
            ForEach(QueueRackCell.cells(sleeves, of: QueueRecordRackLayout.visibleLimit)) { cell in
                if let song = records.song(at: cell.index) {
                    QueueRackSleeve(song: song, index: cell.index, layout: layout, motion: motion,
                                    revision: cell.index == current ? revision : 0, edge: edge)
                        .zIndex(-Double(cell.index))
                }
            }
            ForEach(QueueRackCell.cells(discs, of: QueueRecordRackLayout.discLimit)) { cell in
                if let song = records.song(at: cell.index) {
                    QueueRackDisc(song: song, index: cell.index, layout: layout, motion: motion,
                                  player: records.player, isCurrent: cell.index == current)
                        // 从自己的封套后面探出来,挡在后一张封套前面。
                        .zIndex(-Double(cell.index) - 0.5)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .mask {
            LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.09),
                                   .init(color: .black, location: 0.72), .init(color: .clear, location: 1)],
                           startPoint: .top, endPoint: .bottom)
        }
        .onChange(of: upNext, initial: true) { _, ids in
            for id in ids { records.player.noteUpNextEntryShown(id) }
        }
        .task(id: QueueRackEdge.Size(side: layout.side, corner: layout.corner, scale: displayScale)) { await drawEdge() }
    }

    /// 露出来看得清的几首「接下来」,随机重排时要给它们留着原来的位置。
    private var upNext: [UUID] {
        let first = max(records.order.current + 1, motion.front - 2), end = min(records.order.count, motion.front + 5)
        guard !parks, first < end else { return [] }
        return (first..<end).compactMap { index in
            records.order.occurrence(at: index)?.roundOffset == 0 ? records.entry(at: index)?.id : nil
        }
    }

    private func drawEdge() async {
        // 开合、拉高弹出页时边长一路在变:先拉伸手上这张,停下来再重画。
        if edge != nil { try? await Task.sleep(for: .milliseconds(150)) }
        guard !Task.isCancelled else { return }
        let drawn = await QueueRackEdge.draw(.init(side: layout.side, corner: layout.corner, scale: displayScale))
        if !Task.isCancelled, let drawn { edge = drawn }
    }
}

/// 轮着用的一格,此刻装的是第几张。
private struct QueueRackCell: Identifiable {
    let id: Int
    let index: Int

    static func cells(_ range: Range<Int>, of limit: Int) -> [QueueRackCell] {
        range.map { QueueRackCell(id: $0 % limit, index: $0) }
    }
}

private struct QueueRackSleeve: View {
    let song: Song
    let index: Int
    let layout: QueueRecordRackLayout
    let motion: QueueRackMotion
    let revision: Int
    let edge: QueueRackEdge?

    var body: some View {
        let side = layout.side
        let shape = RoundedRectangle(cornerRadius: layout.corner, style: .continuous)
        QueueRackArtwork(song: song, size: side,
                         // 松手时就换成要停的那几张,不等停稳。
                         maxPixels: motion.isSharp(index) ? 768 : 384,
                         cornerRadius: layout.corner, revision: revision)
            // 封面还没读出来时也是一张实的封套,不透出后面那几张。
            .background { shape.fill(Color(white: 0.13)) }
            .overlay { QueueRackShade(index: index, shape: shape, motion: motion) }
            .overlay {
                if let edge {
                    let span = CGFloat(side) + 2 * QueueRackEdge.bleed
                    Image(decorative: edge.image, scale: edge.size.scale).resizable().frame(width: span, height: span)
                } else {
                    shape.strokeBorder(LinearGradient(colors: QueueRackEdge.colors, startPoint: .topLeading, endPoint: .bottomTrailing),
                                       lineWidth: QueueRackEdge.lineWidth)
                }
            }
            .frame(width: side, height: side)
            .modifier(QueueRackPlacement(index: index, layout: layout, motion: motion, isDisc: false))
            #if DEBUG
            .onAppear { QueueRackProbe.mounts += 1 }
            #endif
    }
}

/// 越靠后越暗。
private struct QueueRackShade: View {
    let index: Int
    let shape: RoundedRectangle
    let motion: QueueRackMotion

    var body: some View {
        shape.fill(Color.black).opacity(min(0.56, abs(Double(index) - motion.position) * 0.065))
    }
}

/// 逐帧跟着走的只有这里。全是绘制时的变换,不改排版:一张挪动不会让别的几张重新量一遍。
private struct QueueRackPlacement: ViewModifier {
    let index: Int
    let layout: QueueRecordRackLayout
    let motion: QueueRackMotion
    let isDisc: Bool

    func body(content: Content) -> some View {
        let distance = Double(index) - motion.position
        let pose = layout.sleeve(distance: distance)
        let side = layout.side
        // 黑胶只有面前那张探出来,离开面前就缩回封套后面。
        let rise = isDisc ? -side * 0.235 * (layout.reducedMotion ? 1 : pose.focus) : 0
        content
            .rotation3DEffect(.degrees(isDisc ? -47 : pose.angle), axis: (x: 1, y: 0, z: 0), anchor: .top,
                              perspective: isDisc ? 0.05 : 0.32)
            .offset(y: rise)
            .opacity(isDisc ? pose.focus : 1)
            .frame(width: side, height: side, alignment: .top)
            .rotationEffect(.degrees(layout.reducedMotion ? 0 : min(0, distance + 1) * 2.8), anchor: .top)
            .scaleEffect(pose.width / side, anchor: .top)
            .opacity(pose.opacity)
            .offset(y: pose.top)
    }
}

private struct QueueRackDisc: View {
    let song: Song
    let index: Int
    let layout: QueueRecordRackLayout
    let motion: QueueRackMotion
    let player: AudioPlayerService
    let isCurrent: Bool
    @Environment(\.queueParksAtCurrent) private var parks
    @Environment(\.playerSurfaceIsAwake) private var awake
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        // 停着时只有面前那张露在外面,翻动途中多露出后一张;藏在封套后面的不转。
        // 不是正在播放的那几张不去问翻到哪了,翻过一张时纹路不重画。
        let spin = isCurrent && !parks && awake && scenePhase == .active && player.isPlaying
            && (index == motion.front || (motion.isTurning && index == motion.front + 1))
        ImmersiveVinylRecord(
            palette: .init(primary: .black, secondary: .black),
            isSpinning: spin, reduceMotion: !spin || reduceMotion || ProcessInfo.processInfo.isLowPowerModeEnabled,
            diameter: layout.side * 0.70, spinPeriod: 12, face: nil
        ) { size in
            QueueRackArtwork(song: song, size: size, revision: isCurrent ? player.coverRevision : 0)
        }
        .modifier(QueueRackPlacement(index: index, layout: layout, motion: motion, isDisc: true))
        #if DEBUG
        .onAppear { QueueRackProbe.mounts += 1 }
        #endif
    }
}

private struct QueueRackArtwork: View {
    let song: Song
    let size: CGFloat
    var maxPixels: CGFloat = 384
    var cornerRadius: CGFloat = 0
    var revision: Int = 0
    @Environment(\.displayScale) private var scale

    var body: some View {
        CachedArtworkView(
            coverRef: song.coverArtFileName, songID: song.id,
            size: min(size, maxPixels / max(1, scale)), cornerRadius: cornerRadius,
            sourceID: song.sourceID, filePath: song.filePath, fileFormat: song.fileFormat,
            fillsProposedSize: true, revisionToken: revision
        )
        .frame(width: size, height: size)
    }
}

/// 封套的描边和投影。每张都一样,画成一张图大家盖着用:原先十几张封套每一帧各算一遍模糊的投影和渐变描边。
private struct QueueRackEdge: Equatable {
    struct Size: Equatable, Sendable {
        let side: CGFloat
        let corner: CGFloat
        let scale: CGFloat
    }

    let image: CGImage
    let size: Size

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.image === rhs.image }

    static let lineWidth: CGFloat = 0.9
    static let colors: [Color] = [.white.opacity(0.68), .white.opacity(0.16), .black.opacity(0.25)]
    static let shadowRadius: CGFloat = 6
    static let shadowDrop: CGFloat = 2
    /// 投影画出封套外多远。
    static let bleed: CGFloat = 17

    @MainActor
    static func draw(_ size: Size) async -> QueueRackEdge? {
        let image = await Task.detached(priority: .userInitiated) { QueueRackEdge.render(size) }.value
        return image.map { QueueRackEdge(image: $0, size: size) }
    }

    private static func render(_ size: Size) -> CGImage? {
        let scale = size.scale, corner = size.corner
        let pixels = Int(((size.side + 2 * bleed) * scale).rounded(.up))
        guard size.side >= 24, pixels <= 4_096, let context = CGContext(
            data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        // 这块画布的原点在左下角,往下投影的位移是负的;投影的位移和模糊按像素给。
        context.scaleBy(x: scale, y: scale)
        let rect = CGRect(x: bleed, y: bleed, width: size.side, height: size.side)
        let outline = CGPath(roundedRect: rect, cornerWidth: corner, cornerHeight: corner, transform: nil)
        context.saveGState()
        context.setShadow(offset: CGSize(width: 0, height: -shadowDrop * scale), blur: shadowRadius * 2 * scale,
                          color: CGColor(gray: 0, alpha: 0.6))
        context.setFillColor(CGColor(gray: 0, alpha: 1))
        context.addPath(outline)
        context.fillPath()
        context.restoreGState()
        // 盖在封面上面,封套里面挖空。
        context.setBlendMode(.clear)
        context.addPath(outline)
        context.fillPath()
        context.setBlendMode(.normal)

        let inner = max(0, corner - lineWidth)
        context.addPath(outline)
        context.addPath(CGPath(roundedRect: rect.insetBy(dx: lineWidth, dy: lineWidth),
                               cornerWidth: inner, cornerHeight: inner, transform: nil))
        context.clip(using: .evenOdd)
        let stops = [
            CGColor(red: 1, green: 1, blue: 1, alpha: 0.68), CGColor(red: 1, green: 1, blue: 1, alpha: 0.16),
            CGColor(red: 0, green: 0, blue: 0, alpha: 0.25),
        ]
        if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: stops as CFArray, locations: [0, 0.5, 1]) {
            context.drawLinearGradient(gradient, start: CGPoint(x: rect.minX, y: rect.maxY),
                                       end: CGPoint(x: rect.maxX, y: rect.minY), options: [])
        }
        return context.makeImage()
    }
}
#endif
