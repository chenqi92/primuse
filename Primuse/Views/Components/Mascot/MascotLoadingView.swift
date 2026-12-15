import PrimuseKit
import SwiftUI
#if os(iOS)
import UIKit
#endif

/// 现在选没选「萌宠」图标（整页加载小猴的入口，见 `MascotIconPolicy`；冷启动开场不看它）。
///
/// - iOS 按系统的 `alternateIconName` 判断；顺带读一下 `AppIconService` 的当前图标，
///   界面在换图标之后跟着刷新（加载动画和设置里的说明立即按新状态显示）。
/// - Mac 读 App 自己存的图标偏好。
/// - 调试构建可以用 `PRIMUSE_DEBUG_MASCOT_ICON=1` 直接当作已选萌宠图标，录屏用；正式版没有这个开关。
@MainActor
enum MascotIconSelection {
    static var isSelected: Bool {
        if isForcedForDebugging { return true }
        #if os(iOS)
        _ = AppIconService.shared.currentIconID
        return MascotIconPolicy.isMascotIcon(UIApplication.shared.alternateIconName)
        #elseif os(macOS)
        return MascotIconPolicy.isMascotIcon(MacUIPreferences.shared.appIconID)
        #else
        return false
        #endif
    }

    static var isForcedForDebugging: Bool {
        #if DEBUG
        ProcessInfo.processInfo.environment["PRIMUSE_DEBUG_MASCOT_ICON"] == "1"
        #else
        false
        #endif
    }
}

/// 小猴两张姿势图的画布与锚点。两张图画布一样大（754×900），已经按头对齐、脚底在同一条地面线上，
/// 换图时位置不动，直接换。
enum MascotArt {
    static let canvasWidth: CGFloat = 754
    static let canvasHeight: CGFloat = 900
    static let aspect: CGFloat = canvasWidth / canvasHeight
    /// 地面线 y≈881：压扁、摇摆都以底边中点为轴。
    static let groundAnchor = UnitPoint(x: 0.5, y: 881 / 900)
    /// 坐姿（P2）左右耳罩外沿，音符从这里冒出来（画布比例）。
    static let leftEarCup = CGPoint(x: 130.0 / 754, y: 450.0 / 900)
    static let rightEarCup = CGPoint(x: 630.0 / 754, y: 420.0 / 900)
    /// 坐姿两只脚掌的落点（落地灰尘从这里冒）。
    static let leftFoot = CGPoint(x: 255.0 / 754, y: 881.0 / 900)
    static let rightFoot = CGPoint(x: 500.0 / 754, y: 881.0 / 900)
    /// 音符的玫红。
    static let noteColor = Color(.sRGB, red: 0xE8 / 255.0, green: 0x33 / 255.0, blue: 0x8A / 255.0, opacity: 1)

    static func imageName(_ pose: MascotPose) -> String {
        switch pose {
        case .jump: "MascotJump"
        case .listen: "MascotListen"
        }
    }
}

/// 摆在画布上的小猴：一张姿势图加上冒出来的音符。尺寸按画布高度（点）给。
struct MascotStage: View {
    let height: CGFloat
    let pose: MascotPose
    var scaleX: Double = 1
    var scaleY: Double = 1
    var tilt: Double = 0
    var notes: [MascotNote] = []

    var body: some View {
        let width = height * MascotArt.aspect
        ZStack(alignment: .topLeading) {
            figure
            ForEach(notes, id: \.beat) { note in
                MascotNoteGlyph(note: note, canvasHeight: height)
                    .position(MascotNoteGlyph.position(of: note, width: width, height: height))
            }
        }
        .frame(width: width, height: height)
    }

    private var figure: some View {
        Image(MascotArt.imageName(pose))
            .resizable()
            .interpolation(.high)
            .scaledToFit()
            .scaleEffect(x: scaleX, y: scaleY, anchor: MascotArt.groundAnchor)
            .rotationEffect(.degrees(tilt), anchor: MascotArt.groundAnchor)
    }
}

/// 一个音符：`music.note` 与 `music.quarternote.3` 交替，放大、上飘、淡出。
struct MascotNoteGlyph: View {
    let note: MascotNote
    let canvasHeight: CGFloat

