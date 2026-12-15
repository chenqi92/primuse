#if os(iOS)
import PrimuseKit
import QuartzCore
import SwiftUI
import UIKit

/// 播放页展开、收起与跟手拖动的原生图层舞台：
/// 直接在 UIKit / Core Animation 图层上驱动位移、缩放、高度裁剪（`clipsToBounds` + 连续硬件圆角 `cornerCurve = .continuous`）
/// 与透明度，不在 80–120Hz 动画帧中触发任何 SwiftUI `ViewModifier` 求值或整屏 `CAShapeLayer` 路径离屏遮罩光栅化。
/// 下层页面后退与封面起落也只改图层属性。
final class PlayerOverlayMorphStageView: UIView {
    /// 下层页面往后缩时露出来的黑边与上沿两个圆角。
    private let recessionView = UIView()
    private let recessionTopEdge = UIView()
    private let recessionLeadingEdge = UIView()
    private let recessionTrailingEdge = UIView()
    private let recessionLeftCorner = UIImageView(image: PlayerOverlayMorphStageView.recessionCornerImage)
    private let recessionRightCorner = UIImageView(image: PlayerOverlayMorphStageView.recessionCornerImage)
    /// 下层标签页所在的那一层容器：缩的是它的 `sublayerTransform`。
    private weak var recessionHost: UIView?
    private weak var bottomTabBar: UITabBar?
    private var recessionHostAttempted = false
    private let backdropView = UIView()
    private let cardClipView = UIView()
    private let cardFillView = UIView()
    private weak var hostedContentView: UIView?
    private var lastLaidOutSize: CGSize = .zero
    private var lastProgress: CGFloat = 0
    private var lastOffset: CGSize = .zero
    private var lastCapsule: CGRect = .zero
    private var lastIsIdle = true
    /// 迷你条缩略图在容器里的位置与圆角。
    var miniArtworkFrame: CGRect = .zero
    var miniArtworkCornerRadius: CGFloat = 6
    private var flightArtwork: NowPlayingCardArtworkStageView?
    private var flightAttempted = false
    private let grabbers = NSHashTable<UIView>.weakObjects()
    private var grabberOpacity: CGFloat = 1

