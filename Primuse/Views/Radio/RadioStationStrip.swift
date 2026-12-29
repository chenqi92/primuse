import SwiftUI
import PrimuseKit

// MARK: - 电台空间的颜色

/// 电台这个收听空间的颜色（默认浅色 #D9480F，深色 #FF8A4C，可在颜色和图标里换），取自 `ListeningSpace.radio.tint`。
/// 只在电台自己的零件里用（直播点、「正在播」卡、电台列表里正在播的那一台、收听按钮），不替换全局强调色。
@MainActor
enum RadioSpacePalette {
    static var accent: Color { ListeningSpace.radio.tint }
}

// MARK: - 起播

/// 电台页、首页电台条、详情页共用的起播/停播。
///
/// 明文 HTTP 的台要先问一次用户（`.pls` 包装除外 —— 它拆出来的真实主机由播放器在起播时再问），
/// 这一步需要一个弹框，所以这里只回答「要不要先问」，弹框由 `radioInsecureStationAlert` 挂。
@MainActor
enum RadioStationPlaybackAction {
    static func requiresInsecureApproval(_ station: RadioStation) -> Bool {
        guard !RadioImportParser.isPlaylistWrapper(station.streamURL),
              let url = station.url,
              TrustedHTTPTransport.requiresPlainSocket(for: url),
              let trustTarget = TrustedHTTPTransport.trustTarget(for: url) else { return false }
        return !SSLTrustStore.allowsInsecureHTTPHostSync(domain: trustTarget)
    }

    static func isActive(_ station: RadioStation, player: AudioPlayerService) -> Bool {
        player.currentRadioStation?.id == station.id && (player.isPlaying || player.isLoading)
    }

    /// 直接起播这个台（不触发暂停），覆盖可能尚在解析中的前一次切台请求。已确认过（或不需要确认）明文 HTTP 时调用。
    static func play(_ station: RadioStation, player: AudioPlayerService, within stations: [RadioStation]) {
        SiriMediaInteractionDonor.donate(station: station)
        Task { await player.play(station: station, within: stations) }
    }

    /// 正在播这个台就停，否则起播。已确认过（或不需要确认）明文 HTTP 时调用。
    static func toggle(_ station: RadioStation, player: AudioPlayerService, within stations: [RadioStation]) {
        if isActive(station, player: player) {
            player.pause()
        } else {
            play(station, player: player, within: stations)
        }
    }
}

private struct RadioInsecureStationAlert: ViewModifier {
    @Binding var pending: RadioStation?
    let onApproved: (RadioStation) -> Void

    func body(content: Content) -> some View {
        content.alert("insecure_http_warning_title", isPresented: Binding(
            get: { pending != nil },
            set: { if !$0 { pending = nil } }
        )) {
            Button("cancel", role: .cancel) { pending = nil }
            Button("insecure_http_continue", role: .destructive) {
                guard let station = pending,
                      let url = station.url,
                      let trustTarget = TrustedHTTPTransport.trustTarget(for: url) else { return }
                SSLTrustStore.shared.allowInsecureHTTP(domain: trustTarget)
                pending = nil
                onApproved(station)
            }
        } message: {
            Text(String(
                format: String(localized: "insecure_http_warning_message %@"),
                pending?.url.flatMap(TrustedHTTPTransport.trustTarget(for:)) ?? ""
            ))
        }
    }
}

extension View {
    /// 明文 HTTP 电台起播前的确认框。`pending` 非空时弹出，用户同意后交给 `onApproved`。
    func radioInsecureStationAlert(
        pending: Binding<RadioStation?>,
        onApproved: @escaping (RadioStation) -> Void
    ) -> some View {
        modifier(RadioInsecureStationAlert(pending: pending, onApproved: onApproved))
    }
}

extension RadioStationRecencyPolicy {
    /// 听过的台，最近的在最前。`stations` 按全局优先级排好（`RadioStationsStore.stations`）。
    static func recentStations(_ stations: [RadioStation], limit: Int = recentLimit) -> [RadioStation] {
        recent(stations, limit: limit, lastPlayedAt: \.lastPlayedAt)
    }
}

