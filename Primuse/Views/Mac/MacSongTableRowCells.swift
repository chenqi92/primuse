#if os(macOS)
import AppKit
import SwiftUI
import PrimuseKit

@MainActor
enum MacSongTableNavigation {
    #if DEBUG
    static var artistLookupCountForTesting = 0
    #endif

    static func hasArtistID(for song: Song) -> Bool {
        guard let id = song.artistID?.trimmingCharacters(in: .whitespacesAndNewlines) else { return false }
        return !id.isEmpty
    }

    static func hasAlbumID(for song: Song) -> Bool {
        if let id = song.albumID?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty {
            return true
        }
        return ServerCatalogAlbumIdentity.serverAlbumID(for: song) != nil
    }

    static func targetArtist(for song: Song, in library: MusicLibrary) -> Artist? {
        #if DEBUG
        artistLookupCountForTesting += 1
        #endif
        guard let id = song.artistID?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty else {
            return nil
        }
        if let artist = library.visibleArtist(id: id) {
            return artist
        }
        if let firstName = library.artistNames(for: song).first?.trimmingCharacters(in: .whitespacesAndNewlines),
           !firstName.isEmpty,
           let artist = library.visibleArtist(named: firstName) {
            return artist
        }
        return nil
    }

    static func targetArtist(named name: String, index: Int, for song: Song, in library: MusicLibrary) -> Artist? {
        #if DEBUG
        artistLookupCountForTesting += 1
        #endif
        guard hasArtistID(for: song) else { return nil }
        if let artist = library.visibleArtist(named: name) {
            return artist
        }
        guard index == 0,
              let id = song.artistID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !id.isEmpty else { return nil }
        return library.visibleArtist(id: id)
    }

    static func targetAlbum(for song: Song, in library: MusicLibrary) -> Album? {
        guard hasAlbumID(for: song) else { return nil }
        if let album = library.linkedAlbum(for: song) {
            return album
        }
        return CatalogAlbumNavigation.fallbackCatalogAlbum(for: song, in: library)
    }

    @discardableResult
    static func openArtist(for song: Song, in library: MusicLibrary, excludingArtistID: String? = nil) -> Bool {
        guard let artist = targetArtist(for: song, in: library),
              artist.id != excludingArtistID else {
            return false
        }
        NotificationCenter.default.post(name: .primuseDetailOpenArtist, object: artist)
        return true
    }

    @discardableResult
    static func openArtist(
        named name: String,
        index: Int,
        for song: Song,
        in library: MusicLibrary,
        excludingArtistID: String? = nil
    ) -> Bool {
        guard let artist = targetArtist(named: name, index: index, for: song, in: library),
              artist.id != excludingArtistID else {
            return false
        }
        NotificationCenter.default.post(name: .primuseDetailOpenArtist, object: artist)
        return true
    }

    @discardableResult
    static func openArtist(_ artist: Artist) -> Bool {
        NotificationCenter.default.post(name: .primuseDetailOpenArtist, object: artist)
        return true
    }

    @discardableResult
    static func openAlbum(for song: Song, in library: MusicLibrary) -> Bool {
        guard let album = targetAlbum(for: song, in: library) else { return false }
        NotificationCenter.default.post(name: .primuseDetailOpenAlbum, object: album)
        return true
    }
}

// MARK: - AppKit interactive cells for native NSTableView

@MainActor
final class MacSongLikedCellView: NSTableCellView {
    private let button = NSButton()
    private var onToggle: (@MainActor () -> Void)?
    private var isLiked = false
    private var isInteractive = true
    private var isRowHovered = false
    private var isCellHovered = false
    private var hoverTrackingArea: NSTrackingArea?

    /// 按设置里的「喜欢」图标(心形或五角星)各备一份,换了样式下次配置单元格就用新的。
    private static var likeImages: [LikeSymbolStyle: (filled: NSImage?, outline: NSImage?)] = [:]