    func registerGrabber(_ view: UIView) {
        grabbers.add(view)
        view.alpha = grabberOpacity
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear

        recessionView.backgroundColor = .clear
        recessionView.isUserInteractionEnabled = false
        recessionView.isHidden = true
        for edge in [recessionTopEdge, recessionLeadingEdge, recessionTrailingEdge] {
            edge.backgroundColor = .black
            recessionView.addSubview(edge)
        }
        recessionRightCorner.transform = CGAffineTransform(scaleX: -1, y: 1)
        recessionView.addSubview(recessionLeftCorner)
        recessionView.addSubview(recessionRightCorner)
        addSubview(recessionView)

        backdropView.backgroundColor = .black
        backdropView.isUserInteractionEnabled = false
        backdropView.isHidden = true
        backdropView.alpha = 0
        addSubview(backdropView)

        cardClipView.backgroundColor = .clear
        cardClipView.clipsToBounds = true
        cardClipView.layer.cornerCurve = .continuous
        cardClipView.layer.anchorPoint = CGPoint(x: 0, y: 0)
        addSubview(cardClipView)

        cardFillView.backgroundColor = .secondarySystemBackground
        cardFillView.isUserInteractionEnabled = false
        cardClipView.addSubview(cardFillView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func willMove(toWindow newWindow: UIWindow?) {
        super.willMove(toWindow: newWindow)
        // 舞台离开窗口时下层页面不能停在缩小的样子。
        if newWindow == nil { resetTransition() }
    }

    func resetTransition() {
        endArtworkFlight()
        flightAttempted = false
        releaseRecession()
        recessionHostAttempted = false
    }

    func installHostedView(_ contentView: UIView) {
        guard hostedContentView !== contentView else { return }
        resetTransition()
        hostedContentView?.removeFromSuperview()
        contentView.backgroundColor = .clear
        contentView.layer.anchorPoint = CGPoint(x: 0.5, y: 0)
        cardClipView.addSubview(contentView)
        hostedContentView = contentView
        lastLaidOutSize = .zero
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let size = bounds.size
        guard size.width > 0, size.height > 0 else { return }
        if size != lastLaidOutSize {
            lastLaidOutSize = size
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            recessionView.frame = CGRect(origin: .zero, size: size)
            backdropView.frame = CGRect(origin: .zero, size: size)
            cardFillView.frame = CGRect(origin: .zero, size: size)
            if let hostedContentView {
                hostedContentView.bounds = CGRect(origin: .zero, size: size)
                hostedContentView.layer.position = CGPoint(x: size.width * 0.5, y: 0)
            }
            CATransaction.commit()
            apply(progress: lastProgress, offset: lastOffset, capsule: lastCapsule, container: size, isIdle: lastIsIdle)
        }
    }

    /// `isIdle`：没有进行中的弹簧。停在铺满、没被拖开的时候才放掉下层快照（回弹越过原位时不来回重拍）。
    func apply(progress: CGFloat, offset: CGSize, capsule: CGRect, container: CGSize, isIdle: Bool = true) {
        lastProgress = progress
        lastOffset = offset
        lastCapsule = capsule
        lastIsIdle = isIdle
        let resolvedSize = container.width > 0 && container.height > 0 ? container : bounds.size
        guard resolvedSize.width > 0, resolvedSize.height > 0 else { return }

        let geometry = PlayerOverlayMorphGeometry(
            progress: progress,
            offset: offset,
            capsule: capsule,
            container: resolvedSize,
            hasCapsuleArtwork: miniArtworkFrame.width > 1 && resolvedSize.height > resolvedSize.width
        )

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        let width = resolvedSize.width
        let clipHeight = max(0, geometry.clipHeight)
        let targetBounds = CGRect(x: 0, y: 0, width: width, height: clipHeight)
        if cardClipView.bounds != targetBounds {
            cardClipView.bounds = targetBounds
        }
        let targetPosition = CGPoint(x: geometry.transform.tx, y: geometry.transform.ty)
        if cardClipView.layer.position != targetPosition {
            cardClipView.layer.position = targetPosition
        }
        let scaleTransform: CGAffineTransform =
            (abs(geometry.transform.a - 1) < 0.0005 && abs(geometry.transform.d - 1) < 0.0005)
            ? .identity
            : CGAffineTransform(scaleX: geometry.transform.a, y: geometry.transform.d)
        if cardClipView.transform != scaleTransform {
            cardClipView.transform = scaleTransform
        }

        let corners: CACornerMask = geometry.roundsTopCornersOnly
            ? [.layerMinXMinYCorner, .layerMaxXMinYCorner]
            : [.layerMinXMinYCorner, .layerMaxXMinYCorner, .layerMinXMaxYCorner, .layerMaxXMaxYCorner]
        if cardClipView.layer.maskedCorners != corners {
            cardClipView.layer.maskedCorners = corners
        }
        let radius = max(0, min(geometry.cornerRadius, clipHeight * 0.5, width * 0.5))
        if abs(cardClipView.layer.cornerRadius - radius) > 0.01 {
            cardClipView.layer.cornerRadius = radius
        }

        let hidesFill = geometry.cardFillOpacity <= 0.001
        if cardFillView.isHidden != hidesFill {
            cardFillView.isHidden = hidesFill
        }
        if !hidesFill {
            let fillAlpha = CGFloat(geometry.cardFillOpacity)
            if abs(cardFillView.alpha - fillAlpha) > 0.001 {
                cardFillView.alpha = fillAlpha
            }
        }

        if let hostedContentView {
            let contentAlpha = CGFloat(geometry.contentOpacity)
            if abs(hostedContentView.alpha - contentAlpha) > 0.001 {
                hostedContentView.alpha = contentAlpha
            }
            let innerTransform: CGAffineTransform =
                abs(geometry.contentScale - 1) < 0.0005
                ? .identity
                : CGAffineTransform(scaleX: geometry.contentScale, y: geometry.contentScale)
            if hostedContentView.transform != innerTransform {
                hostedContentView.transform = innerTransform
            }
        }

        let hidesBackdrop = geometry.coversContainerOpaque || geometry.backdropOpacity <= 0.001
        if backdropView.isHidden != hidesBackdrop {
            backdropView.isHidden = hidesBackdrop
        }
        if !hidesBackdrop {
            let backdropAlpha = CGFloat(geometry.backdropOpacity)
            if abs(backdropView.alpha - backdropAlpha) > 0.001 {
                backdropView.alpha = backdropAlpha
            }
        }

        let overallAlpha = CGFloat(geometry.overallOpacity)
        if abs(alpha - overallAlpha) > 0.001 {
            alpha = overallAlpha
        }
        let cardAlpha = CGFloat(geometry.cardOpacity)
        if abs(cardClipView.alpha - cardAlpha) > 0.001 {
            cardClipView.alpha = cardAlpha
        }

        applyRecession(geometry, progress: progress, offset: offset, size: resolvedSize, isIdle: isIdle)
        if geometry.grabberOpacity != grabberOpacity {
            grabberOpacity = geometry.grabberOpacity
            for grabber in grabbers.allObjects { grabber.alpha = grabberOpacity }
        }
        applyArtworkFlight(geometry)

        CATransaction.commit()
    }
}

/// 下层页面只改容器的 sublayerTransform，封面全程复用播放页的同一张图。
extension PlayerOverlayMorphStageView {
    fileprivate func applyRecession(
        _ geometry: PlayerOverlayMorphGeometry,
        progress: CGFloat,
        offset: CGSize,
        size: CGSize,
        isIdle: Bool
    ) {
        let recedes = geometry.isFullWidthSheet || geometry.tracksCapsuleArtwork
        let atRest = !recedes || progress <= 0.0001
            || (abs(progress - 1) < 0.0001 && offset == .zero && isIdle)
        if atRest {
            releaseRecession()
            recessionHostAttempted = false
        }
        // 横滑收起时卡片往旁边走，照旧只压暗，不缩下层页面。
        let wantsRecession = recedes && progress > 0.0001
            && !geometry.coversContainerOpaque && abs(offset.width) < 0.5
        if wantsRecession, recessionHost == nil, !recessionHostAttempted {
            recessionHostAttempted = true
            if let page = Self.underlyingPage(in: window, size: size) {
                recessionHost = page.host
                let bar = page.tabs.tabBar
                if geometry.isFullWidthSheet, !bar.isHidden, bar.window != nil,
                   CATransform3DIsIdentity(bar.layer.sublayerTransform),
                   abs(bar.convert(bar.bounds, to: window).minY - lastCapsule.maxY) < 2 {
                    bottomTabBar = bar
                }
            }
            #if DEBUG
            if FrameHitchMonitor.shared.isRunning {
                plog("🩺 player recession host=\(recessionHost.map { String(describing: type(of: $0)) } ?? "none")")
            }
            #endif
        }
        guard wantsRecession, let host = recessionHost else {
            if !recessionView.isHidden { recessionView.isHidden = true }
            return
        }
        let width = size.width
        let height = size.height
        let scale = max(geometry.recessionScale, 0.01)
        let inset = geometry.recessionTopInset
        // 以页面顶边中点为锚缩小、顶边落到 inset：sublayerTransform 绕容器的锚点作用，按锚点换算。
        let bounds = host.layer.bounds
        let anchor = CGPoint(
            x: bounds.minX + bounds.width * host.layer.anchorPoint.x,
            y: bounds.minY + bounds.height * host.layer.anchorPoint.y
        )
        let dx = (1 - scale) * (bounds.midX - anchor.x)
        let dy = inset - (1 - scale) * (anchor.y - bounds.minY)
        let transform = CATransform3DConcat(
            CATransform3DMakeScale(scale, scale, 1),
            CATransform3DMakeTranslation(dx, dy, 0)
        )
        if !CATransform3DEqualToTransform(host.layer.sublayerTransform, transform) {
            host.layer.sublayerTransform = transform
        }
        // 标签栏内容贴着播放页下沿移出和返回，不改变系统用于计算安全区的栏高和位置。
        if let bottomTabBar {
            let bottom = geometry.transform.ty + geometry.clipHeight
            let shift = geometry.isFullWidthSheet ? max(0, (bottom - inset) / scale - lastCapsule.maxY) : 0
            bottomTabBar.layer.sublayerTransform = CATransform3DMakeTranslation(0, shift, 0)
        }

        if recessionView.isHidden { recessionView.isHidden = false }
        let margin = (1 - scale) * width / 2
        let edges = (
            top: CGRect(x: 0, y: 0, width: width, height: inset),
            leading: CGRect(x: 0, y: inset, width: margin, height: height - inset),
            trailing: CGRect(x: width - margin, y: inset, width: margin, height: height - inset)
        )
        if recessionTopEdge.frame != edges.top { recessionTopEdge.frame = edges.top }
        if recessionLeadingEdge.frame != edges.leading { recessionLeadingEdge.frame = edges.leading }
        if recessionTrailingEdge.frame != edges.trailing { recessionTrailingEdge.frame = edges.trailing }
        let radius = max(geometry.recessionCornerRadius, 0)
        let corners = (
            left: CGPoint(x: margin + radius / 2, y: inset + radius / 2),
            right: CGPoint(x: width - margin - radius / 2, y: inset + radius / 2)
        )
        let cornerBounds = CGRect(x: 0, y: 0, width: radius, height: radius)
        if recessionLeftCorner.bounds != cornerBounds {
            recessionLeftCorner.bounds = cornerBounds
            recessionRightCorner.bounds = cornerBounds
        }
        if recessionLeftCorner.center != corners.left { recessionLeftCorner.center = corners.left }
        if recessionRightCorner.center != corners.right { recessionRightCorner.center = corners.right }
    }

    /// 下层页面复原：容器的 sublayerTransform 回到原样，黑边收起。
    func releaseRecession() {
        if let bottomTabBar {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            bottomTabBar.layer.sublayerTransform = CATransform3DIdentity
            CATransaction.commit()
            self.bottomTabBar = nil
        }
        if let host = recessionHost, !CATransform3DIsIdentity(host.layer.sublayerTransform) {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            host.layer.sublayerTransform = CATransform3DIdentity
            CATransaction.commit()
        }
        recessionHost = nil
        if !recessionView.isHidden { recessionView.isHidden = true }
    }

    /// 下层标签页（UITabBarController 的视图，含标签栏，不含叠在上面的迷你条与播放页）所在的容器。
    /// 只在这一层只装着它、和窗口一样大时才用；缩它的 sublayerTransform 不重画、不拍快照，SwiftUI 也不碰这个属性。
    private static func underlyingPage(in window: UIWindow?, size: CGSize) -> (host: UIView, tabs: UITabBarController)? {
        guard let window, let root = window.rootViewController else { return nil }
        var queue: [UIViewController] = [root] // bounded: walks at most 64 view controllers
        var index = 0
        while index < queue.count, index < 64 {
            let controller = queue[index]
            index += 1
            if let tabs = controller as? UITabBarController,
               let view = tabs.viewIfLoaded, view.window === window, !view.isHidden {
                guard let host = view.superview, host.subviews.count == 1,
                      CATransform3DIsIdentity(host.layer.sublayerTransform) else { return nil }
                let frame = host.convert(host.bounds, to: nil)
                guard abs(frame.minX) < 1, abs(frame.minY) < 1,
                      abs(frame.width - size.width) < 1, abs(frame.height - size.height) < 1 else { return nil }
                return (host, tabs)
            }
            queue.append(contentsOf: controller.children)
        }
        return nil
    }

    /// 上角的黑色补片在两端与直边平滑衔接，右上角镜像复用。
    fileprivate static let recessionCornerImage: UIImage = {
        let side: CGFloat = 40
        let format = UIGraphicsImageRendererFormat.preferred()
        format.opaque = false
        return UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).image { context in
            let cg = context.cgContext
            cg.setFillColor(UIColor.black.cgColor)
            cg.move(to: .zero)
            cg.addLine(to: CGPoint(x: side, y: 0))
            cg.addCurve(to: CGPoint(x: 0, y: side),
                        control1: CGPoint(x: side * 0.30, y: 0),
                        control2: CGPoint(x: 0, y: side * 0.30))
            cg.closePath()
            cg.fillPath()
        }
    }()

    fileprivate func applyArtworkFlight(_ geometry: PlayerOverlayMorphGeometry) {
        let inFlight = (geometry.isFullWidthSheet || geometry.tracksCapsuleArtwork)
            && geometry.sheetExpansion > 0 && geometry.sheetExpansion < 1
        guard inFlight else {
            endArtworkFlight()
            flightAttempted = false
            return
        }
        // 只在这一程的第一帧找一次：中途才找到的话封面会从卡片里跳到半空。
        if flightArtwork == nil, !flightAttempted {
            flightAttempted = true
            beginArtworkFlight(inCapsule: geometry.tracksCapsuleArtwork)
        }
        guard let artwork = flightArtwork, let content = hostedContentView,
              artwork.isDescendant(of: content), let rest = artwork.lastPose else {
            endArtworkFlight()
            return
        }
        let destination = artwork.convert(rest.rect, to: content)
        let frame = geometry.artworkFlightFrame(source: miniArtworkFrame, destination: destination)
        let pageFrame = frame.applying(geometry.transform.inverted())
        let radius = PlayerOverlayMorphGeometry.artworkFlightCornerRadius(
            progress: geometry.artworkProgress,
            source: miniArtworkCornerRadius,
            destination: rest.cornerRadius
        )
        // 拉下来松手以后卡片渐渐透明，封面挪到舞台最上层（同一个屏幕位置，看不出换层），不透明地落进缩略图。
        if geometry.carriesArtworkAboveCard, artwork.moverView.superview !== self { addSubview(artwork.moverView) }
        if artwork.moverView.superview === self {
            artwork.applyOverlayFlight(rect: frame, cornerRadius: radius, emphasis: geometry.artworkEmphasis)
            return
        }
        let rect = artwork.moverView.superview === cardClipView ? pageFrame : content.convert(pageFrame, to: artwork)
        artwork.applyOverlayFlight(rect: rect, cornerRadius: radius / geometry.transform.a,
                                   emphasis: geometry.artworkEmphasis)
    }

    private func beginArtworkFlight(inCapsule: Bool) {
        guard miniArtworkFrame.width > 1, let content = hostedContentView,
              let artwork = PlayerOverlayArtworkFlightRegistry.visibleArtwork(in: content),
              let rest = artwork.lastPose else { return }
        let destination = artwork.convert(rest.rect, to: content)
        // 大封面不在这一面（转轮转到别的面、歌词模式没有大图）就不飞，只让卡片推上来。
        guard destination.width >= 40,
              content.bounds.contains(CGPoint(x: destination.midX, y: destination.midY)) else { return }
        flightArtwork = artwork
        artwork.beginOverlayFlight()
        // 胶囊变形时整页内容会淡出，封面要留在裁剪层内独立移动，直到和真实缩略图重合。
        if inCapsule { cardClipView.addSubview(artwork.moverView) }
    }

    func endArtworkFlight() {
        guard let artwork = flightArtwork else { return }
        if artwork.moverView.superview === cardClipView || artwork.moverView.superview === self {
            artwork.addSubview(artwork.moverView)
        }
        artwork.endOverlayFlight()
        flightArtwork = nil
    }
}

/// 播放页里画大封面的原生合成器（iPhone 竖屏卡片样式）。
@MainActor
enum PlayerOverlayArtworkFlightRegistry {
    private final class WeakArtwork {
        weak var view: NowPlayingCardArtworkStageView?
        init(_ view: NowPlayingCardArtworkStageView) { self.view = view }
    }

