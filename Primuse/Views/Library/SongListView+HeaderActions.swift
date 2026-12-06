import Foundation
import PrimuseKit
#if os(macOS)
import AppKit
import SwiftUI
#endif

enum SongListHeaderSongs {
    static let catalogBatchSize = 1_000

    #if DEBUG
    nonisolated(unsafe) static var catalogRefusesForTesting = false
    #endif

    @MainActor
    static func resolveVisibleSongs(
        ids: [String],
        playableOnly: Bool,
        in library: MusicLibrary,
        holdTimeout: Duration = .seconds(60)
    ) async -> [Song]? {
        guard !ids.isEmpty else { return [] }
        if !library.isUsable {
            _ = await library.whenUsable(timeout: holdTimeout)
        }
        return await resolveFromCatalog(ids: ids, playableOnly: playableOnly, library: library)
    }

    @MainActor
    private static func resolveFromCatalog(
        ids: [String],
        playableOnly: Bool,
        library: MusicLibrary
    ) async -> [Song]? {
        #if DEBUG
        if catalogRefusesForTesting { return nil }
        #endif
        guard let catalog = await library.continuationCatalogOutsideTheModel() else { return nil }
        let batchSize = catalogBatchSize
        let fetched = await Task.detached(priority: .userInitiated) {
            Result {
                try catalog.readingOneVersion { read -> [Song]? in
                    let unique = Array(Set(ids))
                    var byID: [String: Song] = [:]
                    byID.reserveCapacity(unique.count)
                    var start = 0
                    while start < unique.count {
                        guard !Task.isCancelled else { return nil }
                        let end = min(unique.count, start + batchSize)
                        let chunk = Array(unique[start..<end])
                        let resolved = try read.queueWindowSongs(ids: chunk, playableOnly: playableOnly)
                        for (id, song) in resolved where byID[id] == nil {
                            byID[id] = song
                        }
                        start = end
                    }
                    return ids.compactMap { byID[$0] }
                }.value
            }
        }.value
        switch fetched {
        case .success(let songs?):
            let disabled = library.disabledPlaybackSourceIDs
            return songs.compactMap { song in
                guard !disabled.contains(song.sourceID), !playableOnly || song.isPlayable else { return nil }
                return library.admittedOutsideTheModel(song)
            }
        case .success(nil):
            return nil
        case .failure(let error):
            plog("📚 songs header batch: catalog read failed (\(error))")
            return nil
        }
    }
}

#if os(macOS)
// MARK: - Pooled AppKit cell, row, and header views for native NSTableView

@MainActor
enum MacSongTableCellID {
    static let ordinal = NSUserInterfaceItemIdentifier("pm.song.ordinal")
    static let artwork = NSUserInterfaceItemIdentifier("pm.song.artwork")
    static let title = NSUserInterfaceItemIdentifier("pm.song.title")
    static let text = NSUserInterfaceItemIdentifier("pm.song.text")
    static let linkText = NSUserInterfaceItemIdentifier("pm.song.linkText")
    static let format = NSUserInterfaceItemIdentifier("pm.song.format")
    static let liked = NSUserInterfaceItemIdentifier("pm.song.liked")
    static let downloaded = NSUserInterfaceItemIdentifier("pm.song.downloaded")
    static let source = NSUserInterfaceItemIdentifier("pm.song.source")
}

@MainActor
final class MacSongNativeHeaderCell: NSTableHeaderCell {
    static let horizontalTextInset: CGFloat = 8
    static let ordinalLeadingOffset: CGFloat = 10
    private static let headerFont = NSFont.systemFont(ofSize: 10.5, weight: .semibold)
    private static let sortArrowSpacing: CGFloat = 4
    private static let sortArrowSize = NSSize(width: 8.5, height: 9)
    private static let sortArrowUp = NSImage(systemSymbolName: "arrow.up", accessibilityDescription: nil)?
        .withSymbolConfiguration(.init(pointSize: 8.5, weight: .bold))
    private static let sortArrowDown = NSImage(systemSymbolName: "arrow.down", accessibilityDescription: nil)?
        .withSymbolConfiguration(.init(pointSize: 8.5, weight: .bold))

    var columnAlignment: NSTextAlignment = .left
    var leadingContentOffset: CGFloat = 0
    var sortAscending: Bool?
    var showsDivider = false

    func contentTextRect(for cellFrame: NSRect) -> NSRect {
        let minX = cellFrame.minX + Self.horizontalTextInset + leadingContentOffset
        let maxX = cellFrame.maxX - Self.horizontalTextInset
        return NSRect(
            x: minX,
            y: floor(cellFrame.midY - 7),
            width: max(0, maxX - minX),
            height: 15
        )
    }

