import Foundation
import Testing

@testable import PrimuseKit

@Suite("Sing-along button on the player page (#595)")
struct KaraokeSingAlongControlPolicyTests {
    private func tap(
        enabled: Bool = false,
        model: KaraokeSingAlongModelStatus = .ready,
        availability: KaraokeSingAlongAvailability = .available
    ) -> KaraokeSingAlongPolicy.ControlTap {
        KaraokeSingAlongPolicy.controlTap(isEnabled: enabled, model: model, availability: availability)
    }

    @Test("A tap switches sing-along on and off once the model is here")
    func togglesWhenReady() {
        #expect(tap() == .toggle)
        #expect(tap(enabled: true) == .toggle)
        // 正在下载时打开也不用再问:下载早就同意过了。
        #expect(tap(model: .downloading(0.4)) == .toggle)
        #expect(tap(enabled: true, model: .downloading(0.4)) == .toggle)
    }

    @Test("Turning on asks before the model download starts; turning off never asks")
    func confirmsTheDownloadBeforeTurningOn() {
        #expect(tap(model: .notDownloaded) == .confirmModelDownload)
        #expect(tap(model: .failed) == .confirmModelDownload)
        #expect(tap(enabled: true, model: .failed) == .toggle)
        #expect(tap(enabled: true, model: .notDownloaded) == .toggle)
    }

    @Test("With nothing or no song playing, a tap still switches the preference")
    func notApplicableStillToggles() {
        #expect(tap(availability: .notApplicable) == .toggle)
        #expect(tap(enabled: true, availability: .notApplicable) == .toggle)
        #expect(tap(model: .notDownloaded, availability: .notApplicable) == .confirmModelDownload)
    }

    @Test("While the current playback can't use it, a tap explains why instead of switching")
    func explainsWhenTheOriginalWouldPlay() {
        let reasons: [KaraokeSingAlongAvailability] = [
            .appleMusic, .casting, .highFidelityOutput, .spatialAudio, .unsupportedPlayback, .unsupportedSystem,
        ]
        for reason in reasons {
            #expect(tap(availability: reason) == .explain(reason))
            #expect(tap(enabled: true, availability: reason) == .explain(reason))
            // 要先下载模型也一样:先说清楚这首为什么用不了。
            #expect(tap(model: .notDownloaded, availability: reason) == .explain(reason))
        }
    }

    @Test("Only real songs that can't use sing-along keep the original vocal")
    func keepsOriginalVocal() {
        #expect(!KaraokeSingAlongAvailability.available.keepsOriginalVocal)
        #expect(!KaraokeSingAlongAvailability.notApplicable.keepsOriginalVocal)
        let reasons: [KaraokeSingAlongAvailability] = [
            .appleMusic, .casting, .highFidelityOutput, .spatialAudio, .unsupportedPlayback, .unsupportedSystem,
        ]
        for reason in reasons {
            #expect(reason.keepsOriginalVocal)
        }
    }

    @Test("A device that can't get the model explains that first")
    func unsupportedSystemExplains() {
        #expect(tap(model: .unsupportedSystem) == .explain(.unsupportedSystem))
        #expect(tap(enabled: true, model: .unsupportedSystem) == .explain(.unsupportedSystem))
        #expect(tap(model: .unsupportedSystem, availability: .appleMusic) == .explain(.unsupportedSystem))
    }
}
