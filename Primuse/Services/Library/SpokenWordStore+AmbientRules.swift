import Foundation
import PrimuseKit

// 「自动归为环境音」的规则(#586),以及按整首歌判断类别的几个入口。
//
// 规则存在 UserDefaults 的 `AmbientSoundRules.storageKey` 里,经 `CloudKVSSync` 的普通键同步:整份覆盖,
// 后写的赢;iCloud 设置同步关着时只存本机(和别的同步设置一样)。老版本不读这个键。
// 规则一变(本机保存、别的设备同步来、扫码直传到电视),都走改目录标签那一条重分类的路:
// `scheduleFolderTagReclassification()` → `.primuseSpokenWordClassificationDidChange` → 曲库整库重分。
extension SpokenWordStore {
    // MARK: - Classification by whole song

    func kind(for song: Song) -> ListeningContentKind {
        classificationSnapshot.kind(of: song)
    }

    /// The kind the song falls back to once its own correction is removed:
    /// folder tags and ambient rules count, so "mark as music" inside a tagged
    /// folder or on a song a rule matches must store an explicit correction
    /// rather than clear one.
    func inferredKind(for song: Song) -> ListeningContentKind {
        classificationSnapshot.inferredKind(of: song)
    }

    func move(_ songs: [Song], to kind: ListeningContentKind) {
        let inputs = classificationSnapshot
        var corrected: [String] = []
        var inferred: [String] = []
        for song in songs {
            if inputs.inferredKind(of: song) == kind { inferred.append(song.id) } else { corrected.append(song.id) }
        }
        setKind(kind, forSongIDs: corrected)
        setKind(nil, forSongIDs: inferred)
    }

    // MARK: - Ambient rules

    /// 启动时读回本机存的规则,并登记 iCloud 键值同步。测试实例(带 `storeURL`)只在内存里。
    func startAmbientRules() {
        guard syncsThroughICloud else { return }
        ambientRules = AmbientSoundRules.decode(UserDefaults.standard.data(forKey: AmbientSoundRules.storageKey))
        CloudKVSSync.shared.register(key: AmbientSoundRules.storageKey) { [weak self] in
            // 登记时会当场回调一次(`shared` 还在建),所以一律放到下一轮再读。
            Task { @MainActor [weak self] in self?.reloadAmbientRules() }
        }
    }

    /// 别的设备同步来、扫码直传写进来的规则:和手上的不一样才重分。
    func reloadAmbientRules() {
        let stored = AmbientSoundRules.decode(UserDefaults.standard.data(forKey: AmbientSoundRules.storageKey))
        guard stored != ambientRules else { return }
        plog("Ambient rules arrived: \(stored.ruleCount) rule(s)")
        adoptAmbientRules(stored)
    }

    /// 保存编辑器里的规则(先去掉草稿行、空组)。空规则就是删掉。
    func setAmbientRules(_ rules: AmbientSoundRules) {
        let saved = rules.sanitizedForSave()
        guard saved != ambientRules else { return }
        if syncsThroughICloud {
            let defaults = UserDefaults.standard
            if let data = saved.storedData() {
                defaults.set(data, forKey: AmbientSoundRules.storageKey)
            } else {
                defaults.removeObject(forKey: AmbientSoundRules.storageKey)
            }
            CloudKVSSync.shared.markChanged(key: AmbientSoundRules.storageKey)
        }
        plog("Ambient rules saved: \(saved.ruleCount) rule(s)")
        adoptAmbientRules(saved)
    }

    private func adoptAmbientRules(_ rules: AmbientSoundRules) {
        ambientRules = rules
        // 修订号与分类快照跟着变(看分类的缓存按 `nonProgressRevision` 失效);规则本身不进有声同步文档。
        didChange(cloud: nil)
        scheduleFolderTagReclassification()
    }
}
