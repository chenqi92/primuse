import Foundation

// MARK: - Song traits

/// What the listening features — intents, album picks and queue continuation —
/// read from a song. `Song` conforms (SongListeningTraits.swift); tests use
/// light stand-ins. Everything built on it is generic, so a whole-library pass
/// walks the library's own array off the main actor without copying songs.
public protocol ListeningSongTraits {
    var id: String { get }
    var albumID: String? { get }
    var albumTitle: String? { get }
    var artistName: String? { get }
    var albumArtistName: String? { get }
    var genre: String? { get }
    var year: Int? { get }
    var duration: TimeInterval { get }
    var dateAdded: Date { get }
    var trackNumber: Int? { get }
    var discNumber: Int? { get }
    var cueSheetPath: String? { get }
    var coverArtFileName: String? { get }
    var isPlayable: Bool { get }
    /// Where the file lives: the source and its path inside it. Folder intents
    /// match on these; stand-ins that do not care keep the empty defaults.
    var sourceID: String { get }
    var filePath: String { get }
    var listeningQuality: ListeningAudioQuality { get }
}

public extension ListeningSongTraits {
    var sourceID: String { "" }
    var filePath: String { "" }
    var listeningQuality: ListeningAudioQuality { .lossy }
}

/// How a file sounds on paper: lossy, lossless, or hi-res (24-bit or
/// 88.2 kHz and above, or DSD) — the quality badge's grading in three steps.
public enum ListeningAudioQuality: Int, Codable, Comparable, Sendable {
    case lossy = 0
    case lossless = 1
    case hiRes = 2

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }

    public static func classify(isLossless: Bool, isDSD: Bool, bitDepth: Int?, sampleRate: Int?) -> ListeningAudioQuality {
        if isDSD { return .hiRes }
        guard isLossless else { return .lossy }
        if let bitDepth, bitDepth >= 24 { return .hiRes }
        if let sampleRate, sampleRate >= 88_200 { return .hiRes }
        return .lossless
    }
}

/// A folder in one source, by its path inside the source (no leading or
/// trailing slash). It covers every song below it.
public struct ListeningFolderScope: Codable, Hashable, Sendable {
    public var sourceID: String
    public var path: String

    public init(sourceID: String, path: String) {
        self.sourceID = sourceID
        self.path = ListeningFolderScope.normalized(path)
    }

    public static func normalized(_ path: String) -> String {
        path.trimmingCharacters(in: CharacterSet(charactersIn: "/").union(.whitespaces))
    }

    /// Whether a song at `filePath` in `sourceID` sits below this folder.
    public func contains(sourceID songSourceID: String, filePath: String) -> Bool {
        guard songSourceID == sourceID, !path.isEmpty else { return false }
        let relative = filePath.hasPrefix("/") ? filePath.dropFirst() : Substring(filePath)
        guard relative.count > path.count, relative.hasPrefix(path) else { return false }
        return relative[relative.index(relative.startIndex, offsetBy: path.count)] == "/"
    }
}

/// Song artist identity for artist intents: the primary credited artist,
/// folded the way new-song discovery compares names.
public struct ListeningArtistKeyMemo {
    private var keys: [String: String] = [:]

    public init() {}

    public mutating func key(for song: some ListeningSongTraits) -> String {
        let name = [song.artistName, song.albumArtistName]
            .compactMap { $0 }
            .first { !$0.isEmpty } ?? ""
        guard !name.isEmpty else { return "" }
        if let cached = keys[name] { return cached }
        let key = SongDiscoveryMatching.artistKey(name)
        keys[name] = key
        return key
    }
}

