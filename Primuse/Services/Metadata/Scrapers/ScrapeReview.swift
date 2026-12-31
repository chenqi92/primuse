import Foundation
import PrimuseKit

enum ScrapeReviewLayout {
    static let candidateListDefaultsKey = "scrapeReviewCandidateList"
}

struct ScrapeReviewCover: Sendable {
    var data: Data?
    var url: String?
    var config: ScraperSourceConfig?

    func load() async throws -> Data {
        if let data { return data }
        guard let url, let config,
              let bytes = try await ConfigurableScraper.downloadResource(from: url, sourceConfig: config, timeout: 12),
              ArtworkImageCompatibility.isCompleteImage(bytes) else { throw ScraperError.parseError(String(localized: "scrape_song_failed")) }
        return bytes
    }
}

struct ScrapeReviewLyrics: Sendable {
    let lines: [LyricLine]
    let format: String?
    let summary: LyricsDocumentSummary

    init(_ lines: [LyricLine], raw: String? = nil) {
        self.lines = lines
        summary = LyricsDocumentSummary(lines: lines)
        if let raw, LyricsContentParser.isTTML(raw) { format = "TTML" }
        else if let raw, let type = WordTimedLyricsParser.detect(raw) { format = type.rawValue.uppercased() }
        else if let raw, let type = SubtitleLyricsParser.detect(raw) {
            switch type { case .webVTT: format = "VTT"; case .subRip: format = "SRT"; case .substationAlpha: format = "ASS/SSA" }
        }
        else if let raw, LyricsFormat.detect(raw) != .plain { format = "LRC" }
        else { format = nil }
    }
}

/// 选项属于哪一首：歌名、歌手、专辑、年份、时长，有什么带什么。结果页在选项下面显示成一行副标题，
/// 时长和这首歌自己的时长对着看，就分得清是不是同一个录音。
struct ScrapeReviewContext: Sendable, Equatable {
    var title: String?
    var artist: String?
    var album: String?
    var year: Int?
    var releaseDateTag: Int?
    var durationMs: Int?

    init(title: String? = nil, artist: String? = nil, album: String? = nil, year: Int? = nil, releaseDateTag: Int? = nil, durationMs: Int? = nil) {
        self.title = title
        self.artist = artist
        self.album = album
        self.year = year
        self.releaseDateTag = releaseDateTag
        self.durationMs = durationMs
    }

    init(_ item: ScraperSearchItem) {
        self.init(title: item.title, artist: item.artist, album: item.album, year: item.year, releaseDateTag: item.releaseDateTag, durationMs: item.durationMs)
    }

    init(_ detail: ScraperDetail) {
        self.init(title: detail.title, artist: detail.artist, album: detail.album, year: detail.year, releaseDateTag: detail.releaseDateTag, durationMs: detail.durationMs)
    }

    /// 资料库里这首歌现在的样子，「当前」那一项用。
    init(song: Song) {
        let milliseconds: Int? = song.duration > 0 ? Int(exactly: (song.duration * 1000).rounded()) : nil
        self.init(title: song.title, artist: song.artistName, album: song.albumTitle, year: song.year, releaseDateTag: song.releaseDateTag, durationMs: milliseconds)
    }

    var isEmpty: Bool { subtitle(for: nil) == nil }