    private static func likeImage(filled: Bool) -> NSImage? {
        let style = LikeSymbolStyle.current
        if let cached = likeImages[style] { return filled ? cached.filled : cached.outline }
        let images = (
            filled: NSImage(systemSymbolName: style.filled, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 12.5, weight: .semibold)),
            outline: NSImage(systemSymbolName: style.outline, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 12.5, weight: .regular))
        )
        likeImages[style] = images
        return filled ? images.filled : images.outline
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        button.isBordered = false
        button.bezelStyle = .inline
        button.imagePosition = .imageOnly
        button.imageScaling = .scaleProportionallyDown
        button.focusRingType = .none
        button.target = self
        button.action = #selector(handleToggle(_:))
        addSubview(button)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func prepareForReuse() {
        super.prepareForReuse()
        onToggle = nil
        isInteractive = true
        isRowHovered = false
        isCellHovered = false
    }

    func configure(
        songID: String,
        isLiked: Bool,
        isInteractive: Bool = true,
        isRowHovered: Bool = false,
        onToggle: @escaping @MainActor () -> Void
    ) {
        self.isLiked = isLiked
        self.isInteractive = isInteractive
        self.isRowHovered = isRowHovered
        self.onToggle = isInteractive ? onToggle : nil
        button.setAccessibilityIdentifier("songTable.like.\(songID)")
        applyVisualState()
    }

    func setRowHovered(_ hovered: Bool) {
        guard isRowHovered != hovered else { return }
        isRowHovered = hovered
        applyVisualState()
    }

    private func applyVisualState() {
        if isLiked {
            button.image = Self.likeImage(filled: true)
            button.contentTintColor = NSColor(PMColor.brand)
        } else if isInteractive && (isRowHovered || isCellHovered) {
            button.image = Self.likeImage(filled: false)
            button.contentTintColor = NSColor(isCellHovered ? PMColor.text : PMColor.textFaint)
        } else {
            button.image = nil
        }
        let label = String(localized: isLiked ? "a11y_unlike" : "a11y_like")
        button.setAccessibilityLabel(label)
        button.toolTip = isInteractive ? label : nil
    }

    @objc private func handleToggle(_ sender: Any?) {
        guard isInteractive else { return }
        isLiked.toggle()
        applyVisualState()
        onToggle?()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard isInteractive else { return nil }
        let local = convert(point, from: superview)
        return button.frame.contains(local) ? button : nil
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTrackingArea { removeTrackingArea(hoverTrackingArea) }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        isCellHovered = true
        applyVisualState()
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        isCellHovered = false
        applyVisualState()
    }

    override func layout() {
        super.layout()
        let hitWidth = min(bounds.width, 36)
        button.frame = NSRect(x: (bounds.width - hitWidth) / 2, y: 0, width: hitWidth, height: bounds.height)
    }
}

@MainActor
final class MacSongLinkTextCellView: NSTableCellView {
    private struct WidthKey: Hashable {
        let text: String
        let fontSize: CGFloat
    }

    static let passthroughModifiers: NSEvent.ModifierFlags = [.command, .shift, .option, .control]

    static func hasBypassModifiers(_ flags: NSEvent.ModifierFlags) -> Bool {
        !flags.intersection(passthroughModifiers).isEmpty
    }

    private static var textWidthCache: [WidthKey: CGFloat] = [:]

    var modifierFlagsProvider: () -> NSEvent.ModifierFlags = {
        NSApp.currentEvent?.modifierFlags ?? NSEvent.modifierFlags
    }

