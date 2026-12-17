#if os(tvOS)
import SwiftUI
import PrimuseKit

extension EnvironmentValues {
    @Entry var tvHomeCanRotate = true
}

enum TVHomeRotation {
    static let limit = 6

    static func candidates(first: String, picks: [String]) -> [String] {
        var result = [first]
        for id in picks where !result.contains(id) {
            result.append(id)
            if result.count == limit { break }
        }
        return result
    }

    static func next(in ids: [String], current: String, by delta: Int) -> String? {
        guard ids.count > 1 else { return nil }
        let index = ids.firstIndex(of: current) ?? 0
        return ids[(index + delta % ids.count + ids.count) % ids.count]
    }

    static func canAdvance(count: Int, visible: Bool, automatic: Bool, focus: String?) -> Bool {
        count > 1 && visible && automatic && (focus == nil || focus?.hasPrefix("home.rotate.") == true)
    }
}

/// 轮播只改变本页当前显示的专辑,不改「换一张」的全局选择,也不让后台换图触发智能重排。
struct TVHomeSpotlight: View {
    let snapshot: TVHomeHeroSnapshot
    let style: TVHomeStyle
    let links: TVHomeLinks

    @Environment(TVStore.self) private var store
    @Environment(\.tvHomeCanRotate) private var enabled
    @Environment(\.scenePhase) private var phase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @AppStorage("primuse.tv.homeAutoRotate.v1") private var autoRotate = true
    @State private var selected: Album?
    @State private var visible = false
    @State private var pendingMedley: [String]?
    @State private var anchor = Date.now
    @FocusState private var menuFocused: Bool
    @Namespace private var spotlightScope

    private var ids: [String] {
        guard let first = snapshot.heroAlbum else { return [] }
        let picks = AlbumRecommendationService.shared.picks
        let others = picks.count > 1 ? picks.prefix(TVHomeRotation.limit).map(\.albumID)
            : store.recommended.prefix(TVHomeRotation.limit).map(\.id)
        return TVHomeRotation.candidates(first: first.id, picks: others)
    }

    private struct Dwell: Equatable {
        let album: String
        let running: Bool
    }