    /// 去掉这个字段自己那一项（专辑字段不再重复专辑名）。
    func subtitle(for field: ScrapeField?) -> String? {
        var parts: [String] = []
        func append(_ text: String?) {
            guard let value = text?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return }
            parts.append(value)
        }
        if field != .title { append(title) }
        if field != .artist && field != .albumArtist { append(artist) }
        if field != .album { append(album) }
        if field != .year, let year, year > 0, let date = ArtistReleaseDate.text(year: year, detailTag: releaseDateTag) { parts.append(date) }
        if let durationMs, durationMs > 0 {
            let seconds = durationMs / 1000
            parts.append(String(format: "%d:%02d", seconds / 60, seconds % 60))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

/// 选项来自哪一条候选。只拿到搜索行字段的候选（`hasDetail == false`）选中后可以按需补拉这一条的详情。
struct ScrapeReviewCandidate: Sendable {
    let config: ScraperSourceConfig
    let item: ScraperSearchItem
    var hasDetail: Bool

    var id: String { config.id + "|" + item.externalId }
}

struct ScrapeReviewOption: Identifiable, Sendable {
    enum Value: Sendable {
        case text(String)
        case cover(ScrapeReviewCover)
        case lyrics(ScrapeReviewLyrics)
    }

    let id: String
    let source: String?
    var value: Value
    var context: ScrapeReviewContext? = nil
    var candidate: ScrapeReviewCandidate? = nil
    var isManual: Bool = false
}

/// 结果页这次搜索用的刮削器和设置。选中一条还没拉过详情的候选、或改选了别的歌名歌手时，
/// 用同一个刮削器补拉（共用它的冷却和熔断状态），搜到的选项并回这次的结果里。
struct ScrapeReviewSession: Sendable {
    let id = UUID()
    let manager: ScraperManager
    let settings: ScraperSettings
    /// 这次按什么歌名、歌手找的歌词：改选回同一个身份时不必再找。
    let title: String
    let artist: String?
}

struct ScrapeReviewCandidateItem: Identifiable, Sendable {
    var candidate: ScrapeReviewCandidate
    var optionIDs: [ScrapeField: String] = [:]
    var cover: ScrapeReviewCover?
    private var detailedFields = Set<ScrapeField>()

    init(candidate: ScrapeReviewCandidate) { self.candidate = candidate }

    var id: String { candidate.id }
    var sourceName: String { candidate.config.displayName }
    var title: String { candidate.item.title }

    var durationText: String? {
        guard let ms = candidate.item.durationMs, ms > 0 else { return nil }
        let seconds = ms / 1000
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }

    var metadataSubtitle: String? {
        let item = candidate.item
        return ScrapeReviewContext(artist: item.artist, album: item.album, year: item.year, releaseDateTag: item.releaseDateTag).subtitle(for: .title)
    }

    mutating func record(_ option: ScrapeReviewOption, for field: ScrapeField) {
        guard let origin = option.candidate else { return }
        if origin.hasDetail && !candidate.hasDetail { candidate = origin }
        if optionIDs[field] == nil || (origin.hasDetail && !detailedFields.contains(field)) {
            optionIDs[field] = option.id
            if origin.hasDetail { detailedFields.insert(field) }
            if case .cover(let value) = option.value { cover = value }
        } else if field == .cover, optionIDs[field] == option.id, case .cover(let value) = option.value, value.data != nil {
            cover = value
        }
    }

    mutating func merge(_ other: Self) {
        if other.candidate.hasDetail && !candidate.hasDetail { candidate = other.candidate }
        for (field, id) in other.optionIDs {
            if optionIDs[field] == nil || (other.detailedFields.contains(field) && !detailedFields.contains(field)) {
                optionIDs[field] = id
                if field == .cover { cover = other.cover }
            } else if field == .cover, optionIDs[field] == id, other.cover?.data != nil {
                cover = other.cover
            }
        }
        detailedFields.formUnion(other.detailedFields)
    }
}

struct ScrapeReviewCatalog: Sendable {
    var options: [ScrapeField: [ScrapeReviewOption]] = [:]
    var recommended: [ScrapeField: String] = [:]
    var session: ScrapeReviewSession?
    fileprivate private(set) var candidateOrder: [String] = []
    fileprivate private(set) var candidates: [String: ScrapeReviewCandidateItem] = [:]

    // 同一字段的值会去重，先记下每条候选实际提供的值，避免同名歌曲丢失关联。
    private mutating func record(_ option: ScrapeReviewOption, for field: ScrapeField) {
        guard let origin = option.candidate else { return }
        if candidates[origin.id] == nil { candidateOrder.append(origin.id) }
        candidates[origin.id, default: .init(candidate: origin)].record(option, for: field)
    }

    /// 已经有同一个值时不重复列；新来的这份带着更全的出处（副标题、拉过详情的候选）就补上。
    mutating func add(_ option: ScrapeReviewOption, for field: ScrapeField) {
        record(option, for: field)
        mergeOption(option, for: field)
    }

    private mutating func mergeOption(_ option: ScrapeReviewOption, for field: ScrapeField) {
        guard let index = options[field]?.firstIndex(where: { $0.id == option.id }) else {
            options[field, default: []].append(option)
            return
        }
        guard var existing = options[field]?[index] else { return }
        if existing.context == nil || existing.context?.isEmpty == true, let context = option.context {
            existing.context = context
        }
        if existing.candidate == nil {
            existing.candidate = option.candidate
        } else if let candidate = option.candidate, candidate.hasDetail, existing.candidate?.id == candidate.id {
            existing.candidate?.hasDetail = true
        }
        options[field]?[index] = existing
    }

    mutating func addText(_ text: String?, field: ScrapeField, source: String?,
                          context: ScrapeReviewContext? = nil, candidate: ScrapeReviewCandidate? = nil) {
        guard let value = text?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return }
        add(.init(id: value, source: source, value: .text(value), context: context, candidate: candidate), for: field)
    }

    mutating func addCover(_ url: String, config: ScraperSourceConfig, data: Data? = nil,
                           context: ScrapeReviewContext? = nil, candidate: ScrapeReviewCandidate? = nil) {
        let choice = ScrapeReviewOption(id: url, source: config.displayName, value: .cover(.init(data: data, url: url, config: config)),
                                        context: context, candidate: candidate)
        if let index = options[.cover]?.firstIndex(where: { $0.id == url }), data != nil {
            record(choice, for: .cover)
            var upgraded = choice
            upgraded.context = choice.context ?? options[.cover]?[index].context
            upgraded.candidate = choice.candidate ?? options[.cover]?[index].candidate
            options[.cover]?[index] = upgraded
        } else { add(choice, for: .cover) }
        if data != nil, recommended[.cover] == nil { recommended[.cover] = url }
    }

    mutating func addLyrics(_ lines: [LyricLine], source: String?, raw: String? = nil, context: ScrapeReviewContext? = nil) {
        guard !lines.isEmpty else { return }
        let id = LyricsDocumentFingerprint(lines: lines).rawValue
        add(.init(id: id, source: source, value: .lyrics(.init(lines, raw: raw)), context: context), for: .lyrics)
    }

    /// 并进补拉回来的选项：只加新值、补全已有选项的出处，不动推荐项，也不清掉已有的选项。
    mutating func merge(_ other: ScrapeReviewCatalog) {
        for field in ScrapeField.reviewOrder {
            for option in other.options[field] ?? [] { mergeOption(option, for: field) }
        }
        for id in other.candidateOrder {
            guard let item = other.candidates[id] else { continue }
            if candidates[id] == nil {
                candidateOrder.append(id)
                candidates[id] = item
            } else {
                candidates[id]?.merge(item)
            }
        }
    }

    /// 边搜边显示时并进同一次搜索后来的一份（每份都是到那时为止的全部）：新值照 `merge` 加进来，
    /// 同一张图后来下载好了就换成带图的那份，推荐跟着新的一份走。
    mutating func absorb(_ snapshot: ScrapeReviewCatalog) {
        merge(snapshot)
        for option in snapshot.options[.cover] ?? [] {
            guard case .cover(let cover) = option.value, cover.data != nil,
                  let index = options[.cover]?.firstIndex(where: { $0.id == option.id }),
                  case .cover(let existing)? = options[.cover]?[index].value, existing.data == nil else { continue }
            options[.cover]?[index].value = option.value
        }
        recommended.merge(snapshot.recommended) { _, latest in latest }
    }

    mutating func includeLocalResults(original: Song, updated: Song, fields: Set<ScrapeField>, cover: Data?, lyrics: [LyricLine]?) {
        for field in fields.intersection(ScrapeField.tags) {
            guard recommended[field] == nil, let value = field.text(in: updated.scrapeFields),
                  value != field.text(in: original.scrapeFields) else { continue }
            addText(value, field: field, source: nil)
            recommended[field] = value
        }
        if fields.contains(.cover), recommended[.cover] == nil, let cover {
            let id = "embedded"
            add(.init(id: id, source: nil, value: .cover(.init(data: cover))), for: .cover)
            recommended[.cover] = id
        }
        if fields.contains(.lyrics), recommended[.lyrics] == nil, let lyrics, !lyrics.isEmpty {
            addLyrics(lyrics, source: nil)
            recommended[.lyrics] = LyricsDocumentFingerprint(lines: lyrics).rawValue
        }
    }

}

extension ScrapeField {
    static let reviewOrder: [Self] = [.cover, .title, .artist, .album, .albumArtist, .year, .track, .disc, .genre, .lyrics]
    static let manualMetadataOrder: [Self] = [.title, .artist, .album, .albumArtist, .genre, .year, .track, .disc]

