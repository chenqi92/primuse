#if os(iOS)
import PrimuseKit
import QuartzCore
import SwiftUI
import UIKit

/// 一次转场开始时定下来的东西,途中不再变。
struct TurntableLyricsRun {
    var style: TurntableLyricsTransitionStyle
    var geometry: TurntableLyricsGeometry
    var strands: [TurntableGrooveStrand]
    /// 定落点时歌词滚到哪、有几行,和那以后歌词又移了多少。
    var plannedOffset: CGFloat?
    var plannedRows = 0
    var lyricsShift: CGFloat = 0
}

/// 一次转场画了多少帧、最长隔了多久。给日志和真机核对流畅度用。
struct TurntableLyricsFrameLog {
    private(set) var count = 0
    private(set) var longest: CFTimeInterval = 0
    private(set) var busiest: CFTimeInterval = 0
    private var first: CFTimeInterval = 0
    private var last: CFTimeInterval = 0

    mutating func note(_ timestamp: CFTimeInterval, work: CFTimeInterval) {
        if count == 0 { first = timestamp } else { longest = max(longest, timestamp - last) }
        last = timestamp
        count += 1
        busiest = max(busiest, work)
    }

    var summary: String {
        let fps = last > first ? Double(count - 1) / (last - first) : 0
        return String(format: "%.0f fps, %d frames, longest gap %.1f ms, longest step %.2f ms", fps, count, longest * 1_000, busiest * 1_000)
    }
}

// MARK: - 开始、反向、停下

extension TurntableLyricsMotion {
    /// 歌词开关要变了,在它变之前说一声:歌词那一层这一次更新就得知道归谁管。
    func lyricsWillChange(to isVisible: Bool) {
        guard let setup, setup.sharesLyrics else { return }
        move(to: isVisible ? 1 : 0, sharing: true)
    }

    func update(_ new: TurntableLyricsSetup) {
        let previous = setup
        setup = new
        let goal: Double = new.isCoverPlacement ? 0 : 1
        guard let previous else {
            surfaces.surfaceDidAttach = { [weak self] in self?.surfaceDidAttach() }
            return jump(to: goal)
        }
        if new.sharesLyrics, previous.sharesLyrics {
            // 这种版面里歌词开关先说过了(`lyricsWillChange`),这里只是跟上版面。
            guard !isRunning else { return }
            if goal != target { jump(to: goal) } else { refreshAtRest(movesSmoothly: new.coverRect == previous.coverRect) }
        } else if goal != target {
            move(to: goal, sharing: false)
        } else if !isRunning {
            refreshAtRest(movesSmoothly: false)
        }
    }

    func lyricsRectChanged(to rect: CGRect) {
        guard rect != lyricsRect else { return }
        lyricsRect = rect
        if !isRunning { refreshAtRest(movesSmoothly: true) }
    }

    /// 唱盘的图层重建了。等它排好版再摆:直接打开歌词页时「推近唱片」也要落在歌词后面。
    private func surfaceDidAttach() {
        Task { @MainActor [weak self] in
            await Task.yield()
            guard let self, !self.isRunning else { return }
            self.refreshAtRest(movesSmoothly: false)
        }
    }

    /// 唱盘这一层没了(换了样式、开了 MV)。
    func detach() {
        stopLink()
        isRunning = false
        run = nil
        setup = nil
        if drivesLyrics { drivesLyrics = false }
        lyrics = .settled
        deckBehindLyrics = nil
    }

    private func move(to goal: Double, sharing: Bool) {
        guard goal != target || isRunning else { return }
        guard let setup, setup.isAwake, !setup.reduceMotion, stage?.window != nil,
              let run = isRunning ? run : makeRun(setup, sharing: sharing) else { return jump(to: goal) }
        target = goal
        self.run = run
        if sharing { drivesLyrics = true }
        if !isRunning {
            isRunning = true
            restFade = nil
            speed = 0
            clock = 0
            frames = TurntableLyricsFrameLog()
            if restsInLyrics { restsInLyrics = false }
            stage?.begin(run, image: coverImage, tint: setup.lead)
            prepareSurfaces(for: run)
        }
        // 这一段算交互,后台的维护工作等它做完。
        UserScrollActivityMonitor.shared.recordInteraction(lasting: run.style.duration + 0.2)
        render()
        startLink()
    }

