import Foundation

extension AppServices {
    /// 退到后台时交给 Palveni Connect 计时关隧道;到点时还在放歌或扫描就不关。
    func palveniConnectSceneDidEnterBackground() {
        PalveniConnectService.shared.sceneDidEnterBackground { [playerService, scanService] in
            playerService.isPlaybackActive || scanService.hasActiveScans
        }
    }
}