    var isNumericMetadata: Bool {
        switch self {
        case .year, .track, .disc: true
        default: false
        }
    }

    var numericBounds: ClosedRange<Int>? {
        switch self {
        case .year: 1000...2999
        case .track: 1...9999
        case .disc: 1...999
        default: nil
        }
    }

    func text(in tags: ScrapedMetadataMergePolicy.Fields) -> String? {
        switch self {
        case .title: tags.title
        case .artist: tags.artist
        case .album: tags.albumTitle
        case .albumArtist: tags.albumArtist
        case .year: ArtistReleaseDate.text(year: tags.year, detailTag: tags.releaseDateTag)
        case .track: tags.trackNumber.map(String.init)
        case .disc: tags.discNumber.map(String.init)
        case .genre: tags.genre
        case .cover, .lyrics: nil
        }
    }

    func apply(_ value: String, to tags: inout ScrapedMetadataMergePolicy.Fields) {
        switch self {
        case .title: tags.title = value
        case .artist:
            if tags.artist != value { tags.sourceArtistNames = nil }
            tags.artist = value
        case .album: tags.albumTitle = value
        case .albumArtist: tags.albumArtist = value
        case .year:
            guard let date = ArtistReleaseDate(text: value) else { return }
            tags.year = date.year
            tags.releaseDateTag = date.detailTag
        case .track: tags.trackNumber = Int(value)
        case .disc: tags.discNumber = Int(value)
        case .genre: tags.genre = value
        case .cover, .lyrics: break
        }
    }
}

extension ScraperDetail {
    var reviewTags: ScrapedMetadataMergePolicy.Fields {
        .init(title: title, artist: artist, albumTitle: album, albumArtist: albumArtist, year: year, releaseDateTag: releaseDateTag,
              genre: genres.flatMap { GenreTagValues.joined(Array($0.prefix(3))) },
              trackNumber: trackNumber, discNumber: discNumber)
    }
}

enum ScrapeManualMetadataValidationError: Equatable, Sendable {
    case emptyTitle
    case invalidInteger
    case invalidReleaseDate
    case outOfRange(ClosedRange<Int>)