// MARK: - 方形台标格

/// 横排里的一格：方形台标、台名、正在播时的直播点。
///
/// 首页电台条、电台页「最近收听」、Mac 电台页的「最近收听」都用这一格。
/// 点一下起播/停播；iOS 上长按直接打开电台详情，Mac 上右键菜单里有「电台信息」。
/// 播放状态在格子自己的 body 里读，换台只重画新旧两格。
struct RadioStationStripTile: View {
    static let defaultCornerRadius: CGFloat = 14

    let station: RadioStation
    var width: CGFloat = 104
    var cornerRadius: CGFloat = RadioStationStripTile.defaultCornerRadius
    let onPlay: () -> Void
    let onDetails: () -> Void

    @Environment(AudioPlayerService.self) private var player
    @State private var isPressed = false

    var body: some View {
        let isCurrent = player.currentRadioStation?.id == station.id
        let isPlaying = isCurrent && (player.isPlaying || player.isLoading)

        VStack(alignment: .leading, spacing: 6) {
            Color.clear
                .frame(width: width, height: width)
                .overlay {
                    RadioStationArtworkContent(
                        station: station,
                        decodeSize: width,
                        contentMode: .fit
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .stroke(
                            isCurrent ? RadioSpacePalette.accent : Color.secondary.opacity(0.15),
                            lineWidth: isCurrent ? 1.6 : 0.6
                        )
                }
                .overlay(alignment: .bottomTrailing) {
                    if isPlaying {
                        Image(systemName: "stop.fill")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(RadioSpacePalette.accent)
                            .frame(width: 26, height: 26)
                            .background(.thinMaterial, in: Circle())
                            .padding(6)
                            .pmFadeTransition(motion: .control)
                    }
                }

            HStack(alignment: .firstTextBaseline, spacing: 4) {
                if isPlaying {
                    Circle()
                        .fill(RadioSpacePalette.accent)
                        .frame(width: 5, height: 5)
                }
                Text(station.name)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(isCurrent ? RadioSpacePalette.accent : .primary)
                    .lineLimit(2, reservesSpace: true)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(width: width, alignment: .leading)
        }
        .scaleEffect(isPressed ? 0.96 : 1)
        .pmAnimation(.press, value: isPressed)
        .pmAnimation(.hover, value: isPlaying)
        .contentShape(Rectangle())
        .onTapGesture { onPlay() }
        #if os(iOS)
        .onLongPressGesture(minimumDuration: 0.45) {
            onDetails()
        } onPressingChanged: { pressing in
            isPressed = pressing
        }
        #else
        .contextMenu {
            Button("radio_details", systemImage: "info.circle") { onDetails() }
        }
        #endif
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { onPlay() }
        .accessibilityAction(named: Text("radio_details")) { onDetails() }
        .accessibilityValue(isPlaying ? Text("live_badge") : Text(verbatim: ""))
    }
}

/// 一排横滑的台标格。只负责排版，播放与详情交给调用方。
struct RadioStationTileRow: View {
    let stations: [RadioStation]
    var tileWidth: CGFloat = 104
    var tileCornerRadius: CGFloat = RadioStationStripTile.defaultCornerRadius
    var horizontalInset: CGFloat = 16
    let onPlay: (RadioStation) -> Void
    let onDetails: (RadioStation) -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(alignment: .top, spacing: 12) {
                ForEach(stations) { @Sendable station in LazyItemCell {
                    RadioStationStripTile(
                        station: station,
                        width: tileWidth,
                        cornerRadius: tileCornerRadius,
                        onPlay: { onPlay(station) },
                        onDetails: { onDetails(station) }
                    )
                } }
            }
            .padding(.horizontal, horizontalInset)
        }
        .pmStopsAtVerticalBar()
    }
}

// MARK: - 首页电台条

