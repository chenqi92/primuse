import Foundation

/// The one place that decides how a song boundary is crossed while crossfade
/// is on. Pure: the player gathers the facts, asks, and caches the answer per
/// boundary.
///
/// Precedence, fixed: a saved transition, then "plays as mastered" (gapless),
/// then the adaptive blend, then today's smart plan, then the fixed overlap.
/// Everything the policy cannot be sure about falls to the smart plan or the
/// fixed overlap, which the player already knew how to run.
/// 用户存的过渡同样只在淡入淡出开着时才用:关着(或这个输出用不上)时照旧是 `off`。
public enum TransitionBoundaryPolicy {
    public enum Rule: String, Equatable, Sendable {
        /// A transition the user saved for this pair of songs (`SavedSongTransitionPolicy`).
        case savedTransition
        case masteredGapless
        case adaptive
        case smart
        case fixed
        /// Crossfade is off or does not apply to this output.
        case off
    }

    /// What the player needs of a song to judge continuity, taken from the two
    /// `Song` values only (no library read).
    public struct SongFacts: Equatable, Sendable {
        public var id: String
        public var album: ContinuousTransitionSampleRatePolicy.AlbumKey
        public var sourceID: String
        public var discNumber: Int?
        public var trackNumber: Int?
        public var filePath: String
        public var cueSheetPath: String?
        public var cueStartTime: TimeInterval?
        public var cueEndTime: TimeInterval?

        public init(
            id: String,
            album: ContinuousTransitionSampleRatePolicy.AlbumKey,
            sourceID: String,
            discNumber: Int? = nil,
            trackNumber: Int? = nil,
            filePath: String = "",
            cueSheetPath: String? = nil,
            cueStartTime: TimeInterval? = nil,
            cueEndTime: TimeInterval? = nil
        ) {
            self.id = id
            self.album = album
            self.sourceID = sourceID
            self.discNumber = discNumber
            self.trackNumber = trackNumber
            self.filePath = filePath
            self.cueSheetPath = cueSheetPath
            self.cueStartTime = cueStartTime
            self.cueEndTime = cueEndTime
        }
    }

    /// The tail of the playing song as the probe measured it. Times are song
    /// time (the file's own timeline), the same clock the player's progress runs on.
    public struct OutgoingMeasurement: Equatable, Sendable {
        public var character: TransitionEnvelopeClassifier.TailCharacter
        /// Where the decoded data ends.
        public var decodedEnd: TimeInterval

        public init(character: TransitionEnvelopeClassifier.TailCharacter, decodedEnd: TimeInterval) {
            self.character = character
            self.decodedEnd = decodedEnd
        }
    }

    /// A blend a user saved for a pair of songs, already fitted to this
    /// boundary (`SavedSongTransitionPolicy.Applied.boundaryTransition()`).
    public struct SavedTransition: Equatable, Sendable {
        public var plan: AdaptivePlan
        public var reason: String
        /// 下一首从这里开始放(它自己的歌曲时间)。
        public var incomingStart: TimeInterval

        public init(plan: AdaptivePlan, reason: String, incomingStart: TimeInterval = 0) {
            self.plan = plan
            self.reason = reason
            self.incomingStart = incomingStart
        }
    }

    public struct Input: Sendable {
        public var savedTransition: SavedTransition?
        public var crossfadeIsOn: Bool
        public var isSmartMode: Bool
        public var keepAlbumsAsMastered: Bool
        public var shuffleIsOn: Bool
        public var isMedley: Bool
        public var current: SongFacts
        public var next: SongFacts
        /// The user's "longest transition".
        public var longestTransition: TimeInterval
        /// The playing song's resolved length; the measurement is only trusted
        /// when it agrees with the decoded end.
        public var currentDuration: TimeInterval
        /// Either song plays a slice (playback range, CUE track): the file's
        /// own ends are not its ends.
        public var currentIsWindowed: Bool
        public var nextIsWindowed: Bool
        public var outgoing: OutgoingMeasurement?
        public var incoming: TransitionEnvelopeClassifier.HeadCharacter?