    override func draw(withFrame cellFrame: NSRect, in controlView: NSView) {
        NSColor(PMColor.bg).setFill()
        cellFrame.fill()
        drawInterior(withFrame: cellFrame, in: controlView)
    }

    override func drawInterior(withFrame cellFrame: NSRect, in controlView: NSView) {
        let titleText = stringValue.uppercased()
        guard !titleText.isEmpty else { return }
        let box = contentTextRect(for: cellFrame)
        guard box.width > 0 else { return }

        let textColor = NSColor(PMColor.textFaint)
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        style.alignment = sortAscending == nil ? columnAlignment : .left
        let attrs: [NSAttributedString.Key: Any] = [
            .font: Self.headerFont,
            .foregroundColor: textColor,
            .kern: 0.6,
            .paragraphStyle: style,
        ]

        guard let asc = sortAscending else {
            (titleText as NSString).draw(in: box, withAttributes: attrs)
            return
        }

        let arrowSlot = box.width >= Self.sortArrowSize.width
            ? min(box.width, Self.sortArrowSize.width + Self.sortArrowSpacing)
            : 0
        let naturalWidth = ceil((titleText as NSString).size(withAttributes: attrs).width)
        let textWidth = min(max(0, box.width - arrowSlot), naturalWidth)
        let groupWidth = textWidth + arrowSlot
        let groupX: CGFloat
        switch columnAlignment {
        case .center:
            groupX = box.minX + (box.width - groupWidth) / 2
        case .right:
            groupX = box.maxX - groupWidth
        default:
            groupX = box.minX
        }

        if textWidth > 0 {
            let textRect = NSRect(x: groupX, y: box.minY, width: textWidth, height: box.height)
            (titleText as NSString).draw(in: textRect, withAttributes: attrs)
        }
        if arrowSlot > 0,
           let symbol = (asc ? Self.sortArrowUp : Self.sortArrowDown)?
               .withSymbolConfiguration(.init(paletteColors: [textColor])) {
            let arrowX = textWidth > 0 ? groupX + textWidth + Self.sortArrowSpacing : groupX
            let arrowRect = NSRect(
                x: arrowX,
                y: round(cellFrame.midY - Self.sortArrowSize.height / 2),
                width: Self.sortArrowSize.width,
                height: Self.sortArrowSize.height
            )
            symbol.draw(in: arrowRect)
        }
    }
}

@MainActor
final class MacSongNativeRowView: NSTableRowView {
    var isEmphasizedRow = false { didSet { if oldValue != isEmphasizedRow { needsDisplay = true } } }
    var isBatchSelectedRow = false { didSet { if oldValue != isBatchSelectedRow { needsDisplay = true } } }
    var isHoveredRow = false { didSet { if oldValue != isHoveredRow { needsDisplay = true } } }
    var isLocatedRow = false { didSet { if oldValue != isLocatedRow { needsDisplay = true } } }
    var isCompactStyle = false { didSet { if oldValue != isCompactStyle { needsDisplay = true } } }
    var horizontalInset: CGFloat = PMSpace.xxxl

    override var isEmphasized: Bool {
        get { false }
        set {}
    }

    override func drawSelection(in dirtyRect: NSRect) {}

    override func drawBackground(in dirtyRect: NSRect) {
        let insetRect = bounds.insetBy(dx: horizontalInset, dy: isCompactStyle ? 0.5 : 1)
        let radius: CGFloat = isCompactStyle ? 4 : PMRadius.s

        if isEmphasizedRow || isBatchSelectedRow || isHoveredRow {
            let color: NSColor
            if isEmphasizedRow {
                color = NSColor(PMColor.brand).withAlphaComponent(0.22)
            } else if isBatchSelectedRow {
                color = NSColor(PMColor.brand).withAlphaComponent(0.16)
            } else {
                color = NSColor(PMColor.rowHover)
            }
            color.setFill()
            NSBezierPath(roundedRect: insetRect, xRadius: radius, yRadius: radius).fill()
        }

        if isBatchSelectedRow {
            NSColor(PMColor.brand).setFill()
            let bar = NSRect(x: insetRect.minX + 1, y: insetRect.minY + 4, width: 3, height: max(4, insetRect.height - 8))
            NSBezierPath(roundedRect: bar, xRadius: 1.5, yRadius: 1.5).fill()
        }

        if isLocatedRow {
            NSColor(PMColor.brand).withAlphaComponent(0.78).setStroke()
            let border = NSBezierPath(roundedRect: insetRect.insetBy(dx: 0.5, dy: 0.5), xRadius: radius, yRadius: radius)
            border.lineWidth = 1
            border.stroke()
        }

        if isCompactStyle {
            NSColor(PMColor.divider).setFill()
            NSRect(x: insetRect.minX, y: bounds.maxY - 0.5, width: insetRect.width, height: 0.5).fill()
        }
    }
}