    private static var artworks: [WeakArtwork] = [] // bounded: live compositors in the player, normally one or two

    static func register(_ view: NowPlayingCardArtworkStageView) {
        artworks.removeAll { $0.view == nil }
        artworks.append(WeakArtwork(view))
    }

    static func visibleArtwork(in content: UIView) -> NowPlayingCardArtworkStageView? {
        artworks.removeAll { $0.view == nil }
        for entry in artworks.reversed() {
            guard let view = entry.view, view.lastPose != nil, view.isDescendant(of: content) else { continue }
            var current: UIView? = view
            var visible = true
            while let candidate = current, candidate !== content {
                if candidate.isHidden || candidate.alpha < 0.01 {
                    visible = false
                    break
                }
                current = candidate.superview
            }
            if visible { return view }
        }
        return nil
    }
}

extension NowPlayingCardArtworkStageView {
    func beginOverlayFlight() {
        guard !isInOverlayFlight else { return }
        isInOverlayFlight = true
        moverView.layer.removeAllAnimations()
        clipView.layer.removeAllAnimations()
        shadowContainerView.layer.removeAllAnimations()
    }

    /// `rect` 在本视图坐标里，`cornerRadius` 是屏幕上的圆角。都是图层属性，柔光那一圈也只改圆角与边宽。
    func applyOverlayFlight(rect: CGRect, cornerRadius: CGFloat, emphasis: CGFloat) {
        guard isInOverlayFlight, var pose = lastPose, rect.width > 0.5 else { return }
        pose.rect = rect
        pose.cornerRadius = cornerRadius
        pose.shadowOpacity *= Double(emphasis)
        pose.cardEmphasis *= emphasis
        applyPose(pose)
    }