    var message: String {
        switch self {
        case .emptyTitle:
            return String(localized: "scrape_manual_title_required")
        case .invalidReleaseDate:
            return String(localized: "scrape_manual_date_invalid")
        case .invalidInteger:
            return String(localized: "scrape_manual_number_invalid")
        case .outOfRange(let bounds):
            return String(format: String(localized: "scrape_manual_number_range_format"), bounds.lowerBound, bounds.upperBound)
        }
    }
}

/// 单曲刮削预览中的手动元数据编辑表单草稿。只修改表单输入，确认后由 `ScrapeReviewDraft.applyManualEdits` 回写到预览草稿，取消直接丢弃。
struct ScrapeManualMetadataForm: Equatable, Sendable {
    let editableFields: [ScrapeField]
    let baselineValues: [ScrapeField: String]
    let originalValues: [ScrapeField: String]
    var inputs: [ScrapeField: String]

    init(draft: ScrapeReviewDraft) {
        let fields = draft.editableMetadataFields
        editableFields = fields
        var baseline: [ScrapeField: String] = [:]
        var original: [ScrapeField: String] = [:]
        var current: [ScrapeField: String] = [:]
        for field in fields {
            let originalText = field.text(in: draft.original.scrapeFields) ?? ""
            let effectiveText = draft.effectiveText(for: field) ?? ""
            original[field] = originalText
            baseline[field] = effectiveText
            current[field] = effectiveText
        }
        baselineValues = baseline
        originalValues = original
        inputs = current
    }

    var textFields: [ScrapeField] { editableFields.filter { !$0.isNumericMetadata } }
    var numericFields: [ScrapeField] { editableFields.filter(\.isNumericMetadata) }

    func text(for field: ScrapeField) -> String { inputs[field] ?? "" }

    mutating func setText(_ value: String, for field: ScrapeField) {
        guard editableFields.contains(field) else { return }
        inputs[field] = value
    }

    mutating func resetToOriginal() {
        for field in editableFields {
            inputs[field] = originalValues[field] ?? ""
        }
    }

    func validationError(for field: ScrapeField) -> ScrapeManualMetadataValidationError? {
        guard editableFields.contains(field) else { return nil }
        if field.isNumericMetadata, inputs[field] == baselineValues[field] { return nil }
        return Self.parse(inputs[field] ?? "", for: field).error
    }