@MainActor
private func makeTableLabel(font: NSFont, alignment: NSTextAlignment = .left) -> NSTextField {
    let field = NSTextField(labelWithString: "")
    field.font = font
    field.alignment = alignment
    field.lineBreakMode = .byTruncatingTail
    field.maximumNumberOfLines = 1
    field.cell?.truncatesLastVisibleLine = true
    field.isBezeled = false
    field.drawsBackground = false
    field.isEditable = false
    field.isSelectable = false
    return field
}

@MainActor
final class MacSongOrdinalCellView: NSTableCellView {
    private let label = makeTableLabel(font: .monospacedDigitSystemFont(ofSize: 11, weight: .regular))
    private let playIcon = NSImageView()
    private static let playSymbol = NSImage(systemSymbolName: "play.fill", accessibilityDescription: nil)?
        .withSymbolConfiguration(.init(pointSize: 10.5, weight: .semibold))

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        playIcon.image = Self.playSymbol
        playIcon.imageScaling = .scaleProportionallyDown
        addSubview(label)
        addSubview(playIcon)
    }

    required init?(coder: NSCoder) { fatalError() }

    func configure(ordinalText: String?, isCurrent: Bool, isCompact: Bool) {
        if isCurrent {
            playIcon.isHidden = false
            playIcon.contentTintColor = NSColor(PMColor.brand)
            label.isHidden = true
        } else {
            playIcon.isHidden = true
            label.isHidden = ordinalText == nil
            if let ordinalText {
                label.font = NSFont.monospacedSystemFont(ofSize: isCompact ? 10.5 : 11, weight: .regular)
                label.textColor = NSColor(PMColor.textFaint)
                if label.stringValue != ordinalText { label.stringValue = ordinalText }
            }
        }
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let x: CGFloat = 10
        let width = max(0, bounds.width - x)
        label.frame = NSRect(x: x, y: (bounds.height - 15) / 2, width: width, height: 15)
        playIcon.frame = NSRect(x: x, y: (bounds.height - 12) / 2, width: 12, height: 12)
    }
}

@MainActor
final class MacSongArtworkCellView: NSTableCellView {
    private let artworkView = NSImageView()
    private let placeholderView = NSImageView()
    private var loadTask: Task<Void, Never>?
    private(set) var representedSongID: String?
    private var representedCoverRef: String?
    var displayedArtworkImage: NSImage? { artworkView.isHidden ? nil : artworkView.image }
    static var resolveAppleMusicArtwork: @MainActor (Song, Int) async -> NSImage? = { song, pixelSize in
        await AppleMusicSongArtwork.image(for: song, pixelSize: pixelSize)
    }
    private static let placeholderSymbol = NSImage(systemSymbolName: "music.note", accessibilityDescription: nil)?
        .withSymbolConfiguration(.init(pointSize: 11, weight: .medium))

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        artworkView.wantsLayer = true
        artworkView.layer?.cornerRadius = 4
        artworkView.layer?.masksToBounds = true
        artworkView.layer?.contentsGravity = .resizeAspectFill
        artworkView.imageScaling = .scaleProportionallyUpOrDown
        placeholderView.wantsLayer = true
        placeholderView.layer?.cornerRadius = 4
        placeholderView.layer?.masksToBounds = true
        placeholderView.image = Self.placeholderSymbol
        placeholderView.imageScaling = .scaleNone
        addSubview(placeholderView)
        addSubview(artworkView)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func prepareForReuse() {
        super.prepareForReuse()
        loadTask?.cancel()
        loadTask = nil
        representedSongID = nil
        representedCoverRef = nil
        artworkView.image = nil
        artworkView.isHidden = true
        placeholderView.isHidden = false
    }

