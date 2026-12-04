import PrimuseKit
import SwiftUI

// iPhone Duo 这类有系统竖栏的设备上,播放页排进竖栏那一列的按钮(`NowPlayingView.barToolColumn`)与它的开关。
// 判定在 Kit 的 `NowPlayingBarToolColumnPolicy`,这里只把它换成 SwiftUI 的边,并放那一列用到的几个小类型。

/// 播放页这副构图上竖栏那一列怎么摆(`NowPlayingBarToolColumnPolicy.Placement` 换成 SwiftUI 的边)。
struct NowPlayingBarToolColumnLayout: Equatable {
    /// 那一列排在哪一侧;nil 是不排,按钮在播放页本体里。
    var column: HorizontalEdge?
    /// 播放器本体让开哪一侧的竖栏;nil 是整屏居中、只让开遮挡区。
    var keepsClearOf: HorizontalEdge?

    static let unplaced = NowPlayingBarToolColumnLayout(column: nil, keepsClearOf: nil)

    init(column: HorizontalEdge?, keepsClearOf: HorizontalEdge?) {
        self.column = column
        self.keepsClearOf = keepsClearOf
    }

    init(_ placement: NowPlayingBarToolColumnPolicy.Placement) {
        self.init(column: placement.column?.horizontalEdge, keepsClearOf: placement.keepsClearOf?.horizontalEdge)
    }
}

extension NowPlayingBarToolColumnPolicy.Side {
    init(_ edge: HorizontalEdge) {
        self = edge == .leading ? .leading : .trailing
    }

    var horizontalEdge: HorizontalEdge {
        self == .leading ? .leading : .trailing
    }
}

extension NowPlayingArrangement {
    /// 交给 `NowPlayingBarToolColumnPolicy` 的那一种排法。
    var barToolColumnArrangement: NowPlayingBarToolColumnPolicy.Arrangement {
        switch self {
        case .split: .split
        case .tabletop: .tabletop
        }
    }
}

/// 「更多」菜单里那个快捷开关(和「播放页样式与按钮」里那一项同一个键,`NowPlayingBarToolColumnPolicy`)。
/// 只在这副构图本来能排那一列时出现;拨了直接生效,那一列收起或排回竖栏。
struct NowPlayingBarToolColumnMenuToggle: View {
    @Binding var isOn: Bool
    /// 竖栏在哪一侧,图标跟着它。
    let side: HorizontalEdge

    var body: some View {
        Toggle(isOn: $isOn) {
            Label(String(localized: "player_bar_tool_column"), systemImage: side == .leading ? "sidebar.leading" : "sidebar.trailing")
        }
        .accessibilityIdentifier("nowPlaying.more.barToolColumn")
    }
}

/// iPhone Duo 竖栏那一列里的一颗：只有图标，玻璃底是整组共用的胶囊（和系统竖栏一样）；
/// 选中时图标换成强调色，下面垫一个淡淡的圆。
struct NowPlayingBarColumnIcon: View {
    var symbol: String
    var appearance: NowPlayingAppearance
    var size: CGFloat
    var tint: Color? = nil
    var isSelected = false

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size * 0.4, weight: .semibold))
            .foregroundStyle(isSelected ? (tint ?? appearance.primary) : appearance.primary.opacity(0.86))
            .frame(width: size, height: size)
            .background {
                if isSelected {
                    Circle().fill(appearance.primary.opacity(appearance.isLight ? 0.1 : 0.16))
                }
            }
            .contentShape(Circle())
    }
}

/// iPhone Duo 竖栏那一列按钮放不下时收进「更多」的几颗(按收走的先后:锁、全屏效果、喜欢)。
struct NowPlayingBarColumnOverflow: Equatable {
    var lock = false
    var effect = false
    var like = false

    var isEmpty: Bool { !lock && !effect && !like }
}

/// 竖屏播放页的左右让位(见 `NowPlayingView.portraitInsets`)。普通设备只有两侧安全区,
/// 系统竖栏的设备(iPhone Duo)整屏居中,只让开遮挡区。
struct NowPlayingPortraitInsets: Equatable {
    /// 整列两侧。
    var containerLeading: CGFloat
    var containerTrailing: CGFloat
    /// 方形封面边长。
    var artworkSize: CGFloat
    /// MV 画面的宽度上限(整屏居中时不碰遮挡区)。
    var mediaWidthLimit: CGFloat
    /// 封面下面几行两边各多让的(灵动岛长到这段高度时)。
    var rows: CGFloat
    /// 歌词模式里歌词与顶栏在遮挡那一侧让的。
    var lyricsLeading: CGFloat
    var lyricsTrailing: CGFloat
    /// 沉浸歌词:歌词区从遮挡区下沿以下才开始(整屏居中,不为整条竖栏让位),顶上那排圆钮在遮挡那侧让开。
    var immersiveContentTop: CGFloat = 0
    var immersiveTopRowLeading: CGFloat = 0
    var immersiveTopRowTrailing: CGFloat = 0
    /// 铺满封面在这块画布两侧之外还要伸出去多宽:iPhone Duo 内屏分栏时左栏外面让出的那条竖栏,
    /// 封面要一直画到屏幕边。别处都是 0(这块画布本来就到屏幕边)。
    var artworkOuterLeading: CGFloat = 0
    var artworkOuterTrailing: CGFloat = 0

    func extendingArtwork(leading: CGFloat, trailing: CGFloat) -> NowPlayingPortraitInsets {
        var insets = self
        insets.artworkOuterLeading = leading
        insets.artworkOuterTrailing = trailing
        return insets
    }
}