    private let button = NSButton()
    private var onOpen: (@MainActor () -> Void)?
    private var displayText = ""
    private var displayFont: NSFont = .systemFont(ofSize: 12.5)
    private var measuredTextWidth: CGFloat = 0
    private var isInteractive = false
    private var isHovered = false
    private var hoverTrackingArea: NSTrackingArea?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        button.isBordered = false
        button.bezelStyle = .inline
        button.alignment = .left
        button.lineBreakMode = .byTruncatingTail
        button.focusRingType = .none
        button.target = self
        button.action = #selector(handleClick(_:))
        addSubview(button)
    }

    required init?(coder: NSCoder) { fatalError() }

    private static func measuredWidth(for text: String, font: NSFont) -> CGFloat {
        guard !text.isEmpty else { return 0 }
        let key = WidthKey(text: text, fontSize: font.pointSize)
        if let cached = textWidthCache[key] { return cached }
        let width = ceil((text as NSString).size(withAttributes: [.font: font]).width) + 4
        if textWidthCache.count >= 512 { textWidthCache.removeAll(keepingCapacity: true) }
        textWidthCache[key] = width
        return width
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        onOpen = nil
        isInteractive = false
        isHovered = false
    }

    func configure(
        text: String,
        font: NSFont,
        help: String?,
        accessibilityIdentifier: String?,
        onOpen: (@MainActor () -> Void)?
    ) {
        let textChanged = displayText != text || displayFont.pointSize != font.pointSize
        let interactiveChanged = isInteractive != (onOpen != nil)
        displayText = text
        displayFont = font
        if textChanged {
            measuredTextWidth = Self.measuredWidth(for: text, font: font)
        }
        self.onOpen = onOpen
        isInteractive = onOpen != nil
        if !isInteractive { isHovered = false }
        button.toolTip = isInteractive ? help : nil
        button.setAccessibilityLabel(text)
        button.setAccessibilityHelp(isInteractive ? help : nil)
        button.setAccessibilityIdentifier(accessibilityIdentifier)
        applyAttributedTitle()
        if interactiveChanged { updateTrackingAreas() }
        needsLayout = true
    }

    private func applyAttributedTitle() {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        style.alignment = .left
        var attrs: [NSAttributedString.Key: Any] = [
            .font: displayFont,
            .foregroundColor: NSColor(isInteractive && isHovered ? PMColor.text : PMColor.textMuted),
            .paragraphStyle: style,
        ]
        if isInteractive && isHovered {
            attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue
        }
        button.attributedTitle = NSAttributedString(string: displayText, attributes: attrs)
    }

    @objc private func handleClick(_ sender: Any?) {
        guard isInteractive, !Self.hasBypassModifiers(modifierFlagsProvider()) else { return }
        onOpen?()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard isInteractive, !Self.hasBypassModifiers(modifierFlagsProvider()) else { return nil }
        let local = convert(point, from: superview)
        return button.frame.contains(local) ? button : nil
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTrackingArea {
            removeTrackingArea(hoverTrackingArea)
            self.hoverTrackingArea = nil
        }
        guard isInteractive else { return }
        let area = NSTrackingArea(
            rect: button.frame,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .cursorUpdate],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func cursorUpdate(with event: NSEvent) {
        if isInteractive && !Self.hasBypassModifiers(modifierFlagsProvider()) {
            NSCursor.pointingHand.set()
        } else {
            super.cursorUpdate(with: event)
        }
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        guard isInteractive, !Self.hasBypassModifiers(modifierFlagsProvider()) else { return }
        isHovered = true
        applyAttributedTitle()
        NSCursor.pointingHand.set()
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        guard isHovered else { return }
        isHovered = false
        applyAttributedTitle()
        NSCursor.arrow.set()
    }

    override func layout() {
        super.layout()
        let width = min(bounds.width, measuredTextWidth)
        let height: CGFloat = 18
        let nextFrame = NSRect(x: 0, y: (bounds.height - height) / 2, width: width, height: height)
        if button.frame != nextFrame {
            button.frame = nextFrame
            updateTrackingAreas()
        }
    }
}

// MARK: - Shared SwiftUI song table rows

struct MacSongTableOrdinalCell: View {
    @AppStorage(LibraryRowNumberPreferences.storageKey)
    private var showsRowNumbers = LibraryRowNumberPreferences.defaultValue
    @Environment(\.locale) private var locale

    let number: Int
    let isCurrent: Bool
    var isSelectionActive = false
    /// 悬停时换成的播放键点下去做什么;nil 时不换(`MacSongRowPlayButtonSlot`)。
    var onPlay: (() -> Void)?