    func configure(song: Song, sourceManager: SourceManager) {
        if representedSongID == song.id,
           representedCoverRef == song.coverArtFileName,
           artworkView.image != nil {
            return
        }
        loadTask?.cancel()
        loadTask = nil
        representedSongID = song.id
        representedCoverRef = song.coverArtFileName
        applyPlaceholderAppearance()

        if let cached = CachedArtworkView.memoryCachedSongArtwork(
            coverRef: song.coverArtFileName,
            songID: song.id,
            size: 28,
            sourceID: song.sourceID,
            filePath: song.filePath,
            fileFormat: song.fileFormat
        ) {
            artworkView.image = cached
            artworkView.isHidden = false
            placeholderView.isHidden = true
            return
        }

        artworkView.image = nil
        artworkView.isHidden = true
        placeholderView.isHidden = false

        let targetID = song.id
        let coverRef = song.coverArtFileName
        let sourceID = song.sourceID
        let filePath = song.filePath
        let fileFormat = song.fileFormat
        let capturedSong = song
        loadTask = Task { @MainActor [weak self] in
            var image = await CachedArtworkView.resolveImage(
                coverRef: coverRef,
                songID: targetID,
                size: 28,
                sourceID: sourceID,
                filePath: filePath,
                fileFormat: fileFormat,
                sourceManager: sourceManager
            )
            if image == nil, !Task.isCancelled, sourceID == AppleMusicLibraryIdentity.sourceID {
                if let appleImage = await Self.resolveAppleMusicArtwork(capturedSong, 96) {
                    CachedArtworkView.cacheMemorySongArtwork(
                        appleImage,
                        coverRef: coverRef,
                        songID: targetID,
                        size: 28,
                        sourceID: sourceID,
                        filePath: filePath,
                        fileFormat: fileFormat
                    )
                    image = appleImage
                }
            }
            guard !Task.isCancelled, let self, self.representedSongID == targetID else { return }
            if let image {
                self.artworkView.image = image
                self.artworkView.isHidden = false
                self.placeholderView.isHidden = true
            }
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyPlaceholderAppearance()
    }

    private func applyPlaceholderAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            placeholderView.layer?.backgroundColor = NSColor(PMColor.card).cgColor
            placeholderView.contentTintColor = NSColor(PMColor.textFaint)
        }
    }

    override func layout() {
        super.layout()
        let side: CGFloat = 28
        let rect = NSRect(x: 0, y: (bounds.height - side) / 2, width: side, height: side)
        artworkView.frame = rect
        placeholderView.frame = rect
    }
}

@MainActor
final class MacSongTitleCellView: NSTableCellView {
    private static let unboundedBounds = NSRect(
        x: 0,
        y: 0,
        width: CGFloat.greatestFiniteMagnitude,
        height: CGFloat.greatestFiniteMagnitude
    )

    private let titleLabel = makeTableLabel(font: .systemFont(ofSize: 12.5, weight: .medium))
    private let explicitIcon = NSImageView()
    private let heartIcon = NSImageView()
    private var showsExplicit = false
    private var showsHeart = false
    private var measuredNaturalWidth: CGFloat?
    private var measuredFontSize: CGFloat = 0
    private var measuredIsEmphasized = false

    var titleLabelFrame: NSRect { titleLabel.frame }
    var explicitIconFrame: NSRect { explicitIcon.frame }
    var heartIconFrame: NSRect { heartIcon.frame }

    private static let explicitSymbol = NSImage(systemSymbolName: "e.square.fill", accessibilityDescription: nil)?
        .withSymbolConfiguration(.init(pointSize: 10, weight: .regular))
    /// 喜欢的歌标题后面那颗,按「喜欢的图标」画心形或五角星;两种都只做一次。
    private static let likeSymbols: [LikeSymbolStyle: NSImage] = {
        var symbols: [LikeSymbolStyle: NSImage] = [:]
        for style in LikeSymbolStyle.allCases {
            symbols[style] = NSImage(systemSymbolName: style.filled, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 9.5, weight: .regular))
        }
        return symbols
    }()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        explicitIcon.image = Self.explicitSymbol
        explicitIcon.contentTintColor = .secondaryLabelColor
        addSubview(titleLabel)
        addSubview(explicitIcon)
        addSubview(heartIcon)
    }

    required init?(coder: NSCoder) { fatalError() }

    func configure(title: String, isEmphasized: Bool, isExplicit: Bool, isLiked: Bool, isCompact: Bool) {
        let size: CGFloat = isCompact ? 12 : 12.5
        let fontChanged = measuredFontSize != size || measuredIsEmphasized != isEmphasized
        if fontChanged {
            measuredFontSize = size
            measuredIsEmphasized = isEmphasized
            titleLabel.font = .systemFont(ofSize: size, weight: isEmphasized ? .semibold : .medium)
        }
        titleLabel.textColor = isEmphasized ? NSColor(PMColor.brand) : NSColor(PMColor.text)
        let textChanged = titleLabel.stringValue != title
        if textChanged { titleLabel.stringValue = title }
        if fontChanged || textChanged { measuredNaturalWidth = nil }
        showsExplicit = isExplicit && !isCompact
        showsHeart = isLiked
        explicitIcon.isHidden = !showsExplicit
        heartIcon.isHidden = !showsHeart
        if showsHeart {
            heartIcon.image = Self.likeSymbols[LikeSymbolStyle.current]
            heartIcon.contentTintColor = NSColor(PMColor.brand)
        }
        needsLayout = true
    }

    private func naturalTitleWidth() -> CGFloat {
        if let measuredNaturalWidth { return measuredNaturalWidth }
        let rawWidth = titleLabel.cell?.cellSize(forBounds: Self.unboundedBounds).width
            ?? titleLabel.fittingSize.width
        let resolved = ceil(rawWidth)
        measuredNaturalWidth = resolved
        return resolved
    }

    override func layout() {
        super.layout()
        let iconSpacing: CGFloat = 5
        var trailingWidth: CGFloat = 0
        if showsExplicit { trailingWidth += 13 + iconSpacing }
        if showsHeart { trailingWidth += 11 + iconSpacing }
        let maxTextWidth = max(0, bounds.width - trailingWidth)
        let labelWidth = (showsExplicit || showsHeart)
            ? min(maxTextWidth, naturalTitleWidth())
            : maxTextWidth
        titleLabel.frame = NSRect(x: 0, y: (bounds.height - 16) / 2, width: labelWidth, height: 16)
        var cursorX = labelWidth
        if showsExplicit {
            cursorX += iconSpacing
            explicitIcon.frame = NSRect(x: cursorX, y: (bounds.height - 12) / 2, width: 13, height: 12)
            cursorX += 13
        }
        if showsHeart {
            cursorX += iconSpacing
            heartIcon.frame = NSRect(x: cursorX, y: (bounds.height - 11) / 2, width: 11, height: 11)
        }
    }
}