    private func jump(to goal: Double) {
        target = goal
        restFade = setup?.isAwake == true && progress != goal && !isRunning ? .easeInOut(duration: 0.18) : nil
        progress = goal
        settle()
    }

    private func settle() {
        stopLink()
        if isRunning, let run { plog("Turntable \(run.style.rawValue) \(target == 1 ? "to lyrics" : "to record"): \(frames.summary)") }
        isRunning = false
        speed = 0
        progress = target
        if drivesLyrics { drivesLyrics = false }
        if lyrics != .settled { lyrics = .settled }
        let rests = target == 1
        if restsInLyrics != rests { restsInLyrics = rests }
        refreshAtRest(movesSmoothly: false)
        // 真的小封面这一帧才露出来,飞过去的那张晚两帧再撤,中间不空一下。
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(50))
            guard let self, !self.isRunning else { return }
            self.stage?.end()
        }
    }

    // MARK: 这一次怎么走

    private func makeRun(_ setup: TurntableLyricsSetup, sharing: Bool) -> TurntableLyricsRun? {
        guard let geometry = geometry(for: setup) else { return nil }
        var style = setup.style
        var strands: [TurntableGrooveStrand] = []
        switch style {
        case .sleeve: break
        case .horizon: if !sharing || deckBehindLyrics == nil { style = .sleeve }
        case .groove:
            strands = sharing && TurntableGrooveRenderer.isReady
                ? TurntableGroovePlan.strands(for: visibleLines(), geometry: geometry) : []
            // 还没有歌词可落,或者歌词不和唱片同页。
            if strands.count < 2 * TurntableGroovePlan.strandsPerLine { style = .sleeve }
        }
        return TurntableLyricsRun(style: style, geometry: geometry, strands: strands,
                                  plannedOffset: rows?.metrics?.offsetY, plannedRows: rows?.rows.count ?? 0)
    }

    /// 歌词关着时不滚动,打开那一刻才对准当前句,途中也可能正好换句。头几帧声槽还贴着唱片,
    /// 重新定落点;之后跟着歌词一起移。
    private func followLyrics(_ step: Double) {
        guard var run, run.style == .groove, drivesLyrics, let rows, let offset = rows.metrics?.offsetY else { return }
        if target == 1, progress < 0.16, offset != run.plannedOffset || rows.rows.count != run.plannedRows {
            let strands = TurntableGroovePlan.strands(for: visibleLines(), geometry: run.geometry)
            if strands.count >= 2 * TurntableGroovePlan.strandsPerLine {
                run.strands = strands
                run.plannedOffset = offset
                run.plannedRows = rows.rows.count
                run.lyricsShift = 0
                stage?.replaceStrands(strands)
            }
        }
        let shift = (run.plannedOffset ?? offset) - offset
        run.lyricsShift += (shift - run.lyricsShift) * CGFloat(1 - exp(-step * 16))
        self.run = run
    }

    private func geometry(for setup: TurntableLyricsSetup) -> TurntableLyricsGeometry? {
        guard let compact = setup.compactRect, let stage else { return nil }
        let side = min(setup.coverRect.width, setup.coverRect.height)
        // 与 `NowPlayingTurntableDeckView` 里盘心、盘径的比例一致;着色器里盘沿是 0.955。
        let radius = side * 0.905 * 0.5 * 0.955
        let geometry = TurntableLyricsGeometry(
            discCenter: CGPoint(x: setup.coverRect.midX - side * 0.048, y: setup.coverRect.midY + side * 0.012),
            discRadius: radius, labelRadius: radius * setup.labelRatio,
            compactRect: compact, compactCornerRadius: setup.compactCornerRadius,
            pageWidth: stage.bounds.width, lyricsBottom: lyricsRect.height > 40 ? lyricsRect.maxY : setup.coverRect.maxY + 140
        )
        return geometry.isUsable ? geometry : nil
    }

    /// 屏幕上看得见的那几行歌词,各自的下沿在哪、字有多宽。
    private func visibleLines() -> [TurntableLyricLine] {
        guard let rows, let metrics = rows.metrics, lyricsRect.height > 80 else { return [] }
        let focus = metrics.viewportHeight * 0.36
        var lines: [(line: TurntableLyricLine, distance: CGFloat)] = []
        for (index, row) in rows.rows {
            guard let anchorY = rows.values[index] else { continue }
            let local = anchorY - metrics.offsetY
            guard local > 18, local < lyricsRect.height - 34, !row.text.isEmpty, row.frame.width > 20 else { continue }
            let font = UIFont.systemFont(ofSize: max(row.fontSize, 8), weight: .semibold)
            let measured = (row.text as NSString).size(withAttributes: [.font: font]).width
            // 一格按放大后的当前句留宽,字实际排在 1/1.08 里。
            let room = row.frame.width / 1.08
            let wraps = max(1, (measured / room).rounded(.up))
            let width = min(measured, room)
            // 一格上下各留了放大当前句的余量,译文排在原文下面。
            let top = row.frame.minY + row.frame.height * 0.037
            let y = lyricsRect.minY + top - metrics.offsetY + min(wraps * font.lineHeight + 4, row.frame.height)
            let left = lyricsRect.minX + 24 + row.frame.minX
            lines.append((
                TurntableLyricLine(
                    centerX: left + row.frame.width * row.alignment + (0.5 - row.alignment) * width, y: y, width: width, isActive: false
                ), abs(local - focus)
            ))
        }
        lines.sort { $0.distance < $1.distance }
        var result = lines.prefix(TurntableGroovePlan.maximumLines).map(\.line)
        if !result.isEmpty { result[0].isActive = true }
        return result
    }

    // MARK: 每一帧

    private func startLink() {
        if link == nil {
            let proxy = TurntableLyricsLinkTarget(self)
            let link = CADisplayLink(target: proxy, selector: #selector(TurntableLyricsLinkTarget.tick(_:)))
            let maximum = Float(stage?.window?.windowScene?.screen.maximumFramesPerSecond ?? 60)
            link.preferredFrameRateRange = CAFrameRateRange(minimum: min(80, maximum), maximum: maximum, preferred: maximum)
            link.add(to: .main, forMode: .common)
            self.link = link
            lastTimestamp = nil
        }
    }

    private func stopLink() {
        link?.invalidate()
        link = nil
        lastTimestamp = nil
    }

    fileprivate func tick(_ link: CADisplayLink) {
        guard let run, stage?.window != nil, UIApplication.shared.applicationState != .background else {
            progress = target
            return settle()
        }
        let started = CACurrentMediaTime()
        // 按这一帧要显示的时刻算,掉了帧也不会慢下来。
        let step = lastTimestamp.map { min(max(link.targetTimestamp - $0, 0), 0.05) } ?? 1 / 120
        lastTimestamp = link.targetTimestamp
        clock += step
        let heading: Double = target > progress ? 1 : -1
        speed += (heading / run.style.duration - speed) * (1 - exp(-step * 26))
        progress += speed * step
        let arrived = heading > 0 ? progress >= target : progress <= target
        if arrived { progress = target }
        followLyrics(step)
        render()
        frames.note(link.targetTimestamp, work: CACurrentMediaTime() - started)
        if arrived { settle() }
    }

    private func render() {
        guard let run, let setup else { return }
        let frame = TurntableLyricsChoreography.frame(
            style: run.style, progress: progress, geometry: run.geometry, isLight: setup.isLight
        )
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        pose(frame, run: run)
        stage?.apply(frame, run: run, progress: progress, clock: clock, rotation: surfaces.radians, setup: setup)
        CATransaction.commit()
        if drivesLyrics, lyrics != frame.lyrics { lyrics = frame.lyrics }
    }

    // MARK: 唱片与唱臂的图层

    private var discView: UIView? { surfaces.surface as? UIView }
    private var armView: ProMotionTonearmUIView? { surfaces.arm as? ProMotionTonearmUIView }

    private func prepareSurfaces(for run: TurntableLyricsRun) {
        guard let disc = discView else { return }
        setResolutionBoost(1, on: disc)
        switch run.style {
        case .groove: disc.layer.mask = TurntableDiscMask.circle(in: disc.bounds)
        case .horizon: disc.layer.mask = TurntableDiscMask.fade(in: disc.bounds)
        case .sleeve: disc.layer.mask = nil
        }
        TurntableDiscDressing.dress(disc, labelRadius: run.style == .horizon ? run.geometry.labelRadius : nil,
                                    discRadius: run.geometry.discRadius, tint: setup?.lead ?? SIMD3(1, 1, 1))
    }

    private func setResolutionBoost(_ boost: Double, on disc: UIView) {
        guard surfaces.resolutionBoost != boost else { return }
        surfaces.resolutionBoost = boost
        disc.setNeedsLayout()
    }

    /// 看不见时转盘自己会停下刷新,露出来要叫它一声,不然回到封面后唱片不转。
    private func setOpacity(_ opacity: Float, on disc: UIView) {
        let wasHidden = disc.layer.opacity <= 0.01
        disc.layer.opacity = opacity
        if wasHidden, opacity > 0.01 { disc.setNeedsLayout() }
    }

    /// 唱片视图的 frame 由 SwiftUI 排版时重设,在它身上加 transform 会把它自己的尺寸反推坏。
    /// 变换放在装着它的那一层容器的子图层上,SwiftUI 不碰这个属性。
    private func place(_ disc: UIView, _ frame: TurntableLyricsFrame.Disc?, home: CGPoint, springs: Bool = false) {
        guard let host = disc.superview?.layer else { return }
        var transform = CATransform3DIdentity
        if let frame {
            // sublayerTransform 绕容器的锚点作用,换算成绕唱片自己的中心。
            let anchorX = host.bounds.minX + host.bounds.width * host.anchorPoint.x
            let anchorY = host.bounds.minY + host.bounds.height * host.anchorPoint.y
            transform = CATransform3DMakeAffineTransform(CGAffineTransform(
                a: frame.scaleX, b: 0, c: 0, d: frame.scaleY,
                tx: (disc.center.x - anchorX) * (1 - frame.scaleX) + frame.center.x - home.x,
                ty: (disc.center.y - anchorY) * (1 - frame.scaleY) + frame.center.y - home.y
            ))
        }
        let key = "sublayerTransform"
        let shown = host.presentation()?.sublayerTransform ?? host.sublayerTransform
        host.sublayerTransform = transform
        host.removeAnimation(forKey: key)
        guard springs, !CATransform3DEqualToTransform(shown, transform) else { return }
        let spring = CASpringAnimation(perceptualDuration: 0.4, bounce: 0)
        spring.keyPath = key
        spring.fromValue = NSValue(caTransform3D: shown)
        spring.toValue = NSValue(caTransform3D: transform)
        spring.duration = spring.settlingDuration
        host.add(spring, forKey: key)
    }

    private func pose(_ frame: TurntableLyricsFrame, run: TurntableLyricsRun, springs: Bool = false) {
        armView?.parking = frame.arm.park
        armView?.alpha = CGFloat(frame.arm.opacity)
        guard let disc = discView else { return }
        place(disc, frame.disc, home: run.geometry.discCenter, springs: springs)
        setOpacity(Float(frame.disc.opacity), on: disc)
        switch run.style {
        case .groove: TurntableDiscMask.setKeep(frame.disc.keep, discRadius: run.geometry.discRadius, on: disc.layer)
        case .horizon:
            TurntableDiscMask.setFade(above: run.geometry.lyricsBottom, frame: frame.disc, on: disc.layer)
            TurntableDiscDressing.update(disc, hidesLabel: frame.disc.hidesLabel,
                                         glint: Double(min(1, max(0, (frame.disc.scaleX - 1) / 1.6))), isPlaying: setup?.isPlaying == true)
        case .sleeve: break
        }
    }

    /// 停着的时候:封面位把唱片、唱臂摆回原样;「推近唱片」停在歌词后面时按现在的版面摆好。
    private func refreshAtRest(movesSmoothly: Bool) {
        guard let setup else { return }
        guard progress == 1 else {
            armView?.parking = 0
            armView?.alpha = 1
            guard let disc = discView else { return }
            place(disc, nil, home: .zero)
            setOpacity(1, on: disc)
            disc.layer.mask = nil
            TurntableDiscDressing.undress(disc)
            setResolutionBoost(1, on: disc)
            return
        }
        guard deckBehindLyrics != nil, setup.style == .horizon, let geometry = geometry(for: setup), let disc = discView else { return }
        let run = TurntableLyricsRun(style: .horizon, geometry: geometry, strands: [])
        let frame = TurntableLyricsChoreography.frame(style: .horizon, progress: 1, geometry: geometry, isLight: setup.isLight)
        // 还没布置过,或者唱片换了大小。
        if (disc.layer.mask as? CAGradientLayer)?.frame != TurntableDiscMask.fadeFrame(in: disc.bounds) { prepareSurfaces(for: run) }
        setResolutionBoost(2, on: disc)
        if movesSmoothly, setup.isAwake, !setup.reduceMotion {
            UIView.animate(springDuration: 0.4, bounce: 0) { pose(frame, run: run, springs: true) }
        } else {
            pose(frame, run: run)
        }
    }
}