/// 首页的电台条：放哪些台、什么顺序由「首页电台」挑选决定（`HomeSpotlightSelection`）；
/// 没挑过时最近听过的台在前，再按优先级补满，默认最多 12 个。
///
/// 自带起播（含明文 HTTP 确认）和电台详情页，调用方只需要放进去：
/// `RadioStationStrip()`。环境里要有 `RadioStationsStore`、`AudioPlayerService`
/// （以及台标用到的 `SourceManager`、`ThemeService`）—— 首页本来就都有。
/// 没有电台时什么都不画，调用方改放 `RadioAddStationCard()`。
/// 不带标题和「全部」入口，那是首页分区标题的事。
struct RadioStationStrip: View {
    var horizontalInset: CGFloat = 16
    var limit: Int = RadioStationRecencyPolicy.stripLimit
    /// 首页传入横排封面卡的边长与圆角,台标格和旁边几排一样大(#349);不传是电台自己那一档。
    var tileWidth: CGFloat? = nil
    var tileCornerRadius: CGFloat? = nil

    @Environment(RadioStationsStore.self) private var store
    @Environment(AudioPlayerService.self) private var player
    @Environment(\.pmHeightClass) private var heightClass
    @State private var pendingInsecureStation: RadioStation?
    @State private var detailStation: RadioStation?
    @AppStorage(HomeSpotlightSelection.radioStorageKey) private var selectionRawValue = ""

    private var resolvedTileWidth: CGFloat {
        if let tileWidth { return tileWidth }
        #if os(macOS)
        return 120
        #else
        return heightClass.value(104, compact: 88)
        #endif
    }

    var body: some View {
        let stations = HomeSpotlightSelection.decode(selectionRawValue).resolve(
            store.stations,
            limit: limit,
            id: \.id,
            name: \.name,
            lastListenedAt: \.lastPlayedAt
        )
        if !stations.isEmpty {
            RadioStationTileRow(
                stations: stations,
                tileWidth: resolvedTileWidth,
                tileCornerRadius: tileCornerRadius ?? RadioStationStripTile.defaultCornerRadius,
                horizontalInset: horizontalInset,
                onPlay: play,
                onDetails: { detailStation = $0 }
            )
            .radioInsecureStationAlert(pending: $pendingInsecureStation) { station in
                RadioStationPlaybackAction.toggle(station, player: player, within: store.stations)
            }
            .sheet(item: $detailStation) { station in
                RadioStationDetailView(stationID: station.id)
            }
        }
    }

    private func play(_ station: RadioStation) {
        if RadioStationPlaybackAction.requiresInsecureApproval(station) {
            pendingInsecureStation = station
        } else {
            RadioStationPlaybackAction.toggle(station, player: player, within: store.stations)
        }
    }
}

// MARK: - 电台页「最近收听」

/// 电台页顶部的「最近收听」：标题 + 一排台标格。一个都没听过时不画。
/// 起播和详情交给页面，页面上已经挂着明文 HTTP 确认和详情页。
struct RadioRecentStationsSection: View {
    var horizontalInset: CGFloat = 16
    let onPlay: (RadioStation) -> Void
    let onDetails: (RadioStation) -> Void

    @Environment(RadioStationsStore.self) private var store

    #if os(macOS)
    private static let tileWidth: CGFloat = 112
    #else
    private static let tileWidth: CGFloat = 92
    #endif

    var body: some View {
        let recent = RadioStationRecencyPolicy.recentStations(store.stations)
        if !recent.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Text("radio_recent_title")
                    .font(.headline)
                    .padding(.horizontal, horizontalInset)
                    .accessibilityAddTraits(.isHeader)
                RadioStationTileRow(
                    stations: recent,
                    tileWidth: Self.tileWidth,
                    horizontalInset: horizontalInset,
                    onPlay: onPlay,
                    onDetails: onDetails
                )
            }
        }
    }
}

// MARK: - 「正在播」卡

/// 电台页顶部的「正在播」：有台在播（或正在连）时出现。
/// 读播放状态的只有这张卡，节目标题一变不会让整页重算。
struct RadioNowPlayingCard: View {
    let onDetails: (RadioStation) -> Void

    @Environment(AudioPlayerService.self) private var player

    var body: some View {
        if player.isLiveRadio,
           let station = player.currentRadioStation,
           player.isPlaying || player.isLoading {
            content(station)
                .pmFadeTransition(motion: .contentAppear)
        }
    }

