import Testing
@testable import PrimuseKit

/// AI 分离默认用 HTDemucs,「保留和声」打开才换成和声模型;分离、缓存键、下载和检查更新都只认选中的那一个。
@Suite("AI vocal separation model choice")
struct KaraokeSeparationModelTests {
    @Test func demucsIsTheDefaultAndHarmonyIsOptIn() {
        #expect(KaraokeSeparationModel.selected(keepsHarmonies: false) == .demucs)
        #expect(KaraokeSeparationModel.selected(keepsHarmonies: true) == .harmony)
    }

    @Test func devicesWithOnlyTheHarmonyModelKeepUsingItUntilTheyChoose() {
        #expect(KaraokeSeparationModel.defaultKeepsHarmonies(demucsInstalled: false, harmonyInstalled: true))
        #expect(!KaraokeSeparationModel.defaultKeepsHarmonies(demucsInstalled: true, harmonyInstalled: true))
        #expect(!KaraokeSeparationModel.defaultKeepsHarmonies(demucsInstalled: true, harmonyInstalled: false))
        #expect(!KaraokeSeparationModel.defaultKeepsHarmonies(demucsInstalled: false, harmonyInstalled: false))
    }

    @Test func eachChoiceLoadsAndDownloadsItsOwnPack() {
        let demucs = KaraokeSeparationModel.selected(keepsHarmonies: false)
        #expect(demucs.assetPackID == "KaraokeVocalModel")
        #expect(demucs.modelDirectory == "HTDemucsVocals.mlmodelc")
        let harmony = KaraokeSeparationModel.selected(keepsHarmonies: true)
        #expect(harmony.assetPackID == "KaraokeHarmonyModel")
        #expect(harmony.modelDirectory == "PrimuseKaraokeHarmony.mlmodelc")
        #expect(demucs.approximateDownloadBytes == 80_000_000)
        #expect(harmony.approximateDownloadBytes == 26_000_000)
    }

    @Test func stemCacheKeysMatchEarlierBuildsAndNeverCrossModels() {
        let demucs = KaraokeSeparationModel.demucs
        let harmony = KaraokeSeparationModel.harmony
        // 和以前写进缓存的键一样:之前分好的人声轨换回这个模型时照样能用。
        #expect(demucs.stemCacheVersion(installedPackVersion: 0) == "htdemucs4-fp16-v1")
        #expect(demucs.stemCacheVersion(installedPackVersion: 1) == "htdemucs4-fp16-v1")
        #expect(demucs.stemCacheVersion(installedPackVersion: 3) == "htdemucs4-fp16-v3")
        #expect(harmony.stemCacheVersion(installedPackVersion: 0) == "harmony-conformer-fp16-v1-p1")
        #expect(harmony.stemCacheVersion(installedPackVersion: 2) == "harmony-conformer-fp16-v1-p2")
        let versions = 0...4
        let demucsKeys = Set(versions.map { demucs.stemCacheVersion(installedPackVersion: $0) })
        let harmonyKeys = Set(versions.map { harmony.stemCacheVersion(installedPackVersion: $0) })
        #expect(demucsKeys.isDisjoint(with: harmonyKeys))
    }

    @Test func onlyTheChosenModelReportsAnUpdate() {
        // 只装了 HTDemucs、云端也有和声模型:「保留和声」关着只问 HTDemucs,版本没变就没有更新。
        #expect(KaraokeSeparationModel.selected(keepsHarmonies: false).assetPackID == "KaraokeVocalModel")
        #expect(!KaraokeSeparationModel.hasCloudUpdate(isInstalled: true, installedVersion: 2, cloudVersion: 2, isUpdating: false))
        // 选中的模型不在本机:那是还没下载,不算有更新。
        #expect(!KaraokeSeparationModel.hasCloudUpdate(isInstalled: false, installedVersion: 0, cloudVersion: 1, isUpdating: false))
        #expect(!KaraokeSeparationModel.hasCloudUpdate(isInstalled: false, installedVersion: 0, cloudVersion: 1, isUpdating: true))
        // 同一个资源包云端升版,或系统报它正在更新。
        #expect(KaraokeSeparationModel.hasCloudUpdate(isInstalled: true, installedVersion: 1, cloudVersion: 2, isUpdating: false))
        #expect(KaraokeSeparationModel.hasCloudUpdate(isInstalled: true, installedVersion: 0, cloudVersion: 1, isUpdating: true))
        // 本机还没记下版本:不凭云端版本猜。
        #expect(!KaraokeSeparationModel.hasCloudUpdate(isInstalled: true, installedVersion: 0, cloudVersion: 3, isUpdating: false))
        // 云端查不到这个资源包。
        #expect(!KaraokeSeparationModel.hasCloudUpdate(isInstalled: true, installedVersion: 1, cloudVersion: nil, isUpdating: true))
    }
}