@MainActor
private final class TurntableLyricsLinkTarget: NSObject {
    weak var owner: TurntableLyricsMotion?
    init(_ owner: TurntableLyricsMotion) { self.owner = owner }
    @objc func tick(_ link: CADisplayLink) {
        guard let owner else { return link.invalidate() }
        owner.tick(link)
    }
}

// MARK: - 唱片上的遮罩与装饰

/// 唱片图层上的遮罩:「声纹化词」从外往里收成圆,「推近唱片」在播放控件上面淡掉。
@MainActor
enum TurntableDiscMask {
    static func circle(in bounds: CGRect) -> CALayer {
        let mask = CALayer()
        mask.frame = bounds
        mask.cornerRadius = bounds.width / 2
        mask.backgroundColor = UIColor.black.cgColor
        return mask
    }

    static func setKeep(_ keep: CGFloat, discRadius: CGFloat, on layer: CALayer) {
        guard let mask = layer.mask, !(mask is CAGradientLayer) else { return }
        // 整张时连盘外那圈淡影一起留着。
        let side = keep >= 0.999 ? layer.bounds.width * 1.2 : discRadius * 2 * keep
        mask.bounds = CGRect(x: 0, y: 0, width: side, height: side)
        mask.position = CGPoint(x: layer.bounds.midX, y: layer.bounds.midY)
        mask.cornerRadius = side / 2
    }