    func endOverlayFlight() {
        guard isInOverlayFlight else { return }
        isInOverlayFlight = false
        if let lastPose { applyPose(lastPose) }
    }
}

/// 播放页变形的进度与位移驱动器（80–120Hz `CADisplayLink` 直驱 `PlayerOverlayMorphStageView`，不走 SwiftUI 状态广播）。
@MainActor
final class PlayerOverlayMotion {
    private(set) var progress: CGFloat = 0
    private(set) var offset = CGSize.zero
    var containerSize = CGSize.zero {
        didSet {
            if containerSize != oldValue { syncStage() }
        }
    }
    var capsule = CGRect.zero {
        didSet {
            if capsule != oldValue { syncStage() }
        }
    }
    var miniArtworkFrame = CGRect.zero {
        didSet {
            if miniArtworkFrame != oldValue { stageView?.miniArtworkFrame = miniArtworkFrame }
        }
    }
    private var miniArtworkCornerRadius = MiniPlayerView.artworkCornerRadius

    func updateMiniPlayerPlacement(isRightToLeft: Bool, reduceMotion: Bool) -> CGRect? {
        // 收起尚未落定就重新展开时，标签栏还在缩放，沿用本次手势开始前的测量。
        if progress > 0, progress < 1, !capsule.isEmpty { return capsule }
        guard let placement = NowPlayingCapsuleGeometry.shared.placement(in: stageView?.window) else {
            miniArtworkFrame = .zero
            return nil
        }
        let bar = placement.bar
        if PlayerOverlayMorphGeometry.isFullWidthBar(capsule: bar, container: containerSize) {
            miniArtworkFrame = MiniPlayerView.artworkFrame(inBar: bar, isRightToLeft: isRightToLeft)
            miniArtworkCornerRadius = MiniPlayerView.artworkCornerRadius
        } else if #available(iOS 26.0, *), UIDevice.current.userInterfaceIdiom == .phone, !reduceMotion {
            miniArtworkFrame = placement.artwork
            miniArtworkCornerRadius = placement.cornerRadius
        } else {
            miniArtworkFrame = .zero
        }
        stageView?.miniArtworkCornerRadius = miniArtworkCornerRadius
        capsule = bar
        return bar
    }

