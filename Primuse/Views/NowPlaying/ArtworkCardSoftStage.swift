#if os(iOS)
import SwiftUI
import UIKit
import PrimuseKit

/// iPhone 竖屏卡片封面的原生宿主(`NowPlayingCardArtworkStageView`)要画的柔光:
/// 光晕、边缘那一圈(含流光)、浮动。nil 时宿主照经典画,一样不加。
struct ArtworkCardSoftStageInput {
    var subject: ArtworkCardGlowSubject?
    /// 停在卡片位时该不该浮动、流光该不该滑动(宿主按姿态再判断是不是停在卡片位)。
    var motion: ArtworkCardMotion
    var sourceManager: SourceManager?
}

/// 柔光那几层 UIKit 视图。全部挂在宿主的移动层里,飞行时跟着同一个缩放走;透明度、圆角在宿主的
/// `UIView.animate` 里一起插值,飞向歌词小封面时平滑收掉。浮动与流光都是 Core Animation 动画,
/// 只在渲染服务里跑,不唤醒主线程、不让 SwiftUI 重算。封面本身不加蒙版(不羽化),不多一遍离屏绘制。
@MainActor
final class ArtworkCardSoftStageLayers {
    let glowView = UIImageView()
    let rimView = ArtworkCardRimView()

    private var glowKey: String?
    private var glowTask: Task<Void, Never>?
    private var renderSize: CGFloat = 1
    private var spec = ArtworkCardSoftLookSpec.spec(isLight: false)
    private var wantsFloat = false

    private static let floatKey = "primuse.cardFloat"
    private static let settleKey = "primuse.cardFloatSettle"

    init() {
        glowView.isUserInteractionEnabled = false
        glowView.contentMode = .scaleToFill
        glowView.alpha = 0
        rimView.alpha = 0
    }

    deinit {
        glowTask?.cancel()
    }

    /// 光晕垫在投影贴图下面;边缘那一圈盖在封面上,跟着封面浮动。
    func install(moverView: UIView, shadowContainerView: UIView, floatView: UIView) {
        moverView.insertSubview(glowView, belowSubview: shadowContainerView)
        floatView.addSubview(rimView)
    }

    func uninstall(floatView: UIView) {
        glowTask?.cancel()
        glowTask = nil
        glowView.removeFromSuperview()
        rimView.setSweeping(false, delay: 0, animated: false)
        rimView.removeFromSuperview()
        stopFloating(floatView: floatView, animated: false)
    }

    func layout(renderSize: CGFloat) {
        self.renderSize = max(renderSize, 1)
        let bounds = CGRect(x: 0, y: 0, width: self.renderSize, height: self.renderSize)
        let extent = self.renderSize * CGFloat(spec.glowExtent)
        glowView.bounds = CGRect(x: 0, y: 0, width: extent, height: extent)
        glowView.center = CGPoint(x: bounds.midX, y: bounds.midY + self.renderSize * CGFloat(spec.glowOffsetY))
        rimView.frame = bounds
    }

    func updateAppearance(isLight: Bool) {
        let next = ArtworkCardSoftLookSpec.spec(isLight: isLight)
        guard next != spec else { return }
        spec = next
        UIView.performWithoutAnimation {
            rimView.apply(spec: next)
        }
    }

    /// 姿态里随飞行插值的几样:在调用方的动画块里调用。`unscaledCornerRadius` 是封面此刻的圆角(绘制尺寸里)。
    func apply(emphasis: CGFloat, unscaledCornerRadius: CGFloat, scale: CGFloat) {
        let amount = min(max(emphasis, 0), 1)
        glowView.alpha = CGFloat(ArtworkCardLookPolicy.glowOpacity(spec: spec, emphasis: Double(amount)))
        rimView.alpha = amount
        rimView.setCornerRadius(unscaledCornerRadius)
        // 停在卡片位时按这一位的缩放把那一圈折成屏幕上的宽度;飞行途中它跟着淡掉,不重做。
        if amount >= 1 {
            UIView.performWithoutAnimation {
                rimView.setLineWidth(CGFloat(spec.rimWidth) / max(scale, 0.0001))
            }
        }
    }