@MainActor
final class MacSongTextCellView: NSTableCellView {
    private let label = makeTableLabel(font: .systemFont(ofSize: 12.5))

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        addSubview(label)
    }

    required init?(coder: NSCoder) { fatalError() }

    func configure(text: String, font: NSFont, color: NSColor, alignment: NSTextAlignment) {
        if label.font != font { label.font = font }
        label.textColor = color
        if label.alignment != alignment { label.alignment = alignment }
        if label.stringValue != text { label.stringValue = text }
    }

    override func layout() {
        super.layout()
        label.frame = NSRect(x: 0, y: (bounds.height - 16) / 2, width: bounds.width, height: 16)
    }
}

@MainActor
final class MacSongFormatCellView: NSTableCellView {
    private static let pillFont = NSFont.monospacedSystemFont(ofSize: 9.5, weight: .semibold)
    private static var pillLabelWidthCache: [String: CGFloat] = [:]

    private let pillContainer = NSView()
    private let pillLabel = makeTableLabel(font: MacSongFormatCellView.pillFont, alignment: .center)
    private let sampleRateLabel = makeTableLabel(font: .monospacedSystemFont(ofSize: 10.5, weight: .regular))

    private var pillTintColor: NSColor = NSColor(PMColor.textMuted)
    private var cachedPillLabelWidth: CGFloat = 0

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        pillContainer.wantsLayer = true
        pillContainer.layer?.cornerRadius = 3
        pillContainer.addSubview(pillLabel)
        addSubview(pillContainer)
        addSubview(sampleRateLabel)
    }

    required init?(coder: NSCoder) { fatalError() }

    private static func measuredLabelWidth(for text: String) -> CGFloat {
        if let cached = pillLabelWidthCache[text] { return cached }
        // NSTextFieldCell adds horizontal cell margin + lineFragmentPadding (4pt per edge).
        let width = ceil((text as NSString).size(withAttributes: [.font: pillFont]).width) + 8
        if pillLabelWidthCache.count >= 64 { pillLabelWidthCache.removeAll(keepingCapacity: true) }
        pillLabelWidthCache[text] = width
        return width
    }

    func configure(format: String, sampleRate: String?, isCompact: Bool) {
        let upper = format.uppercased()
        let tint: NSColor
        switch upper {
        case "FLAC", "ALAC", "APE", "WAV", "AIFF": tint = NSColor(PMColor.flac)
        case "DSD", "DSF", "DFF": tint = NSColor(PMColor.dsd)
        case "": tint = NSColor(PMColor.textFaint)
        default: tint = NSColor(PMColor.textMuted)
        }
        pillTintColor = tint
        let display = upper.isEmpty ? "—" : upper
        if pillLabel.stringValue != display { pillLabel.stringValue = display }
        cachedPillLabelWidth = Self.measuredLabelWidth(for: display)
        pillLabel.textColor = tint
        effectiveAppearance.performAsCurrentDrawingAppearance {
            pillContainer.layer?.backgroundColor = tint.withAlphaComponent(0.18).cgColor
        }
        if let sampleRate, !sampleRate.isEmpty {
            sampleRateLabel.isHidden = false
            sampleRateLabel.font = .monospacedSystemFont(ofSize: isCompact ? 10 : 10.5, weight: .regular)
            sampleRateLabel.textColor = NSColor(PMColor.textFaint)
            if sampleRateLabel.stringValue != sampleRate { sampleRateLabel.stringValue = sampleRate }
        } else {
            sampleRateLabel.isHidden = true
        }
        needsLayout = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        effectiveAppearance.performAsCurrentDrawingAppearance {
            pillContainer.layer?.backgroundColor = pillTintColor.withAlphaComponent(0.18).cgColor
        }
    }

    override func layout() {
        super.layout()
        let pillWidth = min(bounds.width, cachedPillLabelWidth + 8)
        let pillHeight: CGFloat = 15
        pillContainer.frame = NSRect(x: 0, y: (bounds.height - pillHeight) / 2, width: pillWidth, height: pillHeight)
        pillLabel.frame = NSRect(x: 4, y: 1, width: max(0, pillWidth - 8), height: 13)
        if !sampleRateLabel.isHidden {
            let x = pillWidth + 5
            sampleRateLabel.frame = NSRect(x: x, y: (bounds.height - 14) / 2, width: max(0, bounds.width - x), height: 14)
        }
    }
}