    private weak var stageView: PlayerOverlayMorphStageView?
    private var progressRun: PlayerOverlayMotionRun<CGFloat>?
    private var stripReturn: (threshold: CGFloat, speed: CGFloat)?
    private var offsetRun: PlayerOverlayMotionRun<AnimatablePair<CGFloat, CGFloat>>?
    private var dragSamples: [(time: CFTimeInterval, offset: CGSize)] = [] // bounded: <= 6 touch samples (~0.1s gesture window)
    private var link: CADisplayLink?
    private var lastFrameTime: CFTimeInterval?
    #if DEBUG
    private var linkStats: (start: CFTimeInterval, frames: Int, first: CFTimeInterval, longest: CFTimeInterval)?
    #endif

    func attach(stageView: PlayerOverlayMorphStageView) {
        guard self.stageView !== stageView else { return }
        self.stageView = stageView
        stageView.miniArtworkFrame = miniArtworkFrame
        stageView.miniArtworkCornerRadius = miniArtworkCornerRadius
        syncStage()
    }

    func syncStage() {
        stageView?.apply(
            progress: progress,
            offset: offset,
            capsule: capsule,
            container: containerSize,
            isIdle: progressRun == nil && offsetRun == nil
        )
    }

    func setProgress(_ value: CGFloat) {
        progressRun = nil
        stripReturn = nil
        progress = value
        syncStage()
        stopLinkIfIdle()
    }