    var body: some View {
        MacSongRowPlayButtonSlot(isSelectionActive: isSelectionActive, onPlay: onPlay) {
            if isCurrent {
                SongRowPlayingWaveform(tint: PMColor.brand)
                    .pmFadeTransition()
            } else if showsRowNumbers {
                Text(verbatim: number.formatted(.number.locale(locale)))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(PMColor.textFaint)
                    .lineLimit(1)
                    .pmFadeTransition()
            }
        }
    }
}

private struct MacSongRowHoveredKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var macSongRowHovered: Bool {
        get { self[MacSongRowHoveredKey.self] }
        set { self[MacSongRowHoveredKey.self] = newValue }
    }
}

private struct MacSongRowSurfaceModifier: ViewModifier {
    let selected: Bool
    var cornerRadius: CGFloat = PMRadius.s
    @State private var isHovered = false

    func body(content: Content) -> some View {
        content
            .environment(\.macSongRowHovered, isHovered)
            .background {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(selected ? PMColor.brand.opacity(0.22)
                          : (isHovered ? PMColor.rowHover : .clear))
            }
            .pmScrollingOnHover { isHovered = $0 }
            .pmAnimation(.hover, value: isHovered)
            .pmAnimation(.hover, value: selected)
            .contentShape(Rectangle())
    }
}

extension View {
    func macSongScrollingRowSurface(selected: Bool = false, cornerRadius: CGFloat = PMRadius.s) -> some View {
        modifier(MacSongRowSurfaceModifier(selected: selected, cornerRadius: cornerRadius))
    }

    @ViewBuilder
    fileprivate func pmScrollingLinkPointer() -> some View {
        if PMScrollingControls.registersPointerRegions {
            pointerStyle(.link)
        } else {
            self
        }
    }
}

struct MacSongTableRowCells: View, Equatable {
    let song: Song
    let isEmphasized: Bool
    var isCatalogOnly = false
    /// 资料库外补上的行在歌名后面标的出处;没给时按 Apple Music 目录曲处理。
    var catalogOrigin: CatalogTrackOrigin? = nil
    /// 资料库外补上的行画谁的封面(`AlbumCompletionDisplayPolicy.artworkSong`);nil 时画自己的。
    var artworkSong: Song? = nil
    var showsArtwork = true
    var enablesMetadataLinks = false
    var isSelectionActive = false
    let liked: Bool
    /// 标了「不喜欢」:标题与封面压暗,标题后面带一枚标记(#584)。不挪位置。
    var disliked = false
    let plays: Int
    let artistName: String?
    let sourceName: String?
    let sourceDotColor: Color?
    var nextSongID: String? = nil
    var currentAlbumID: String? = nil
    var currentArtistID: String? = nil
    let columns: [MacSongsColumn]
    let columnWidths: [MacSongsColumn: CGFloat]

    var body: some View {
        HStack(spacing: MacSongTableLayout.spacing) {
            if showsArtwork {
                let artwork = artworkSong ?? song
                CachedArtworkView(
                    coverRef: artwork.coverArtFileName,
                    songID: artwork.id,
                    size: 28,
                    cornerRadius: 4,
                    sourceID: artwork.sourceID,
                    filePath: artwork.filePath,
                    fileFormat: artwork.fileFormat
                )
                .opacity(disliked ? DislikedSongsPlaylistPolicy.dimmedRowOpacity : 1)
                .frame(width: MacSongTableLayout.artworkWidth, alignment: .leading)
            }

            ForEach(columns) { column in
                cell(column)
                    .frame(width: columnWidths[column] ?? 0, alignment: column.alignment)
            }
        }
    }