        public init(
            savedTransition: SavedTransition? = nil,
            crossfadeIsOn: Bool,
            isSmartMode: Bool,
            keepAlbumsAsMastered: Bool,
            shuffleIsOn: Bool,
            isMedley: Bool = false,
            current: SongFacts,
            next: SongFacts,
            longestTransition: TimeInterval,
            currentDuration: TimeInterval,
            currentIsWindowed: Bool = false,
            nextIsWindowed: Bool = false,
            outgoing: OutgoingMeasurement? = nil,
            incoming: TransitionEnvelopeClassifier.HeadCharacter? = nil
        ) {
            self.savedTransition = savedTransition
            self.crossfadeIsOn = crossfadeIsOn
            self.isSmartMode = isSmartMode
            self.keepAlbumsAsMastered = keepAlbumsAsMastered
            self.shuffleIsOn = shuffleIsOn
            self.isMedley = isMedley
            self.current = current
            self.next = next
            self.longestTransition = longestTransition
            self.currentDuration = currentDuration
            self.currentIsWindowed = currentIsWindowed
            self.nextIsWindowed = nextIsWindowed
            self.outgoing = outgoing
            self.incoming = incoming
        }
    }

    public struct AdaptivePlan: Equatable, Sendable {
        /// Song time at which the player starts the blend (it prepares the
        /// successor a little earlier and holds it until then).
        public var triggerTime: TimeInterval
        public var overlap: TimeInterval
        /// Song time of the last audible sample of the outgoing song; the
        /// blend ends there, never before it.
        public var playableEndpoint: TimeInterval
        public var curves: TransitionCurvePair
        /// The floor `effectiveOverlap` applies when the plan is late.
        public var minimumRamp: TimeInterval

        public init(
            triggerTime: TimeInterval,
            overlap: TimeInterval,
            playableEndpoint: TimeInterval,
            curves: TransitionCurvePair,
            minimumRamp: TimeInterval
        ) {
            self.triggerTime = triggerTime
            self.overlap = overlap
            self.playableEndpoint = playableEndpoint
            self.curves = curves
            self.minimumRamp = minimumRamp
        }
    }

    public struct Decision: Equatable, Sendable {
        public var rule: Rule
        public var plan: AdaptivePlan?
        /// A short line for the log: which rule decided and why.
        public var reason: String
        /// 只有用户存的过渡会让下一首不从开头放;其余规则都是 0。
        public var incomingStart: TimeInterval

        public init(rule: Rule, plan: AdaptivePlan? = nil, reason: String, incomingStart: TimeInterval = 0) {
            self.rule = rule
            self.plan = plan
            self.reason = reason
            self.incomingStart = incomingStart
        }
    }

    // MARK: - Tunables

    /// The measurement is trusted only when the decoded end and the song's
    /// length agree this closely.
    public static let durationAgreement: TimeInterval = 0.5
    /// Added to every adaptive overlap: the successor is committed a moment
    /// after the trigger, and that moment must not eat into the overlap.
    public static let startAllowance: TimeInterval = 0.15
    public static let shortestOverlap: TimeInterval = 0.1
    /// How long before the trigger the successor is opened and held.
    public static let preparationLead: TimeInterval = 2
    /// A blend that is already this close to the audible end is too late to start.
    public static let latestStartBeforeEnd: TimeInterval = 0.1

    // MARK: - Decision

    public static func decide(_ input: Input) -> Decision {
        guard input.crossfadeIsOn else {
            return Decision(rule: .off, reason: "crossfade off")
        }
        // 串烧按自己的片段定时,存的过渡不插手。
        if let saved = input.savedTransition, !input.isMedley {
            return Decision(rule: .savedTransition, plan: saved.plan, reason: saved.reason, incomingStart: saved.incomingStart)
        }
        guard input.isSmartMode else {
            return Decision(rule: .fixed, reason: "fixed mode")
        }
        if let continuity = albumContinuity(from: input.current, to: input.next),
           input.keepAlbumsAsMastered, !input.shuffleIsOn, !input.isMedley {
            return Decision(rule: .masteredGapless, reason: "as mastered: \(continuity)")
        }
        return adaptiveOrSmart(input)
    }

