#if os(tvOS)
import PrimuseKit
import SwiftUI
import UIKit

// MARK: - 电台卡片（系统 `.card` 原生视差焦点）

struct TVRadioStationCard: View {
    @Environment(TVStore.self) private var store
    let station: RadioStation
    var width: CGFloat = 220
    var siblingIDs: [String]? = nil
    var focusBinding: FocusState<String?>.Binding? = nil
    let onDelete: (RadioStation) -> Void
    var onModalPresentationChanged: (Bool) -> Void = { _ in }
    var onFocusChanged: (Bool) -> Void = { _ in }
    var action: () -> Void = {}
    @State private var showsRename = false
    @FocusState private var focused: Bool

    private var isFirstInRow: Bool {
        guard let siblingIDs else { return store.radioStations.first?.id == station.id }
        return siblingIDs.first == station.id
    }

    private var isLastInRow: Bool {
        guard let siblingIDs else { return store.radioStations.last?.id == station.id }
        return siblingIDs.last == station.id
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: play) {
                TVRadioArtworkView(station: station, size: width, radius: TVRadius.cover, store: store)
            }
            .buttonStyle(.card)
            .focused($focused)
            .modifier(TVExternalFocusModifier(binding: focusBinding, id: station.id))
            .onChange(of: focused) { _, value in onFocusChanged(value) }
            .contextMenu { contextMenuItems }
            .accessibilityLabel(Text(station.name))
            .accessibilityValue(Text(verbatim: store.radioSubtitle(for: station)))

            VStack(alignment: .leading, spacing: 6) {
                Text(station.name)
                    .tvFont(.cardTitle)
                    .foregroundStyle(TVColor.text)
                    .lineLimit(2, reservesSpace: true)
                Text(verbatim: store.radioSubtitle(for: station))
                    .tvFont(.caption)
                    .foregroundStyle(TVColor.textFaint)
                    .lineLimit(1)
            }
            .padding(.top, 12)
            .padding(.horizontal, 2)
            .frame(width: width, alignment: .leading)
        }
        .frame(width: width, alignment: .leading)
        .tvFullScreenCover(isPresented: $showsRename) {
            TVRadioRenameView(station: station)
                .environment(store)
        }
        .onChange(of: showsRename) { _, shows in onModalPresentationChanged(shows) }
        .onDisappear {
            if showsRename { onModalPresentationChanged(false) }
        }
    }

    @ViewBuilder
    private var contextMenuItems: some View {
        Button(action: play) {
            Label(PMString("ext.tv.radio.play"), systemImage: "play.fill")
        }
        if store.canManageRadioStation(station) {
            let isFirst = isFirstInRow
            let isLast = isLastInRow
            if !isFirst {
                Button {
                    store.moveRadioStation(id: station.id, by: -1, within: siblingIDs)
                } label: {
                    Label(PMString("ext.tv.radio.moveEarlier"), systemImage: "arrow.backward")
                }
            }
            if !isLast {
                Button {
                    store.moveRadioStation(id: station.id, by: 1, within: siblingIDs)
                } label: {
                    Label(PMString("ext.tv.radio.moveLater"), systemImage: "arrow.forward")
                }
            }
            if !isFirst {
                Button {
                    store.moveRadioStationToTop(id: station.id, within: siblingIDs)
                } label: {
                    Label(PMString("ext.tv.radio.moveToTop"), systemImage: "arrow.up.to.line")
                }
            }
            if !station.isSubscribed {
                Button {
                    showsRename = true
                } label: {
                    Label(PMString("ext.tv.radio.rename"), systemImage: "pencil")
                }
            }
            Button(role: .destructive) {
                onDelete(station)
            } label: {
                Label(PMString("ext.tv.radio.delete"), systemImage: "trash")
            }
        }
    }

    private func play() {
        TVSiriMediaInteractionDonor.donate(station: station)
        store.play(station)
        action()
    }
}

struct TVRadioArtworkView: View {
    let station: RadioStation
    let size: CGFloat
    var radius: CGFloat = TVRadius.cover
    let store: TVStore

    @State private var logo: UIImage?

    private var pixelSize: Int { max(1, Int((size * 2).rounded(.up))) }

    private var loadKey: Int {
        var hasher = Hasher()
        hasher.combine(TVRadioLogoLoader.identity(for: station))
        hasher.combine(store.radioLogoSourceFingerprint(for: station))
        hasher.combine(pixelSize)
        return hasher.finalize()
    }