    @ViewBuilder
    private func cell(_ column: MacSongsColumn) -> some View {
        switch column {
        case .title:
            HStack(spacing: 5) {
                Text(verbatim: song.title)
                    .font(.system(size: 12.5, weight: isEmphasized ? .semibold : .medium))
                    .foregroundStyle(isEmphasized ? PMColor.brand : (disliked ? PMColor.textFaint : PMColor.text))
                    .lineLimit(1)
                    .truncationMode(.tail)
                SongContentRatingBadge(song: song)
                if liked && !columns.contains(.liked) {
                    Image(systemName: LikeSymbolStyle.current.filled)
                        .font(.system(size: 9.5))
                        .foregroundStyle(PMColor.brand)
                } else if disliked {
                    Image(systemName: "hand.thumbsdown.fill")
                        .font(.system(size: 9.5))
                        .foregroundStyle(PMColor.textFaint)
                        .accessibilityLabel(Text("song_disliked_badge"))
                } else if isCatalogOnly {
                    let origin = catalogOrigin ?? .appleMusic
                    Image(systemName: origin.symbolName)
                        .font(.system(size: 9.5))
                        .foregroundStyle(PMColor.textFaint)
                        .pmScrollingHelp(Text(verbatim: origin.name))
                        .accessibilityLabel(Text(verbatim: origin.name))
                }
                if let nextSongID {
                    MacSongTableShuffleLinkGlyph(songID: song.id, nextSongID: nextSongID)
                }
            }
        case .artist:
            MacSongTableArtistCell(
                song: song,
                displayName: artistName,
                currentArtistID: currentArtistID,
                enablesLinks: enablesMetadataLinks && !isSelectionActive
            )
        case .album:
            MacSongTableAlbumCell(
                song: song,
                currentAlbumID: currentAlbumID,
                enablesLinks: enablesMetadataLinks && !isSelectionActive
            )
        case .format:
            HStack(spacing: 5) {
                PMFormatPill.forFormat(song.codecFormat.displayName)
                if let sampleRate = song.formattedSampleRate, !sampleRate.isEmpty {
                    Text(verbatim: sampleRate)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(PMColor.textFaint)
                        .lineLimit(1)
                }
            }
        case .liked:
            if isCatalogOnly {
                Color.clear.frame(width: 1, height: 1).accessibilityHidden(true)
            } else {
                MacSongTableLikeButton(songID: song.id, isLiked: liked)
            }
        case .duration:
            Text(verbatim: song.duration.formattedDuration)
                .font(.system(size: 11.5, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(PMColor.textMuted)
                .lineLimit(1)
        case .plays:
            playCountText(plays)
        case .sourcePlays:
            playCountText(song.serverPlayCount ?? 0)
        case .downloaded:
            if isCatalogOnly {
                Color.clear.frame(width: 1, height: 1).accessibilityHidden(true)
            } else {
                MacSongTableDownloadIndicator(song: song)
            }
        case .source:
            sourceCell
        case .year:
            Text(verbatim: song.year.map(String.init) ?? "—")
                .font(.system(size: 11.5, design: .monospaced))
                .foregroundStyle(PMColor.textMuted)
                .lineLimit(1)
        case .rating:
            Text(verbatim: "—")
                .font(.system(size: 11.5, design: .monospaced))
                .foregroundStyle(PMColor.textFaint)
                .lineLimit(1)
        case .dateAdded:
            // 资料库外补上的那首没加进过资料库:服务器给了入库日期就写它(资料库里服务器的歌也是这个日期),
            // 没给时写「—」,不拿现取的那一刻充数。
            if let added = isCatalogOnly ? song.serverDateAdded : song.dateAdded {
                Text(added, style: .date)
                    .font(.system(size: 11))
                    .foregroundStyle(PMColor.textMuted)
                    .lineLimit(1)
            } else {
                Text(verbatim: "—")
                    .font(.system(size: 11))
                    .foregroundStyle(PMColor.textFaint)
                    .lineLimit(1)
            }
        case .bitRate:
            Text(verbatim: song.formattedBitRate ?? "—")
                .font(.system(size: 11.5, design: .monospaced))
                .foregroundStyle(PMColor.textMuted)
                .lineLimit(1)
        case .bitDepth:
            Text(verbatim: song.formattedBitDepth ?? "—")
                .font(.system(size: 11.5, design: .monospaced))
                .foregroundStyle(PMColor.textMuted)
                .lineLimit(1)
        }
    }

    @ViewBuilder
    private func playCountText(_ count: Int) -> some View {
        if count > 0 {
            Text(verbatim: "\(count)")
                .font(.system(size: 11.5, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(PMColor.textMuted)
                .lineLimit(1)
        } else {
            Text(verbatim: "—")
                .font(.system(size: 11.5, design: .monospaced))
                .foregroundStyle(PMColor.textFaint)
                .lineLimit(1)
        }
    }

    private var sourceCell: some View {
        HStack(spacing: 5) {
            if let sourceName, !sourceName.isEmpty {
                Circle()
                    .fill(sourceDotColor ?? PMColor.textFaint)
                    .frame(width: 6, height: 6)
                Text(verbatim: sourceName)
                    .font(.system(size: 10.5))
                    .foregroundStyle(PMColor.textFaint)
                    .lineLimit(1)
                    .truncationMode(.tail)
            } else {
                Text(verbatim: "—")
                    .font(.system(size: 10.5))
                    .foregroundStyle(PMColor.textFaint)
            }
        }
    }
}

struct MacSongTableMetadataLink: View {
    let title: String
    let help: LocalizedStringKey
    var accessibilityIdentifier: String? = nil
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        PMScrollingButton {
            guard !MacSongLinkTextCellView.hasBypassModifiers(NSEvent.modifierFlags) else { return }
            action()
        } label: {
            Text(verbatim: title)
                .font(.system(size: 12.5))
                .underline(isHovered)
                .foregroundStyle(isHovered ? PMColor.text : PMColor.textMuted)
                .lineLimit(1)
                .truncationMode(.tail)
                .contentShape(Rectangle())
        }
        .pmScrollingLinkPointer()
        .pmScrollingOnHover { isHovered = $0 }
        .pmScrollingHelp(Text(help))
        .accessibilityIdentifier(accessibilityIdentifier ?? "")
    }
}

struct MacSongTableArtistCell: View {
    @Environment(MusicLibrary.self) private var library
    let song: Song
    let displayName: String?
    var currentArtistID: String? = nil
    var enablesLinks = false
    var splitArtistNames: (Song, MusicLibrary) -> [String] = { song, library in
        library.artistNames(for: song)
    }

    var body: some View {
        let text = (displayName ?? song.artistName)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if enablesLinks, !text.isEmpty, MacSongTableNavigation.hasArtistID(for: song) {
            let names = splitArtistNames(song, library)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            if names.count > 1 {
                HStack(spacing: 0) {
                    ForEach(Array(names.enumerated()), id: \.offset) { index, name in
                        if index > 0 {
                            Text(verbatim: " · ")
                                .font(.system(size: 12.5))
                                .foregroundStyle(PMColor.textFaint)
                        }
                        if currentArtistID != nil && index == 0 && song.artistID == currentArtistID {
                            plainText(name)
                        } else {
                            MacSongTableMetadataLink(
                                title: name,
                                help: "go_to_artist",
                                accessibilityIdentifier: index == 0
                                    ? "songTable.artist.\(song.id)"
                                    : "songTable.artist.\(song.id).\(index)"
                            ) {
                                MacSongTableNavigation.openArtist(
                                    named: name,
                                    index: index,
                                    for: song,
                                    in: library,
                                    excludingArtistID: currentArtistID
                                )
                            }
                        }
                    }
                }
            } else if currentArtistID != nil && song.artistID == currentArtistID {
                plainText(text)
            } else {
                MacSongTableMetadataLink(
                    title: text,
                    help: "go_to_artist",
                    accessibilityIdentifier: "songTable.artist.\(song.id)"
                ) {
                    MacSongTableNavigation.openArtist(
                        for: song,
                        in: library,
                        excludingArtistID: currentArtistID
                    )
                }
            }
        } else {
            plainText(text.isEmpty ? "—" : text)
        }
    }

    private func plainText(_ value: String) -> some View {
        Text(verbatim: value)
            .font(.system(size: 12.5))
            .foregroundStyle(PMColor.textMuted)
            .lineLimit(1)
            .truncationMode(.tail)
    }
}

struct MacSongTableAlbumCell: View {
    @Environment(MusicLibrary.self) private var library
    let song: Song
    var currentAlbumID: String? = nil
    var enablesLinks = false

    var body: some View {
        let text = song.albumTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let canLink = enablesLinks && MacSongTableNavigation.hasAlbumID(for: song)
        let isDifferentAlbum = currentAlbumID == nil || song.albumID != currentAlbumID
        if canLink && !text.isEmpty && isDifferentAlbum {
            MacSongTableMetadataLink(
                title: text,
                help: "go_to_album",
                accessibilityIdentifier: "songTable.album.\(song.id)"
            ) {
                MacSongTableNavigation.openAlbum(for: song, in: library)
            }
        } else {
            Text(verbatim: text.isEmpty ? "—" : text)
                .font(.system(size: 12.5))
                .foregroundStyle(PMColor.textMuted)
                .lineLimit(1)
                .truncationMode(.tail)
        }
    }
}

struct MacSongTableLikeButton: View {
    @Environment(MusicLibrary.self) private var library
    @Environment(\.macSongRowHovered) private var isRowHovered
    @State private var isHovered = false
    let songID: String
    let isLiked: Bool

    var body: some View {
        let showsOutline = !isLiked && (isRowHovered || isHovered)
        PMScrollingButton {
            PMHaptics.likeToggled(isLiked: !isLiked)
            library.toggleLiked(songID: songID)
        } label: {
            Image(systemName: LikeSymbolStyle.current.symbol(isLiked: isLiked))
                .font(.system(size: 12.5, weight: isLiked ? .semibold : .regular))
                .foregroundStyle(isLiked ? PMColor.brand : (isHovered ? PMColor.text : PMColor.textFaint))
                .opacity(isLiked || showsOutline ? 1 : 0)
                .frame(width: 32, height: 28)
                .contentShape(Rectangle())
        }
        .pmScrollingOnHover { isHovered = $0 }
        .pmScrollingHelp(Text(isLiked ? "a11y_unlike" : "a11y_like"))
        .accessibilityLabel(Text(isLiked ? "a11y_unlike" : "a11y_like"))
        .accessibilityIdentifier("songTable.like.\(songID)")
    }
}

struct MacSongTableRowButton: View {
    @Environment(MusicLibrary.self) private var library
    let number: Int
    let isCurrent: Bool
    let ordinalWidth: CGFloat
    let rowWidth: CGFloat
    let rowHeight: CGFloat
    let cells: MacSongTableRowCells
    /// 序号那一格悬停时的播放键(「单击歌曲」设为选中时);nil 时不显示。
    var playButtonAction: (() -> Void)?
    /// 点这一行。能多选的行传 `SongSelectionModel.performRowPrimaryAction`,按设置选中或播放。
    let action: () -> Void

    var body: some View {
        HStack(spacing: MacSongTableLayout.spacing) {
            MacSongTableOrdinalCell(
                number: number, isCurrent: isCurrent,
                isSelectionActive: cells.isSelectionActive, onPlay: playButtonAction
            )
                .frame(width: ordinalWidth, alignment: .leading)
            cells.equatable()
        }
        .padding(.horizontal, MacSongTableLayout.horizontalPadding)
        .frame(width: rowWidth, height: rowHeight, alignment: .leading)
        .macSongScrollingRowSurface(selected: isCurrent)
        .onTapGesture(perform: action)
        .allowsWindowActivationEvents(true)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(.default, action)
        .accessibilityAction(named: Text(cells.liked ? "a11y_unlike" : "a11y_like")) {
            guard !cells.isCatalogOnly else { return }
            PMHaptics.likeToggled(isLiked: !cells.liked)
            library.toggleLiked(songID: cells.song.id)
        }
        .pmAnimation(.hover, value: isCurrent)
    }
}

private struct MacSongTableShuffleLinkGlyph: View {
    @Environment(MusicLibrary.self) private var library
    let songID: String
    let nextSongID: String

    var body: some View {
        if library.isShuffleJoined(songID, to: nextSongID) {
            Image(systemName: "link")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
                .accessibilityLabel(Text("shuffle_link_joined_a11y"))
        }
    }
}
#endif