    func setOffset(_ value: CGSize, timestamp: CFTimeInterval = CACurrentMediaTime()) {
        offsetRun = nil
        if value == .zero {
            dragSamples.removeAll(keepingCapacity: true)
        } else {
            recordDragSample(offset: value, timestamp: timestamp)
        }
        offset = value
        syncStage()
        stopLinkIfIdle()
    }

    func recordDragSample(offset: CGSize, timestamp: CFTimeInterval) {
        if let last = dragSamples.last, timestamp - last.time > 0.15 {
            dragSamples.removeAll(keepingCapacity: true)
        }
        dragSamples.append((time: timestamp, offset: offset))
        if dragSamples.count > 6 {
            dragSamples.removeFirst(dragSamples.count - 6)
        }
    }

    func interactiveOffsetVelocity(at now: CFTimeInterval = CACurrentMediaTime()) -> CGSize {
        guard dragSamples.count >= 2, let latest = dragSamples.last, now - latest.time <= 0.09 else {
            return .zero
        }
        var anchor = dragSamples[dragSamples.count - 2]
        for candidate in dragSamples.dropLast() where latest.time - candidate.time <= 0.085 {
            anchor = candidate
            break
        }
        let dt = latest.time - anchor.time
        guard dt >= 0.002 else { return .zero }
        return CGSize(
            width: (latest.offset.width - anchor.offset.width) / dt,
            height: (latest.offset.height - anchor.offset.height) / dt
        )
    }

    func clearInteractiveVelocity() {
        dragSamples.removeAll(keepingCapacity: true)
    }

    func animateProgress(
        to target: CGFloat,
        spring: Spring,
        initialVelocity: CGFloat? = nil,
        completion: (@MainActor () -> Void)? = nil
    ) {
        startProgressRun(
            to: target,
            spring: spring,
            initialVelocity: initialVelocity,
            isCompleteAt: nil,
            completion: completion
        )
    }

    private func startProgressRun(
        to target: CGFloat,
        spring: Spring,
        initialVelocity: CGFloat?,
        isCompleteAt: ((CGFloat) -> Bool)?,
        completion: (@MainActor () -> Void)?
    ) {
        stripReturn = nil
        clearInteractiveVelocity()
        let velocity = initialVelocity ?? (lastFrameTime.flatMap { progressRun?.velocity(at: $0) } ?? 0)
        progressRun = PlayerOverlayMotionRun(
            from: progress,
            to: target,
            initialVelocity: velocity,
            spring: spring,
            valueEpsilon: 0.001,
            velocityEpsilon: 0.05,
            isCompleteAt: isCompleteAt,
            completion: completion
        )
        startLink()
    }

