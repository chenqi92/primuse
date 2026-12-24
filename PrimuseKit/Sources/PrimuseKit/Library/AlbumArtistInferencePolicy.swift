import Foundation

/// Chooses an album artist for tracks whose own tag is missing or is only the
/// per-track fallback, by looking at the tracks that sit next to them.
///
/// A folder of one album whose files lack an album-artist tag falls apart
/// into one "album" per track artist: the OST folder where most files say
/// "雾港电台" and a few name the individual composer becomes several
/// same-titled albums. The folder is the missing signal, and a source whose
/// paths carry real folders is judged folder by folder, majority included.
///
/// A source that addresses tracks by ID (fnOS Music, Subsonic, Audio Station,
/// a media server) synthesises one flat path for every track, so it has no
/// folder to judge by. It splits the same album all the same, whenever the
/// server answers the album artist for some of its tracks and not the rest.
/// Those sources are grouped by album title alone and only the unambiguous
/// verdict is taken: one explicit tag in the album, everyone else untagged.
/// A credit that is evidently a same-titled release of its own — a disc and
/// track number the album already has, or another year — is not taken in.
///
/// A track whose server already put it in an album (`serverAlbumID`, the
/// Subsonic family) has been grouped there. It is only ever regrouped inside
/// that server album; same-titled albums the server keeps apart stay apart
/// (#462).
///
/// Cloud drives that address files by item ID (Google Drive, OneDrive, 123…)
/// do have real folders, only not in the path. `AlbumArtistFolderIndex`
/// carries the parent each file was listed under, and a track whose parent is
/// not known yet has no directory: it takes the explicit-tag verdict only.
public enum AlbumArtistInferencePolicy {
    public struct Track: Sendable, Equatable {
        public let id: String
        public let sourceID: String
        /// Parent directory of the source-relative path (see `directory(ofPath:)`),
        /// or nil when the source's paths carry no folder and the track's
        /// folder is not known.
        public let directory: String?
        public let albumTitle: String?
        public let albumArtistName: String?
        public let trackArtistName: String?
        /// Only consulted before folding a co-credited track into the solo
        /// credit beside it (`creditContainmentTargets`): a different year or
        /// a track number already taken there means a different release.
        public let year: Int?
        public let discNumber: Int?
        public let trackNumber: Int?
        /// The server's own album for a track the server already grouped
        /// (`Song.serverCatalogAlbum`), nil for every other source.
        public let serverAlbumID: String?

        /// `taggedAlbumArtistName` is the album artist the track's own tags
        /// give, before the server album's credit was put in its place (#333);
        /// it is only read together with `serverAlbumID`.
        public init(
            id: String,
            sourceID: String,
            directory: String?,
            albumTitle: String?,
            albumArtistName: String?,
            trackArtistName: String?,
            year: Int? = nil,
            discNumber: Int? = nil,
            trackNumber: Int? = nil,
            serverAlbumID: String? = nil,
            taggedAlbumArtistName: String? = nil,
            trackTitle: String? = nil,
            releaseType: String? = nil
        ) {
            self.id = id
            self.sourceID = sourceID
            self.directory = directory
            self.albumTitle = albumTitle
            self.albumArtistName = albumArtistName
            self.trackArtistName = trackArtistName
            self.year = year
            self.discNumber = discNumber
            self.trackNumber = trackNumber
            let serverAlbumID = AlbumArtistInferencePolicy.trimmed(serverAlbumID)
            self.serverAlbumID = serverAlbumID
            let albumArtist = AlbumArtistInferencePolicy.trimmed(albumArtistName)
            let trackArtist = AlbumArtistInferencePolicy.trimmed(trackArtistName)
            let title = AlbumArtistInferencePolicy.trimmed(albumTitle)
            trimmedAlbumTitle = title
            scopeDirectory = directory.map(DiscFolderPolicy.albumScopeDirectory(ofFolder:))
            inferredDiscNumber = discNumber ?? directory.flatMap(DiscFolderPolicy.inferredDiscNumber(ofFolder:))
            effectiveArtist = albumArtist ?? trackArtist
            hasExplicitAlbumArtist = AlbumArtistInferencePolicy.isExplicit(albumArtist, beside: trackArtist)
            let tag = serverAlbumID == nil ? nil : AlbumArtistInferencePolicy.trimmed(taggedAlbumArtistName)
            explicitTaggedAlbumArtist = AlbumArtistInferencePolicy.isExplicit(tag, beside: trackArtist) ? tag : nil
            let hasCredit = serverAlbumID == nil ? hasExplicitAlbumArtist : explicitTaggedAlbumArtist != nil
            isTitleSingle = !hasCredit && trackArtist != nil
                && AlbumArtistInferencePolicy.matchesSingleTitle(trackTitle, albumTitle: title)
                && !AlbumReleaseClassification.indicatesCompilation(title: title, releaseType: releaseType)
        }

