#if os(macOS)
import AppKit
import SwiftUI
import PrimuseKit

@MainActor
enum MacSongTableNavigation {
    static func targetArtist(for song: Song, in library: MusicLibrary) -> Artist? {
        if let id = song.artistID, let artist = library.visibleArtist(id: id) {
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
        if let artist = library.visibleArtist(named: name) {
            return artist
        }
        guard index == 0, let id = song.artistID else { return nil }
        return library.visibleArtist(id: id)
    }

    static func targetAlbum(for song: Song, in library: MusicLibrary) -> Album? {
        if let album = library.linkedAlbum(for: song) {
            return album
        }
        guard song.sourceID == AppleMusicLibraryService.systemSourceID else { return nil }
        return AppServices.shared.appleMusicLibrary.catalogAlbum(forCatalogOnlySong: song)
    }

    @discardableResult
    static func openArtist(for song: Song, in library: MusicLibrary) -> Bool {
        guard let artist = targetArtist(for: song, in: library) else { return false }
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
    private var isHovered = false
    private var hoverTrackingArea: NSTrackingArea?

    private static let filledHeart = NSImage(systemSymbolName: "heart.fill", accessibilityDescription: nil)?
        .withSymbolConfiguration(.init(pointSize: 12.5, weight: .semibold))
    private static let outlineHeart = NSImage(systemSymbolName: "heart", accessibilityDescription: nil)?
        .withSymbolConfiguration(.init(pointSize: 12.5, weight: .regular))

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
        isHovered = false
    }

    func configure(
        songID: String,
        isLiked: Bool,
        isInteractive: Bool = true,
        onToggle: @escaping @MainActor () -> Void
    ) {
        self.isLiked = isLiked
        self.isInteractive = isInteractive
        self.onToggle = isInteractive ? onToggle : nil
        button.setAccessibilityIdentifier("songTable.like.\(songID)")
        applyVisualState()
    }

    private func applyVisualState() {
        button.image = isLiked ? Self.filledHeart : Self.outlineHeart
        button.contentTintColor = isLiked
            ? NSColor(PMColor.brand)
            : NSColor(isInteractive && isHovered ? PMColor.text : PMColor.textFaint)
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
        isHovered = true
        applyVisualState()
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        isHovered = false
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
    private let button = NSButton()
    private var onOpen: (@MainActor () -> Void)?
    private var displayText = ""
    private var displayFont: NSFont = .systemFont(ofSize: 12.5)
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
        displayText = text
        displayFont = font
        self.onOpen = onOpen
        isInteractive = onOpen != nil
        button.toolTip = isInteractive ? help : nil
        button.setAccessibilityLabel(text)
        button.setAccessibilityHelp(isInteractive ? help : nil)
        button.setAccessibilityIdentifier(accessibilityIdentifier)
        applyAttributedTitle()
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
        guard isInteractive else { return }
        onOpen?()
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
            rect: button.frame,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .cursorUpdate],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func cursorUpdate(with event: NSEvent) {
        if isInteractive {
            NSCursor.pointingHand.set()
        } else {
            super.cursorUpdate(with: event)
        }
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        guard isInteractive else { return }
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
        let width = min(bounds.width, max(0, ceil(button.fittingSize.width)))
        let height: CGFloat = 18
        let nextFrame = NSRect(x: 0, y: (bounds.height - height) / 2, width: width, height: height)
        if button.frame != nextFrame {
            button.frame = nextFrame
            updateTrackingAreas()
        }
    }
}

// MARK: - Shared SwiftUI song table container & rows

struct MacSongTableHorizontalContainer<Content: View>: View {
    let layout: MacSongTableLayout
    let ordinalWidth: CGFloat
    var showsArtwork = true
    var isSelectionActive = false
    var sortOrder: LibrarySongSortOrder? = nil
    var sortableCriteria: Set<LibrarySongSortCriterion>? = []
    var onSort: (LibrarySongSortCriterion) -> Void = { _ in }
    @ViewBuilder let content: (CGFloat) -> Content