    private func content(_ station: RadioStation) -> some View {
        HStack(spacing: 14) {
            Button {
                onDetails(station)
            } label: {
                HStack(spacing: 14) {
                    RadioStationArtworkView(station: station, size: 64, cornerRadius: 14)

                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 5) {
                            Circle()
                                .fill(RadioSpacePalette.accent)
                                .frame(width: 6, height: 6)
                            Group {
                                if player.isLoading && !player.isPlaying {
                                    Text("radio_buffering")
                                } else {
                                    Text("live_badge")
                                }
                            }
                            .font(.system(size: 10, weight: .bold))
                            .tracking(0.8)
                            .foregroundStyle(RadioSpacePalette.accent)
                        }

                        Text(station.name)
                            .font(.headline)
                            .foregroundStyle(.primary)
                            .lineLimit(1)

                        Text(player.radioMetadataTitle ?? station.playbackSubtitle)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .contentTransition(.opacity)
                            .pmAnimation(.trackChange, value: player.radioMetadataTitle)
                    }

                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint(Text("radio_details"))

            Button {
                player.pause()
            } label: {
                Image(systemName: "stop.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 44)
                    .background(RadioSpacePalette.accent, in: Circle())
            }
            .buttonStyle(.pmPressable)
            .accessibilityLabel(Text("radio_stop"))
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RadioSpacePalette.accent.opacity(0.1),
            in: RoundedRectangle(cornerRadius: 18, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(RadioSpacePalette.accent.opacity(0.3), lineWidth: 0.7)
        }
    }
}

// MARK: - 没有电台时的引导卡

/// 还没有电台时放在首页的一张卡：说明电台是什么，给出批量添加和手动添加两个入口。
/// 两个入口打开的就是电台页「+」菜单里的那两个页面。
/// 调用：`RadioAddStationCard()`，环境要求同 `RadioStationStrip`。
struct RadioAddStationCard: View {
    @State private var showingBatchAdd = false
    @State private var showingNewStation = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 14) {
                Image(systemName: "dot.radiowaves.left.and.right")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 48, height: 48)
                    .background(RadioSpacePalette.accent, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 4) {
                    Text("radio_add_card_title")
                        .font(.headline)
                    Text("radio_add_card_message")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            HStack(spacing: 10) {
                Button {
                    showingBatchAdd = true
                } label: {
                    Label("radio_batch_add_title", systemImage: "square.and.arrow.down")
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                }
                .buttonStyle(.borderedProminent)
                .tint(RadioSpacePalette.accent)

                Button {
                    showingNewStation = true
                } label: {
                    Label("radio_add", systemImage: "plus")
                        .font(.subheadline.weight(.medium))
                        .lineLimit(1)
                }
                .buttonStyle(.bordered)
                .tint(RadioSpacePalette.accent)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RadioSpacePalette.accent.opacity(0.08),
            in: RoundedRectangle(cornerRadius: 18, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(RadioSpacePalette.accent.opacity(0.25), lineWidth: 0.7)
        }
        .sheet(isPresented: $showingBatchAdd) {
            #if os(macOS)
            MacRadioBatchAddView()
            #else
            RadioBatchAddView()
            #endif
        }
        .sheet(isPresented: $showingNewStation) {
            #if os(macOS)
            MacRadioStationEditorView(station: nil)
            #else
            RadioStationEditorView(station: nil)
            #endif
        }
    }
}

// MARK: - 首页电台大卡

/// 自带横向手势的电台大卡按屏幕坐标登记范围，起手时才读取，避免滚动触发重画。
@MainActor
final class HomeFaceSwipeExclusion {
    var frame: CGRect?
}

extension EnvironmentValues {
    @Entry var homeFaceSwipeExclusion: HomeFaceSwipeExclusion? = nil
}

enum HomeRadioWallPreferences {
    /// 电台卡片名字下面那行格式与码率要不要显示（首页电台墙与上面那张大卡）。
    /// 正在播的那张照旧显示节目标题。
    static let showsStreamInfoKey = "primuse.home.radioShowsStreamInfo"
}

/// 首页电台面顶上那张大卡。按 `HomeSpotlightSelection.radioStorageKey` 的挑选与顺序展示并切换
/// （无命中挑选时退回当前可见列表，不截断到 12）。遍历顺序只在初次显示或挑选/列表结构变化时重算，
/// 不随播放元数据和 `lastPlayedAt` 刷新重排。
struct HomeRadioSpotlightCard: View {
    @Binding var selectedStationID: String?
    let stations: [RadioStation]
    let usesPadMetrics: Bool
    let traversalResetToken: Int
    let onToggle: (RadioStation) -> Void
    let onPlay: (RadioStation) -> Void

    @AppStorage(HomeSpotlightSelection.radioStorageKey) private var spotlightRawValue = ""
    @State private var order = HomeRadioSpotlightOrder()

    var body: some View {
        let resolvedOrder = order.stationIDs.isEmpty ? makeOrder(for: stations) : order
        HomeRadioSpotlightContent(
            selectedStationID: $selectedStationID,
            order: resolvedOrder,
            stations: stations,
            usesPadMetrics: usesPadMetrics,
            onToggle: onToggle,
            onPlay: onPlay
        )
        .onAppear {
            if order.stationIDs.isEmpty { order = resolvedOrder }
        }
        .onChange(of: spotlightRawValue) { _, _ in
            order = makeOrder(for: stations)
        }
        .onChange(of: stations) { oldStations, newStations in
            if HomeRadioSpotlightOrder.needsRefresh(from: oldStations, to: newStations) {
                order = makeOrder(for: newStations)
            }
        }
        .onChange(of: traversalResetToken) { _, _ in
            order = makeOrder(for: stations)
        }
    }

    private func makeOrder(for stations: [RadioStation]) -> HomeRadioSpotlightOrder {
        HomeRadioSpotlightOrder(
            stations: stations,
            selection: HomeSpotlightSelection.decode(spotlightRawValue)
        )
    }
}

/// 实际观察播放状态与元数据的大卡内容：切台或节目标题刷新时只重绘这一层，
/// 不重复解码首页挑选配置或重排电台列表。
private struct HomeRadioSpotlightContent: View {
    @Binding var selectedStationID: String?
    let order: HomeRadioSpotlightOrder
    let stations: [RadioStation]
    let usesPadMetrics: Bool
    let onToggle: (RadioStation) -> Void
    let onPlay: (RadioStation) -> Void

    @Environment(AudioPlayerService.self) private var player
    @Environment(\.pmHeightClass) private var heightClass
    @AppStorage(HomeRadioWallPreferences.showsStreamInfoKey) private var showsStreamInfo = true
    @Environment(\.homeFaceSwipeExclusion) private var swipeExclusion

    var body: some View {
        let stationID = order.displayedID(
            selectedID: selectedStationID,
            playingID: player.currentRadioStation?.id
        )
        if let station = stationID.flatMap({ id in stations.first(where: { $0.id == id }) }) ?? stations.first {
            card(station)
        }
    }

    private func preview(offset: Int) {
        guard let targetID = order.steppedID(
            selectedID: selectedStationID,
            playingID: player.currentRadioStation?.id,
            offset: offset
        ) else { return }
        selectedStationID = targetID
    }

    private func step(offset: Int) {
        guard let targetID = order.steppedID(
            selectedID: selectedStationID,
            playingID: player.currentRadioStation?.id,
            offset: offset
        ),
              let target = stations.first(where: { $0.id == targetID }) else { return }
        selectedStationID = target.id
        onPlay(target)
    }

    private func card(_ station: RadioStation) -> some View {
        let isCurrent = player.currentRadioStation?.id == station.id
        let isPlaying = isCurrent && (player.isPlaying || player.isLoading)
        let streamInfo = showsStreamInfo ? station.streamInfoSummary : nil
        let subtitle = isCurrent ? (player.radioMetadataTitle ?? streamInfo) : streamInfo

        return VStack(alignment: .leading, spacing: heightClass.value(14, compact: 10)) {
            HStack(spacing: 20) {
                RadioStationArtworkView(
                    station: station,
                    size: usesPadMetrics ? 126 : heightClass.value(106, compact: 76),
                    cornerRadius: 20
                )
                .shadow(color: .black.opacity(0.2), radius: 10, y: 5)
                .transaction { transaction in
                    transaction.animation = nil
                    transaction.disablesAnimations = true
                }

                // 卡片按有说明那一行时的高度排，切台时下面的电台墙不跟着上下跳；
                // 没有说明的台收起这一行，让台名和按键之间保持紧凑。
                ZStack(alignment: .leading) {
                    textColumn(station, subtitle: subtitle ?? " ", isPlaying: isPlaying)
                        .hidden()
                        .accessibilityHidden(true)
                    textColumn(station, subtitle: subtitle, isPlaying: isPlaying)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .foregroundStyle(.white)
        .padding(heightClass.value(18, compact: 14))
        .padding(.leading, 6)
        .frame(
            maxWidth: .infinity,
            minHeight: heightClass.value(142, compact: 110),
            alignment: .leading
        )
        .background {
            backdrop
                .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        }
        .contentShape(RoundedRectangle(cornerRadius: 22))
        .simultaneousGesture(
            DragGesture(minimumDistance: 24).onEnded { value in
                guard abs(value.translation.width) > abs(value.translation.height) * 1.25 else { return }
                preview(offset: value.translation.width < 0 ? 1 : -1)
            }
        )
        .onGeometryChange(for: CGRect.self) { proxy in
            proxy.frame(in: .global)
        } action: { frame in
            swipeExclusion?.frame = frame
        }
        .pmAnimation(.contentAppear, value: station.id)
    }

    private func textColumn(_ station: RadioStation, subtitle: String?, isPlaying: Bool) -> some View {
        let currentIndex = order.stationIDs.firstIndex(of: station.id) ?? 0
        let totalCount = order.stationIDs.count
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                if isPlaying {
                    Circle()
                        .fill(.red)
                        .frame(width: 7, height: 7)
                    Text("live_badge")
                        .font(.caption2.weight(.bold))
                        .tracking(0.8)
                } else {
                    Image(systemName: "radio")
                        .font(.system(size: 10, weight: .semibold))
                    Text("radio_title")
                        .font(.caption2.weight(.bold))
                        .tracking(0.8)
                }
                Spacer()
                Text("\(currentIndex + 1) / \(totalCount)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.white.opacity(0.72))
            }

            Text(station.name)
                .font(.title3.weight(.bold))
                .lineLimit(1)

            if let subtitle {
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.76))
                    .lineLimit(1)
            }

            Spacer(minLength: 2)

            HStack(spacing: 10) {
                Button {
                    step(offset: -1)
                } label: {
                    Image(systemName: "chevron.left")
                        .frame(width: 32, height: 32)
                }
                .buttonStyle(.plain)
                .background(.white.opacity(0.14), in: Circle())
                .disabled(totalCount < 2)
                .accessibilityLabel("radio_previous_station")

                Button {
                    onToggle(station)
                } label: {
                    Image(systemName: isPlaying ? "stop.fill" : "play.fill")
                        .font(.system(size: 15, weight: .bold))
                        .frame(width: 38, height: 38)
                        .contentTransition(.symbolEffect(.replace))
                        .pmAnimation(.control, value: isPlaying)
                }
                .buttonStyle(.plain)
                .foregroundStyle(ListeningSpace.radio.backdropTint)
                .background(.white, in: Circle())
                .accessibilityLabel(isPlaying ? "radio_stop" : "play")

                Button {
                    step(offset: 1)
                } label: {
                    Image(systemName: "chevron.right")
                        .frame(width: 32, height: 32)
                }
                .buttonStyle(.plain)
                .background(.white.opacity(0.14), in: Circle())
                .disabled(totalCount < 2)
                .accessibilityLabel("radio_next_station")
            }
        }
    }

    private var backdrop: some View {
        ZStack {
            ListeningSpace.radio.backdropTint
            LinearGradient(
                colors: [ListeningSpace.radio.glyphTileTint.opacity(0.76), .clear],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            Color.black.opacity(0.08)
        }
    }
}