    /// 换歌、换封面时取新的光晕,好了交叉淡入;没好之前留着上一张。
    func updateGlow(subject: ArtworkCardGlowSubject?, sourceManager: SourceManager?) {
        let key = subject?.cacheKey
        guard key != glowKey else { return }
        glowKey = key
        glowTask?.cancel()
        glowTask = nil
        guard let subject else {
            glowView.image = nil
            return
        }
        if let cached = ArtworkCardGlowLoader.cached(subject) {
            setGlow(cached.image, animated: glowView.image != nil)
            return
        }
        glowTask = Task { @MainActor [weak self] in
            let loaded = await ArtworkCardGlowLoader.load(subject, sourceManager: sourceManager)
            guard !Task.isCancelled, let self, self.glowKey == key, let loaded else { return }
            self.setGlow(loaded.image, animated: true)
        }
    }

    private func setGlow(_ image: CGImage, animated: Bool) {
        let next = UIImage(cgImage: image)
        guard animated else {
            glowView.image = next
            return
        }
        UIView.transition(with: glowView, duration: 0.35, options: [.transitionCrossDissolve, .allowUserInteraction]) {
            self.glowView.image = next
        }
    }

    /// 浮动:位移只加在浮动那一层的渲染值上(模型值一直是 0),往上抬 `floatAmplitude` 点(按此刻的缩放折回
    /// 绘制尺寸)再落回,一直往返。起点就是原位,从停着到开始浮动没有跳动;落地后过一会儿才开始,不和飞行叠在一起。
    func setFloating(_ active: Bool, floatView: UIView, scale: CGFloat, delay: TimeInterval) {
        let amplitude = CGFloat(spec.floatAmplitude) / max(scale, 0.0001)
        if active {
            let layer = floatView.layer
            guard !wantsFloat || layer.animation(forKey: Self.floatKey) == nil else { return }
            wantsFloat = true
            layer.removeAnimation(forKey: Self.settleKey)
            let float = CABasicAnimation(keyPath: "transform.translation.y")
            float.fromValue = 0
            float.toValue = -amplitude
            float.duration = max(0.5, spec.floatPeriod / 2)
            float.autoreverses = true
            float.repeatCount = .infinity
            float.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            float.beginTime = CACurrentMediaTime() + delay
            float.fillMode = .backwards
            layer.add(float, forKey: Self.floatKey)
        } else {
            stopFloating(floatView: floatView, animated: true)
        }
    }

    private func stopFloating(floatView: UIView, animated: Bool) {
        guard wantsFloat || floatView.layer.animation(forKey: Self.floatKey) != nil else { return }
        wantsFloat = false
        let layer = floatView.layer
        let current = (layer.presentation()?.value(forKeyPath: "transform.translation.y") as? NSNumber)?.doubleValue ?? 0
        layer.removeAnimation(forKey: Self.floatKey)
        guard animated, abs(current) > 0.01 else { return }
        // 暂停、飞走时从此刻的高度缓缓落回原位,不一下跳回去。
        let settle = CABasicAnimation(keyPath: "transform.translation.y")
        settle.fromValue = current
        settle.toValue = 0
        settle.duration = 0.6
        settle.timingFunction = CAMediaTimingFunction(name: .easeOut)
        layer.add(settle, forKey: Self.settleKey)
    }

    var isFloating: Bool { wantsFloat }
    var isSweeping: Bool { rimView.isSweeping }
}