    var body: some View {
        Group {
            if let logo {
                Image(uiImage: logo)
                    .resizable()
                    .scaledToFill()
            } else {
                TVRadioPlaceholderArtwork()
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .strokeBorder(TVColor.cardBorder, lineWidth: 1)
        }
        .task(id: loadKey) {
            let targetPixels = pixelSize
            let data = await TVRadioLogoLoader.data(for: station) { [store] id in
                store.radioLogoSourceContext(sourceID: id)
            }
            guard !Task.isCancelled else { return }
            guard let data else {
                logo = nil
                return
            }
            let decoded = await Task.detached(priority: .utility) {
                TVRadioLogoLoader.thumbnail(from: data, maxPixelSize: targetPixels)
            }.value
            guard !Task.isCancelled else { return }
            logo = decoded
        }
    }
}

private struct TVRadioPlaceholderArtwork: View {
    var body: some View {
        GeometryReader { proxy in
            let side = max(min(proxy.size.width, proxy.size.height), 1)
            ZStack {
                TVColor.brandSecondary
                LinearGradient(
                    colors: [TVColor.brand.opacity(0.84), TVColor.brand.opacity(0.10)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                Circle()
                    .stroke(.white.opacity(0.10), lineWidth: max(1, side * 0.008))
                    .frame(width: side * 0.82, height: side * 0.82)
                Circle()
                    .stroke(.white.opacity(0.14), lineWidth: max(1, side * 0.009))
                    .frame(width: side * 0.58, height: side * 0.58)
                Image(systemName: "radio.fill")
                    .font(.system(size: side * 0.31, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.94))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

// MARK: - 艺术家卡片（纯圆光环阻尼缩放，不套方形 `.card`）

struct TVArtistCard: View {
    let artist: TVArtist
    var size: CGFloat = 180
    var action: () -> Void = {}
    var onFocusChanged: (Bool) -> Void = { _ in }
    var focusBinding: FocusState<String?>.Binding? = nil
    var focusID: String? = nil
    var nameLineLimit = 2

    var body: some View {
        TVFocusButton(ring: false, action: action, onFocusChanged: onFocusChanged,
                      focusBinding: focusBinding, focusID: focusID) { focused in
            VStack(spacing: 12) {
                TVArtistArtworkView(artist: artist, size: size)
                    .tvCircularCardFocus(focused, size: size)
                Text(artist.name).tvFont(.cardTitle)
                    .foregroundStyle(TVColor.text)
                    .multilineTextAlignment(.center)
                    .lineLimit(nameLineLimit, reservesSpace: true)
                    .frame(width: size + 32)
            }
        }
        .accessibilityLabel(Text(artist.name))
        .accessibilityValue(Text(PMString("ext.tv.search.artistMeta", artist.songCount)))
    }
}

// MARK: - 电台功能磁贴卡片（系统 `.card` 原生视差焦点）

struct TVRadioTileCard: View {
    let icon: String
    let title: String
    let subtitle: String
    var dashed = true
    var width: CGFloat = 220
    var focusBinding: FocusState<String?>.Binding? = nil
    var focusID: String? = nil
    let action: () -> Void
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: action) {
                ZStack {
                    RoundedRectangle(cornerRadius: TVRadius.cover, style: .continuous)
                        .fill(focused ? TVColor.surfaceStrong : TVColor.surfaceSubtle)
                    RoundedRectangle(cornerRadius: TVRadius.cover, style: .continuous)
                        .strokeBorder(
                            TVColor.cardBorder,
                            style: dashed
                                ? StrokeStyle(lineWidth: 2, dash: [10, 8])
                                : StrokeStyle(lineWidth: 2)
                        )
                    Image(systemName: icon)
                        .font(.system(size: width * 0.24, weight: .semibold))
                        .foregroundStyle(focused ? TVColor.brand : TVColor.textMuted)
                }
                .frame(width: width, height: width)
                .clipShape(RoundedRectangle(cornerRadius: TVRadius.cover, style: .continuous))
            }
            .buttonStyle(.card)
            .focused($focused)
            .modifier(TVExternalFocusModifier(binding: focusBinding, id: focusID))
            .accessibilityLabel(Text(title))
            .accessibilityValue(Text(subtitle))

            VStack(alignment: .leading, spacing: 6) {
                Text(title)
                    .tvFont(.cardTitle)
                    .foregroundStyle(TVColor.text)
                    .lineLimit(2, reservesSpace: true)
                Text(subtitle)
                    .tvFont(.caption)
                    .foregroundStyle(TVColor.textFaint)
                    .lineLimit(1)
            }
            .padding(.top, 12)
            .padding(.horizontal, 2)
            .frame(width: width, alignment: .leading)
        }
        .frame(width: width, alignment: .leading)
    }
}

struct TVRadioAddCard: View {
    var width: CGFloat = 220
    var focusBinding: FocusState<String?>.Binding? = nil
    let action: () -> Void

    var body: some View {
        TVRadioTileCard(
            icon: "plus",
            title: PMString("ext.tv.radio.add"),
            subtitle: PMString("ext.tv.radio.modeManual"),
            width: width,
            focusBinding: focusBinding,
            focusID: TVRadioFocusID.add,
            action: action
        )
    }
}

struct TVRadioAllStationsCard: View {
    let count: Int
    var width: CGFloat = 220
    let action: () -> Void

    var body: some View {
        TVRadioTileCard(
            icon: "square.grid.2x2",
            title: PMString("ext.tv.radio.allStations"),
            subtitle: TVRadioText.stationCount(count),
            dashed: false,
            width: width,
            action: action
        )
    }
}

enum TVRadioText {
    static func stationCount(_ count: Int) -> String {
        count == 1
            ? PMString("ext.tv.radio.stationCount.one")
            : PMString("ext.tv.radio.stationCount", count)
    }
}

enum TVRadioFocusID {
    static let add = "tv.radio.focus.add"
}
#endif