@MainActor
final class MacSongDownloadedCellView: NSTableCellView {
    private let icon = NSImageView()
    private static let checkSymbol = NSImage(systemSymbolName: "checkmark.circle.fill", accessibilityDescription: nil)?
        .withSymbolConfiguration(.init(pointSize: 13, weight: .semibold))

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        icon.image = Self.checkSymbol
        icon.contentTintColor = .systemGreen
        addSubview(icon)
    }

    required init?(coder: NSCoder) { fatalError() }

    func configure(isDownloaded: Bool) {
        icon.isHidden = !isDownloaded
    }

    override func layout() {
        super.layout()
        let side: CGFloat = 14
        icon.frame = NSRect(x: (bounds.width - side) / 2, y: (bounds.height - side) / 2, width: side, height: side)
    }
}

@MainActor
final class MacSongSourceCellView: NSTableCellView {
    private let dot = NSView()
    private let label = makeTableLabel(font: .systemFont(ofSize: 10.5))
    private var showsDot = false
    private var dotNSColor: NSColor?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 3
        addSubview(dot)
        addSubview(label)
    }

    required init?(coder: NSCoder) { fatalError() }

    func configure(name: String?, dotColor: NSColor?) {
        dotNSColor = dotColor
        if let name, !name.isEmpty {
            showsDot = true
            dot.isHidden = false
            effectiveAppearance.performAsCurrentDrawingAppearance {
                dot.layer?.backgroundColor = (dotColor ?? NSColor(PMColor.textFaint)).cgColor
            }
            label.textColor = NSColor(PMColor.textFaint)
            if label.stringValue != name { label.stringValue = name }
        } else {
            showsDot = false
            dot.isHidden = true
            label.textColor = NSColor(PMColor.textFaint)
            if label.stringValue != "—" { label.stringValue = "—" }
        }
        needsLayout = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        guard showsDot else { return }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            dot.layer?.backgroundColor = (dotNSColor ?? NSColor(PMColor.textFaint)).cgColor
        }
    }

    override func layout() {
        super.layout()
        if showsDot {
            dot.frame = NSRect(x: 0, y: (bounds.height - 6) / 2, width: 6, height: 6)
            label.frame = NSRect(x: 11, y: (bounds.height - 14) / 2, width: max(0, bounds.width - 11), height: 14)
        } else {
            label.frame = NSRect(x: 0, y: (bounds.height - 14) / 2, width: bounds.width, height: 14)
        }
    }
}

extension MacSongNativeTableView.Coordinator {
    func applyRangeSelection(
        from anchor: Int,
        to targetRow: Int,
        targetSong: Song,
        activatingIfNeeded: Bool
    ) {
        guard config.rowCount > 0 else { return }
        let lower = max(0, min(anchor, targetRow))
        let upper = min(config.rowCount - 1, max(anchor, targetRow))
        guard lower <= upper else { return }

        rangeSelectionGeneration &+= 1
        let generation = rangeSelectionGeneration
        let wasInactive = activatingIfNeeded && !config.selection.isActive
        let anchorSeedID = (anchor == selectionAnchorRow ? selectionAnchorSongID : nil)
            ?? config.cachedSongAt(anchor)?.id

        let ordered = config.orderedSongIDs()
        if !ordered.isEmpty {
            if wasInactive {
                let seed = anchorSeedID
                    ?? (ordered.indices.contains(anchor) ? ordered[anchor] : nil)
                    ?? targetSong.id
                config.selection.activate(seed: seed)
            }
            config.selection.selectRange(to: targetSong.id, in: ordered)
            selectionAnchorRow = targetRow
            selectionAnchorSongID = targetSong.id
            refreshVisibleRowSelectionStates()
            return
        }

        if wasInactive {
            config.selection.activate(seed: anchorSeedID ?? targetSong.id)
        }
        selectionAnchorRow = targetRow
        selectionAnchorSongID = targetSong.id
        refreshVisibleRowSelectionStates()

        config.resolveRangeSongIDs(lower...upper) { [weak self] rangeIDs in
            guard let self,
                  self.rangeSelectionGeneration == generation,
                  self.config.selection.isActive,
                  !rangeIDs.isEmpty else { return }
            if wasInactive {
                let resolvedAnchor = anchor <= targetRow ? rangeIDs.first : rangeIDs.last
                if let resolvedAnchor {
                    self.config.selection.selectOnly(resolvedAnchor)
                }
            }
            self.config.selection.selectRange(to: targetSong.id, in: rangeIDs)
            self.refreshVisibleRowSelectionStates()
        }
    }