    static func fadeFrame(in bounds: CGRect) -> CGRect { bounds.insetBy(dx: -8, dy: 0) }

    static func fade(in bounds: CGRect) -> CAGradientLayer {
        let mask = CAGradientLayer()
        mask.frame = fadeFrame(in: bounds)
        mask.colors = [UIColor.black.cgColor, UIColor.black.cgColor, UIColor.clear.cgColor]
        mask.locations = [0, 1, 1]
        return mask
    }

    /// 页面上的一条水平线换算到唱片自己的坐标里:唱片在变大、压扁,淡出的位置不动。
    static func setFade(above bottom: CGFloat, frame: TurntableLyricsFrame.Disc, on layer: CALayer) {
        guard let mask = layer.mask as? CAGradientLayer, layer.bounds.height > 1, frame.scaleY > 0.01 else { return }
        func local(_ y: CGFloat) -> Double { Double(min(1, max(0, (y - frame.center.y) / (frame.scaleY * layer.bounds.height) + 0.5))) }
        mask.locations = [0, NSNumber(value: local(bottom - 92)), NSNumber(value: local(bottom - 4))]
    }
}

/// 「推近唱片」时加在唱片上的两样:封面飞走后盘心的空白圆标,和跟着唱片转的几道反光(放平以后看得出在转)。
@MainActor
enum TurntableDiscDressing {
    private static let blankName = "turntable.blankLabel"
    private static let glintName = "turntable.glints"