    /// 胶囊落定后封面回弹。全宽底栏在卡片开始让出迷你条时就接住这次下拉。
    func animateDownwardDismissal(
        spring: Spring,
        now: CFTimeInterval = CACurrentMediaTime(),
        completion: (@MainActor () -> Void)? = nil
    ) {
        let fullWidth = PlayerOverlayMorphGeometry.isFullWidthBar(capsule: capsule, container: containerSize)
        let barTop = min(max(capsule.minY, 0), containerSize.height)
        let pull = fullWidth ? PlayerOverlayMorphGeometry.sheetPull(offset.height, barTop: barTop)
                             : (offset: offset.height, slope: 1)
        let remaining = max(barTop - pull.offset, containerSize.height * 0.25)
        let speed = interactiveOffsetVelocity(at: now).height * pull.slope
        let gestureProgressVelocity = PlayerOverlayMorphGeometry.dismissalProgressVelocity(
            downwardSpeed: speed,
            remainingDistance: remaining,
            fullWidth: fullWidth
        )
        let inherited = lastFrameTime.flatMap { progressRun?.velocity(at: $0) } ?? 0
        let initialVelocity = abs(gestureProgressVelocity) >= abs(inherited) ? gestureProgressVelocity : inherited
        startProgressRun(
            to: 0,
            spring: spring,
            initialVelocity: initialVelocity,
            // 临界阻尼的尾巴很长：落到迷你条顶边、卡片只剩一点点透明度时就收尾交给真的迷你条。
            isCompleteAt: { $0 <= 0.01 },
            completion: {
                if !fullWidth { NowPlayingCollapseSignal.shared.landed() }
                completion?()
            }
        )
        if fullWidth, remaining > 1 {
            stripReturn = (threshold: barTop * PlayerOverlayMorphGeometry.stripHandoff / remaining, speed: speed)
        }
    }

    func animateOffset(
        to target: CGSize,
        spring: Spring,
        inheritingInteractiveVelocity: Bool = false,
        now: CFTimeInterval = CACurrentMediaTime(),
        completion: (@MainActor () -> Void)? = nil
    ) {
        startOffsetRun(
            to: target,
            spring: spring,
            inheritingInteractiveVelocity: inheritingInteractiveVelocity,
            now: now,
            isCompleteAt: nil,
            completion: completion
        )
    }

    func animateLeadingSheetDismissal(
        direction: CGFloat,
        spring: Spring,
        now: CFTimeInterval = CACurrentMediaTime(),
        completion: (@MainActor () -> Void)? = nil
    ) {
        let travel = max(containerSize.width, containerSize.height) + 1
        startOffsetRun(
            to: CGSize(width: travel * direction, height: 0),
            spring: spring,
            inheritingInteractiveVelocity: true,
            now: now,
            isCompleteAt: { direction > 0 ? $0.first >= travel - 0.5 : $0.first <= -travel + 0.5 },
            completion: completion
        )
    }

    private func startOffsetRun(
        to target: CGSize,
        spring: Spring,
        inheritingInteractiveVelocity: Bool,
        now: CFTimeInterval,
        isCompleteAt: ((AnimatablePair<CGFloat, CGFloat>) -> Bool)?,
        completion: (@MainActor () -> Void)?
    ) {
        let gestureVelocity = inheritingInteractiveVelocity ? interactiveOffsetVelocity(at: now) : .zero
        clearInteractiveVelocity()
        let activeVelocity = lastFrameTime.flatMap { offsetRun?.velocity(at: $0) }
        let velocity = activeVelocity ?? gestureVelocity.animatableData
        offsetRun = PlayerOverlayMotionRun(
            from: offset.animatableData,
            to: target.animatableData,
            initialVelocity: velocity,
            spring: spring,
            valueEpsilon: 0.25,
            velocityEpsilon: 5,
            isCompleteAt: isCompleteAt,
            completion: completion
        )
        startLink()
    }

    func stop() {
        progressRun = nil
        stripReturn = nil
        offsetRun = nil
        clearInteractiveVelocity()
        stopLinkIfIdle()
        stageView?.resetTransition()
    }