        /// The track as a library row hands it over. A row the user edited no
        /// longer follows the server (`ServerSongCatalogMergePolicy`): the
        /// album artist it carries now is its own tag.
        public init(song: Song, directory: String?) {
            let serverAlbum = song.serverCatalogAlbum
            self.init(
                id: song.id,
                sourceID: song.sourceID,
                directory: directory,
                albumTitle: song.albumTitle,
                albumArtistName: song.albumArtistName,
                trackArtistName: song.artistName,
                year: song.year,
                discNumber: song.discNumber,
                trackNumber: song.trackNumber,
                serverAlbumID: serverAlbum?.id,
                taggedAlbumArtistName: serverAlbum.flatMap {
                    song.userMetadataEditedAt == nil ? $0.taggedArtist : song.albumArtistName
                },
                trackTitle: song.title, releaseType: song.contentMetadata?.releaseType
            )
        }

        // Worked out once per track: a library-wide pass reads each of these
        // several times, and trimming allocates.
        let trimmedAlbumTitle: String?
        let scopeDirectory: String?
        let inferredDiscNumber: Int?
        let effectiveArtist: String?
        let isTitleSingle: Bool
        let hasExplicitAlbumArtist: Bool
        /// The tagged album artist of a track in a server album, when it names
        /// someone other than the track's own artist.
        let explicitTaggedAlbumArtist: String?
    }

    /// An album artist says something only when it is not the track artist
    /// standing in for a missing tag.
    static func isExplicit(_ albumArtist: String?, beside trackArtist: String?) -> Bool {
        guard let albumArtist else { return false }
        guard let trackArtist else { return true }
        return albumArtist != trackArtist && albumArtist.caseInsensitiveCompare(trackArtist) != .orderedSame
    }

    /// `ArtistIdentityPolicy.groupingKey` remembered per spelling for one
    /// library-wide pass; the same few thousand artist names repeat across
    /// hundreds of thousands of tracks, and each key builds a Locale and
    /// folds the string.
    struct GroupingKeys {
        private var keyBySpelling: [String: String] = [:]
        private var creditsBySpelling: [String: Set<String>] = [:]

        mutating func key(_ spelling: String) -> String {
            if let key = keyBySpelling[spelling] { return key }
            let key = ArtistIdentityPolicy.groupingKey(spelling)
            keyBySpelling[spelling] = key
            return key
        }

        /// The grouping keys of the artists one credit names, see `creditNames(in:)`.
        mutating func credits(_ spelling: String) -> Set<String> {
            if let credits = creditsBySpelling[spelling] { return credits }
            var credits: Set<String> = []
            for name in AlbumArtistInferencePolicy.creditNames(in: spelling) {
                credits.insert(key(name))
            }
            if credits.isEmpty { credits.insert(key(spelling)) }
            creditsBySpelling[spelling] = credits
            return credits
        }
    }

    private struct ScopeKey: Hashable {
        let sourceID: String
        let directory: String
        let albumTitle: String
    }

    /// 只有整组都像同名单曲才分开，合辑和原声带里的同名主打歌仍跟着其余曲目。
    private static func separateSingles(_ tracks: [Track], keys: inout GroupingKeys) -> Bool {
        guard tracks.count > 1, tracks.allSatisfy(\.isTitleSingle),
              let first = tracks.first?.trackArtistName else { return false }
        let artist = keys.key(first)
        return tracks.dropFirst().contains { keys.key($0.trackArtistName ?? "") != artist }
    }

    public static func directory(ofPath path: String) -> String {
        // The common shape — no trailing or doubled slash — is cut at the last
        // slash after one pass over the bytes; anything else keeps NSString's
        // own normalisation. (Foundation's substring search for "//" cost more
        // than the bridge it was meant to avoid.)
        let slash = UInt8(ascii: "/")
        var lastSlash = -1
        var length = 0
        var previousWasSlash = false
        for byte in path.utf8 {
            if byte == slash {
                if previousWasSlash { return (path as NSString).deletingLastPathComponent }
                previousWasSlash = true
                lastSlash = length
            } else {
                previousWasSlash = false
            }
            length += 1
        }
        guard length > 0, !previousWasSlash else { return (path as NSString).deletingLastPathComponent }
        guard lastSlash >= 0 else { return "" }
        if lastSlash == 0 { return "/" }
        return String(path[..<path.utf8.index(path.utf8.startIndex, offsetBy: lastSlash)])
    }

    /// Sources with at least two distinct directories among their tracks.
    public static func directoryAuthoritativeSourceIDs(for tracks: [Track]) -> Set<String> {
        var directoriesBySource: [String: Set<String>] = [:]
        var authoritative: Set<String> = []
        for track in tracks {
            guard !authoritative.contains(track.sourceID),
                  let directory = track.directory else { continue }
            directoriesBySource[track.sourceID, default: []].insert(directory)
            if (directoriesBySource[track.sourceID]?.count ?? 0) >= 2 {
                authoritative.insert(track.sourceID)
                directoriesBySource[track.sourceID] = nil
            }
        }
        return authoritative
    }