    private static func layer(_ name: String, on disc: UIView) -> CALayer? {
        disc.layer.sublayers?.first { $0.name == name }
    }

    static func undress(_ disc: UIView) {
        layer(blankName, on: disc)?.removeFromSuperlayer()
        layer(glintName, on: disc)?.removeFromSuperlayer()
    }

    static func dress(_ disc: UIView, labelRadius: CGFloat?, discRadius: CGFloat, tint: SIMD3<Float>) {
        undress(disc)
        guard let labelRadius else { return }
        let center = CGPoint(x: disc.bounds.midX, y: disc.bounds.midY)
        let blank = CALayer()
        blank.name = blankName
        let side = min(labelRadius, discRadius * 0.5) * 2.04
        blank.bounds = CGRect(x: 0, y: 0, width: side, height: side)
        blank.position = center
        blank.cornerRadius = side / 2
        blank.backgroundColor = UIColor(red: 0.05, green: 0.045, blue: 0.06, alpha: 1).cgColor
        blank.isHidden = true
        disc.layer.addSublayer(blank)

        let glints = CAShapeLayer()
        glints.name = glintName
        glints.frame = disc.bounds
        glints.fillColor = nil
        glints.strokeColor = UIColor(red: CGFloat(0.5 + tint.x * 0.5), green: CGFloat(0.5 + tint.y * 0.5),
                                     blue: CGFloat(0.5 + tint.z * 0.5), alpha: 1).cgColor
        glints.lineWidth = 0.5
        glints.lineCap = .round
        glints.contentsScale = (disc.window?.windowScene?.screen.scale ?? 3) * 2
        let path = CGMutablePath()
        for index in 0 ..< 9 {
            let radius = discRadius * (0.52 + 0.05 * CGFloat(index)), start = CGFloat(index) * 2.1
            path.move(to: CGPoint(x: center.x + cos(start) * radius, y: center.y + sin(start) * radius))
            path.addArc(center: center, radius: radius, startAngle: start, endAngle: start + 0.5, clockwise: false)
        }
        glints.path = path
        glints.opacity = 0
        let spin = CABasicAnimation(keyPath: "transform.rotation.z")
        spin.fromValue = 0
        spin.toValue = Double.pi * 2
        spin.duration = TurntableChoreographyPolicy.visualSpinPeriod
        spin.repeatCount = .infinity
        spin.isRemovedOnCompletion = false
        glints.add(spin, forKey: "spin")
        disc.layer.addSublayer(glints)
    }