    func handleRowClick(row: Int, modifiers: NSEvent.ModifierFlags, clickCount: Int) {
        guard let song = config.cachedSongAt(row) ?? config.songAt(row) else { return }
        if config.selection.isActive {
            if clickCount >= 2 {
                config.onPlay(song)
            } else if modifiers.contains(.shift) {
                let anchor = selectionAnchorRow ?? row
                applyRangeSelection(from: anchor, to: row, targetSong: song, activatingIfNeeded: false)
            } else if modifiers.contains(.command) {
                rangeSelectionGeneration &+= 1
                config.selection.toggle(song.id)
                selectionAnchorRow = row
                selectionAnchorSongID = song.id
                refreshVisibleRowSelectionStates()
            } else {
                rangeSelectionGeneration &+= 1
                config.selection.selectOnly(song.id)
                selectionAnchorRow = row
                selectionAnchorSongID = song.id
                refreshVisibleRowSelectionStates()
            }
        } else if clickCount == 1, modifiers.contains(.command) {
            rangeSelectionGeneration &+= 1
            config.selection.activate(seed: song.id)
            selectionAnchorRow = row
            selectionAnchorSongID = song.id
            refreshVisibleRowSelectionStates()
        } else if clickCount == 1, modifiers.contains(.shift) {
            if let anchor = selectionAnchorRow, anchor != row {
                applyRangeSelection(from: anchor, to: row, targetSong: song, activatingIfNeeded: true)
            } else {
                rangeSelectionGeneration &+= 1
                config.selection.activate(seed: song.id)
                selectionAnchorRow = row
                selectionAnchorSongID = song.id
                refreshVisibleRowSelectionStates()
            }
        } else {
            selectionAnchorRow = row
            selectionAnchorSongID = song.id
            config.onPlay(song)
        }
    }

    func handleKeyNavigate(previousRow: Int?, nextRow: Int, modifiers: NSEvent.ModifierFlags) {
        updateHoveredRow(nextRow)
        guard let song = config.cachedSongAt(nextRow) ?? config.songAt(nextRow) else { return }
        if modifiers.contains(.shift) {
            if !config.selection.isActive {
                if let prev = previousRow, prev != nextRow {
                    applyRangeSelection(from: prev, to: nextRow, targetSong: song, activatingIfNeeded: true)
                } else {
                    rangeSelectionGeneration &+= 1
                    config.selection.activate(seed: song.id)
                    selectionAnchorRow = nextRow
                    selectionAnchorSongID = song.id
                    refreshVisibleRowSelectionStates()
                }
            } else {
                let anchor = selectionAnchorRow ?? previousRow ?? nextRow
                applyRangeSelection(from: anchor, to: nextRow, targetSong: song, activatingIfNeeded: false)
            }
        } else if config.selection.isActive {
            if !modifiers.contains(.command) {
                rangeSelectionGeneration &+= 1
                config.selection.selectOnly(song.id)
                selectionAnchorRow = nextRow
                selectionAnchorSongID = song.id
                refreshVisibleRowSelectionStates()
            }
        }
    }

    func handleKeyActivate(row: Int, isSpace: Bool) {
        guard let song = config.cachedSongAt(row) ?? config.songAt(row) else { return }
        if config.selection.isActive, isSpace {
            rangeSelectionGeneration &+= 1
            config.selection.toggle(song.id)
            selectionAnchorRow = row
            selectionAnchorSongID = song.id
            refreshVisibleRowSelectionStates()
        } else {
            config.onPlay(song)
        }
    }

    func handleSelectAll() {
        guard config.rowCount > 0 else { return }
        if !config.selection.isActive {
            config.selection.activate()
        }
        let immediate = config.orderedSongIDs()
        if !immediate.isEmpty {
            config.selection.selectAll(immediate)
            selectionAnchorRow = config.rowCount - 1
            refreshVisibleRowSelectionStates()
        } else {
            config.resolveAllSongIDs { [weak self] ids in
                guard let self, self.config.selection.isActive else { return }
                self.config.selection.selectAll(ids)
                self.selectionAnchorRow = max(0, ids.count - 1)
                self.refreshVisibleRowSelectionStates()
            }
        }
    }