    /// Track ID → album artist to use instead of the track's own effective
    /// value. Tracks absent from the result keep `albumArtistName ?? trackArtistName`.
    public static func inferredAlbumArtists(
        for tracks: [Track],
        directoryAuthoritativeSourceIDs: Set<String>,
        configuration: ArtistNameConfiguration = .defaultValue
    ) -> [String: String] {
        var result: [String: String] = [:]
        var keys = GroupingKeys()
        let protectSingles = !configuration.mergesSameNamedAlbums
        // A track in a server album is only regrouped inside that album, so no
        // folder vote reaches it either.
        var unresolvedFolderScopes: [[Track]] = []
        for scope in scopes(
            for: tracks.lazy.filter { $0.serverAlbumID == nil },
            restrictedTo: directoryAuthoritativeSourceIDs
        ) where scope.count >= 2 {
            if protectSingles && separateSingles(scope, keys: &keys) { continue }
            guard let target = target(for: scope, keys: &keys) else {
                result.merge(creditContainmentTargets(for: scope, keys: &keys)) { _, new in new }
                unresolvedFolderScopes.append(scope)
                continue
            }
            for track in scope where track.effectiveArtist != target {
                result[track.id] = target
            }
        }

        // Sources without real folders, and tracks whose folder is not known.
        // Their scope spans a whole album title, so a majority vote would be
        // free to rename a same-titled album by another artist; only an
        // undisputed explicit tag may speak for them.
        // Lazily: a source without real folders (a server catalogue) puts every
        // track here, and a filtered copy of the whole library's tracks was the
        // largest allocation of a library rebuild.
        let unfoldered = tracks.lazy.filter {
            $0.serverAlbumID != nil
                || !directoryAuthoritativeSourceIDs.contains($0.sourceID)
                || $0.directory == nil
        }
        // Folding a duet into the solo credit beside it needs no majority, so
        // it is open to these scopes too: it only ever joins credits that
        // already share an artist, never an album by somebody else.
        var unresolvedServerGroups: [[Track]] = []
        for scope in scopes(for: unfoldered, restrictedTo: nil, byDirectory: false)
        where scope.count >= 2 {
            // Tracks the server placed in an album stay out of the title-wide
            // verdict: a same-titled album the server keeps apart is another
            // release, not a track that is missing its tag (#462).
            let (placed, unresolvedPlaced) = serverAlbumTargets(for: scope, protectSingles: protectSingles, keys: &keys)
            unresolvedServerGroups.append(contentsOf: unresolvedPlaced)
            let loose = scope.contains(where: { $0.serverAlbumID != nil })
                ? scope.filter { $0.serverAlbumID == nil } : scope
            if loose.count >= 2, let target = target(for: loose, explicitTagsOnly: true, keys: &keys) {
                result.merge(explicitTagTargets(for: loose, target: target, keys: &keys)) { _, new in new }
            } else if !protectSingles || !separateSingles(scope, keys: &keys) {
                result.merge(creditContainmentTargets(for: scope, keys: &keys)) { _, new in new }
            }
            result.merge(placed) { _, new in new }
        }
        if configuration.mergesCollaborativeAlbums {
            result.merge(sharedArtistTargets(for: tracks, current: result, configuration: configuration)) { _, shared in shared }
        }
        for scope in unresolvedFolderScopes {
            applyCompilationTargets(for: scope, isFolderScope: true, into: &result, keys: &keys)
        }
        for group in unresolvedServerGroups {
            applyCompilationTargets(for: group, isFolderScope: false, into: &result, keys: &keys)
        }
        if configuration.mergesSameNamedAlbums {
            for scope in Dictionary(grouping: tracks.filter { $0.trimmedAlbumTitle != nil }, by: { $0.trimmedAlbumTitle! }).values
            where scope.count >= 2 {
                let names = scope.compactMap { result[$0.id] ?? $0.effectiveArtist }
                let artistKeys = Set(names.map { keys.key($0) })
                // Keep an already agreed album credit; otherwise use a stable compilation
                // credit so scan order and display language cannot change the album ID.
                let artist = artistKeys.count > 1 ? "Various Artists" : names.min()
                guard let artist else { continue }
                for track in scope { result[track.id] = artist }
            }
        }
        return result
    }

    public static func inferredAlbumArtists(
        for tracks: [Track],
        configuration: ArtistNameConfiguration = .defaultValue
    ) -> [String: String] {
        inferredAlbumArtists(
            for: tracks,
            directoryAuthoritativeSourceIDs: directoryAuthoritativeSourceIDs(for: tracks),
            configuration: configuration
        )
    }