    @State private var viewportWidth: CGFloat = 0

    var body: some View {
        let tableWidth = layout.contentWidth(ordinalWidth: ordinalWidth, showsArtwork: showsArtwork)
            + MacSongTableLayout.horizontalPadding * 2
        let renderedWidth = max(viewportWidth, tableWidth)
        ScrollView(.horizontal, showsIndicators: tableWidth > viewportWidth + 1) {
            VStack(alignment: .leading, spacing: 0) {
                if layout.showsHeader {
                    MacSongTableHeader(
                        layout: layout,
                        ordinalWidth: ordinalWidth,
                        showsArtwork: showsArtwork,
                        isSelectionActive: isSelectionActive,
                        sortOrder: sortOrder,
                        sortableCriteria: sortableCriteria,
                        onSort: onSort
                    )
                    .padding(.horizontal, MacSongTableLayout.horizontalPadding)
                    .padding(.vertical, 8)
                    Rectangle().fill(PMColor.divider).frame(height: 0.5)
                }

                content(renderedWidth)
            }
            .frame(width: renderedWidth, alignment: .leading)
        }
        .defaultScrollAnchor(.topLeading, for: .alignment)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
            if abs(viewportWidth - width) > 0.5 {
                viewportWidth = width
            }
        }
    }
}

struct MacSongTableOrdinalCell: View {
    @AppStorage(LibraryRowNumberPreferences.storageKey)
    private var showsRowNumbers = LibraryRowNumberPreferences.defaultValue
    @Environment(\.locale) private var locale

    let number: Int
    let isCurrent: Bool