    func handleCancelSelection() {
        guard config.selection.isActive else { return }
        config.selection.deactivate()
        selectionAnchorRow = nil
        selectionAnchorSongID = nil
        refreshVisibleRowSelectionStates()
    }

    func unobscuredTableVisibleRect() -> NSRect? {
        guard let tableView else { return nil }
        guard let scrollView else { return tableView.visibleRect }
        let clipBounds = scrollView.contentView.bounds
        let headerHeight = tableView.headerView?.frame.height ?? 0
        let visibleTop = clipBounds.minY + headerHeight + scrollView.contentInsets.top
        let visibleBottom = clipBounds.maxY - scrollView.contentInsets.bottom
        guard visibleBottom > visibleTop else { return nil }
        let rect = NSRect(
            x: clipBounds.minX,
            y: visibleTop,
            width: clipBounds.width,
            height: visibleBottom - visibleTop
        ).intersection(tableView.bounds)
        return rect.isNull || rect.isEmpty ? nil : rect
    }

    func isSongVisible(_ songID: String) -> Bool {
        guard let tableView, let visibleRect = unobscuredTableVisibleRect() else { return false }
        let nsRange = tableView.rows(in: visibleRect)
        guard nsRange.location != NSNotFound, nsRange.length > 0 else { return false }
        for row in nsRange.location..<(nsRange.location + nsRange.length) {
            guard config.cachedSongAt(row)?.id == songID else { continue }
            let rowRect = tableView.rect(ofRow: row)
            let overlap = rowRect.intersection(visibleRect)
            if rowRect.height > 0 && overlap.height >= rowRect.height * 0.9 {
                return true
            }
        }
        return false
    }

    func performLocate(_ request: MacSongNativeLocateRequest, reduceMotion: Bool) {
        guard let scrollView, let tableView,
              request.rowIndex >= 0, request.rowIndex < tableView.numberOfRows else { return }

        let prefetchLower = max(0, request.rowIndex - 12)
        let prefetchUpper = min(config.rowCount, request.rowIndex + 16)
        if prefetchLower < prefetchUpper {
            config.onPrefetchRange(prefetchLower..<prefetchUpper)
        }

        let rowRect = tableView.rect(ofRow: request.rowIndex)
        let headerHeight = tableView.headerView?.frame.height ?? 0
        let topInset = scrollView.contentInsets.top
        let bottomInset = scrollView.contentInsets.bottom
        let currentViewportHeight = max(1, scrollView.contentSize.height)
        let currentUsableHeight = max(1, currentViewportHeight - headerHeight - topInset - bottomInset)
        let uncollapsedRemaining = max(0, config.chromeModel.heroHeight - config.chromeModel.clampedVerticalOffset)
        var effectiveViewportHeight = currentViewportHeight

        if uncollapsedRemaining > 0.5 && rowRect.midY > currentUsableHeight / 2 {
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                config.chromeModel.clampedVerticalOffset = config.chromeModel.heroHeight
            }
            effectiveViewportHeight += uncollapsedRemaining
        }

        let usableHeight = max(1, effectiveViewportHeight - headerHeight - topInset - bottomInset)
        let minOriginY = -(headerHeight + topInset)
        let targetY = max(minOriginY, rowRect.midY - headerHeight - topInset - usableHeight / 2)
        let maxY = max(minOriginY, tableView.bounds.height - effectiveViewportHeight + bottomInset)
        let clampedY = min(targetY, maxY)
        let currentOrigin = scrollView.contentView.bounds.origin
        let distance = abs(clampedY - currentOrigin.y)
        let destination = NSPoint(x: currentOrigin.x, y: clampedY)
        tableView.focusedRow = request.rowIndex

        let finish: @MainActor () -> Void = { [weak self, weak tableView] in
            guard let self, self.lastLocateRequestID == request.requestID else { return }
            self.config.onLocateRevealed(request.songID, request.requestID)
            if let tableView,
               let rowView = tableView.rowView(atRow: request.rowIndex, makeIfNecessary: false) as? MacSongNativeRowView {
                rowView.isLocatedRow = true
                rowView.isEmphasizedRow = true
            }
        }

        if !reduceMotion && distance > 1 && distance <= effectiveViewportHeight * 3 {
            let duration = min(0.30, max(0.16, Double(distance / 3200)))
            NSAnimationContext.runAnimationGroup { context in
                context.duration = duration
                context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                context.allowsImplicitAnimation = true
                scrollView.contentView.animator().setBoundsOrigin(destination)
            } completionHandler: { [weak scrollView] in
                Task { @MainActor in
                    if let scrollView { scrollView.reflectScrolledClipView(scrollView.contentView) }
                    finish()
                }
            }
        } else {
            scrollView.contentView.setBoundsOrigin(destination)
            scrollView.reflectScrolledClipView(scrollView.contentView)
            finish()
        }
    }
}
#endif