    var body: some View {
        let candidates = ids
        let selection = selected.flatMap { candidates.contains($0.id) ? $0 : nil }
        let album = selection.map(store.albumMapper.map) ?? snapshot.hero
        let index = candidates.firstIndex(of: album.id) ?? 0
        let automatic = autoRotate && !reduceMotion && !voiceOver
        let run = TVHomeRotation.canAdvance(
            count: candidates.count, visible: visible && enabled && phase == .active && !menuFocused,
            automatic: automatic, focus: links.focus.wrappedValue
        )
        let dwell = Dwell(album: album.id, running: run)
        let pick = AlbumRecommendationService.shared.picks.first { $0.albumID == album.id }
        let reason = pick?.reason.text ?? (album.id == snapshot.hero.id ? snapshot.reason : nil)
        GeometryReader { geometry in
            let width = geometry.size.width
            let artWidth = width * 0.51
            ZStack(alignment: .leading) {
                LinearGradient(colors: [album.tint, album.tint2.opacity(0.35), TVColor.bg.opacity(0.2)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                cover(album, side: artWidth)
                    .id(album.id)
                    .transition(.opacity)
                    .frame(width: artWidth, height: geometry.size.height)
                    .clipped()
                    .mask(LinearGradient(stops: [.init(color: .white, location: 0.54),
                                                 .init(color: .clear, location: 1)],
                                         startPoint: .leading, endPoint: .trailing))
                LinearGradient(colors: [.clear, TVColor.bg.opacity(0.76)], startPoint: .center, endPoint: .bottom)
                VStack(alignment: .leading, spacing: 13) {
                    Label(snapshot.eyebrow, systemImage: "waveform")
                        .tvFont(.caption, weight: .bold).foregroundStyle(TVColor.textMuted)
                    Text(album.displayTitle)
                        .tvFont(size: 68, weight: .bold, relativeTo: .largeTitle)
                        .lineLimit(2).minimumScaleFactor(0.65)
                    Text(metadata(album, selection: selection))
                        .tvFont(.body, weight: .medium).lineLimit(1).minimumScaleFactor(0.78)
                        .foregroundStyle(TVColor.textMuted)
                    if let reason, !reason.isEmpty {
                        Text(reason).tvFont(.caption).lineLimit(2).foregroundStyle(TVColor.text)
                    }
                    actions(album, pick: pick)
                        .padding(.top, 13)
                }
                .foregroundStyle(TVColor.text)
                .frame(width: width * 0.515, alignment: .leading)
                .padding(.leading, width * 0.46)
                if candidates.count > 1 {
                    controls(candidates, index: index, running: run)
                        .padding(.leading, 44).padding(.bottom, 32)
                        .frame(maxHeight: .infinity, alignment: .bottom)
                }
            }
            .frame(width: width, height: geometry.size.height)
        }
        .frame(height: 456)
        .clipShape(.rect(cornerRadius: 30))
        .defaultFocus(links.focus, candidates.count > 1 ? "home.rotate.previous" : "home.play")
        .focusScope(spotlightScope)
        .focusSection()
        .onGeometryChange(for: Bool.self) { proxy in
            let frame = proxy.frame(in: .scrollView)
            return frame.minY > -frame.height * 0.4 && frame.minY < frame.height
        } action: { visible = $0 }
        .task(id: dwell) {
            guard dwell.running else { return }
            anchor = .now
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(9)) } catch { return }
                guard !Task.isCancelled else { return }
                if !TVNavigationStylePromptGate.windowHasPresentation && !TVPlayerPresentationCenter.shared.isPresented {
                    move(by: 1, candidates: ids, current: album.id)
                }
                anchor = .now
            }
        }
        .onChange(of: snapshot.hero.id) { _, _ in selected = nil }
        .modifier(TVMedleyConfirmation(pendingIDs: $pendingMedley, onStarted: links.player))
    }

    @ViewBuilder private func cover(_ album: TVAlbum, side: CGFloat) -> some View {
        if let song = snapshot.heroSong {
            TVArtworkView(coverKey: "", artist: song.artist, album: "", songID: song.id, coverRef: song.coverRef,
                          tint: album.tint, tint2: album.tint2, glyph: album.glyph, size: side)
        } else {
            TVArtworkView(album: album, size: side)
        }
    }

    private func metadata(_ album: TVAlbum, selection: Album?) -> String {
        var facts = [album.artist]
        if album.year > 0 { facts.append(String(album.year)) }
        let count = selection?.songCount ?? snapshot.displayedSongCount
        if count > 0 { facts.append(PMString("ext.tv.songsCount", count)) }
        return facts.filter { !$0.isEmpty }.joined(separator: "   ·   ")
    }

    private func actions(_ album: TVAlbum, pick: AlbumRecommendation?) -> some View {
        TVButtonFlow(spacing: 13, lineSpacing: 12) {
            TVPillButton(title: snapshot.heroAlbum != nil ? String(localized: "album_pick_play") : PMString("ext.tv.home.playAll"),
                         systemImage: "play.fill", style: .solid,
                         focusBinding: links.focus, focusID: "home.play") {
                if snapshot.heroAlbum != nil {
                    if store.playResolvedQueue(songIDs: store.albumPlaybackSongIDs(album.id), shuffled: false) { links.player() }
                } else if store.playAll(shuffle: false) { links.player() }
            }
            .accessibilityIdentifier("tv.home.play")
            TVPillButton(title: style.featureTitle, systemImage: style.featureIcon,
                         focusBinding: links.focus, focusID: "home.feature") {
                links.open(style == .charts ? .recommendations : .ranking(.week, .songs), "home.feature")
            }
            .accessibilityIdentifier("tv.home.feature")
            TVPillButton(title: PMString("ext.tv.home.shuffle"), systemImage: "shuffle",
                         focusBinding: links.focus, focusID: "home.shuffle") {
                if store.playAll(shuffle: true) { links.player() }
            }
            Menu {
                TVDeferredMenuContent {
                    Button("medley_play_selection", systemImage: "shuffle") { pendingMedley = store.songIDs }
                        .disabled(!store.canPlayLibraryMedley)
                    Button(TVDiscoveryText.string("home_freeform_customize"), systemImage: "slider.horizontal.3") {
                        links.open(.settings, "home.more")
                    }
                    if let pick {
                        Button("album_pick_dismiss", systemImage: "hand.thumbsdown") {
                            selected = nil
                            AlbumRecommendationService.shared.dismiss(albumID: pick.albumID)
                        }
                    }
                }
            } label: {
                Image(systemName: "ellipsis").font(.system(size: 24, weight: .bold))
                    .foregroundStyle(menuFocused ? TVColor.onFocusFill : TVColor.text)
                    .frame(width: 68, height: 68)
                    .background(menuFocused ? TVColor.focusFill : TVColor.surfaceStrong, in: Circle())
            }
            .buttonStyle(TVBareButtonStyle()).focused($menuFocused)
            .focused(links.focus, equals: "home.more").focusEffectDisabled()
            .accessibilityLabel(Text("more"))
        }
    }

    private func controls(_ candidates: [String], index: Int, running: Bool) -> some View {
        HStack(spacing: 16) {
            control("previous", icon: "chevron.backward", label: PMString("ext.tv.homeStyle.previous")) {
                move(by: -1, candidates: candidates, current: candidates[index])
            }
            if !reduceMotion && !voiceOver {
                control("pause", icon: autoRotate ? "pause.fill" : "play.fill",
                        label: autoRotate ? PMString("ext.tv.homeStyle.pause") : PMString("ext.tv.homeStyle.resume")) {
                    autoRotate.toggle()
                }
            }
            control("next", icon: "chevron.forward", label: String(localized: "album_pick_another")) {
                move(by: 1, candidates: candidates, current: candidates[index])
            }
            TimelineView(.animation(minimumInterval: 0.1, paused: !running)) { context in
                let fraction = running ? min(1, max(0.04, context.date.timeIntervalSince(anchor) / 9)) : 1
                HStack(spacing: 9) {
                    ForEach(candidates.indices, id: \.self) { i in
                        Capsule().fill(.white.opacity(0.5))
                            .frame(width: i == index ? 66 : 10, height: 10)
                            .overlay(alignment: .leading) {
                                if i == index { Capsule().fill(.white).frame(width: 66 * fraction) }
                            }
                    }
                }
            }.accessibilityHidden(true)
        }
    }

    private func control(_ id: String, icon: String, label: String, action: @escaping () -> Void) -> some View {
        TVFocusButton(capsule: true, scale: 1.08, lift: 1, action: action,
                      focusBinding: links.focus, focusID: "home.rotate." + id) { focused in
            Image(systemName: icon).font(.system(size: 21, weight: .semibold))
                .foregroundStyle(focused ? Color.black : Color.white)
                .frame(width: 55, height: 55)
                .background(focused ? Color.white : Color.black.opacity(0.62), in: Circle())
        }
        .accessibilityLabel(Text(label))
        .accessibilityIdentifier("tv.home.rotate." + id)
    }

    private func move(by delta: Int, candidates: [String], current: String) {
        var cursor = current
        for _ in candidates {
            guard let target = TVHomeRotation.next(in: candidates, current: cursor, by: delta), target != current else { return }
            cursor = target
            guard let item = store.library.visibleAlbum(id: target) else { continue }
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.55)) {
                selected = target == snapshot.hero.id ? nil : item
            }
            return
        }
    }
}
#endif