    /// Uses the title and shared artist across folders and sources.
    /// Competing shared artists are left unresolved, so A & B cannot bridge an
    /// A collaboration album into a separate B collaboration album.
    private static func sharedArtistTargets(
        for tracks: [Track],
        current: [String: String],
        configuration: ArtistNameConfiguration
    ) -> [String: String] {
        let parsing = configuration.normalized()
        var keys = GroupingKeys()
        var namesByCredit: [String: [String: String]] = [:]
        var result: [String: String] = [:]
        for scope in Dictionary(grouping: tracks.filter { $0.trimmedAlbumTitle != nil }, by: { $0.trimmedAlbumTitle! }).values {
            var explicitKeys = Set<String>()
            for track in scope where track.hasExplicitAlbumArtist {
                if let artist = track.effectiveArtist { explicitKeys.insert(keys.key(artist)) }
            }
            guard explicitKeys.count <= 1 else { continue }
            var tracksByCredit: [String: [Track]] = [:]
            var creditsByArtist: [String: Set<String>] = [:]
            var spellingByArtist: [String: String] = [:]
            for track in scope {
                guard let credit = current[track.id] ?? track.effectiveArtist else { continue }
                let creditKey = keys.key(credit)
                let names: [String: String]
                if let cached = namesByCredit[credit] {
                    names = cached
                } else {
                    var parsed: [String: String] = [:]
                    for name in creditNames(in: credit, configuration: parsing) {
                        guard !PlaceholderArtistPolicy.isPlaceholder(name) else { continue }
                        parsed[keys.key(name)] = name
                    }
                    namesByCredit[credit] = parsed
                    names = parsed
                }
                tracksByCredit[creditKey, default: []].append(track)
                for (artist, spelling) in names {
                    creditsByArtist[artist, default: []].insert(creditKey)
                    spellingByArtist[artist] = min(spellingByArtist[artist] ?? spelling, spelling)
                }
            }
            let candidates = creditsByArtist.filter { $0.value.count >= 2 }
            var candidatesByCredit: [String: Set<String>] = [:]
            for (artist, credits) in candidates {
                for credit in credits { candidatesByCredit[credit, default: []].insert(artist) }
            }
            for (artist, credits) in candidates {
                guard credits.allSatisfy({ candidatesByCredit[$0]?.count == 1 }),
                      let spelling = spellingByArtist[artist] else { continue }
                let members = credits.flatMap { tracksByCredit[$0] ?? [] }
                if !configuration.mergesSameNamedAlbums && separateSingles(members, keys: &keys) { continue }
                guard Set(members.compactMap(\.year).filter { $0 > 0 }).count <= 1 else { continue }
                var numberOwner: [DiscTrack: String] = [:]
                var conflicts = false
                for credit in credits {
                    for track in tracksByCredit[credit] ?? [] {
                        guard let number = DiscTrack(track) else { continue }
                        if let owner = numberOwner[number], owner != credit { conflicts = true }
                        numberOwner[number] = credit
                    }
                }
                guard !conflicts else { continue }
                for track in members where track.effectiveArtist != spelling { result[track.id] = spelling }
            }
        }
        return result
    }

