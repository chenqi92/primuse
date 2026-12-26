#if os(iOS)
import UIKit

/// Uses the public scene-geometry API to make MV fullscreen behave like a video
/// player on iPhone. The previous orientation is restored when the cover closes,
/// so the rest of the app does not get stranded in landscape.
@MainActor
enum MusicVideoOrientationController {
    private static var restoreMask: UIInterfaceOrientationMask?

    static func canRequestPhoneOrientation(
        idiom: UIUserInterfaceIdiom,
        horizontal: UIUserInterfaceSizeClass,
        vertical: UIUserInterfaceSizeClass
    ) -> Bool {
        idiom == .phone && !(horizontal == .regular && vertical == .regular)
    }

    static func enterLandscape() {
        // 宽内屏（regular × regular）不接受界面朝向请求；iPhone Plus / Pro Max 横屏为 regular × compact，允许切换。
        guard let scene = foregroundWindowScene,
              canRequestPhoneOrientation(
                idiom: UIDevice.current.userInterfaceIdiom,
                horizontal: scene.traitCollection.horizontalSizeClass,
                vertical: scene.traitCollection.verticalSizeClass
              ) else { return }

        if restoreMask == nil {
            restoreMask = mask(for: scene.interfaceOrientation)
        }
        // 设置里固定了竖屏、或者播放页按住了竖屏时，先放开横屏，否则这次请求会被系统拒掉。
        PlayerOrientationControl.beginContentOrientation(landscape: true)
        request([.landscapeLeft, .landscapeRight], in: scene)
    }

    static func enterPortrait() {
        guard let scene = foregroundWindowScene else { return }
        request(.portrait, in: scene)
    }

    static func restorePreviousOrientation() {
        PlayerOrientationControl.endContentOrientation()
        guard let restoreMask else { return }
        defer { self.restoreMask = nil }
        guard let scene = foregroundWindowScene,
              canRequestPhoneOrientation(
                idiom: UIDevice.current.userInterfaceIdiom,
                horizontal: scene.traitCollection.horizontalSizeClass,
                vertical: scene.traitCollection.verticalSizeClass
              ) else { return }
        request(restoreMask, in: scene)
    }

    private static var foregroundWindowScene: UIWindowScene? {
        let applicationScenes = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .filter {
                $0.activationState == .foregroundActive
                    && $0.session.role == .windowApplication
            }
        // CarPlay and external-display scenes can be foreground-active at the
        // same time as the phone. Only the main application scene may receive
        // phone orientation requests; prefer its key window when available.
        return applicationScenes.first { $0.keyWindow != nil }
            ?? applicationScenes.first
    }

    private static func mask(for orientation: UIInterfaceOrientation) -> UIInterfaceOrientationMask {
        switch orientation {
        case .landscapeLeft: return .landscapeLeft
        case .landscapeRight: return .landscapeRight
        case .portraitUpsideDown: return .portraitUpsideDown
        default: return .portrait
        }
    }

    private static func request(_ orientations: UIInterfaceOrientationMask, in scene: UIWindowScene) {
        // 系统拒绝请求时在后台队列回调:闭包不能沿用外面的主线程隔离,否则运行时的隔离检查当场崩溃。
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: orientations)) { @Sendable error in
            plog("⚠️ MV orientation request failed: \(error.localizedDescription)")
        }
    }
}
#endif