    var validationErrors: [ScrapeField: ScrapeManualMetadataValidationError] {
        var result: [ScrapeField: ScrapeManualMetadataValidationError] = [:]
        for field in editableFields {
            if let error = validationError(for: field) { result[field] = error }
        }
        return result
    }

    var isValid: Bool { validationErrors.isEmpty }

    var hasFormChanges: Bool {
        editableFields.contains { isFieldModified($0) }
    }

    var canResetToOriginal: Bool {
        editableFields.contains { field in
            let current = Self.parse(inputs[field] ?? "", for: field)
            let original = Self.parse(originalValues[field] ?? "", for: field)
            return current.error != nil || current.value != original.value
        }
    }

    func isFieldModified(_ field: ScrapeField) -> Bool {
        guard editableFields.contains(field), inputs[field] != baselineValues[field] else { return false }
        let current = resolvedValue(for: inputs[field] ?? "", field: field)
        let baseline = resolvedValue(for: baselineValues[field] ?? "", field: field)
        return current.error != nil || current.value != baseline.value
    }

    func resolvedValue(for raw: String, field: ScrapeField) -> (value: String?, error: ScrapeManualMetadataValidationError?) {
        let parsed = Self.parse(raw, for: field)
        guard parsed.error == nil else { return parsed }
        if let value = parsed.value { return (value, nil) }
        return (Self.parse(originalValues[field] ?? "", for: field).value, nil)
    }

    static func normalizedDigits(_ text: String) -> String {
        var output = String()
        output.reserveCapacity(text.count)
        for scalar in text.unicodeScalars {
            if (0xFF10...0xFF19).contains(scalar.value),
               let ascii = UnicodeScalar(scalar.value - 0xFF10 + 0x30) {
                output.unicodeScalars.append(ascii)
            } else {
                output.unicodeScalars.append(scalar)
            }
        }
        return output
    }

    static func parse(_ raw: String, for field: ScrapeField) -> (value: String?, error: ScrapeManualMetadataValidationError?) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if field == .title {
            return trimmed.isEmpty ? (nil, .emptyTitle) : (trimmed, nil)
        }
        guard !trimmed.isEmpty else { return (nil, nil) }
        guard let bounds = field.numericBounds else {
            return (trimmed, nil)
        }
        let normalized = normalizedDigits(trimmed)
        if field == .year {
            guard let date = ArtistReleaseDate(text: normalized) else { return (nil, .invalidReleaseDate) }
            guard bounds.contains(date.year) else { return (nil, .outOfRange(bounds)) }
            return (date.text, nil)
        }
        guard normalized.unicodeScalars.allSatisfy({ (0x30...0x39).contains($0.value) }) else {
            return (nil, .invalidInteger)
        }
        guard let number = Int(normalized), bounds.contains(number) else {
            return (nil, .outOfRange(bounds))
        }
        return (String(number), nil)
    }
}

/// Selection is local to one presentation. A missing selection keeps the library value.
struct ScrapeReviewDraft: Sendable {
    let original: Song
    private(set) var catalog: ScrapeReviewCatalog
    private(set) var fields: [ScrapeField]
    private(set) var selected: [ScrapeField: String]
    private var initial: [ScrapeField: String]
    private(set) var activeCandidateID: String?
    private var candidateFields = Set<ScrapeField>()
    private var manualOverrides = Set<ScrapeField>()
    private(set) var manualValues: [ScrapeField: String] = [:]
    private(set) var protectedManualFields = Set<ScrapeField>()
    private let requested: Set<ScrapeField>
    /// 刮削规则允许预选的字段，默认勾选只在这些字段里出。
    private let preselectable: Set<ScrapeField>

    init(song: Song, catalog: ScrapeReviewCatalog, request: ScrapeFieldRequest, defaults: ScrapeFieldRequest) {
        original = song
        self.catalog = catalog
        requested = request.fields
        preselectable = defaults.fields
        fields = ScrapeField.reviewOrder.filter { request.fields.contains($0) && catalog.options[$0]?.isEmpty == false }
        var picks: [ScrapeField: String] = [:]
        for field in fields {
            picks[field] = Self.defaultPick(for: field, song: song, catalog: catalog, preselectable: defaults.fields)
        }
        selected = picks
        initial = picks
    }

    static func manualOnly(song: Song, settings: ScraperSettings, parts: ScrapeParts = .all) -> ScrapeReviewDraft {
        let effectiveParts = parts.union(.metadata)
        let request = settings.reviewFields(for: song, parts: effectiveParts)
        let defaults = settings.reviewDefaults(for: song, parts: effectiveParts)
        return ScrapeReviewDraft(song: song, catalog: ScrapeReviewCatalog(), request: request, defaults: defaults)
    }

