import Foundation

extension StreamResolverRegistry {
    /// `supportedTypes` 的同步可读版,供 UI(非 async 上下文)判断源能否在 TV 播放。
    /// 电视端能播的类型。`appleMusicLibrary`(macOS iTunesLibrary 源)与 `fnos`
    /// 没有实现。`appleMusic` 不经本注册表:它是 DRM 流,由 MusicKit 的
    /// `ApplicationMusicPlayer` 直接播放(见 `AppleMusicTVPlaybackPolicy`),
    /// 所以 `supportedTypes` 里没有它,这里却要算可播。
    /// 新增源类型时,这里与 init 一起更新。
    public nonisolated static let tvSupportedTypes: Set<MusicSourceType> =
        Set(MusicSourceType.allCases).subtracting([.appleMusicLibrary, .fnos])
}