/// Case-, width- and diacritic-insensitive comparison key shared by the
/// listening features (genre words, artist names, album titles).
public enum ListeningTextKey {
    public static func folded(_ text: String?) -> String {
        guard let text else { return "" }
        return text
            .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - Genre families

/// The broad families the listening features group genre tags into. A tag can
/// fall into more than one ("Pop Rock", "Electropop").
public enum ListeningGenreFamily: String, CaseIterable, Codable, Hashable, Sendable {
    case pop
    case rock
    case electronic
    case classical
    case jazz
    case soundtrack
    case folk
    case hipHop
    case easyListening

    /// Quiet, slow-leaning families: evening, bedtime and focus lean on these.
    public static let gentle: Set<ListeningGenreFamily> = [.classical, .jazz, .folk, .easyListening]
    /// Loud, driving families: workouts lean on these, bedtime avoids them.
    public static let energetic: Set<ListeningGenreFamily> = [.rock, .electronic, .hipHop]
}

/// Maps free-form genre tags ("J-Pop", "華語流行", "Hip-Hop/Rap", "Original
/// Soundtrack") onto `ListeningGenreFamily`. Latin words must match whole
/// ("ost" must not match "Post-Rock"); CJK terms match anywhere in the tag.
public enum ListeningGenreClassifier {
    struct Vocabulary {
        var words: Set<String> = []
        var prefixes: [String] = []
        var phrases: [[String]] = []
        var cjk: [String] = []
    }

    static func vocabulary(_ family: ListeningGenreFamily) -> Vocabulary {
        switch family {
        case .pop:
            return Vocabulary(
                words: ["pop", "kpop", "jpop", "cpop", "mandopop", "cantopop", "britpop", "synthpop", "electropop", "dancepop"],
                cjk: ListeningGenreTerms.pop
            )
        case .rock:
            return Vocabulary(
                words: ["rock", "punk", "metal", "grunge", "emo", "hardcore", "alternative", "indie", "shoegaze"],
                cjk: ListeningGenreTerms.rock
            )
        case .electronic:
            return Vocabulary(
                words: ["edm", "house", "techno", "trance", "dubstep", "dnb", "dance", "disco", "idm", "synthwave", "breakbeat", "garage"],
                prefixes: ["electro"],
                phrases: [["drum", "and", "bass"], ["drum", "n", "bass"], ["drum", "bass"]],
                cjk: ListeningGenreTerms.electronic
            )
        case .classical:
            return Vocabulary(
                words: ["classical", "baroque", "symphony", "symphonic", "orchestral", "orchestra", "opera", "concerto", "chamber", "choral"],
                cjk: ListeningGenreTerms.classical
            )
        case .jazz:
            return Vocabulary(
                words: ["jazz", "swing", "bossa", "bebop", "blues", "fusion"],
                cjk: ListeningGenreTerms.jazz
            )
        case .soundtrack:
            return Vocabulary(
                words: ["soundtrack", "soundtracks", "ost", "score", "anime", "game", "musical", "film", "movie"],
                phrases: [["video", "game"], ["original", "soundtrack"]],
                cjk: ListeningGenreTerms.soundtrack
            )
        case .folk:
            return Vocabulary(
                words: ["folk", "country", "americana", "acoustic", "songwriter", "bluegrass"],
                cjk: ListeningGenreTerms.folk
            )
        case .hipHop:
            return Vocabulary(
                words: ["rap", "hiphop", "trap", "grime", "drill"],
                phrases: [["hip", "hop"]],
                cjk: ListeningGenreTerms.hipHop
            )
        case .easyListening:
            return Vocabulary(
                words: ["ambient", "lounge", "chill", "chillout", "instrumental", "relax", "relaxing", "meditation", "piano", "newage", "lofi", "downtempo"],
                phrases: [["new", "age"], ["easy", "listening"], ["lo", "fi"]],
                cjk: ListeningGenreTerms.easyListening
            )
        }
    }

    private static let vocabularies: [(ListeningGenreFamily, Vocabulary)] =
        ListeningGenreFamily.allCases.map { ($0, vocabulary($0)) }

    public static func families(for genre: String?) -> Set<ListeningGenreFamily> {
        let folded = ListeningTextKey.folded(genre)
        guard !folded.isEmpty else { return [] }
        let words = folded
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map(String.init)
        var result = Set<ListeningGenreFamily>()
        for (family, vocabulary) in vocabularies {
            if words.contains(where: { word in
                vocabulary.words.contains(word)
                    || vocabulary.prefixes.contains(where: { word.hasPrefix($0) })
            }) || vocabulary.phrases.contains(where: { containsPhrase($0, in: words) })
                || vocabulary.cjk.contains(where: { folded.contains($0) }) {
                result.insert(family)
            }
        }
        return result
    }

    private static func containsPhrase(_ phrase: [String], in words: [String]) -> Bool {
        guard !phrase.isEmpty, words.count >= phrase.count else { return false }
        for start in 0...(words.count - phrase.count)
        where words[start..<(start + phrase.count)].elementsEqual(phrase) {
            return true
        }
        return false
    }

    /// A whole-library pass sees the same few hundred tags again and again;
    /// classify each distinct tag once.
    public struct Memo {
        private var masks: [String: UInt16] = [:]

        public init() {}

        public mutating func families(for genre: String?) -> Set<ListeningGenreFamily> {
            ListeningGenreFamily.families(inMask: mask(for: genre))
        }

        /// The families as a bit mask (`ListeningGenreFamily.bit`), the form
        /// whole-library passes compare.
        public mutating func mask(for genre: String?) -> UInt16 {
            guard let genre, !genre.isEmpty else { return 0 }
            if let cached = masks[genre] { return cached }
            let mask = ListeningGenreFamily.mask(of: ListeningGenreClassifier.families(for: genre))
            masks[genre] = mask
            return mask
        }
    }
}

public extension ListeningGenreFamily {
    /// This family's bit in a family mask.
    var bit: UInt16 { UInt16(1) << UInt16(Self.allCases.firstIndex(of: self) ?? 0) }

    static func mask<Families: Sequence>(of families: Families) -> UInt16 where Families.Element == ListeningGenreFamily {
        families.reduce(0) { $0 | $1.bit }
    }

    static func families(inMask mask: UInt16) -> Set<ListeningGenreFamily> {
        Set(allCases.filter { mask & $0.bit != 0 })
    }
}

// MARK: - Intent model

public enum ListeningDecade: Int, CaseIterable, Codable, Hashable, Sendable {
    case eighties = 1980
    case nineties = 1990
    case twoThousands = 2000
    case twentyTens = 2010

    public var years: ClosedRange<Int> { rawValue...(rawValue + 9) }
}

/// Listening habits that are not about what a song is but about when it was
/// heard or added.
public enum ListeningHabit: String, Codable, Hashable, Sendable {
    /// "Pick up where I left off": the music session the player remembers.
    case resume
    /// "Anything": the whole music library, shuffled.
    case anything
    /// Songs not heard for a long while (or never, once there is a history).
    case longUnplayed
    /// Songs added recently.
    case newlyAdded
}

/// Which songs an intent plays. Every constraint that is set must hold.
public struct ListeningIntentRule: Codable, Hashable, Sendable {
    /// The song's genre falls into at least one of these. Empty: any genre.
    public var genreFamilies: Set<ListeningGenreFamily>
    /// The song's genre falls into none of these.
    public var excludedGenreFamilies: Set<ListeningGenreFamily>
    public var years: ClosedRange<Int>?
    /// Seconds.
    public var duration: ClosedRange<Double>?
    public var addedWithinDays: Int?
    /// Never played, or last played at least this many days ago.
    public var notPlayedForDays: Int?
    /// Below one of these folders.
    public var folders: [ListeningFolderScope]?
    /// By one of these artists (`ListeningArtistKeyMemo` keys).
    public var artistKeys: [String]?
    /// On one of these albums, in this order for album-sequence queues.
    public var albumIDs: [String]?
    // crash-pattern: allow song-id-collection-property 单个听歌意图规则指定的曲目列表(如最近常听上限 ListeningProfile.rotationLimit = 300 首)
    public var songIDs: [String]?
    /// At least this quality.
    public var minimumQuality: ListeningAudioQuality?

    public init(
        genreFamilies: Set<ListeningGenreFamily> = [],
        excludedGenreFamilies: Set<ListeningGenreFamily> = [],
        years: ClosedRange<Int>? = nil,
        duration: ClosedRange<Double>? = nil,
        addedWithinDays: Int? = nil,
        notPlayedForDays: Int? = nil,
        folders: [ListeningFolderScope]? = nil,
        artistKeys: [String]? = nil,
        albumIDs: [String]? = nil,
        songIDs: [String]? = nil,
        minimumQuality: ListeningAudioQuality? = nil
    ) {
        self.genreFamilies = genreFamilies
        self.excludedGenreFamilies = excludedGenreFamilies
        self.years = years
        self.duration = duration
        self.addedWithinDays = addedWithinDays
        self.notPlayedForDays = notPlayedForDays
        self.folders = folders
        self.artistKeys = artistKeys
        self.albumIDs = albumIDs
        self.songIDs = songIDs
        self.minimumQuality = minimumQuality
    }

    /// Needs a play history to mean anything.
    public var dependsOnHistory: Bool { notPlayedForDays != nil }
}

/// How an intent starts playing.
public struct ListeningIntentPlayback: Codable, Hashable, Sendable {
    /// Songs in the first queue.
    public var songLimit: Int
    public var shuffles: Bool
    /// Keep going with similar songs once the queue runs out (#166 policy).
    public var continuesWithSimilarSongs: Bool
    /// A sleep timer the intent sets as it starts (TV "night listening").
    public var sleepTimerMinutes: Int?
    /// Dim into the resting overlay once playing (TV "night listening").
    public var startsResting: Bool
    /// Play whole albums in the rule's album order instead of a random pick.
    public var playsAlbumsInSequence: Bool?

    public init(
        songLimit: Int = 50,
        shuffles: Bool = true,
        continuesWithSimilarSongs: Bool = true,
        sleepTimerMinutes: Int? = nil,
        startsResting: Bool = false,
        playsAlbumsInSequence: Bool? = nil
    ) {
        self.songLimit = songLimit
        self.shuffles = shuffles
        self.continuesWithSimilarSongs = continuesWithSimilarSongs
        self.sleepTimerMinutes = sleepTimerMinutes
        self.startsResting = startsResting
        self.playsAlbumsInSequence = playsAlbumsInSequence
    }

    public static let standard = ListeningIntentPlayback()
}

/// "What do you feel like listening to": a name, an icon, a rule for picking
/// songs and how to play them. Built-ins light up when the library has enough
/// songs for them; a smart playlist can be pinned as one; other surfaces (the
/// Apple TV scenes) compose their own from the same rule vocabulary.
public struct ListeningIntent: Codable, Hashable, Identifiable, Sendable {
    public enum Category: String, Codable, Hashable, Sendable {
        case genre, era, mood, habit, smartPlaylist, scene
        /// Worked out from this listener's own library and listening.
        case personal
    }

    public enum Source: Codable, Hashable, Sendable {
        case builtIn(BuiltInListeningIntent)
        /// The songs are whatever the smart playlist matches (resolved by the
        /// app's smart playlist engine), so `rule` is nil.
        case smartPlaylist(id: String)
        /// A composite defined by a surface, e.g. a TV home scene.
        case scene(id: String)
        /// Built from the listener's folders, artists, albums and habits,
        /// on the device or by an AI service.
        case personal(id: String)
    }

    public var id: String
    public var source: Source
    public var category: Category
    public var symbolName: String
    /// Localization key of the title. Nil for a pinned smart playlist, whose
    /// title is the playlist's name.
    public var titleKey: String?
    public var rule: ListeningIntentRule?
    public var habit: ListeningHabit?
    public var playback: ListeningIntentPlayback
    /// A title that is a name, not copy: a folder, an artist, or what an AI
    /// service called it. Wins over `titleKey`.
    public var customTitle: String?
    /// Fills the `%@` in `titleKey` ("Like *album*").
    public var titleArgument: String?
    /// Named and chosen by an AI service.
    public var isAICurated: Bool?

    public init(
        id: String,
        source: Source,
        category: Category,
        symbolName: String,
        titleKey: String?,
        rule: ListeningIntentRule?,
        habit: ListeningHabit? = nil,
        playback: ListeningIntentPlayback = .standard,
        customTitle: String? = nil,
        titleArgument: String? = nil,
        isAICurated: Bool? = nil
    ) {
        self.id = id
        self.source = source
        self.category = category
        self.symbolName = symbolName
        self.titleKey = titleKey
        self.rule = rule
        self.habit = habit
        self.playback = playback
        self.customTitle = customTitle
        self.titleArgument = titleArgument
        self.isAICurated = isAICurated
    }

    public static func builtIn(_ intent: BuiltInListeningIntent) -> ListeningIntent {
        intent.intent
    }

    public static func pinnedSmartPlaylist(id playlistID: String, symbolName: String = "music.note.list") -> ListeningIntent {
        ListeningIntent(
            id: "smart:" + playlistID,
            source: .smartPlaylist(id: playlistID),
            category: .smartPlaylist,
            symbolName: symbolName,
            titleKey: nil,
            rule: nil
        )
    }

    public static func scene(
        id sceneID: String,
        symbolName: String,
        titleKey: String,
        rule: ListeningIntentRule,
        playback: ListeningIntentPlayback = .standard
    ) -> ListeningIntent {
        ListeningIntent(
            id: "scene:" + sceneID,
            source: .scene(id: sceneID),
            category: .scene,
            symbolName: symbolName,
            titleKey: titleKey,
            rule: rule,
            playback: playback
        )
    }

    /// All built-ins in catalog order.
    public static let builtIns: [ListeningIntent] = BuiltInListeningIntent.allCases.map(\.intent)
}

public enum BuiltInListeningIntent: String, CaseIterable, Codable, Hashable, Sendable {
    // Genres
    case pop, rock, electronic, classical, jazz, soundtrack, folk, hipHop, easyListening
    // Eras
    case eighties, nineties, twoThousands, twentyTens
    // Moods: no tempo or energy data, so genre + length heuristics.
    case calm, focus, workout, bedtime
    // Habits
    case resume, anything, longUnplayed, newlyAdded

    /// Localization key of the title, e.g. `listening_intent_pop`.
    public var titleKey: String { "listening_intent_" + rawValue }

    public var category: ListeningIntent.Category {
        switch self {
        case .pop, .rock, .electronic, .classical, .jazz, .soundtrack, .folk, .hipHop, .easyListening: .genre
        case .eighties, .nineties, .twoThousands, .twentyTens: .era
        case .calm, .focus, .workout, .bedtime: .mood
        case .resume, .anything, .longUnplayed, .newlyAdded: .habit
        }
    }

    public var symbolName: String {
        switch self {
        case .pop: "music.mic"
        case .rock: "guitars"
        case .electronic: "waveform"
        case .classical: "music.quarternote.3"
        case .jazz: "music.note"
        case .soundtrack: "film"
        case .folk: "leaf"
        case .hipHop: "beats.headphones"
        case .easyListening: "cloud"
        case .eighties, .nineties, .twoThousands, .twentyTens: "calendar"
        case .calm: "moon.stars"
        case .focus: "brain.head.profile"
        case .workout: "figure.run"
        case .bedtime: "bed.double"
        case .resume: "arrow.uturn.forward"
        case .anything: "shuffle"
        case .longUnplayed: "hourglass"
        case .newlyAdded: "sparkles"
        }
    }

    public var genreFamily: ListeningGenreFamily? {
        switch self {
        case .pop: .pop
        case .rock: .rock
        case .electronic: .electronic
        case .classical: .classical
        case .jazz: .jazz
        case .soundtrack: .soundtrack
        case .folk: .folk
        case .hipHop: .hipHop
        case .easyListening: .easyListening
        default: nil
        }
    }

    public var decade: ListeningDecade? {
        switch self {
        case .eighties: .eighties
        case .nineties: .nineties
        case .twoThousands: .twoThousands
        case .twentyTens: .twentyTens
        default: nil
        }
    }

    public var habit: ListeningHabit? {
        switch self {
        case .resume: .resume
        case .anything: .anything
        case .longUnplayed: .longUnplayed
        case .newlyAdded: .newlyAdded
        default: nil
        }
    }

    /// Nil for "resume", which plays the player's remembered music session.
    public var rule: ListeningIntentRule? {
        if let genreFamily { return ListeningIntentRule(genreFamilies: [genreFamily]) }
        if let decade { return ListeningIntentRule(years: decade.years) }
        switch self {
        case .calm:
            return ListeningIntentRule(
                genreFamilies: ListeningGenreFamily.gentle,
                excludedGenreFamilies: ListeningGenreFamily.energetic,
                duration: 120...900
            )
        case .focus:
            return ListeningIntentRule(
                genreFamilies: [.classical, .easyListening, .soundtrack, .jazz],
                excludedGenreFamilies: [.hipHop],
                duration: 150...1_200
            )
        case .workout:
            return ListeningIntentRule(
                genreFamilies: ListeningGenreFamily.energetic.union([.pop]),
                excludedGenreFamilies: [.classical, .easyListening],
                duration: 120...360
            )
        case .bedtime:
            return ListeningIntentRule(
                genreFamilies: [.classical, .easyListening, .jazz, .folk],
                excludedGenreFamilies: ListeningGenreFamily.energetic,
                duration: 120...900
            )
        case .anything:
            return ListeningIntentRule()
        case .longUnplayed:
            return ListeningIntentRule(notPlayedForDays: 90)
        case .newlyAdded:
            return ListeningIntentRule(addedWithinDays: 30)
        default:
            return nil
        }
    }

    public var playback: ListeningIntentPlayback {
        switch self {
        case .resume: ListeningIntentPlayback(shuffles: false)
        case .bedtime: ListeningIntentPlayback(songLimit: 30)
        default: .standard
        }
    }

    public var intent: ListeningIntent {
        ListeningIntent(
            id: "builtin:" + rawValue,
            source: .builtIn(self),
            category: category,
            symbolName: symbolName,
            titleKey: titleKey,
            rule: rule,
            habit: habit,
            playback: playback
        )
    }
}

// MARK: - History

/// Per-song play history the rules read: last play and play count, and how
/// often each song was played lately (what "you listen to" means for ranking
/// and personal intents).
public struct ListeningHistoryIndex: Sendable {
    /// "Lately": the window behaviour-based ranking looks at.
    public static let recentWindowDays = 60

    public let now: Date
    public private(set) var lastPlayedAt: [String: Date] = [:]
    public private(set) var playCounts: [String: Int] = [:]
    public private(set) var recentPlayCounts: [String: Int] = [:]
    public let totalPlays: Int
    public let recentPlays: Int

    public init(events: [HomeListeningEvent], now: Date) {
        self.now = now
        let recentSince = now.addingTimeInterval(-Double(Self.recentWindowDays) * 86_400)
        var total = 0
        var recent = 0
        for event in events where event.playedAt.timeIntervalSinceReferenceDate <= now.timeIntervalSinceReferenceDate {
            total += 1
            playCounts[event.songID, default: 0] += 1
            if event.playedAt.timeIntervalSinceReferenceDate >= recentSince.timeIntervalSinceReferenceDate {
                recent += 1
                recentPlayCounts[event.songID, default: 0] += 1
            }
            if let last = lastPlayedAt[event.songID], last.timeIntervalSinceReferenceDate >= event.playedAt.timeIntervalSinceReferenceDate { continue }
            lastPlayedAt[event.songID] = event.playedAt
        }
        totalPlays = total
        recentPlays = recent
    }

    public static func empty(now: Date) -> ListeningHistoryIndex {
        ListeningHistoryIndex(events: [], now: now)
    }
}

// MARK: - Matching, lighting, queues

/// How many songs each intent has in this library, and how much it is what
/// this listener actually plays, computed in one pass.
public struct ListeningIntentAvailability: Equatable, Sendable {
    public var songCounts: [String: Int]
    /// Ranking weight: the intent's share of recent plays blended with its
    /// share of the library (only the library share before there is enough
    /// history), plus a nudge for personal intents.
    public var scores: [String: Double]
    /// The library generation (`musicSongsRevision`) the counts belong to.
    public var libraryGeneration: UInt64
    public var computedAt: Date
    /// For each intent, songs from up to `ListeningIntentEngine.coverSampleLimit` different albums.
    // crash-pattern: allow song-id-collection-property 每个听歌意图卡片的封面抽样曲目,每卡至多 ListeningIntentEngine.coverSampleLimit(3 首)
    public var coverSongIDs: [String: [String]]

    public init(
        songCounts: [String: Int],
        scores: [String: Double] = [:],
        libraryGeneration: UInt64,
        computedAt: Date,
        coverSongIDs: [String: [String]] = [:]
    ) {
        self.songCounts = songCounts
        self.scores = scores
        self.libraryGeneration = libraryGeneration
        self.computedAt = computedAt
        self.coverSongIDs = coverSongIDs
    }

    public func songCount(for intent: ListeningIntent) -> Int {
        songCounts[intent.id] ?? 0
    }

    public func coverSongIDs(for intent: ListeningIntent) -> [String] {
        coverSongIDs[intent.id] ?? []
    }

    public func score(for intent: ListeningIntent) -> Double {
        scores[intent.id] ?? 0
    }

    /// Lit when there are enough songs for a proper queue. "Resume" is lit by
    /// the caller (it depends on the player's memory, not the library).
    public func isLit(_ intent: ListeningIntent) -> Bool {
        if intent.habit == .resume { return false }
        return songCount(for: intent) >= ListeningIntentEngine.minimumSongCount
    }

    /// Lit intents, the ones this listener plays most first (by library size
    /// before there is a history), then most songs, ties in catalog order.
    public func litIntents(_ intents: [ListeningIntent], limit: Int = .max) -> [ListeningIntent] {
        let lit = intents.enumerated().filter { isLit($0.element) }
        return lit.sorted { lhs, rhs in
            let leftScore = score(for: lhs.element)
            let rightScore = score(for: rhs.element)
            if abs(leftScore - rightScore) > 1e-9 { return leftScore > rightScore }
            let left = songCount(for: lhs.element)
            let right = songCount(for: rhs.element)
            if left != right { return left > right }
            return lhs.offset < rhs.offset
        }
        .prefix(max(0, limit))
        .map(\.element)
    }
}

public enum ListeningIntentEngine {
    /// Fewer matching songs than this and an intent stays dark.
    public static let minimumSongCount = 12
    /// "Long unplayed" needs this many plays on record before "not played"
    /// means anything.
    public static let minimumHistoryForUnplayed = 30
    /// Recent plays needed before ranking follows listening rather than the
    /// library's make-up.
    public static let minimumRecentPlaysForRanking = 15
    /// How much listening outweighs the library's make-up in the ranking.
    public static let playShareWeight = 0.65
    /// Personal intents are why the shelf adapts; given equal pull they lead.
    public static let personalBonus = 0.12
    /// Lighting is recomputed at most this often while the library churns
    /// (the same cadence as other whole-library derivations).
    public static let refreshInterval: TimeInterval = 300

    /// 按曲库规模放慢的节奏。几十万首的曲库整库算一遍要好几秒到二十几秒，补读标签、扫描时
    /// 曲库一直在变，每五分钟算一遍会让设备一直发热；换源、跨天、听了一阵仍按原规则立即重算。
    public static func refreshInterval(songCount: Int) -> TimeInterval {
        switch songCount {
        case ..<50_000: refreshInterval
        case ..<150_000: 15 * 60
        default: 30 * 60
        }
    }

    /// Recompute when the library moved on and the last pass is old enough,
    /// or when there has never been one.
    public static func shouldRefresh(
        last: ListeningIntentAvailability?,
        libraryGeneration: UInt64,
        now: Date,
        interval: TimeInterval = refreshInterval
    ) -> Bool {
        guard let last else { return true }
        guard last.libraryGeneration != libraryGeneration else { return false }
        return now.timeIntervalSince(last.computedAt) >= interval
    }

    public static func matches<Song: ListeningSongTraits>(
        _ song: Song,
        rule: ListeningIntentRule,
        families: Set<ListeningGenreFamily>,
        history: ListeningHistoryIndex
    ) -> Bool {
        let compiled = CompiledRule(rule, now: history.now)
        var artistMemo = ListeningArtistKeyMemo()
        return compiled.matches(
            song,
            mask: ListeningGenreFamily.mask(of: families),
            artistKey: compiled.needsArtistKey ? artistMemo.key(for: song) : nil,
            history: history
        )
    }

    /// A rule with its sets turned into masks and its day counts into dates,
    /// so checking it against a song does no allocation.
    struct CompiledRule {
        let include: UInt16
        let exclude: UInt16
        let years: ClosedRange<Int>?
        let duration: ClosedRange<Double>?
        let addedAfter: Date?
        let notPlayedSince: Date?
        let folders: [ListeningFolderScope]?
        let artistKeys: Set<String>?
        let albumIDs: Set<String>?
        // crash-pattern: allow song-id-collection-property 编译后的单条意图曲目过滤集合(同 ListeningIntentRule.songIDs,上限 300 首)
        let songIDs: Set<String>?
        let minimumQuality: ListeningAudioQuality?

        var needsArtistKey: Bool { artistKeys != nil }

        init(_ rule: ListeningIntentRule, now: Date) {
            include = ListeningGenreFamily.mask(of: rule.genreFamilies)
            exclude = ListeningGenreFamily.mask(of: rule.excludedGenreFamilies)
            years = rule.years
            duration = rule.duration
            addedAfter = rule.addedWithinDays.map { now.addingTimeInterval(-Double($0) * 86_400) }
            notPlayedSince = rule.notPlayedForDays.map { now.addingTimeInterval(-Double($0) * 86_400) }
            folders = rule.folders.flatMap { $0.isEmpty ? nil : $0 }
            artistKeys = rule.artistKeys.flatMap { $0.isEmpty ? nil : Set($0) }
            albumIDs = rule.albumIDs.flatMap { $0.isEmpty ? nil : Set($0) }
            songIDs = rule.songIDs.flatMap { $0.isEmpty ? nil : Set($0) }
            minimumQuality = rule.minimumQuality
        }

        func matches<Song: ListeningSongTraits>(
            _ song: Song,
            mask: UInt16,
            artistKey: String?,
            history: ListeningHistoryIndex
        ) -> Bool {
            if include != 0, mask & include == 0 { return false }
            if exclude != 0, mask & exclude != 0 { return false }
            if let songIDs, !songIDs.contains(song.id) { return false }
            if let albumIDs {
                guard let albumID = song.albumID, albumIDs.contains(albumID) else { return false }
            }
            if let years {
                guard let year = song.year, years.contains(year) else { return false }
            }
            if let duration {
                let length = song.duration
                guard length > 0, duration.contains(length) else { return false }
            }
            if let addedAfter, song.dateAdded < addedAfter { return false }
            if let notPlayedSince {
                guard history.totalPlays >= minimumHistoryForUnplayed else { return false }
                if let last = history.lastPlayedAt[song.id], last > notPlayedSince { return false }
            }
            if let minimumQuality, song.listeningQuality < minimumQuality { return false }
            if let artistKeys {
                guard let artistKey, !artistKey.isEmpty, artistKeys.contains(artistKey) else { return false }
            }
            if let folders {
                let sourceID = song.sourceID
                let path = song.filePath
                guard folders.contains(where: { $0.contains(sourceID: sourceID, filePath: path) }) else { return false }
            }
            return song.isPlayable
        }
    }

    /// Counts every rule-based intent in one pass over the library and
    /// weighs each by how much of the recent listening it covers. Nil when
    /// cancelled. Intents without a rule (resume, smart playlists) get no count.
    public static func availability<Songs: Collection>(
        songs: Songs,
        intents: [ListeningIntent],
        history: ListeningHistoryIndex,
        libraryGeneration: UInt64,
        isCancelled: () -> Bool = { false }
    ) -> ListeningIntentAvailability? where Songs.Element: ListeningSongTraits {
        var tally = AvailabilityTally(intents: intents, history: history)
        var position = 0
        for song in songs {
            if position.isMultiple(of: 1_024), isCancelled() { return nil }
            position += 1
            tally.add(song)
        }
        return tally.finish(libraryGeneration: libraryGeneration)
    }

    /// `availability` one song at a time, for a source that cannot hand over
    /// the whole library at once (the library catalog streams it). Feeding the
    /// same songs in the same order gives the same answer.
    struct AvailabilityTally {
        private let ruled: [(id: String, rule: CompiledRule, isPersonal: Bool)]
        private let needsArtistKey: Bool
        private let countsPlays: Bool
        private let history: ListeningHistoryIndex
        private let coverDay: UInt64
        private var tallies: [Int]
        private var playTallies: [Int]
        private var covers: [[CoverSample]]
        private var memo = ListeningGenreClassifier.Memo()
        private var artistMemo = ListeningArtistKeyMemo()
        private var playable = 0

        init(intents: [ListeningIntent], history: ListeningHistoryIndex) {
            ruled = intents.compactMap { intent in
                intent.rule.map { CompiledRule($0, now: history.now) }
                    .map { (id: intent.id, rule: $0, isPersonal: intent.category == .personal) }
            }
            needsArtistKey = ruled.contains { $0.rule.needsArtistKey }
            countsPlays = history.recentPlays > 0
            self.history = history
            coverDay = UInt64(max(0, history.now.timeIntervalSince1970 / 86_400))
            tallies = Array(repeating: 0, count: ruled.count)
            playTallies = Array(repeating: 0, count: ruled.count)
            covers = Array(repeating: [CoverSample](), count: ruled.count)
        }

        mutating func add<Song: ListeningSongTraits>(_ song: Song) {
            if song.isPlayable { playable += 1 }
            let mask = memo.mask(for: song.genre)
            let artistKey = needsArtistKey ? artistMemo.key(for: song) : nil
            let plays = countsPlays ? history.recentPlayCounts[song.id] ?? 0 : 0
            var cover: CoverSample??
            for slot in ruled.indices
            where ruled[slot].rule.matches(song, mask: mask, artistKey: artistKey, history: history) {
                tallies[slot] += 1
                playTallies[slot] += plays
                if cover == nil { cover = CoverSample(song, day: coverDay) }
                if let sample = cover ?? nil { sample.offer(to: &covers[slot]) }
            }
        }

        func finish(libraryGeneration: UInt64) -> ListeningIntentAvailability {
            let ranksByListening = history.recentPlays >= minimumRecentPlaysForRanking
            var counts: [String: Int] = [:]
            var scores: [String: Double] = [:]
            var coverSongIDs: [String: [String]] = [:]
            for slot in ruled.indices where tallies[slot] > 0 {
                let id = ruled[slot].id
                counts[id, default: 0] += tallies[slot]
                if coverSongIDs[id] == nil, !covers[slot].isEmpty {
                    coverSongIDs[id] = covers[slot].sorted { $0.rank < $1.rank }.map(\.songID)
                }
                let libraryShare = playable > 0 ? Double(tallies[slot]) / Double(playable) : 0
                var score = libraryShare
                if ranksByListening {
                    let playShare = Double(playTallies[slot]) / Double(history.recentPlays)
                    score = playShareWeight * min(1, playShare) + (1 - playShareWeight) * libraryShare
                }
                if ruled[slot].isPersonal { score += personalBonus }
                scores[id] = max(scores[id] ?? 0, score)
            }
            return ListeningIntentAvailability(
                songCounts: counts,
                scores: scores,
                libraryGeneration: libraryGeneration,
                computedAt: history.now,
                coverSongIDs: coverSongIDs
            )
        }
    }

    /// Covers on an intent card come from this many different albums.
    public static let coverSampleLimit = 3

    /// One song offered for an intent card's covers. Albums are ranked by a
    /// hash of the album and the day, so each card keeps the same covers all
    /// day and shows others tomorrow, whatever order the library is in.
    private struct CoverSample {
        let rank: UInt64
        let album: String
        let songID: String

        /// Nil for a song without a known cover.
        init?<Song: ListeningSongTraits>(_ song: Song, day: UInt64) {
            guard song.isPlayable, let cover = song.coverArtFileName, !cover.isEmpty else { return nil }
            let album = song.albumID ?? song.albumTitle ?? song.id
            var hash: UInt64 = 0xcbf2_9ce4_8422_2325 ^ day &* 0x9e37_79b9_7f4a_7c15
            for byte in album.utf8 {
                hash = (hash ^ UInt64(byte)) &* 0x0000_0100_0000_01b3
            }
            rank = hash
            self.album = album
            songID = song.id
        }

        /// Keeps the lowest-ranked albums, one song each.
        func offer(to samples: inout [CoverSample]) {
            guard !samples.contains(where: { $0.album == album }) else { return }
            if samples.count < ListeningIntentEngine.coverSampleLimit {
                samples.append(self)
            } else if let worst = samples.indices.max(by: { samples[$0].rank < samples[$1].rank }),
                      rank < samples[worst].rank {
                samples[worst] = self
            }
        }
    }

    /// The first queue for a rule-based intent: up to `playback.songLimit`
    /// matching songs, a random sample stable for a given `seed`. Habits that
    /// are about time ("long unplayed") prefer the longest-unheard songs;
    /// album intents play their albums whole, in order.
    public static func queueSongIDs<Songs: Collection>(
        for intent: ListeningIntent,
        songs: Songs,
        history: ListeningHistoryIndex,
        seed: UInt64,
        isCancelled: () -> Bool = { false }
    ) -> [String] where Songs.Element: ListeningSongTraits {
        guard var sampler = QueueSampler(for: intent, history: history, seed: seed) else { return [] }
        var position = 0
        for song in songs {
            if position.isMultiple(of: 1_024), isCancelled() { return [] }
            position += 1
            sampler.add(song)
        }
        return sampler.finish()
    }

    /// `queueSongIDs` one song at a time (see `AvailabilityTally`). Nil when
    /// the intent picks nothing (no rule, no room in the queue).
    struct QueueSampler {
        private let intent: ListeningIntent
        private let rule: CompiledRule
        private let history: ListeningHistoryIndex
        private let limit: Int
        /// Whole albums in the rule's order: album rank by ID.
        private let albumRank: [String: Int]?
        private var generator: ListeningSeededGenerator
        private var memo = ListeningGenreClassifier.Memo()
        private var artistMemo = ListeningArtistKeyMemo()
        // Reservoir sampling keeps memory at `limit` whatever the library size.
        private var sample: [(id: String, key: Double)] = []
        private var picked: [(id: String, album: Int, disc: Int, track: Int, position: Int)] = []
        private var position = 0

        init?(for intent: ListeningIntent, history: ListeningHistoryIndex, seed: UInt64) {
            guard let rule = intent.rule.map({ CompiledRule($0, now: history.now) }) else { return nil }
            limit = max(0, intent.playback.songLimit)
            guard limit > 0 else { return nil }
            self.intent = intent
            self.rule = rule
            self.history = history
            generator = ListeningSeededGenerator(seed: seed)
            if intent.playback.playsAlbumsInSequence == true, let albumOrder = intent.rule?.albumIDs, !albumOrder.isEmpty {
                var rank: [String: Int] = [:]
                for (index, albumID) in albumOrder.enumerated() where rank[albumID] == nil { rank[albumID] = index }
                albumRank = rank
            } else {
                albumRank = nil
                sample.reserveCapacity(limit)
            }
        }

        mutating func add<Song: ListeningSongTraits>(_ song: Song) {
            position += 1
            if let albumRank {
                // Whole albums in the rule's order, each by disc and track.
                guard let albumID = song.albumID, let rank = albumRank[albumID] else { return }
                let artistKey = rule.needsArtistKey ? artistMemo.key(for: song) : nil
                guard rule.matches(song, mask: memo.mask(for: song.genre), artistKey: artistKey, history: history) else { return }
                picked.append((song.id, rank, song.discNumber ?? 1, song.trackNumber ?? Int.max, position))
                return
            }
            let artistKey = rule.needsArtistKey ? artistMemo.key(for: song) : nil
            guard rule.matches(song, mask: memo.mask(for: song.genre), artistKey: artistKey, history: history) else { return }
            var key = Double(generator.next() >> 11) / Double(1 << 53)
            if intent.habit == .longUnplayed {
                // Never played first, then the longest ago; randomness only
                // breaks ties within a day.
                let age = history.lastPlayedAt[song.id].map { history.now.timeIntervalSince($0) / 86_400 } ?? 100_000
                key = age + key
            }
            if sample.count < limit {
                sample.append((song.id, key))
            } else if let minimum = sample.indices.min(by: { sample[$0].key < sample[$1].key }),
                      key > sample[minimum].key {
                sample[minimum] = (song.id, key)
            }
        }

        mutating func finish() -> [String] {
            if albumRank != nil {
                picked.sort {
                    ($0.album, $0.disc, $0.track, $0.position) < ($1.album, $1.disc, $1.track, $1.position)
                }
                return picked.prefix(limit).map(\.id)
            }
            sample.sort { $0.key > $1.key }
            var ids = sample.map(\.id)
            if intent.playback.shuffles, intent.habit != .longUnplayed {
                ids.shuffle(using: &generator)
            }
            return ids
        }
    }
}

/// Small deterministic generator (SplitMix64) for "stable within a day"
/// choices. Not for anything security related.
public struct ListeningSeededGenerator: RandomNumberGenerator, Sendable {
    private var state: UInt64

    public init(seed: UInt64) {
        state = seed
    }

    public mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    /// A stable 64-bit seed from text (FNV-1a), e.g. an album ID plus a day.
    public static func seed(_ text: String) -> UInt64 {
        var hash: UInt64 = 0xCBF2_9CE4_8422_2325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01B3
        }
        return hash
    }

    /// A value in 0..<1 that depends only on `text`.
    public static func unitNoise(_ text: String) -> Double {
        var generator = ListeningSeededGenerator(seed: seed(text))
        return Double(generator.next() >> 11) / Double(1 << 53)
    }
}

/// CJK genre words, matched anywhere in a folded genre tag. Data matched
/// against tags written by taggers and servers, never shown as UI copy.
enum ListeningGenreTerms {
    static let pop: [String] = ["流行", "国语", "國語", "粤语", "粵語", "华语", "華語", "港台", "ポップ", "歌谣", "歌謠"]
    static let rock: [String] = ["摇滚", "搖滾", "金属", "金屬", "朋克", "ロック"]
    static let electronic: [String] = ["电子", "電子", "舞曲", "エレクトロ", "テクノ"]
    static let classical: [String] = ["古典", "交响", "交響", "歌剧", "歌劇", "室内乐", "室內樂", "クラシック"]
    static let jazz: [String] = ["爵士", "蓝调", "藍調", "ジャズ", "ブルース"]
    static let soundtrack: [String] = ["原声", "原聲", "影视", "影視", "电影", "電影", "动漫", "動漫", "动画", "動畫", "游戏", "遊戲", "配乐", "配樂", "サウンドトラック", "アニメ"]
    static let folk: [String] = ["民谣", "民謠", "乡村", "鄉村", "民歌", "フォーク"]
    static let hipHop: [String] = ["说唱", "說唱", "嘻哈", "饶舌", "饒舌", "ヒップホップ"]
    static let easyListening: [String] = ["轻音乐", "輕音樂", "纯音乐", "純音樂", "新世纪", "新世紀", "器乐", "器樂", "钢琴", "鋼琴", "冥想", "放松", "放鬆", "ヒーリング"]
}