    /// Why the two songs are one continuous piece, or nil when they are not:
    /// the same album on the same source, same disc (none counts as 1) and the
    /// next track number; or two neighbouring tracks of one CUE sheet.
    public static func albumContinuity(from a: SongFacts, to b: SongFacts) -> String? {
        guard a.id != b.id else { return nil }
        if let sheet = a.cueSheetPath, !sheet.isEmpty, sheet == b.cueSheetPath,
           a.filePath == b.filePath,
           let end = a.cueEndTime, let start = b.cueStartTime,
           abs(start - end) <= 0.05 {
            return "adjacent CUE tracks"
        }
        guard a.sourceID == b.sourceID,
              ContinuousTransitionSampleRatePolicy.isSameAlbum(a.album, b.album),
              let first = a.trackNumber, let second = b.trackNumber, second == first + 1,
              (a.discNumber ?? 1) == (b.discNumber ?? 1) else { return nil }
        return "same album, disc \(a.discNumber ?? 1), track \(first) to \(second)"
    }

    private static func adaptiveOrSmart(_ input: Input) -> Decision {
        func smart(_ why: String) -> Decision { Decision(rule: .smart, reason: why) }
        if input.isMedley { return smart("medley uses its own timing") }
        if input.currentIsWindowed || input.nextIsWindowed { return smart("slice of a file") }
        guard let outgoing = input.outgoing else { return smart("no tail measurement") }
        guard let incoming = input.incoming else { return smart("no head measurement") }
        guard input.currentDuration.isFinite,
              abs(outgoing.decodedEnd - input.currentDuration) <= durationAgreement else {
            return smart("measured end differs from the song length")
        }
        let end = outgoing.decodedEnd - outgoing.character.trailingSilence
        guard end.isFinite, end > 0 else { return smart("no audible end") }
        let longest = input.longestTransition
        guard longest.isFinite, longest >= 1 else { return smart("no usable longest transition") }

        let allowance = startAllowance
        let rise = incoming.riseTime
        var base: TimeInterval
        var curves: TransitionCurvePair
        let tail: String
        switch (outgoing.character.kind, incoming.kind) {
        case (.fadeOut(let length), _):
            base = min(longest, 0.6 * length, rise + 0.3)
            curves = TransitionCurvePair(outgoing: .hold, incoming: .equalPowerIn)
            tail = "A fades out by itself"
        case (.ringOut, .immediate):
            base = min(longest, 1.5)
            curves = TransitionCurvePair(
                outgoing: .equalPowerOutWithin(fraction: 0.5),
                incoming: .equalPowerInWithin(fraction: min(1, 0.3 / max(base, 0.3)))
            )
            tail = "A rings out, B hits at once"
        case (.ringOut(let length), _):
            base = min(longest, length)
            curves = TransitionCurvePair(outgoing: .equalPowerOut, incoming: .equalPowerIn)
            tail = "A rings out, B comes in softly"
        case (.coldEnd, .immediate):
            base = shortestOverlap
            curves = TransitionCurvePair(outgoing: .hold, incoming: .full)
            tail = "A ends cold, B hits at once"
        case (.coldEnd, _):
            base = min(longest, max(rise, shortestOverlap))
            curves = TransitionCurvePair(outgoing: .hold, incoming: .equalPowerIn)
            tail = "A ends cold, B comes in softly"
        case (.ordinary, .immediate):
            // A is still at its own level here, so B cannot come in at full
            // level beside it: the two would add up to twice the power for a
            // second or more. A short equal-power pair keeps the sum where
            // every crossfade keeps it, and B's first hit is softened only briefly.
            base = min(longest, 1)
            curves = .equalPower
            tail = "ordinary end, B hits at once"
        case (.ordinary, _):
            return smart("ordinary end, soft opening")
        }
        // The overlap never exceeds the user's longest transition, allowance included.
        base = max(shortestOverlap, min(base, longest - allowance))
        let overlap = base + allowance
        let trigger = end - overlap
        guard trigger > 0 else { return smart("song too short for the blend") }
        let plan = AdaptivePlan(
            triggerTime: trigger,
            overlap: overlap,
            playableEndpoint: end,
            curves: curves,
            minimumRamp: min(overlap, 0.5)
        )
        return Decision(
            rule: .adaptive,
            plan: plan,
            reason: "\(tail); \(Self.seconds(overlap)) overlap ending at \(Self.seconds(end))"
        )
    }

    private static func seconds(_ value: TimeInterval) -> String {
        "\((value * 100).rounded() / 100)s"
    }
}
