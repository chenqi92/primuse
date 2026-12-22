import PrimuseKit
import SwiftUI

/// 「播放页按钮」里一颗按钮放在哪种地方:各处原来的画法不同,照各自原样画。
enum NowPlayingControlStyle: Equatable {
    /// 竖屏最下面那排:只有图标,三级灰。
    case bar
    /// iPad 横屏左栏最下面那排:只有图标,二级灰。
    case wideBar
    /// 传输键两端:和随机、循环同一种写法,开着时垫强调色的圆。
    case edge
    /// 歌名旁:和心形同一种写法。
    case header
    /// 手机横屏顶上那排玻璃圆钮。
    case glass
    /// iPhone Duo 竖栏那一列,按钮边长随那一列缩放。
    case column(CGFloat)
    /// 全屏效果页右上角:和效果页自己的玻璃圆钮同一种画法,颜色跟那一页的墨色。
    case effectGlass(ink: Color)
    /// 全屏效果页底部播放胶囊里播放键两侧:和上一首、下一首同一种画法。
    case effectPill(ink: Color)

    /// 全屏效果页上的按钮(右上角、播放胶囊两侧、胶囊下面那一排)。
    var isOnFullscreenEffectPage: Bool {
        switch self {
        case .effectGlass, .effectPill: true
        case .bar, .wideBar, .edge, .header, .glass, .column: false
        }
    }

    /// 点队列键直接弹出半屏的「接下来播放」,不走分栏右栏。
    var opensQueueSheet: Bool {
        switch self {
        case .wideBar, .effectGlass, .effectPill: true
        default: false
        }
    }

    /// 按钮自己的点按区;玻璃圆钮与竖栏那一列由图标自己定大小。
    var fixedFrame: CGFloat? {
        switch self {
        case .bar, .wideBar, .edge, .header: 44
        case .effectPill: 38
        case .glass, .column, .effectGlass: nil
        }
    }
}

/// 一颗可换按钮此刻的样子。
struct NowPlayingControlFace {
    var symbol: String
    var label: String
    var isActive = false
    /// 开着时的颜色;nil 用强调色。
    var activeTint: Color?
    /// 读屏要读「开 / 关」的开关类按钮。
    var isToggle = false
    /// 没有正在放的歌时置灰。
    var requiresSong = false
}

/// 页面上那颗按钮因模式暂时用不了时点出来的说明;能一键解决的(切到音效输出)给按钮。
struct NowPlayingControlNotice: Equatable {
    var title: String
    var message: String
    var offersEffectsOutput = false
    var panelAfterSwitch: NowPlayingAudioPanel?
}