    static func update(_ disc: UIView, hidesLabel: Bool, glint: Double, isPlaying: Bool) {
        layer(blankName, on: disc)?.isHidden = !hidesLabel
        guard let glints = layer(glintName, on: disc) else { return }
        glints.opacity = Float(glint * 0.34)
        guard (glints.speed > 0) != isPlaying else { return }
        if isPlaying {
            let paused = glints.timeOffset
            glints.speed = 1
            glints.timeOffset = 0
            glints.beginTime = 0
            glints.beginTime = glints.convertTime(CACurrentMediaTime(), from: nil) - paused
        } else {
            let now = glints.convertTime(CACurrentMediaTime(), from: nil)
            glints.speed = 0
            glints.timeOffset = now
        }
    }
}

// MARK: - 飞行的封面与声槽

/// 盖在整页上、只在转场时有东西的一层。
final class TurntableLyricsStageView: UIView {
    /// 封面按固定边长画,飞行时只缩放。
    private static let side: CGFloat = 180

    private let coverView = UIView()
    private let shadowLayer = CALayer()
    private let imageLayer = CALayer()
    private var groove: TurntableGrooveView?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        isOpaque = false
        backgroundColor = .clear
        let bounds = CGRect(x: 0, y: 0, width: Self.side, height: Self.side)
        coverView.bounds = bounds
        coverView.isHidden = true
        shadowLayer.frame = bounds
        shadowLayer.shadowPath = UIBezierPath(roundedRect: bounds, cornerRadius: Self.side * 0.12).cgPath
        shadowLayer.shadowColor = UIColor.black.cgColor
        shadowLayer.shadowRadius = 20
        shadowLayer.shadowOffset = CGSize(width: 0, height: 8)
        shadowLayer.shadowOpacity = 1
        imageLayer.frame = bounds
        imageLayer.masksToBounds = true
        imageLayer.contentsGravity = .resizeAspectFill
        imageLayer.minificationFilter = .trilinear
        coverView.layer.addSublayer(shadowLayer)
        coverView.layer.addSublayer(imageLayer)
        addSubview(coverView)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func begin(_ run: TurntableLyricsRun, image: CGImage?, tint: SIMD3<Float>) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayer.contents = image
        imageLayer.backgroundColor = UIColor(red: CGFloat(tint.x), green: CGFloat(tint.y), blue: CGFloat(tint.z), alpha: 1).cgColor
        groove?.removeFromSuperview()
        groove = nil
        if !run.strands.isEmpty, let view = TurntableGrooveView(strands: run.strands) {
            view.frame = bounds
            insertSubview(view, belowSubview: coverView)
            groove = view
        }
        CATransaction.commit()
    }

    func apply(
        _ frame: TurntableLyricsFrame, run: TurntableLyricsRun, progress: Double, clock: Double,
        rotation: Double, setup: TurntableLyricsSetup
    ) {
        let cover = frame.cover
        coverView.isHidden = !cover.isVisible
        if cover.isVisible {
            let scale = cover.side / Self.side
            let turn = rotation.remainder(dividingBy: .pi * 2) * cover.spin + cover.tilt
            coverView.center = cover.center
            coverView.transform = CGAffineTransform(rotationAngle: CGFloat(turn)).scaledBy(x: scale, y: scale)
            imageLayer.cornerRadius = Self.side * cover.cornerRatio
            shadowLayer.opacity = Float(cover.shadow * 0.34)
        }
        groove?.draw(progress: progress, clock: clock, shift: run.lyricsShift, setup: setup)
    }

    func replaceStrands(_ strands: [TurntableGrooveStrand]) {
        groove?.replace(strands)
    }

    /// 收工:飞行的封面藏起来,声槽那一层连同它的画布一起放掉。
    func end() {
        coverView.isHidden = true
        imageLayer.contents = nil
        groove?.removeFromSuperview()
        groove = nil
    }
}

struct TurntableLyricsStage: UIViewRepresentable {
    let motion: TurntableLyricsMotion

    func makeUIView(context: Context) -> TurntableLyricsStageView {
        let view = TurntableLyricsStageView()
        motion.stage = view
        return view
    }

    func updateUIView(_ view: TurntableLyricsStageView, context: Context) {
        if motion.stage !== view { motion.stage = view }
    }
}
#endif
