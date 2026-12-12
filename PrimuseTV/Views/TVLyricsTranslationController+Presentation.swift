#if os(tvOS)
import SwiftUI
import PrimuseKit

extension TVLyricsTranslationController.Activity {
    /// 播放页歌词上方的提示与翻译面板共用的一句话;nil 表示不必说。
    var statusText: String? {
        switch self {
        case .idle:
            return nil
        case .notNeeded:
            return String(localized: "lyrics_translation_not_needed")
        case .translating(.intelligent):
            return String(localized: "lyrics_translation_ai_loading")
        case .translating(.offline):
            return String(localized: "lyrics_translation_local_translating")
        case .translating(.baidu):
            return String(localized: "baidu_translate_loading")
        case .done(.baidu):
            return String(localized: "baidu_translate_success")
        case .done(.intelligent(let provider)):
            guard let provider else { return String(localized: "lyrics_translation_ai_cached") }
            return String(format: String(localized: "lyrics_translation_ai_success_format"), provider)
        case .done(.offline):
            return String(localized: "lyrics_translation_offline_done")
        case .needsModel(let pack):
            return String(
                format: String(localized: "lyrics_translation_offline_needs_pack_format"),
                String(localized: String.LocalizationValue(pack.pairsKey))
            )
        case .unsupported:
            return String(localized: "lyrics_translation_offline_unsupported")
        case .failed:
            return String(localized: "lyrics_translation_unavailable")
        }
    }

    var systemImage: String {
        switch self {
        case .idle, .notNeeded: "character.bubble"
        case .translating(.intelligent), .done(.intelligent): "sparkles"
        case .translating(.offline), .done(.offline): "character.book.closed"
        case .translating(.baidu), .done(.baidu): "character.bubble"
        case .needsModel: "arrow.down.circle"
        case .unsupported, .failed: "exclamationmark.triangle"
        }
    }

    @MainActor var tint: Color {
        switch self {
        case .done: TVColor.ok
        case .needsModel: TVColor.brand
        case .unsupported, .failed: TVColor.warn
        case .idle, .notNeeded, .translating: TVColor.textMuted
        }
    }
}

extension TVLyricsTranslationController.IntelligentIssue {
    var explanation: String {
        switch self {
        case .notReady(.needsBuiltInConsent):
            String(localized: "lyrics_translation_ai_needs_builtin_consent")
        case .notReady(.needsRemoteConsent):
            String(localized: "lyrics_translation_ai_needs_remote_consent")
        case .notReady(.noService):
            String(localized: "lyrics_translation_ai_no_service")
        case .notReady(.ready), .notReady(.regionUnavailable), .requestFailed:
            String(localized: "lyrics_translation_ai_request_failed")
        case .baidu(.notConfigured):
            String(localized: "baidu_translate_tv_needs_setup")
        case .baidu(let issue):
            issue.reason
        }
    }

    /// 播放页歌词上方那一行:没用上、改用了离线翻译包。
    var fellBackText: String {
        switch self {
        case .baidu: String(localized: "baidu_translate_tv_fell_back_offline")
        case .notReady, .requestFailed: String(localized: "lyrics_translation_ai_fell_back_offline")
        }
    }

    var systemImage: String {
        switch self {
        case .baidu: "character.bubble"
        case .notReady, .requestFailed: "sparkles"
        }
    }
}
#endif
