#if os(iOS)
import PrimuseKit
import UIKit

extension CarPlaySceneDelegate {
    struct NowPlayingButtonSignature: Equatable {
        let topAction: CarPlayTopRightAction
        let topRightAudioInfoStyle: CarPlayTopRightAudioInfoStyle
        let minimal: Bool
        let actions: [CarPlayNowPlayingAction]
        let songID: String?
        let isLiveRadio: Bool
        let isSpokenWord: Bool
        let shuffle: Bool
        let repeatMode: RepeatMode
        let liked: Bool
        let likeStyle: LikeSymbolStyle
        let rate: Float
        let voiceBoostEnabled: Bool
        let canToggleRadioVoiceBoost: Bool
        let smartSpeedLevel: SmartSpeedLevel
        let skipBackward: Int
        let skipForward: Int
        let qualityDetails: String?
        let hasAlbum: Bool
        let hasArtist: Bool
        let hasLinkedArtists: Bool
        let scale: CGFloat
    }
}
#endif