    static func manualOptionID(for field: ScrapeField) -> String {
        "primuse.manual." + field.rawValue
    }

    func isManualOptionID(_ id: String?, for field: ScrapeField) -> Bool {
        id == Self.manualOptionID(for: field)
    }

    func manualOption(for field: ScrapeField) -> ScrapeReviewOption? {
        guard ScrapeField.tags.contains(field), let value = manualValues[field] else { return nil }
        return ScrapeReviewOption(id: Self.manualOptionID(for: field), source: nil, value: .text(value), isManual: true)
    }

    var editableMetadataFields: [ScrapeField] {
        ScrapeField.manualMetadataOrder.filter { field in
            !(original.isCueTrack && ScraperSettings.cueAlbumIdentityFields.contains(field))
        }
    }

    var activeManualFields: Set<ScrapeField> {
        Set(manualValues.keys.filter { selected[$0] == Self.manualOptionID(for: $0) })
    }

    var hasManualEdits: Bool {
        !manualValues.isEmpty || !protectedManualFields.isEmpty
    }

    func effectiveText(for field: ScrapeField) -> String? {
        if case .text(let value) = choice(for: field)?.value { return value }
        return field.text(in: original.scrapeFields)
    }

    /// 把表单里校验通过的手动修改合进当前预览草稿；不影响封面、歌词和其他未改动字段，也不触发持久化。
    @discardableResult
    mutating func applyManualEdits(from form: ScrapeManualMetadataForm) -> Bool {
        guard form.isValid else { return false }
        let allowed = Set(editableMetadataFields)
        var changedAny = false
        for field in form.editableFields where allowed.contains(field) {
            let baseline = form.resolvedValue(for: form.baselineValues[field] ?? "", field: field).value
            let submitted = form.resolvedValue(for: form.inputs[field] ?? "", field: field).value
            guard submitted != baseline else { continue }
            changedAny = true
            let originalValue = ScrapeManualMetadataForm.parse(field.text(in: original.scrapeFields) ?? "", for: field).value
            if let value = submitted, value != originalValue {
                manualValues[field] = value
                selected[field] = Self.manualOptionID(for: field)
            } else {
                manualValues.removeValue(forKey: field)
                selected[field] = nil
            }
            protectedManualFields.insert(field)
            if activeCandidateID != nil { manualOverrides.insert(field) }
        }
        if changedAny { recomputeFields() }
        return changedAny
    }

    private mutating func recomputeFields() {
        fields = ScrapeField.reviewOrder.filter { field in
            if original.isCueTrack, ScraperSettings.cueAlbumIdentityFields.contains(field) { return false }
            let hasCatalogOptions = requested.contains(field) && catalog.options[field]?.isEmpty == false
            return hasCatalogOptions || manualValues[field] != nil
        }
    }

    /// 推荐项只给出了同一日期的年份或月份时，保留本地更精确的日期。仍允许手动选回较短的值。
    private static func suggestedChange(_ value: String, for field: ScrapeField, song: Song) -> String? {
        let current = field.text(in: song.scrapeFields)
        if current == value || (field == .year && current?.hasPrefix(value + "-") == true) { return nil }
        return value
    }

    /// 默认勾选推荐的那一项：规则允许预选、选项里有它、和这首歌现在的不一样（CUE 分轨不预选封面）。
    private static func defaultPick(for field: ScrapeField, song: Song, catalog: ScrapeReviewCatalog,
                                    preselectable: Set<ScrapeField>) -> String? {
        guard preselectable.contains(field), !(field == .cover && song.isCueTrack),
              let id = catalog.recommended[field], catalog.options[field]?.contains(where: { $0.id == id }) == true else { return nil }
        return suggestedChange(id, for: field, song: song)
    }

    /// 边搜边显示：并进同一次搜索后来、更全的一份（最后一份就是搜完的结果）。选项只加不删，推荐跟着新的一份；
    /// 用户没改过的字段，默认勾选跟着推荐走，用户改过的一律不动。不是这次搜索的不并。
    mutating func absorb(_ snapshot: ScrapeReviewCatalog) {
        guard let session = snapshot.session, catalog.session?.id == session.id else { return }
        catalog.absorb(snapshot)
        recomputeFields()
        if let id = activeCandidateID { applyAvailableFields(id, limitingTo: Set(fields)) }
        for field in fields where !isEdited(field) && !candidateFields.contains(field)
            && !manualOverrides.contains(field) && !protectedManualFields.contains(field) {
            let pick = Self.defaultPick(for: field, song: original, catalog: catalog, preselectable: preselectable)
            selected[field] = pick
            initial[field] = pick
        }
    }