    fileprivate func advance(_ link: CADisplayLink) {
        let time = link.targetTimestamp
        #if DEBUG
        if var stats = linkStats {
            if let lastFrameTime { stats.longest = max(stats.longest, time - lastFrameTime) }
            if stats.frames == 0 { stats.first = CACurrentMediaTime() - stats.start }
            stats.frames += 1
            linkStats = stats
        }
        #endif
        lastFrameTime = time
        var completions: [@MainActor () -> Void] = []
        if var run = progressRun {
            if run.startTime == nil { run.startTime = link.timestamp }
            let sample = run.sample(at: time)
            if let stripReturn, sample.value <= stripReturn.threshold {
                self.stripReturn = nil
                if !sample.isSettled {
                    NowPlayingCollapseSignal.shared.returningToStrip(speed: stripReturn.speed)
                }
            }
            if sample.isSettled {
                progress = run.target
                progressRun = nil
                if let completion = run.completion { completions.append(completion) }
            } else {
                progress = sample.value
                progressRun = run
            }
        }
        if var run = offsetRun {
            if run.startTime == nil { run.startTime = link.timestamp }
            let sample = run.sample(at: time)
            if sample.isSettled {
                offset = CGSize(width: run.target.first, height: run.target.second)
                offsetRun = nil
                if let completion = run.completion { completions.append(completion) }
            } else {
                offset = CGSize(width: sample.value.first, height: sample.value.second)
                offsetRun = run
            }
        }
        syncStage()
        stopLinkIfIdle()
        completions.forEach { $0() }
    }

    private func startLink() {
        guard link == nil else { return }
        let link = CADisplayLink(
            target: PlayerOverlayDisplayLinkTarget(motion: self),
            selector: #selector(PlayerOverlayDisplayLinkTarget.tick(_:))
        )
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        self.link = link
        #if DEBUG
        linkStats = (CACurrentMediaTime(), 0, 0, 0)
        #endif
    }

    private func stopLinkIfIdle() {
        guard progressRun == nil, offsetRun == nil, let link else { return }
        link.invalidate()
        self.link = nil
        lastFrameTime = nil
        #if DEBUG
        if let stats = linkStats, FrameHitchMonitor.shared.isRunning {
            let elapsed = CACurrentMediaTime() - stats.start
            if elapsed > 0.1 {
                plog(String(
                    format: "🩺 player motion %.0f fps (%d frames / %.2fs) first %.1fms max gap %.1fms",
                    Double(stats.frames) / elapsed, stats.frames, elapsed, stats.first * 1000, stats.longest * 1000
                ))
            }
        }
        linkStats = nil
        #endif
    }
}

private struct PlayerOverlayMotionRun<Value: VectorArithmetic> {
    let spring: Spring
    let from: Value
    let delta: Value
    let initialVelocity: Value
    let valueEpsilon: Double
    let velocityEpsilon: Double
    let maximumDuration: TimeInterval
    let isCompleteAt: ((Value) -> Bool)?
    let completion: (@MainActor () -> Void)?
    var startTime: CFTimeInterval?

    init(
        from: Value,
        to target: Value,
        initialVelocity: Value,
        spring: Spring,
        valueEpsilon: Double,
        velocityEpsilon: Double,
        isCompleteAt: ((Value) -> Bool)? = nil,
        completion: (@MainActor () -> Void)?
    ) {
        self.spring = spring
        self.from = from
        self.delta = target - from
        self.initialVelocity = initialVelocity
        self.valueEpsilon = valueEpsilon
        self.velocityEpsilon = velocityEpsilon
        self.maximumDuration = spring.settlingDuration(target: delta, initialVelocity: initialVelocity, epsilon: valueEpsilon)
        self.isCompleteAt = isCompleteAt
        self.completion = completion
    }

    var target: Value { from + delta }

    func sample(at time: CFTimeInterval) -> (value: Value, isSettled: Bool) {
        let elapsed = elapsed(at: time)
        let travelled = spring.value(target: delta, initialVelocity: initialVelocity, time: elapsed)
        let current = from + travelled
        if elapsed > 0, let isCompleteAt, isCompleteAt(current) {
            return (target, true)
        }
        let remaining = delta - travelled
        let velocity = spring.velocity(target: delta, initialVelocity: initialVelocity, time: elapsed)
        let isSettled = elapsed >= maximumDuration
            || (remaining.magnitudeSquared < valueEpsilon * valueEpsilon
                && velocity.magnitudeSquared < velocityEpsilon * velocityEpsilon)
        return (current, isSettled)
    }

    func velocity(at time: CFTimeInterval) -> Value {
        spring.velocity(target: delta, initialVelocity: initialVelocity, time: elapsed(at: time))
    }

    private func elapsed(at time: CFTimeInterval) -> TimeInterval {
        startTime.map { max(0, time - $0) } ?? 0
    }
}

@MainActor
private final class PlayerOverlayDisplayLinkTarget: NSObject {
    weak var motion: PlayerOverlayMotion?

    init(motion: PlayerOverlayMotion) {
        self.motion = motion
    }

    @objc func tick(_ link: CADisplayLink) {
        guard let motion else {
            link.invalidate()
            return
        }
        motion.advance(link)
    }
}
#endif