extension NowPlayingCardArtworkStageView {
    /// 柔光 ⇄ 经典、换歌、换深浅时由宿主调用(在摆姿态之前)。从经典换到柔光时装上那几层,换回去时整个拆掉。
    func updateSoftCard(_ input: ArtworkCardSoftStageInput?, emphasis: CGFloat, environment: EnvironmentValues) {
        let wasSoft = softLayers != nil
        if let input {
            let layers: ArtworkCardSoftStageLayers
            if let existing = softLayers {
                layers = existing
            } else {
                layers = ArtworkCardSoftStageLayers()
                layers.install(moverView: moverView, shadowContainerView: shadowContainerView, floatView: floatView)
                softLayers = layers
            }
            layers.updateAppearance(isLight: environment.colorScheme == .light)
            UIView.performWithoutAnimation {
                layers.layout(renderSize: moverView.bounds.width)
            }
            layers.updateGlow(subject: input.subject, sourceManager: input.sourceManager)
        } else if let layers = softLayers {
            layers.uninstall(floatView: floatView)
            softLayers = nil
        }
        softCard = input
        cardEmphasis = emphasis
        // 换了样式:按现在的位置重画一次,不动画。
        if wasSoft != (softLayers != nil), var pose = lastPose {
            pose.cardEmphasis = input == nil ? 0 : emphasis
            UIView.performWithoutAnimation { applyPose(pose) }
            lastPose = pose
            updateSoftMotion(pose: pose)
        }
    }

    /// 摆完姿态后按此刻的位置与播放状态开关浮动和流光:只在停在卡片位(`cardEmphasis` 为 1)时动。
    func updateSoftMotion(pose: Pose) {
        guard let softLayers else { return }
        let settled = pose.cardEmphasis >= 1
        let motion = softCard?.motion ?? .still
        let scale = max(pose.rect.width, 1) / max(pose.renderSize, 1)
        softLayers.setFloating(motion.floats && settled, floatView: floatView, scale: scale, delay: 0.5)
        softLayers.rimView.setSweeping(motion.sweeps && settled, delay: softLayers.rimView.sheenSpec.startDelay)
    }
}

/// 卡片边缘那一圈:静止时是一层竖向渐变(浅色外观的暗下沿;深色外观全透明),流光是盖在上面的一张锥形渐变,
/// 围着中心转。两样都用同一块只有边框的视图做蒙版;边框的圆角跟着封面的圆角在动画块里一起变,
/// 宽度按停在卡片位时的缩放折成屏幕上的点。流光的转动与明暗是两段 Core Animation 关键帧(与 SwiftUI 那边的
/// `ArtworkCardSheenSpec.frame(elapsed:)` 同一条曲线),限帧到每秒 `framesPerSecond` 帧。
@MainActor
final class ArtworkCardRimView: UIView {
    override class var layerClass: AnyClass { CAGradientLayer.self }

    static let sweepTurnKey = "primuse.cardSheenTurn"
    static let sweepOpacityKey = "primuse.cardSheenOpacity"
    private static let sweepFadeKey = "primuse.cardSheenFade"