    var isEdited: Bool { selected != initial }
    var hasChanges: Bool { !selected.isEmpty }

    /// 这一项是不是用户自己改选过（和打开时的默认勾选不一样）。
    func isEdited(_ field: ScrapeField) -> Bool { selected[field] != initial[field] }

    func choice(for field: ScrapeField) -> ScrapeReviewOption? {
        guard let id = selected[field] else { return nil }
        if let manual = manualOption(for: field), manual.id == id { return manual }
        return catalog.options[field]?.first { $0.id == id }
    }

    func choices(for field: ScrapeField) -> [ScrapeReviewOption] {
        let originalText = field.text(in: original.scrapeFields)
        // 切换到与自填值同名的平台候选后，保留实际选中的那一项。
        let manual = manualOption(for: field).flatMap { option -> ScrapeReviewOption? in
            if case .text(let text) = option.value, selected[field] == text { return nil }
            return option
        }
        var values = (catalog.options[field] ?? []).filter { option in
            guard option.id != originalText else { return false }
            if let manual, case .text(let manualText) = manual.value,
               case .text(let optionText) = option.value, optionText == manualText {
                return false
            }
            return true
        }
        if let index = values.firstIndex(where: { $0.id == catalog.recommended[field] }), index != 0 {
            let best = values.remove(at: index)
            values.insert(best, at: 0)
        }
        if let manual { values.insert(manual, at: 0) }
        return values
    }

    mutating func select(_ id: String?, for field: ScrapeField) {
        guard fields.contains(field), id == nil || choices(for: field).contains(where: { $0.id == id }) else { return }
        selected[field] = id
        if isManualOptionID(id, for: field) {
            protectedManualFields.insert(field)
        } else if id != nil {
            protectedManualFields.remove(field)
        }
        if activeCandidateID != nil { manualOverrides.insert(field) }
    }

    var candidateItems: [ScrapeReviewCandidateItem] {
        catalog.candidateOrder.compactMap { candidateItem(id: $0) }
    }

    func candidateItem(id: String) -> ScrapeReviewCandidateItem? {
        guard let item = catalog.candidates[id], !requested.isDisjoint(with: item.optionIDs.keys) else { return nil }
        return item
    }

    mutating func applyCandidate(_ id: String) {
        guard candidateItem(id: id) != nil else { return }
        activeCandidateID = id
        manualOverrides.removeAll()
        candidateFields.removeAll()
        applyAvailableFields(id, limitingTo: requested)
    }

    private mutating func applyAvailableFields(_ id: String, limitingTo supplied: Set<ScrapeField>) {
        guard let item = candidateItem(id: id) else { return }
        for field in fields where supplied.contains(field) && !manualOverrides.contains(field) && !protectedManualFields.contains(field) {
            guard let value = item.optionIDs[field] else { continue }
            if field == .cover, original.isCueTrack, selected[.cover] == nil { continue }
            selected[field] = Self.suggestedChange(value, for: field, song: original)
            candidateFields.insert(field)
        }
    }

    func matchingCandidateID() -> String? {
        func matches(_ item: ScrapeReviewCandidateItem) -> Bool {
            var selectedValue = false
            for (field, value) in item.optionIDs where requested.contains(field) {
                if field == .cover, original.isCueTrack, selected[.cover] == nil { continue }
                let expected = Self.suggestedChange(value, for: field, song: original)
                guard selected[field] == expected else { return false }
                if expected != nil { selectedValue = true }
            }
            return selectedValue || item.id == activeCandidateID
        }
        if let id = activeCandidateID, let item = candidateItem(id: id), matches(item) { return id }
        return catalog.candidateOrder.first { id in
            guard let item = candidateItem(id: id) else { return false }
            return matches(item)
        }
    }

    func defaultOption(for field: ScrapeField, preferringCandidate id: String?) -> ScrapeReviewOption? {
        let available = choices(for: field)
        if let manual = manualOption(for: field), available.contains(where: { $0.id == manual.id }) {
            return manual
        }
        if let id, let optionID = candidateItem(id: id)?.optionIDs[field],
           let match = available.first(where: { $0.id == optionID }) { return match }
        return available.first
    }