    private static func creditNames(in credit: String, configuration: ArtistNameConfiguration) -> [String] {
        var masked = credit
        var protected: [(token: String, name: String)] = []
        for (index, name) in configuration.protectedNames.sorted(by: { $0.count > $1.count }).enumerated() {
            let token = "\u{E000}\(index)\u{E001}"
            masked = masked.replacingOccurrences(of: name, with: token, options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive])
            protected.append((token, name))
        }
        return creditNames(in: masked).flatMap {
            ArtistNameParser.names(rawName: $0, configuration: configuration)
        }.map { name in
            protected.reduce(name) { $0.replacingOccurrences(of: $1.token, with: $1.name) }
        }
    }

    /// Tracks whose stored album artist carries no information: nobody in the
    /// folder tagged one, so every value is the per-track fallback, and those
    /// fallbacks disagree, which also denies `inferredAlbumArtists` a majority.
    /// The stored value then says nothing about what the file contains — an
    /// OST folder in this state stays split into one same-titled album per
    /// composer forever, because every later pass sees a non-empty album
    /// artist and leaves it alone. Reading the file once is the only way out.
    ///
    /// Folders whose fallbacks already agree are left out: rereading them
    /// cannot change any grouping, and sweeping the whole library for that
    /// would cost one file read per song.
    public static func unconfirmedAlbumArtistTrackIDs(for tracks: [Track]) -> Set<String> {
        var groupingKeys = GroupingKeys()
        return unconfirmedAlbumArtistTrackIDs(for: tracks, keys: &groupingKeys)
    }

    static func unconfirmedAlbumArtistTrackIDs(for tracks: [Track], keys groupingKeys: inout GroupingKeys) -> Set<String> {
        var result: Set<String> = []
        // Every source takes part, and the folder is not part of the key.
        // Unlike an inference this only asks for the file to be read again, so
        // it is scoped the way albums themselves are grouped — two tracks with
        // one album title are one album whether or not they sit side by side.
        for scope in scopes(for: tracks, restrictedTo: nil, byDirectory: false)
        where isUnconfirmed(scope, keys: &groupingKeys) {
            for track in scope { result.insert(track.id) }
        }
        return result
    }

    /// Whether the tracks of one album title leave its album artist open. It
    /// keeps no copy of the tracks: one title can hold a whole library.
    static func isUnconfirmed<Scope: Collection>(_ scope: Scope, keys: inout GroupingKeys) -> Bool
    where Scope.Element: AlbumCreditTrack {
        guard scope.count >= 2, !scope.contains(where: \.hasExplicitAlbumArtist) else { return false }
        var artists: Set<String> = []
        for track in scope {
            if let value = track.effectiveArtist { artists.insert(keys.key(value)) }
        }
        guard artists.count >= 2, target(for: scope, keys: &keys) == nil else { return false }
        // A duet folded into the solo credit beside it settles the album as
        // firmly as a majority does: rereading cannot change the grouping.
        return artists.count - creditFolds(for: scope, keys: &keys).count >= 2
    }

    /// Tracks grouped by source, album title and — for an inference, which
    /// rewrites grouping and must stay conservative — the folder too. Input
    /// order is preserved so the chosen spelling and every tie-break stay
    /// independent of Dictionary iteration order.
    private static func scopes<Tracks: Sequence>(
        for tracks: Tracks,
        restrictedTo sourceIDs: Set<String>?,
        byDirectory: Bool = true
    ) -> [[Track]] where Tracks.Element == Track {
        var scopeIndexByKey: [ScopeKey: Int] = [:]
        var scopedTracks: [[Track]] = []

        for track in tracks {
            if let sourceIDs, !sourceIDs.contains(track.sourceID) { continue }
            guard let albumTitle = track.trimmedAlbumTitle else { continue }
            let directory: String
            if byDirectory {
                guard let known = track.scopeDirectory else { continue }
                directory = known
            } else {
                directory = ""
            }
            let key = ScopeKey(sourceID: track.sourceID, directory: directory, albumTitle: albumTitle)
            if let index = scopeIndexByKey[key] {
                scopedTracks[index].append(track)
            } else {
                scopeIndexByKey[key] = scopedTracks.count
                scopedTracks.append([track])
            }
        }
        return scopedTracks
    }

    // MARK: - Scope resolution

    /// The album artist the whole scope should use, or nil when the tracks do
    /// not agree strongly enough to overrule their own tags.
    ///
    /// `explicitTagsOnly` drops the majority vote, leaving only the verdict a
    /// scope can reach without the folder having vouched for it.
    private static func target<Scope: Collection>(
        for scope: Scope,
        explicitTagsOnly: Bool = false,
        keys: inout GroupingKeys
    ) -> String? where Scope.Element: AlbumCreditTrack {
        // One tally over the whole scope: it decides both how strong a key is
        // and which spelling of that key the scope actually uses.
        var tally = Tally()
        var missingCount = 0
        for track in scope {
            if let value = track.effectiveArtist {
                tally.add(value, key: keys.key(value))
            } else {
                missingCount += 1
            }
        }

        var explicitKey: String?
        for track in scope where track.hasExplicitAlbumArtist {
            guard let value = track.effectiveArtist else { continue }
            let key = keys.key(value)
            // Two different tags settle nothing, however many more follow.
            if let explicitKey, explicitKey != key { return nil }
            explicitKey = key
        }
        if let explicitKey { return tally.spelling(forKey: explicitKey) }
        if explicitTagsOnly {
            guard tally.keyOrder.count == 1, missingCount == 0 else { return nil }
            return tally.spelling(forKeyAt: 0)
        }

        guard let top = tally.dominantKeyIndex() else { return nil }
        guard tally.count(forKeyAt: top) * 2 > scope.count else { return nil }
        guard tally.keyOrder.count >= 2 || missingCount > 0 else { return nil }
        return tally.spelling(forKeyAt: top)
    }

    /// Track ID → `target` for the tracks of a title-wide scope that one
    /// undisputed explicit tag takes in: fnOS Music answers the album artist
    /// for part of an album only, and the rest would split off by composer.
    ///
    /// The tracks to take in are judged per credit, the way they would group
    /// on their own. A credit stays out when it is evidently a same-titled
    /// release of its own (#462): a disc and track number the album already
    /// has (disc 1 when not given), or one year on each side and not the
    /// same one. Years that differ from track to track, as on a compilation
    /// dated by each song's original release, say nothing either way.
    private static func explicitTagTargets(
        for scope: [Track],
        target: String,
        keys: inout GroupingKeys
    ) -> [String: String] {
        let targetKey = keys.key(target)
        var result: [String: String] = [:]
        var staying: [Track] = []
        var creditOrder: [String?] = []
        var tracksByCredit: [String?: [Track]] = [:]
        for track in scope {
            var key: String?
            if let artist = track.effectiveArtist { key = keys.key(artist) }
            if key == targetKey {
                staying.append(track)
                if track.effectiveArtist != target { result[track.id] = target }
                continue
            }
            if tracksByCredit[key] == nil { creditOrder.append(key) }
            tracksByCredit[key, default: []].append(track)
        }
        let stayingYear = singleYear(of: staying)
        var taken = Set(staying.compactMap(DiscTrack.init))
        for key in creditOrder {
            guard let moving = tracksByCredit[key] else { continue }
            if let stayingYear, let movingYear = singleYear(of: moving), movingYear != stayingYear {
                continue
            }
            let incoming = moving.compactMap(DiscTrack.init)
            guard taken.isDisjoint(with: incoming) else { continue }
            taken.formUnion(incoming)
            for track in moving { result[track.id] = target }
        }
        return result
    }

    /// The one year the tracks give, or nil when none gives one or they
    /// disagree.
    private static func singleYear(of tracks: [Track]) -> Int? {
        var year: Int?
        for track in tracks {
            guard let value = track.year, value > 0 else { continue }
            if let year, year != value { return nil }
            year = value
        }
        return year
    }

    /// Track ID → the album artist one server album's own tags agree on.
    ///
    /// A server that joins an album by MusicBrainz ID or by title credits it
    /// with one track's album artist (Navidrome: the last one by path). When
    /// that track has no album-artist tag, #333 hands its artist to every
    /// untagged track while the tagged ones keep their tag, and the one
    /// server album splits in two. Explicitness is read from the tags
    /// themselves (`taggedAlbumArtistName`): after #333 both halves look
    /// tagged. One tag across the server album speaks for all of it; several
    /// leave it as the server credited it.
    private static func serverAlbumTargets(
        for scope: [Track],
        protectSingles: Bool,
        keys: inout GroupingKeys
    ) -> (targets: [String: String], unresolvedGroups: [[Track]]) {
        guard scope.contains(where: { $0.serverAlbumID != nil }) else { return ([:], []) }
        var albumOrder: [String] = []
        var tracksByAlbum: [String: [Track]] = [:]
        for track in scope {
            guard let album = track.serverAlbumID else { continue }
            if tracksByAlbum[album] == nil { albumOrder.append(album) }
            tracksByAlbum[album, default: []].append(track)
        }
        var result: [String: String] = [:]
        var unresolved: [[Track]] = []
        for album in albumOrder {
            guard let tracks = tracksByAlbum[album], tracks.count >= 2 else { continue }
            if protectSingles && separateSingles(tracks, keys: &keys) {
                // 服务端可能把某一首的歌手补给整张专辑。只还原没有独立专辑署名的单曲。
                for track in tracks where track.effectiveArtist != track.trackArtistName {
                    result[track.id] = trimmed(track.trackArtistName)
                }
                continue
            }
            var explicitTally = Tally()
            for track in tracks {
                guard let tag = track.explicitTaggedAlbumArtist else { continue }
                explicitTally.add(tag, key: keys.key(tag))
            }
            if explicitTally.keyOrder.count == 1,
               let target = explicitTally.spelling(forKey: explicitTally.keyOrder[0]) {
                for track in tracks where track.effectiveArtist != target {
                    result[track.id] = target
                }
                continue
            }
            guard explicitTally.keyOrder.isEmpty else { continue }
            var tally = Tally()
            var missingCount = 0
            for track in tracks {
                if let value = track.effectiveArtist {
                    tally.add(value, key: keys.key(value))
                } else {
                    missingCount += 1
                }
            }
            if let top = tally.dominantKeyIndex(),
               tally.count(forKeyAt: top) * 2 > tracks.count,
               let target = tally.spelling(forKeyAt: top) {
                for track in tracks where track.effectiveArtist != target {
                    result[track.id] = target
                }
                continue
            }
            result.merge(creditContainmentTargets(for: tracks, keys: &keys)) { _, new in new }
            unresolved.append(tracks)
        }
        return (result, unresolved)
    }

    /// Unifies an album folder (including `CD1`/`CD2` disc subfolders) or one
    /// server-grouped album (`serverAlbumID`) whose tracks have disagreeing
    /// fallback artists (OSTs, compilations, 50/50 split EPs) when there are no
    /// conflicting explicit album-artist tags and no colliding `(disc, track)`
    /// numbers across credits.
    private static func applyCompilationTargets(
        for scope: [Track],
        isFolderScope: Bool,
        into result: inout [String: String],
        keys: inout GroupingKeys
    ) {
        guard let title = scope.first?.trimmedAlbumTitle,
              !isPlaceholderAlbumTitle(title) else { return }
        if isFolderScope {
            guard !scope.contains(where: \.hasExplicitAlbumArtist) else { return }
            if let dir = scope.first?.scopeDirectory, dir.isEmpty || dir == "/" {
                guard scope.allSatisfy({ DiscTrack($0) != nil }) else { return }
            }
        }
        var tally = Tally()
        var missingCount = 0
        for track in scope {
            if let artist = result[track.id] ?? track.effectiveArtist {
                tally.add(artist, key: keys.key(artist))
            } else {
                missingCount += 1
            }
        }
        guard !tally.keyOrder.isEmpty else { return }
        if tally.keyOrder.count == 1 {
            guard missingCount > 0, let single = tally.spelling(forKeyAt: 0) else { return }
            for track in scope where (result[track.id] ?? track.effectiveArtist) != single {
                if track.effectiveArtist == single {
                    result.removeValue(forKey: track.id)
                } else {
                    result[track.id] = single
                }
            }
            return
        }
        var numberOwner: [DiscTrack: String] = [:]
        for track in scope {
            guard let number = DiscTrack(track) else { continue }
            let creditKey = (result[track.id] ?? track.effectiveArtist).map { keys.key($0) } ?? ""
            if let owner = numberOwner[number], owner != creditKey {
                return
            }
            numberOwner[number] = creditKey
        }
        let target: String
        if let top = tally.dominantKeyIndex(),
           tally.count(forKeyAt: top) * 2 > scope.count,
           let dominant = tally.spelling(forKeyAt: top) {
            target = dominant
        } else {
            target = "Various Artists"
        }
        for track in scope {
            if track.effectiveArtist == target {
                result.removeValue(forKey: track.id)
            } else {
                result[track.id] = target
            }
        }
    }

    private static func isPlaceholderAlbumTitle(_ title: String) -> Bool {
        if TagCleanupPolicy.isPlaceholder(title) { return true }
        let brackets = CharacterSet(charactersIn: "[]<>()\u{3010}\u{3011}\u{FF08}\u{FF09}")
        let stripped = title.trimmingCharacters(in: brackets.union(.whitespacesAndNewlines))
        return stripped.isEmpty || TagCleanupPolicy.isPlaceholder(stripped)
    }

    /// Track ID → the credit a co-credited track folds into, for a scope the
    /// rules above leave split (#338). An album without album-artist tags
    /// keys each track by its own artist, so the duet on 李试浩's 《纸船夜航》,
    /// credited 「李试浩 & 张例妹」, became a same-titled album of its own.
    ///
    /// A credit folds into a base credit of the scope — one that contains no
    /// other credit there, the solo artist or the band — whose artists are a
    /// strict subset of its own, and only when exactly one base credit fits:
    /// 「A & B」 beside both 「A」 and 「B」 stays where it is. A band whose name
    /// holds a separator is safe for the same reason: it only ever takes in a
    /// credit of the same album that contains it. Albums where every track is
    /// a duet keep their credits.
    ///
    /// Nothing moves while any track carries an album-artist tag: one tag
    /// already decides the scope above (or, in a server album, marks a
    /// release the server keeps apart), and several disagree on purpose. A
    /// fold is refused when the two credits' years differ or a track number
    /// is taken on both sides — same-titled releases, not one album.
    private static func creditContainmentTargets(
        for scope: [Track],
        keys: inout GroupingKeys
    ) -> [String: String] {
        let folds = creditFolds(for: scope, keys: &keys)
        guard !folds.isEmpty else { return [:] }
        var result: [String: String] = [:]
        for track in scope {
            guard let value = track.effectiveArtist, let target = folds[keys.key(value)] else { continue }
            result[track.id] = target
        }
        return result
    }

    /// Grouping key of a credit → the spelling of the credit it folds into.
    private static func creditFolds<Scope: Collection>(
        for scope: Scope,
        keys: inout GroupingKeys
    ) -> [String: String] where Scope.Element: AlbumCreditTrack {
        guard !scope.contains(where: \.hasExplicitAlbumArtist) else { return [:] }
        var tally = Tally()
        for track in scope {
            guard let value = track.effectiveArtist else { continue }
            tally.add(value, key: keys.key(value))
        }
        guard tally.keyOrder.count >= 2 else { return [:] }

        var credits: [String: Set<String>] = [:]
        for key in tally.keyOrder {
            guard let spelling = tally.spelling(forKey: key) else { continue }
            credits[key] = keys.credits(spelling)
        }
        // A one-artist credit contains nothing, so only the collaborations look
        // for credits inside theirs.
        let collaborations = tally.keyOrder.filter { (credits[$0]?.count ?? 0) >= 2 }
        guard !collaborations.isEmpty else { return [:] }
        let index = CreditIndex(credits, order: tally.keyOrder)
        let nonBases = Set(collaborations.filter { !index.credits(inside: $0, limit: 1).isEmpty })
        var targetByKey: [String: String] = [:]
        for key in collaborations where nonBases.contains(key) {
            let fitting = index.credits(inside: key, limit: 2, leavingOut: nonBases)
            if fitting.count == 1 { targetByKey[key] = fitting[0] }
        }
        guard !targetByKey.isEmpty else { return [:] }

        // Years and track numbers of the credits a fold touches, nothing else.
        let involved = Set(targetByKey.keys).union(targetByKey.values)
        var years: [String: Set<Int>] = [:]
        var numbers: [String: Set<DiscTrack>] = [:]
        for track in scope {
            guard let value = track.effectiveArtist else { continue }
            let key = keys.key(value)
            guard involved.contains(key) else { continue }
            if let year = track.year { years[key, default: []].insert(year) }
            if let number = DiscTrack(track) { numbers[key, default: []].insert(number) }
        }
        var folds: [String: String] = [:]
        for key in tally.keyOrder {
            guard let target = targetByKey[key], let spelling = tally.spelling(forKey: target) else { continue }
            if let moving = years[key], let staying = years[target], moving.isDisjoint(with: staying) { continue }
            let incoming = numbers[key] ?? []
            guard incoming.isDisjoint(with: numbers[target] ?? []) else { continue }
            // Taken now: the next credit folding into the same one must not collide with it either.
            numbers[target, default: []].formUnion(incoming)
            folds[key] = spelling
        }
        return folds
    }

    /// Finds the credits of a scope whose artists lie strictly inside another
    /// credit's. Every credit is filed once, under the artist of its own the
    /// fewest credits name, so a duet is compared with the few credits filed
    /// under its artists and not with the whole scope: one catch-all title can
    /// hold tens of thousands of duets.
    private struct CreditIndex {
        private let artists: [String: Set<String>]
        private var filed: [String: [String]] = [:]

        init(_ artists: [String: Set<String>], order: [String]) {
            self.artists = artists
            var uses: [String: Int] = [:]
            for names in artists.values {
                for name in names { uses[name, default: 0] += 1 }
            }
            for key in order {
                guard let rarest = artists[key]?.min(by: { uses[$0, default: 0] < uses[$1, default: 0] }) else { continue }
                filed[rarest, default: []].append(key)
            }
        }

        func credits(inside key: String, limit: Int, leavingOut excluded: Set<String> = []) -> [String] {
            guard let own = artists[key] else { return [] }
            var found: [String] = []
            for name in own {
                for other in filed[name] ?? [] where !excluded.contains(other) {
                    guard let inner = artists[other], inner.count < own.count, inner.isSubset(of: own) else { continue }
                    found.append(other)
                    if found.count == limit { return found }
                }
            }
            return found
        }
    }

    private struct DiscTrack: Hashable {
        let disc: Int
        let track: Int

        init?(_ track: some AlbumCreditTrack) {
            guard let number = track.trackNumber, number > 0 else { return nil }
            self.disc = track.inferredDiscNumber ?? 1
            self.track = number
        }
    }

    /// The artists one credit string names, split on the separators a
    /// collaboration is written with: 「李试浩 & 张例妹」, 「A feat. B」,
    /// 「A (ft. B)」, 「A、B」, 「A x B」. Only used to compare credits inside
    /// one album title; artist pages keep their own splitting rules.
    static func creditNames(in credit: String) -> [String] {
        let range = NSRange(credit.startIndex..., in: credit)
        let marked = creditSeparator.stringByReplacingMatches(
            in: credit,
            range: range,
            withTemplate: "\u{1F}"
        )
        return marked.split(separator: "\u{1F}").compactMap { trimmed(String($0)) }
    }

    private static let creditSeparator = try! NSRegularExpression(
        pattern: #"[&＆,，、/／;；×()（）\[\]【】]|\b(?:feat|ft|featuring|vs)\b\.?|\s[xX]\s"#,
        options: [.caseInsensitive]
    )

    /// Counts grouping keys in first-seen order and remembers, per key, the
    /// most frequent spelling (ties resolved by the spelling seen first).
    private struct Tally {
        private(set) var keyOrder: [String] = []
        private var indexByKey: [String: Int] = [:]
        private var counts: [Int] = []
        private var spellingOrder: [[String]] = []
        private var spellingCounts: [[String: Int]] = []

        mutating func add(_ value: String, key: String) {
            let index: Int
            if let existing = indexByKey[key] {
                index = existing
            } else {
                index = keyOrder.count
                indexByKey[key] = index
                keyOrder.append(key)
                counts.append(0)
                spellingOrder.append([])
                spellingCounts.append([:])
            }
            counts[index] += 1
            if spellingCounts[index][value] == nil {
                spellingOrder[index].append(value)
            }
            spellingCounts[index][value, default: 0] += 1
        }

        func count(forKeyAt index: Int) -> Int { counts[index] }

        func dominantKeyIndex() -> Int? {
            var best: Int?
            for index in counts.indices where best.map({ counts[index] > counts[$0] }) ?? true {
                best = index
            }
            return best
        }

        func spelling(forKey key: String) -> String? {
            guard let index = indexByKey[key] else { return nil }
            return spelling(forKeyAt: index)
        }

        func spelling(forKeyAt index: Int) -> String? {
            var best: String?
            var bestCount = 0
            for spelling in spellingOrder[index] {
                let count = spellingCounts[index][spelling] ?? 0
                if count > bestCount {
                    best = spelling
                    bestCount = count
                }
            }
            return best
        }
    }

    // MARK: - Track values

    static func trimmed(_ value: String?) -> String? {
        guard let value else { return nil }
        // Almost no tag has blanks around it. Hand that one back as it is:
        // `trimmingCharacters` returns a fresh copy every time, and a library-wide
        // pass keeps two of them alive per track.
        if let first = value.unicodeScalars.first, let last = value.unicodeScalars.last,
           !CharacterSet.whitespacesAndNewlines.contains(first),
           !CharacterSet.whitespacesAndNewlines.contains(last) {
            return value
        }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

}

