import Foundation
import PrimuseKit

extension MusicIntelligenceService {
    /// 兑换 AI 额度兑换码。码先在本机规范一遍,格式不对直接报,不占中转的输错次数;
    /// 成功后重读额度与各项内置功能的开放情况(新套餐可能多给了功能)。
    func redeemBuiltInAICode(_ raw: String) async throws -> AIRedeemCode.Redemption {
        guard let body = AIRedeemCode.normalized(raw) else { throw AIRedeemCode.Failure.malformed }
        guard canRefreshBuiltInQuota else { throw AIRedeemCode.Failure.unavailable }
        let redemption = try await primuseRelayClient.redeemCode(body: body)
        await refreshBuiltInQuota(force: true)
        await refreshBuiltInTranscriptionOffer(force: true)
        await refreshBuiltInTranscriptGenerationOffer(force: true)
        await refreshLyricAlignmentOffer()
        return redemption
    }

    func canAlignLyrics(of song: Song) -> Bool {
        builtInLyricAlignmentOffered && settingsStore.primuseAIEnabled && settingsStore.hasBuiltInAIConsent
            && isBuiltInRelaySupported
            && AIAvailabilityPolicy.decision(for: .bundledRemote, regionContext: regionAvailability.context).isAllowed
            && song.sourceID != AppleMusicLibraryIdentity.sourceID && song.cueSheetPath == nil
            && song.duration > 0 && song.duration <= 600
    }

    var builtInTranscriptGenerationState: TranscriptGenerationCloudState {
        guard settingsStore.primuseAIEnabled, settingsStore.hasBuiltInAIConsent else { return .builtInAIOff }
        guard isBuiltInRelaySupported else { return .deviceUnsupported }
        guard AIAvailabilityPolicy.decision(
            for: .bundledRemote,
            regionContext: regionAvailability.context
        ).isAllowed else { return .regionRestricted }
        if builtInTranscriptGenerationNotInPlan { return .notInPlan }
        return builtInTranscriptGenerationOffered ? .ready : .notOffered
    }
}