    var body: some View {
        Image(systemName: note.beat.isMultiple(of: 2) ? "music.note" : "music.quarternote.3")
            .font(.system(size: canvasHeight * 0.13, weight: .bold))
            .foregroundStyle(MascotArt.noteColor)
            .scaleEffect(note.scale)
            .rotationEffect(.degrees(note.side == .left ? -12 * note.rise : 12 * note.rise))
            .opacity(note.opacity)
    }

    /// 从耳罩外沿往外、往上飘：左边的往左上，右边的往右上。
    static func position(of note: MascotNote, width: CGFloat, height: CGFloat) -> CGPoint {
        let origin = note.side == .left ? MascotArt.leftEarCup : MascotArt.rightEarCup
        let drift = (note.side == .left ? -0.10 : 0.10) * note.rise
        let rise = 0.30 * note.rise
        return CGPoint(x: (origin.x + drift) * width, y: (origin.y - rise) * height)
    }
}

/// 加载中的小猴：坐着扶耳机左右摇、两边耳罩交替冒音符；「减弱动态效果」时不动，只做透明度呼吸。
private struct MascotGrooveFigure: View {
    let height: CGFloat
    let isAnimated: Bool
    @State private var start = Date()

    var body: some View {
        // 摇摆按 30 帧画就够顺；静止时只是很慢的透明度变化。
        TimelineView(.animation(minimumInterval: isAnimated ? 1.0 / 30.0 : 1.0 / 15.0)) { context in
            let elapsed = context.date.timeIntervalSince(start)
            if isAnimated {
                MascotStage(height: height, pose: .listen,
                            tilt: MascotGroove.tilt(at: elapsed),
                            notes: MascotGroove.notes(at: elapsed))
            } else {
                MascotStage(height: height, pose: .listen)
                    .opacity(MascotGroove.breathingOpacity(at: elapsed))
            }
        }
    }
}

/// 整页加载（约 120pt）和比较明显的区块加载（约 72pt）用的小猴。
///
/// 没选「萌宠」图标、或者「萌宠动画」关着时原样显示 `fallback`（默认是系统的转圈），和改动前一样；
/// 萌宠模式里先等 `reveal` 的时长再露面，很快就加载完的不会一闪而过。说明文字照旧显示在小猴下面。
struct MascotLoadingView<Fallback: View>: View {
    enum Size {
        case page
        case section

        var height: CGFloat {
            switch self {
            case .page: 120
            case .section: 72
            }
        }
    }

    private let size: Size
    private let caption: Text?
    private let reveal: MascotLoadingReveal
    private let fallback: Fallback

    @AppStorage(MascotMotionPreferences.storageKey)
    private var isEnabled = MascotMotionPreferences.enabledByDefault
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isRevealed = false

    init(
        _ size: Size = .page,
        caption: Text? = nil,
        reveal: MascotLoadingReveal = .standard,
        @ViewBuilder fallback: () -> Fallback
    ) {
        self.size = size
        self.caption = caption
        self.reveal = reveal
        self.fallback = fallback()
    }

    var body: some View {
        let mode = MascotMotionMode.resolve(isMascotIconSelected: MascotIconSelection.isSelected,
                                            isEnabled: isEnabled, reduceMotion: reduceMotion)
        if mode == .off {
            fallback
        } else {
            mascot
        }
    }

    private var mascot: some View {
        VStack(spacing: size == .page ? 12 : 8) {
            // 露面之前只占位，不跑动画。
            if isRevealed {
                MascotGrooveFigure(height: size.height, isAnimated: !reduceMotion)
                    .transition(.opacity)
            } else {
                Color.clear.frame(width: size.height * MascotArt.aspect, height: size.height)
            }
            if let caption {
                caption
                    .font(size == .page ? .subheadline : .caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .opacity(isRevealed ? 1 : 0)
            }
        }
        .animation(.easeOut(duration: 0.2), value: isRevealed)
        .task {
            try? await Task.sleep(for: .seconds(reveal.delay))
            guard !Task.isCancelled else { return }
            isRevealed = true
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(caption ?? Text("mascot_loading_label"))
    }
}

extension MascotLoadingView where Fallback == ProgressView<EmptyView, EmptyView> {
    /// 关掉动画时回到系统的转圈。
    init(_ size: Size = .page, caption: Text? = nil, reveal: MascotLoadingReveal = .standard) {
        self.init(size, caption: caption, reveal: reveal) { ProgressView() }
    }
}