/// Parent folders of tracks whose `filePath` is a provider item ID. The path
/// of such a track carries no folder, while the scan's sync index keeps the
/// parent the provider listed the file under — the same rows the folder view
/// is built from. A source present here is judged by these folders; one of its
/// files missing from the map has no known folder. A source absent from it
/// keeps the folder of its path.
public struct AlbumArtistFolderIndex: Sendable, Equatable {
    public static let empty = AlbumArtistFolderIndex(parentsBySource: [:])

    /// sourceID → file path (the provider item ID) → parent folder identifier.
    public let parentsBySource: [String: [String: String]]

    public init(parentsBySource: [String: [String: String]]) {
        self.parentsBySource = parentsBySource.filter { !$0.value.isEmpty }
    }

    public func directory(sourceID: String, filePath: String) -> String? {
        guard let parents = parentsBySource[sourceID] else {
            return AlbumArtistInferencePolicy.directory(ofPath: filePath)
        }
        return parents[filePath]
    }

    /// File path → parent folder from one source's sync index. Keyed by the
    /// file rather than the song so CUE tracks cut from one file, and songs
    /// whose IDs were migrated, still find their folder.
    public static func parents(
        fromSyncIndex index: some SourceSyncIndexContents
    ) -> [String: String] {
        var result: [String: String] = [:]
        for item in index.values where !item.isDirectory {
            guard let parent = item.parentPath, !parent.isEmpty else { continue }
            // A file listed by two rows would otherwise follow Dictionary
            // order; keep the verdict stable across launches.
            if let existing = result[item.path], existing <= parent { continue }
            result[item.path] = parent
        }
        return result
    }
}