    private let ringMask = UIView()
    /// 流光整道的显隐:停下时在原处淡出。
    let sheenLayer = CALayer()
    /// 转动的锥形渐变,比卡片大,转到哪个角度四角都盖得住。
    let sheenGradient = CAGradientLayer()
    private(set) var sheenSpec = ArtworkCardSoftLookSpec.spec(isLight: false).sheen
    private(set) var isSweeping = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        backgroundColor = .clear
        ringMask.isUserInteractionEnabled = false
        ringMask.backgroundColor = .clear
        ringMask.layer.borderColor = UIColor.black.cgColor
        ringMask.layer.cornerCurve = .continuous
        mask = ringMask
        if let gradient = layer as? CAGradientLayer {
            gradient.startPoint = CGPoint(x: 0.5, y: 0)
            gradient.endPoint = CGPoint(x: 0.5, y: 1)
        }
        // 这两层不是视图自己的层:关掉隐式动画,摆位置、换颜色都当场生效。
        let still: [String: CAAction] = [
            "position": NSNull(), "bounds": NSNull(), "frame": NSNull(), "opacity": NSNull(),
            "transform": NSNull(), "colors": NSNull(), "locations": NSNull(),
        ]
        sheenLayer.actions = still
        sheenGradient.actions = still
        sheenGradient.type = .conic
        sheenGradient.startPoint = CGPoint(x: 0.5, y: 0.5)
        sheenGradient.endPoint = CGPoint(x: 1, y: 0.5)
        sheenGradient.opacity = 0
        sheenLayer.opacity = 0
        sheenLayer.addSublayer(sheenGradient)
        layer.addSublayer(sheenLayer)
        apply(spec: ArtworkCardSoftLookSpec.spec(isLight: false))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        ringMask.frame = bounds
        let side = max(bounds.width, bounds.height) * 1.5
        sheenLayer.frame = bounds
        sheenGradient.bounds = CGRect(x: 0, y: 0, width: side, height: side)
        sheenGradient.position = CGPoint(x: bounds.midX, y: bounds.midY)
    }

    func apply(spec: ArtworkCardSoftLookSpec) {
        guard let gradient = layer as? CAGradientLayer else { return }
        gradient.colors = [Self.color(spec.rimTop), Self.color(spec.rimBottom)]
        let stops = spec.sheen.stops
        sheenGradient.colors = stops.map { UIColor(white: 1, alpha: CGFloat($0.opacity)).cgColor }
        sheenGradient.locations = stops.map { NSNumber(value: $0.location) }
        var sameTiming = spec.sheen
        sameTiming.peakOpacity = sheenSpec.peakOpacity
        let timingChanged = sameTiming != sheenSpec
        sheenSpec = spec.sheen
        // 换深浅外观只换亮度(色标);节奏变了才按新的节奏重新开始。
        if timingChanged, isSweeping {
            setSweeping(false, delay: 0, animated: false)
            setSweeping(true, delay: 0)
        }
    }

    func setCornerRadius(_ radius: CGFloat) {
        ringMask.layer.cornerRadius = max(0, radius)
    }

    func setLineWidth(_ width: CGFloat) {
        ringMask.layer.borderWidth = max(0, width)
    }

    /// 开始:过 `delay` 秒从左上角淡入、滑过一圈、淡出、停一会儿,一直重复。
    /// 停下:停在此刻的位置,整道光 0.6 秒淡出(`animated` 为 false 时当场收掉)。
    func setSweeping(_ active: Bool, delay: TimeInterval, animated: Bool = true) {
        guard active != isSweeping else { return }
        isSweeping = active
        if active {
            sheenLayer.removeAnimation(forKey: Self.sweepFadeKey)
            sheenLayer.opacity = 1
            let keyframes = sheenSpec.keyframes()
            let keyTimes = keyframes.keyTimes.map { NSNumber(value: $0) }
            let turn = CAKeyframeAnimation(keyPath: "transform.rotation.z")
            turn.values = keyframes.turns.map { $0 * 2 * Double.pi }
            let opacity = CAKeyframeAnimation(keyPath: "opacity")
            opacity.values = keyframes.opacities
            let begin = CACurrentMediaTime() + max(0, delay)
            let rate = Float(max(sheenSpec.framesPerSecond, 1))
            for (animation, key) in [(turn, Self.sweepTurnKey), (opacity, Self.sweepOpacityKey)] {
                animation.keyTimes = keyTimes
                animation.calculationMode = .linear
                animation.duration = sheenSpec.period
                animation.repeatCount = .infinity
                animation.beginTime = begin
                animation.fillMode = .backwards
                animation.preferredFrameRateRange = CAFrameRateRange(minimum: min(10, rate), maximum: rate, preferred: rate)
                sheenGradient.add(animation, forKey: key)
            }
        } else {
            let presentation = sheenGradient.presentation()
            let transform = presentation?.transform ?? sheenGradient.transform
            let current = presentation?.opacity ?? 0
            sheenGradient.removeAnimation(forKey: Self.sweepTurnKey)
            sheenGradient.removeAnimation(forKey: Self.sweepOpacityKey)
            sheenGradient.transform = transform
            sheenGradient.opacity = animated ? current : 0
            sheenLayer.opacity = 0
            guard animated, current > 0.01 else { return }
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 1
            fade.toValue = 0
            fade.duration = 0.6
            fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
            sheenLayer.add(fade, forKey: Self.sweepFadeKey)
        }
    }

    private static func color(_ stop: ArtworkCardSoftLookSpec.RimStop) -> CGColor {
        UIColor(white: CGFloat(stop.white), alpha: CGFloat(stop.opacity)).cgColor
    }
}
#endif
