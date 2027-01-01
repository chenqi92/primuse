import PrimuseKit

/// 播放页、菜单、伴唱面板里的速度与升降调控件读写的那一份:正在放的这首打开了「只用于这首歌」时是它自己的(REQ-495),
/// 从整个设过的歌单、专辑点播时是那张歌单、专辑的(#743),否则是通用值。属性和方法的名字与 `PlaybackSettingsStore` 上的一一对应;设置页改的始终是通用值,
/// 直接用那边。
@MainActor
struct MusicSpeedPitchControls: Sendable {
    let player: AudioPlayerService

    private var general: PlaybackSettingsStore { player.playbackSettings }

    /// 这首歌自己的那份;跟着通用值时为 nil。
    var own: MusicSpeedPitch? { player.ownSpeedPitch(for: player.currentSong) }

    /// 这首歌用的是哪张歌单、专辑的;有自己的那份、或者跟着通用值时为 nil。
    var collection: SpeedPitchCollection? {
        own == nil ? player.collectionSpeedPitch(for: player.currentSong)?.collection : nil
    }

    /// 不跟着通用值时的那一份。
    private var assigned: MusicSpeedPitch? { player.assignedSpeedPitch(for: player.currentSong) }

    // MARK: - 只用于这首歌

    /// 正在放的内容能不能单独设。不能时(有声内容、电台、Apple Music)不给这个开关。
    var canBeOnlyForThisSong: Bool {
        player.currentSong.map { SongSpeedPitchAvailability.supports($0) } ?? false
    }

    var isOnlyForThisSong: Bool {
        get { own != nil }
        nonmutating set { player.setSpeedPitchOnlyForCurrentSong(newValue) }
    }

    // MARK: - 数值

    var speedPitchMode: PlaybackSpeedPitchMode { assigned?.mode ?? general.speedPitchMode }
    var varispeedRate: Float { assigned?.varispeedRate ?? general.varispeedRate }

    var playbackRate: Float {
        get { assigned?.rate ?? general.playbackRate }
        nonmutating set { edit(own: { $0.setRate(newValue) }, general: { $0.playbackRate = newValue }) }
    }

    var pitchSemitones: Int {
        get { assigned?.pitchSemitones ?? general.pitchSemitones }
        nonmutating set { edit(own: { $0.setPitchSemitones(newValue) }, general: { $0.pitchSemitones = newValue }) }
    }

    func setSpeedPitchMode(_ mode: PlaybackSpeedPitchMode) {
        edit(own: { $0.setMode(mode) }, general: { $0.setSpeedPitchMode(mode) })
    }

    func setVarispeed(percentChange: Double) {
        edit(
            own: { $0.setVarispeedRate(VarispeedPolicy.rate(forPercentChange: percentChange)) },
            general: { $0.setVarispeed(percentChange: percentChange) }
        )
    }

    func setVarispeed(semitones: Int) {
        edit(
            own: { $0.setVarispeedRate(VarispeedPolicy.rate(forSemitones: semitones)) },
            general: { $0.setVarispeed(semitones: semitones) }
        )
    }

    func setVarispeed(speedPercent: Double) {
        edit(
            own: { $0.setVarispeedRate(VarispeedPolicy.rate(forSpeedPercent: speedPercent)) },
            general: { $0.setVarispeed(speedPercent: speedPercent) }
        )
    }

    func resetVarispeed() {
        edit(own: { $0.setVarispeedRate(VarispeedPolicy.defaultRate) }, general: { $0.resetVarispeed() })
    }

    func resetActiveSpeedAndPitch() {
        edit(own: { $0.resetActiveMode() }, general: { $0.resetActiveSpeedAndPitch() })
    }

    /// 这首歌有自己的值就改它自己的,用着歌单、专辑的就改那一份,否则改通用值。后两种让播放器记下改之前是多少
    /// (接着打开「只用于这首歌」时要放回去)。
    private func edit(own changeOwn: (inout MusicSpeedPitch) -> Void, general changeGeneral: (PlaybackSettingsStore) -> Void) {
        if let song = player.currentSong, var values = own {
            changeOwn(&values)
            player.songSpeedPitchStore.set(values, for: player.songForSpeedPitchRecord(song))
        } else {
            let before = player.baseSpeedPitch
            if let collection {
                var values = before
                changeOwn(&values)
                player.songSpeedPitchStore.set(values, for: collection)
            } else {
                changeGeneral(general)
            }
            player.noteBaseSpeedPitchAdjusted(from: before)
        }
    }
}