    /// 这次结果页要不要这个字段（勾了这部分、CUE 分轨没被拦下）。
    func requests(_ field: ScrapeField) -> Bool { requested.contains(field) }

    /// 并进补拉回来的选项：只加不删，推荐项和用户已经选中的都不变。不是这次搜索的结果（换过搜索词）不并。
    mutating func merge(_ more: ScrapeReviewCatalog, from session: ScrapeReviewSession) {
        guard catalog.session?.id == session.id else { return }
        catalog.merge(more)
        recomputeFields()
        if let id = activeCandidateID, let item = more.candidates[id] {
            applyAvailableFields(id, limitingTo: Set(item.optionIDs.keys))
        }
    }

    /// 选中了、但只拿到搜索行字段的候选，还没补拉过详情。
    var selectedCandidatesWithoutDetail: [ScrapeReviewCandidate] {
        var seen: Set<String> = []
        var pending: [ScrapeReviewCandidate] = []
        if let id = activeCandidateID, let item = candidateItem(id: id), !item.candidate.hasDetail {
            pending.append(item.candidate)
            seen.insert(id)
        }
        for field in ScrapeField.reviewOrder {
            if let id = activeCandidateID, !manualOverrides.contains(field),
               let value = catalog.candidates[id]?.optionIDs[field], value == selected[field] { continue }
            guard let origin = choice(for: field)?.candidate, !origin.hasDetail,
                  catalog.candidates[origin.id]?.candidate.hasDetail != true, seen.insert(origin.id).inserted else { continue }
            pending.append(origin)
        }
        return pending
    }

    /// 按所选的信息找歌词用的歌名、歌手、专辑：选了别的候选的值就用它，没选就是这首歌现在的。
    var lyricsLookup: (title: String, artist: String?, album: String?) {
        func text(_ field: ScrapeField) -> String? {
            if case .text(let value) = choice(for: field)?.value { return value }
            return field.text(in: original.scrapeFields)
        }
        return (text(.title) ?? original.title, text(.artist), text(.album))
    }

    func proposedTags(on current: Song) -> ScrapedMetadataMergePolicy.Fields {
        var tags = current.scrapeFields
        for field in ScrapeField.tags {
            if case .text(let value) = choice(for: field)?.value { field.apply(value, to: &tags) }
        }
        return tags
    }

    var lyrics: [LyricLine]? {
        guard case .lyrics(let choice) = choice(for: .lyrics)?.value else { return nil }
        return choice.lines
    }

    var cover: ScrapeReviewCover? {
        guard case .cover(let cover) = choice(for: .cover)?.value else { return nil }
        return cover
    }
}

extension ScraperSettings {
    /// CUE 分轨共用整张专辑的这几项，结果页不让单首改。
    static let cueAlbumIdentityFields: Set<ScrapeField> = [.artist, .album, .albumArtist, .track, .disc]

    /// 单曲刮削结果页搜哪些字段、能选哪些字段：这次勾的几部分全都算。刮削规则里的「跳过」
    /// 只管批量刮削、后台自动补全和结果页的预选，用户点开这首歌来换东西时照样能挑。
    func reviewFields(for song: Song, parts: ScrapeParts) -> ScrapeFieldRequest {
        var request = ScrapeFieldRequest()
        request.fields = Set(ScrapeField.allCases.filter { parts.contains($0.part) })
        if song.isCueTrack {
            request.fields.subtract(Self.cueAlbumIdentityFields)
        }
        request.overwrites = request.fields
        return request
    }

    /// 结果页默认勾选哪些字段。用户是专门打开这首歌来换东西的：有变化的标签、找到的封面和歌词都勾上
    /// (CUE 分轨的封面和专辑身份除外)。「仅补全缺失字段」和覆盖 / 补缺规则只管批量和后台；
    /// 规则里设成「跳过」的字段不预选，但仍列出来可以手动选。
    func reviewDefaults(for song: Song, parts: ScrapeParts) -> ScrapeFieldRequest {
        var request = fieldRules.request(parts: parts, overwriteByDefault: true)
        if song.isCueTrack {
            request.fields.subtract(Self.cueAlbumIdentityFields)
            request.overwrites.subtract(Self.cueAlbumIdentityFields)
        }
        return request
    }
}