    var body: some View {
        ZStack(alignment: .leading) {
            if isCurrent {
                Image(systemName: "play.fill")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(PMColor.brand)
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

struct MacSongTableRowCells: View, Equatable {
    let song: Song
    let isEmphasized: Bool
    var isCatalogOnly = false
    var showsArtwork = true
    let liked: Bool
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
                CachedArtworkView(
                    coverRef: song.coverArtFileName,
                    songID: song.id,
                    size: 28,
                    cornerRadius: 4,
                    sourceID: song.sourceID,
                    filePath: song.filePath,
                    fileFormat: song.fileFormat
                )
                .opacity(isCatalogOnly ? 0.7 : 1)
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
                    .foregroundStyle(isEmphasized ? PMColor.brand : (isCatalogOnly ? PMColor.textMuted : PMColor.text))
                    .lineLimit(1)
                    .truncationMode(.tail)
                SongContentRatingBadge(song: song)
                if liked && !columns.contains(.liked) {
                    Image(systemName: "heart.fill")
                        .font(.system(size: 9.5))
                        .foregroundStyle(PMColor.brand)
                }
                if let nextSongID {
                    MacSongTableShuffleLinkGlyph(songID: song.id, nextSongID: nextSongID)
                }
            }
        case .artist:
            MacSongTableArtistCell(
                song: song,
                displayName: artistName,
                currentArtistID: currentArtistID
            )
        case .album:
            MacSongTableAlbumCell(
                song: song,
                currentAlbumID: currentAlbumID
            )
        case .format:
            if isCatalogOnly {
                Label {
                    Text(verbatim: "Apple Music")
                } icon: {
                    Image(systemName: "applelogo")
                }
                .labelStyle(.iconOnly)
                .font(.system(size: 11))
                .foregroundStyle(PMColor.textFaint)
                .help(Text(verbatim: "Apple Music"))
            } else {
                HStack(spacing: 5) {
                    PMFormatPill.forFormat(song.codecFormat.displayName)
                    if let sampleRate = song.formattedSampleRate, !sampleRate.isEmpty {
                        Text(verbatim: sampleRate)
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(PMColor.textFaint)
                            .lineLimit(1)
                    }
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
            Text(song.dateAdded, style: .date)
                .font(.system(size: 11))
                .foregroundStyle(PMColor.textMuted)
                .lineLimit(1)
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
        Button(action: action) {
            Text(verbatim: title)
                .font(.system(size: 12.5))
                .underline(isHovered)
                .foregroundStyle(isHovered ? PMColor.text : PMColor.textMuted)
                .lineLimit(1)
                .truncationMode(.tail)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .pointerStyle(.link)
        .onHover { isHovered = $0 }
        .help(Text(help))
        .accessibilityHint(Text(help))
        .accessibilityIdentifier(accessibilityIdentifier ?? "")
    }
}

struct MacSongTableArtistCell: View {
    @Environment(MusicLibrary.self) private var library
    let song: Song
    let displayName: String?
    var currentArtistID: String? = nil

    var body: some View {
        let names = library.artistNames(for: song)
        if names.count > 1 {
            HStack(spacing: 0) {
                ForEach(Array(names.enumerated()), id: \.offset) { index, name in
                    if index > 0 {
                        Text(verbatim: " · ")
                            .font(.system(size: 12.5))
                            .foregroundStyle(PMColor.textFaint)
                    }
                    let isCurrent = currentArtistID != nil
                        && MacSongTableNavigation.targetArtist(named: name, index: index, for: song, in: library)?.id == currentArtistID
                    if !isCurrent {
                        MacSongTableMetadataLink(
                            title: name,
                            help: "go_to_artist",
                            accessibilityIdentifier: index == 0 ? "songTable.artist.\(song.id)" : nil
                        ) {
                            if let target = MacSongTableNavigation.targetArtist(named: name, index: index, for: song, in: library) {
                                MacSongTableNavigation.openArtist(target)
                            }
                        }
                    } else {
                        Text(verbatim: name)
                            .font(.system(size: 12.5))
                            .foregroundStyle(PMColor.textMuted)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
            }
        } else {
            let text = displayName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let isCurrent: Bool = {
                guard let currentArtistID else { return false }
                if let songArtistID = song.artistID { return songArtistID == currentArtistID }
                return MacSongTableNavigation.targetArtist(for: song, in: library)?.id == currentArtistID
            }()
            if !text.isEmpty && !isCurrent {
                MacSongTableMetadataLink(
                    title: text,
                    help: "go_to_artist",
                    accessibilityIdentifier: "songTable.artist.\(song.id)"
                ) {
                    MacSongTableNavigation.openArtist(for: song, in: library)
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
}

struct MacSongTableAlbumCell: View {
    @Environment(MusicLibrary.self) private var library
    let song: Song
    var currentAlbumID: String? = nil

    var body: some View {
        let text = song.albumTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let isDifferentAlbum = currentAlbumID == nil || song.albumID != currentAlbumID
        if !text.isEmpty && isDifferentAlbum {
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
    @State private var isHovered = false
    let songID: String
    let isLiked: Bool

    var body: some View {
        Button {
            PMHaptics.likeToggled(isLiked: !isLiked)
            library.toggleLiked(songID: songID)
        } label: {
            Image(systemName: isLiked ? "heart.fill" : "heart")
                .font(.system(size: 12.5, weight: isLiked ? .semibold : .regular))
                .foregroundStyle(isLiked ? PMColor.brand : (isHovered ? PMColor.text : PMColor.textFaint))
                .frame(width: 32, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(Text(isLiked ? "a11y_unlike" : "a11y_like"))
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
    let action: () -> Void

    var body: some View {
        HStack(spacing: MacSongTableLayout.spacing) {
            MacSongTableOrdinalCell(number: number, isCurrent: isCurrent)
                .frame(width: ordinalWidth, alignment: .leading)
            cells.equatable()
        }
        .padding(.horizontal, MacSongTableLayout.horizontalPadding)
        .frame(width: rowWidth, height: rowHeight, alignment: .leading)
        .pmRowBackground(selected: isCurrent)
        .contentShape(Rectangle())
        .onTapGesture(perform: action)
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
