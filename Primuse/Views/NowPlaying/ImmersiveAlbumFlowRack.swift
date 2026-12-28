import Foundation
import PrimuseKit
import SwiftUI

// 全屏「封面流」(#191)的三种陈列样式、流光舞台零件与三端共用的浏览状态。
// 几何与规则在 `AlbumFlowLayoutPolicy` / `AlbumFlowBrowsePolicy`，舞台入口在 `ImmersiveStageView.albumFlowScene`，
// 手势、触控板、方向键与遥控器由各端全屏页接进 `ImmersiveAlbumFlowBrowser`。

/// 封面流里一张唱片的标题、取色与封面归属键，由平台容器按播放队列注入。
struct ImmersiveAlbumFlowCardInfo {
    let title: String
    /// 这首歌自己封面的取色；还没取到时为 nil，退回当前主色。
    let tint: Color?
    /// 封面归属键（封面文件名或专辑标识）：相邻曲目同封面时自动错位截取不同局部。
    var coverKey: String? = nil
}

/// 封面流舞台下方的半透明胶囊提示：浏览别的唱片时说明怎么播，切换陈列样式时闪现样式名称。
enum ImmersiveAlbumFlowHint: Equatable {
    case tapOrSwipeUp
    case click
    case select
    case queuedNext
    case styleChanged(AlbumFlowStyle)

    struct Item: Identifiable {
        let symbol: String
        let text: String
        var id: String { "\(symbol):\(text)" }
    }

    var items: [Item] {
        switch self {
        case .tapOrSwipeUp:
            [
                Item(symbol: "hand.tap", text: String(localized: "immersive_flow_hint_tap_play")),
                Item(symbol: "arrow.up", text: String(localized: "immersive_flow_hint_swipe_up_next")),
            ]
        case .click:
            [Item(symbol: "cursorarrow.click", text: String(localized: "immersive_flow_hint_click_play"))]
        case .select:
            [Item(symbol: "play.circle", text: String(localized: "immersive_flow_hint_select_play"))]
        case .queuedNext:
            [Item(symbol: "text.line.first.and.arrowtriangle.forward", text: String(localized: "apple_music_queued_next"))]
        case .styleChanged(let style):
            [Item(symbol: style.symbol, text: PMString(style.titleKey))]
        }
    }

    var isTransientNotice: Bool {
        switch self {
        case .queuedNext, .styleChanged: true
        case .tapOrSwipeUp, .click, .select: false
        }
    }
}

// MARK: - 浏览状态

/// 封面流的浏览状态，三端全屏页各持一份：左右拨动只是浏览，停住的那张展开，选中才换歌；
/// 三秒无操作自动回到正在播的那张。
@MainActor
@Observable
final class ImmersiveAlbumFlowBrowser {
    private(set) var position: Double = 0
    private(set) var settle: Double = 1
    private(set) var queueLift: Double = 0
    private(set) var hint: ImmersiveAlbumFlowHint? = nil

    @ObservationIgnored var browseHint: ImmersiveAlbumFlowHint
    @ObservationIgnored var reduceMotion = false
    @ObservationIgnored private(set) var isTracking = false
    @ObservationIgnored private var browsedItemID: String? = nil
    @ObservationIgnored private var dragAnchor: Double = 0
    @ObservationIgnored private var dragStartSettle: Double = 1
    @ObservationIgnored private var lastDetent = 0
    @ObservationIgnored private var lastInteraction: TimeInterval = 0
    @ObservationIgnored private var hasShownBrowseHint = false
    @ObservationIgnored private var motionTask: Task<Void, Never>? = nil
    @ObservationIgnored private var returnTask: Task<Void, Never>? = nil
    @ObservationIgnored private var hintTask: Task<Void, Never>? = nil

    init(browseHint: ImmersiveAlbumFlowHint) {
        self.browseHint = browseHint
    }
}

extension ImmersiveAlbumFlowBrowser {
    var browseIndex: Int { Int(position.rounded()) }
    var isBrowsing: Bool { browseIndex != 0 }

    func beginDrag() {
        motionTask?.cancel()
        returnTask?.cancel()
        isTracking = true
        dragAnchor = position
        dragStartSettle = settle
        lastDetent = browseIndex
        noteInteraction()
        clearBrowseHint()
    }

    @discardableResult
    func updateDrag(translation: Double, layout: AlbumFlowLayoutPolicy.Layout, before: Int, after: Int) -> Bool {
        guard isTracking else { return false }
        noteInteraction()
        position = layout.browsePosition(from: dragAnchor, translation: translation, before: before, after: after)
        settle = AlbumFlowBrowsePolicy.dragSettle(from: dragStartSettle, travelled: abs(position - dragAnchor))
        let detent = AlbumFlowBrowsePolicy.detent(at: position, before: before, after: after)
        guard detent != lastDetent else { return false }
        lastDetent = detent
        return true
    }

    func endDrag(predictedTranslation: Double, layout: AlbumFlowLayoutPolicy.Layout, neighbors: AlbumFlowNeighbors) {
        guard isTracking else { return }
        isTracking = false
        let before = neighbors.before.count
        let after = neighbors.after.count
        let predicted = layout.browsePosition(
            from: dragAnchor,
            translation: predictedTranslation,
            before: before,
            after: after
        )
        let target = AlbumFlowBrowsePolicy.releaseTarget(
            position: position,
            predictedPosition: predicted,
            before: before,
            after: after
        )
        move(to: target, itemID: neighbors.itemID(at: target))
    }

    func cancelDrag(neighbors: AlbumFlowNeighbors) {
        guard isTracking else { return }
        isTracking = false
        let target = AlbumFlowBrowsePolicy.detent(
            at: position,
            before: neighbors.before.count,
            after: neighbors.after.count
        )
        move(to: target, itemID: neighbors.itemID(at: target))
    }

    @discardableResult
    func step(by delta: Int, neighbors: AlbumFlowNeighbors) -> Bool {
        noteInteraction()
        guard !isTracking else { return false }
        let target = AlbumFlowBrowsePolicy.step(
            from: browseIndex,
            by: delta,
            before: neighbors.before.count,
            after: neighbors.after.count
        )
        guard target != browseIndex else { return false }
        move(to: target, itemID: neighbors.itemID(at: target))
        return true
    }

    func select(_ offset: Int, neighbors: AlbumFlowNeighbors) {
        noteInteraction()
        let target = AlbumFlowBrowsePolicy.step(
            from: offset,
            by: 0,
            before: neighbors.before.count,
            after: neighbors.after.count
        )
        guard !isTracking, target != browseIndex else { return }
        move(to: target, itemID: neighbors.itemID(at: target))
    }

    func commitBrowsedCard() -> Int? {
        guard isBrowsing, !isTracking else { return nil }
        returnTask?.cancel()
        clearBrowseHint()
        return browseIndex
    }

    func returnToPlaying() {
        guard !isTracking else { return }
        guard position != 0 || settle != 1 || browsedItemID != nil else { return }
        move(to: 0, itemID: nil)
    }

    func noteInteraction() {
        lastInteraction = ProcessInfo.processInfo.systemUptime
    }

    /// 手势或菜单切换陈列样式后弹出简短胶囊提示。
    func announceStyle(_ style: AlbumFlowStyle) {
        noteInteraction()
        show(.styleChanged(style), for: AlbumFlowBrowsePolicy.styleToastDuration)
    }

    func updateQueueLift(translation: Double, centerSide: Double) {
        noteInteraction()
        queueLift = AlbumFlowBrowsePolicy.queueLiftOffset(translation: translation, centerSide: centerSide)
    }

    func endQueueLift(translation: Double, predictedTranslation: Double, centerSide: Double) -> Bool {
        noteInteraction()
        animate(.spring(response: 0.36, dampingFraction: 0.8)) { queueLift = 0 }
        return AlbumFlowBrowsePolicy.queueLiftCommits(
            translation: translation,
            predictedTranslation: predictedTranslation,
            centerSide: centerSide
        )
    }

    func didQueueNext() {
        returnToPlaying()
        show(.queuedNext, for: AlbumFlowBrowsePolicy.confirmationDuration)
    }

    func reconcile(with neighbors: AlbumFlowNeighbors) {
        let before = neighbors.before.count
        let after = neighbors.after.count
        if isTracking {
            let clamped = min(max(position, -Double(before)), Double(after))
            dragAnchor += clamped - position
            position = clamped
            return
        }
        motionTask?.cancel()
        let target = browsedItemID.flatMap { neighbors.offset(ofItemID: $0) } ?? 0
        if target == 0 {
            browsedItemID = nil
            hasShownBrowseHint = false
            returnTask?.cancel()
            clearBrowseHint()
        }
        position = Double(target)
        settle = 1
    }

    func reset() {
        motionTask?.cancel()
        returnTask?.cancel()
        hintTask?.cancel()
        isTracking = false
        browsedItemID = nil
        hasShownBrowseHint = false
        position = 0
        settle = 1
        queueLift = 0
        hint = nil
    }

    private func move(to target: Int, itemID: String?) {
        motionTask?.cancel()
        browsedItemID = target == 0 ? nil : itemID
        let destination = Double(target)
        let motion = AlbumFlowBrowsePolicy.motion(distance: abs(destination - position), reduceMotion: reduceMotion)
        if motion.collapse == 0 && motion.expand == 0 {
            animate(.smooth(duration: max(motion.travel, 0.46))) {
                position = destination
                settle = 1
            }
        } else {
            let collapses = settle > 0.01
            if collapses {
                animate(.easeIn(duration: motion.collapse)) { settle = 0 }
            }
            motionTask = Task { @MainActor [weak self] in
                if collapses {
                    try? await Task.sleep(for: .seconds(motion.collapse))
                }
                guard !Task.isCancelled, let self else { return }
                self.animate(.smooth(duration: motion.travel)) { self.position = destination }
                try? await Task.sleep(for: .seconds(motion.travel))
                guard !Task.isCancelled else { return }
                self.animate(.smooth(duration: motion.expand)) { self.settle = 1 }
            }
        }
        landed(on: target)
    }

    private func landed(on target: Int) {
        returnTask?.cancel()
        guard target != 0 else {
            hasShownBrowseHint = false
            clearBrowseHint()
            return
        }
        if !hasShownBrowseHint {
            hasShownBrowseHint = true
            show(browseHint, for: AlbumFlowBrowsePolicy.hintDuration)
        }
        scheduleReturn()
    }

    private func scheduleReturn() {
        returnTask?.cancel()
        returnTask = Task { @MainActor [weak self] in
            while let wait = self?.nextReturnCheck() {
                try? await Task.sleep(for: .seconds(wait))
                if Task.isCancelled { return }
            }
        }
    }

    private func nextReturnCheck() -> Double? {
        guard isBrowsing || browsedItemID != nil else { return nil }
        let idle = ProcessInfo.processInfo.systemUptime - lastInteraction
        if AlbumFlowBrowsePolicy.shouldReturnToPlaying(
            browseIndex: browseIndex,
            isInteracting: isTracking || queueLift != 0,
            idle: idle
        ) {
            returnToPlaying()
            return nil
        }
        return max(AlbumFlowBrowsePolicy.idleReturnDelay - idle, 0.25)
    }

    private func show(_ value: ImmersiveAlbumFlowHint, for duration: Double) {
        hintTask?.cancel()
        animate(.easeOut(duration: 0.22)) { hint = value }
        hintTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(duration))
            guard !Task.isCancelled, let self, self.hint == value else { return }
            self.animate(.easeOut(duration: 0.3)) { self.hint = nil }
        }
    }

    private func clearBrowseHint() {
        guard let hint, !hint.isTransientNotice else { return }
        hintTask?.cancel()
        animate(.easeOut(duration: 0.2)) { self.hint = nil }
    }

    private func animate(_ animation: Animation, _ changes: () -> Void) {
        withAnimation(reduceMotion ? nil : animation, changes)
    }
}

// MARK: - 槽位与封面局部编排

struct ImmersiveAlbumFlowSlot: Identifiable {
    let id: String
    let offset: Int
    /// 实际向容器取封面的偏移量：真实队列项等于 `offset`，虚影补位项借用队列里已有的封面。
    let sourceOffset: Int
    let isEcho: Bool
    /// 封面水平局部取景相位（0…1）。
    let slicePhase: Double
    /// 是否与相邻卡片共用同一张封面（需要开启全景局部错位，避免一排重复纹理）。
    let usesPanoramaSlice: Bool

    static func build(
        before: Int,
        after: Int,
        isLandscape: Bool,
        style: AlbumFlowStyle,
        itemID: (Int) -> String?,
        cardInfo: (Int) -> ImmersiveAlbumFlowCardInfo?
    ) -> [ImmersiveAlbumFlowSlot] {
        let minPerSide = AlbumFlowLayoutPolicy.minimumVisualSlotsPerSide(isLandscape: isLandscape, style: style)
        let leftTotal = max(before, minPerSide)
        let rightTotal = max(after, minPerSide)
        let echoPool = buildEchoPool(before: before, after: after)

        struct RawSlot {
            let id: String
            let offset: Int
            let sourceOffset: Int
            let isEcho: Bool
            let coverIdentity: String
        }

        var seen = Set<String>()
        let rawSlots: [RawSlot] = (-leftTotal ... rightTotal).map { offset in
            let isEcho = offset < -before || offset > after
            let sourceOffset: Int
            let baseID: String
            if isEcho {
                let pick = abs(offset * 5 + (offset < 0 ? 1 : 3)) % max(echoPool.count, 1)
                sourceOffset = echoPool[pick]
                baseID = "echo:\(offset)"
            } else {
                sourceOffset = offset
                baseID = itemID(offset) ?? "offset:\(offset)"
            }
            let uniqueID = seen.insert(baseID).inserted ? baseID : "\(baseID)#\(offset)"
            seen.insert(uniqueID)
            let info = cardInfo(sourceOffset)
            let key = info?.coverKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let fallbackKey = key.isEmpty ? "source:\(sourceOffset):\(info?.title ?? "")" : key
            return RawSlot(id: uniqueID, offset: offset, sourceOffset: sourceOffset, isEcho: isEcho, coverIdentity: fallbackKey)
        }

        // 统计连续相同封面的区间（跳过居中 0 号主卡），把同一张封面的不同局部依次分配给相邻唱片。
        var runIndices = Array(repeating: 0, count: rawSlots.count)
        var runCounts = Array(repeating: 1, count: rawSlots.count)
        var cursor = 0
        while cursor < rawSlots.count {
            if rawSlots[cursor].offset == 0 {
                cursor += 1
                continue
            }
            var end = cursor + 1
            while end < rawSlots.count,
                  rawSlots[end].offset != 0,
                  rawSlots[end].coverIdentity == rawSlots[cursor].coverIdentity {
                end += 1
            }
            let count = end - cursor
            if count > 1 {
                for index in cursor..<end {
                    runIndices[index] = index - cursor
                    runCounts[index] = count
                }
            }
            cursor = end
        }

        return rawSlots.enumerated().map { index, raw in
            let runCount = runCounts[index]
            let phase = AlbumFlowLayoutPolicy.slicePhase(
                offset: raw.offset,
                runIndex: runIndices[index],
                runCount: runCount,
                isEcho: raw.isEcho
            )
            return ImmersiveAlbumFlowSlot(
                id: raw.id,
                offset: raw.offset,
                sourceOffset: raw.sourceOffset,
                isEcho: raw.isEcho,
                slicePhase: phase,
                usesPanoramaSlice: runCount > 1 || raw.isEcho
            )
        }
    }

    private static func buildEchoPool(before: Int, after: Int) -> [Int] {
        var pool: [Int] = []
        if after > 0 { pool.append(contentsOf: 1...after) }
        pool.append(0)
        if before > 0 { pool.append(contentsOf: (1...before).map { -$0 }) }
        return pool.isEmpty ? [0] : pool
    }
}

// MARK: - 唱片卡片（三种样式统一插值 + 全景局部切片 + 镜面倒影）

struct ImmersiveAlbumFlowRackCard: View, Animatable {
    let layout: AlbumFlowLayoutPolicy.Layout
    var position: Double
    var settle: Double
    let cornerRadius: CGFloat
    let slicePhase: Double
    let usesPanoramaSlice: Bool
    let isEcho: Bool
    let ambientTint: Color
    let spine: ImmersiveAlbumFlowSpine
    let cover: () -> AnyView
    let hero: AnyView?

    nonisolated var animatableData: AnimatablePair<Double, Double> {
        get { AnimatablePair(position, settle) }
        set {
            position = newValue.first
            settle = newValue.second
        }
    }

    var body: some View {
        let placement = layout.placement(at: position, settle: settle)
        if layout.isVisibleOnCanvas(placement) {
            cardContent(placement: placement)
        } else {
            Color.clear.frame(width: 0, height: 0).accessibilityHidden(true)
        }
    }

    private func cardContent(placement: AlbumFlowLayoutPolicy.Placement) -> some View {
        let base = CGFloat(max(layout.centerSide, 1))
        let spineShare = CGFloat(layout.spineFaceShare)
        let isRack = layout.style == .crystalRack
        let reveal = isRack ? (spineShare + (1 - spineShare) * CGFloat(placement.faceReveal)) : 1
        let revealedWidth = max(base * reveal, 1)
        let unpulled = CGFloat(1 - placement.pull)
        let cropZoom: CGFloat = (!isRack && usesPanoramaSlice) ? (1 + 0.16 * unpulled) : 1
        let cropPan: CGFloat = isRack
            ? CGFloat(0.5 - slicePhase) * base * (1 - reveal) * 0.82
            : (usesPanoramaSlice ? CGFloat(0.5 - slicePhase) * base * 0.14 * unpulled : 0)
        let cardOpacity = placement.opacity * (isEcho ? 0.56 : 1.0)
        let floorGap = CGFloat(max(layout.baseline - placement.bottomY, 0) / max(placement.scale, 0.25))
        let reflectionHeight = base * 0.28
        let innerAlignment: Alignment = position < 0 ? .trailing : .leading
        let faceRadius = isRack
            ? spine.cornerRadius + (cornerRadius - spine.cornerRadius) * CGFloat(placement.faceReveal)
            : cornerRadius
        let cardShape = RoundedRectangle(cornerRadius: faceRadius, style: .continuous)
        let showsReflection = placement.reflectionOpacity > 0.03
            && !(isEcho && ImmersiveDeviceConditions.shared.capsFastLayers)
        let rawCover = cover().frame(width: base, height: base).scaleEffect(cropZoom).offset(x: cropPan)

        return ZStack(alignment: .top) {
            if showsReflection {
                rawCover
                    .scaleEffect(x: 1, y: -1)
                    .frame(width: revealedWidth, height: reflectionHeight, alignment: .top)
                    .clipped()
                    .mask {
                        LinearGradient(stops: [
                            .init(color: .white.opacity(placement.reflectionOpacity * (isEcho ? 0.55 : 1)), location: 0),
                            .init(color: .white.opacity(placement.reflectionOpacity * 0.26), location: 0.45),
                            .init(color: .clear, location: 1),
                        ], startPoint: .top, endPoint: .bottom)
                    }
                    .offset(y: base + floorGap + 1)
                    .allowsHitTesting(false)
            }

            ZStack {
                rawCover
                    .frame(width: revealedWidth, height: base)
                    .clipShape(cardShape)
                    .overlay { cardShape.fill(ambientTint.opacity(isEcho ? 0.22 : 0.08 * Double(unpulled))) }
                    .overlay { cardShape.fill(.black.opacity(placement.shade)) }
                    .overlay {
                        cardShape.strokeBorder(
                            LinearGradient(
                                colors: [.white.opacity(isEcho ? 0.22 : 0.40), ambientTint.opacity(0.28), .white.opacity(0.08)],
                                startPoint: .topLeading, endPoint: .bottomTrailing
                            ),
                            lineWidth: isRack ? 0.85 : 1.15
                        )
                    }
                    .overlay(alignment: innerAlignment) {
                        if abs(position) > 0.08 {
                            LinearGradient(
                                colors: [.white.opacity(0.52 * placement.innerRimGlow), ambientTint.opacity(0.45 * placement.innerRimGlow), .clear],
                                startPoint: position < 0 ? .trailing : .leading, endPoint: position < 0 ? .leading : .trailing
                            )
                            .frame(width: min(max(revealedWidth * 0.14, 2.2), max(base * 0.045, 3)))
                            .clipShape(cardShape)
                        }
                    }
                    .opacity(placement.faceOpacity)
                    .background {
                        cardShape.inset(by: 0.5).fill(.black).shadow(
                            color: .black.opacity((isRack ? 0.18 : 0.30 * (1 - placement.pull * 0.4)) * placement.faceOpacity),
                            radius: isRack ? 7 : 15,
                            x: position < -0.05 ? -4 : (position > 0.05 ? 4 : 0), y: 7
                        )
                    }

                if let hero {
                    hero.frame(width: base, height: base).opacity(placement.heroOpacity).transition(.opacity)
                }

                if placement.spineOpacity > 0.005 {
                    spine.opacity(placement.spineOpacity)
                }
            }
            .frame(width: base, height: base)
        }
        .frame(width: base, height: base, alignment: .top)
        .rotationEffect(.degrees(placement.cantDegrees), anchor: .bottom)
        .modifier(AlbumFlowPerspectiveTilt(degrees: placement.tiltDegrees, isEnabled: layout.tiltDegrees != 0))
        .scaleEffect(CGFloat(placement.scale), anchor: .bottom)
        .opacity(cardOpacity)
        .position(x: CGFloat(placement.midX), y: CGFloat(placement.bottomY) - base / 2)
        .accessibilityHidden(hero == nil)
    }
}

private struct AlbumFlowPerspectiveTilt: ViewModifier {
    let degrees: Double
    let isEnabled: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if isEnabled {
            content.rotation3DEffect(.degrees(degrees), axis: (x: 0, y: 1, z: 0), anchor: .center, perspective: 0.52)
        } else {
            content
        }
    }
}

/// 水晶书脊外层的亚克力折光壳：不再用纯色块糊死，而是让底下真实封面切片透出来，叠上晶透棱线与竖排歌名。
struct ImmersiveAlbumFlowSpine: View {
    let title: String
    let tint: Color
    let ambientTint: Color
    let width: CGFloat
    let height: CGFloat
    let fontSize: CGFloat
    let cornerRadius: CGFloat
    let isPlaying: Bool
    let isEcho: Bool

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        shape
            .fill(LinearGradient(stops: [
                .init(color: .white.opacity(0.22), location: 0),
                .init(color: tint.opacity(0.20), location: 0.28),
                .init(color: .black.opacity(isEcho ? 0.10 : 0.24), location: 0.72),
                .init(color: ambientTint.opacity(0.26), location: 1),
            ], startPoint: .leading, endPoint: .trailing))
            .frame(width: width, height: height)
            .overlay(alignment: .leading) {
                Rectangle()
                    .fill(LinearGradient(colors: [.white.opacity(0.64), .white.opacity(0.14)], startPoint: .top, endPoint: .bottom))
                    .frame(width: max(width * 0.05, 1.0))
                    .padding(.leading, width * 0.08)
                    .padding(.vertical, height * 0.025)
            }
            .overlay(alignment: .trailing) {
                Rectangle().fill(.white.opacity(0.16)).frame(width: 0.7)
                    .padding(.trailing, width * 0.07).padding(.vertical, height * 0.03)
            }
            .overlay {
                let cap = max(height * 0.018, 2.0)
                VStack(spacing: 0) {
                    Rectangle().fill(.black.opacity(0.20)).frame(height: cap)
                    Rectangle().fill(.white.opacity(0.24)).frame(height: 0.7)
                    Spacer(minLength: 0)
                    Rectangle().fill(.white.opacity(0.18)).frame(height: 0.7)
                    Rectangle().fill(.black.opacity(0.22)).frame(height: cap)
                }
            }
            .overlay {
                if !isEcho, !title.isEmpty {
                    // 用零模糊横向渐变托住竖排白字，避免为每根书脊分配离屏高斯模糊滤镜。
                    LinearGradient(stops: [
                        .init(color: .clear, location: 0),
                        .init(color: .black.opacity(0.26), location: 0.24),
                        .init(color: .black.opacity(0.26), location: 0.76),
                        .init(color: .clear, location: 1),
                    ], startPoint: .leading, endPoint: .trailing)
                    .frame(width: width, height: height * 0.86)
                    Text(verbatim: title)
                        .font(.system(size: fontSize, weight: .medium))
                        .foregroundStyle(.white.opacity(0.95))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(width: height * 0.82, height: width)
                        .rotationEffect(.degrees(90))
                        .shadow(color: .black.opacity(0.55), radius: 1.5, y: 0.8)
                }
            }
            .overlay(alignment: .top) {
                Capsule()
                    .fill(.white.opacity(isPlaying ? 0.96 : 0))
                    .frame(width: width * 0.36, height: max(height * 0.014, 2.2))
                    .shadow(color: .white.opacity(isPlaying ? 0.75 : 0), radius: 4)
                    .padding(.top, height * 0.05)
            }
            .clipShape(shape)
            .overlay {
                shape.strokeBorder(
                    LinearGradient(
                        colors: [.white.opacity(0.46), ambientTint.opacity(0.30), .white.opacity(0.14)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 1
                )
            }
    }
}

// MARK: - 流光背景、晶透台面与歌词提示带

/// 封面流的通透流光底：用当前选中（或浏览中）封面的柔化色彩铺满空气感底光，叠加左右邻曲色晕，彻底告别灰褐死黑。
struct ImmersiveAlbumFlowBackdrop: View {
    let activeCover: AnyView
    let activeKey: String
    let primaryTint: Color
    let secondaryTint: Color
    let leftTint: Color
    let rightTint: Color
    let glowCenter: UnitPoint
    let glowRadius: CGFloat
    let baseline: CGFloat
    let shelfHeight: CGFloat
    let isAnimating: Bool
    let isLowPower: Bool
    let reduceMotion: Bool

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color(red: 0.035, green: 0.042, blue: 0.078)

            if !isLowPower {
                GeometryReader { proxy in
                    activeCover
                        .frame(width: 96, height: 96)
                        .saturation(1.42)
                        .brightness(0.03)
                        .blur(radius: 18)
                        .drawingGroup()
                        .scaleEffect(
                            x: max(proxy.size.width / 74, 1.2),
                            y: max(proxy.size.height / 74, 1.2)
                        )
                        .frame(width: proxy.size.width, height: proxy.size.height)
                        .clipped()
                        .opacity(0.64)
                        .id(activeKey)
                        .transition(.opacity)
                }
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.5), value: activeKey)
            }

            LinearGradient(
                colors: [
                    primaryTint.opacity(isLowPower ? 0.42 : 0.24),
                    secondaryTint.opacity(0.32),
                    Color(red: 0.025, green: 0.030, blue: 0.058).opacity(0.68),
                ],
                startPoint: .top,
                endPoint: .bottom
            )

            ImmersiveAlbumFlowAmbience(
                primaryTint: primaryTint,
                leftTint: leftTint,
                rightTint: rightTint,
                glowCenter: glowCenter,
                glowRadius: glowRadius,
                baseline: baseline,
                shelfHeight: shelfHeight,
                isAnimating: isAnimating
            )

            // 仅在底部歌词与播放条背后轻轻托一层柔暗渐变，顶部与中段保持晶莹透亮。
            LinearGradient(
                stops: [
                    .init(color: .black.opacity(0.10), location: 0),
                    .init(color: .clear, location: 0.24),
                    .init(color: .clear, location: 0.68),
                    .init(color: .black.opacity(0.36), location: 1),
                ],
                startPoint: .top,
                endPoint: .bottom
            )
        }
        .allowsHitTesting(false)
    }
}

private struct ImmersiveAlbumFlowAmbience: View {
    @Environment(\.immersiveFrameRate) private var frameRate
    @Environment(\.immersiveMotionIntensity) private var motion
    let primaryTint: Color
    let leftTint: Color
    let rightTint: Color
    let glowCenter: UnitPoint
    let glowRadius: CGFloat
    let baseline: CGFloat
    let shelfHeight: CGFloat
    let isAnimating: Bool

    private static let breathPeriod = 12.0
    private static let sweepPeriod = 18.0

    var body: some View {
        let runsAmbience = isAnimating && !ImmersiveDeviceConditions.shared.capsFastLayers
        let interval = max(frameRate.minimumInterval(base: 1.0 / 12, televisionFloor: 1.0 / 12) ?? (1.0 / 15), 1.0 / 15)
        TimelineView(.animation(minimumInterval: interval, paused: !runsAmbience)) { context in
            let time = context.date.timeIntervalSinceReferenceDate * motion.speed
            let breath = runsAmbience ? sin(time / Self.breathPeriod * 2 * .pi) * motion.amplitude : 0
            let sweep = (time / Self.sweepPeriod).truncatingRemainder(dividingBy: 1)
            GeometryReader { geometry in
                ZStack(alignment: .topLeading) {
                    RadialGradient(
                        colors: [
                            .white.opacity(0.16 + 0.05 * breath),
                            primaryTint.opacity(0.44 + 0.10 * breath),
                            .clear,
                        ],
                        center: glowCenter,
                        startRadius: 0,
                        endRadius: glowRadius * (1.12 + 0.06 * breath)
                    )
                    RadialGradient(
                        colors: [leftTint.opacity(0.24), .clear],
                        center: UnitPoint(x: 0.18, y: glowCenter.y + 0.04),
                        startRadius: 0,
                        endRadius: glowRadius * 0.95
                    )
                    RadialGradient(
                        colors: [rightTint.opacity(0.24), .clear],
                        center: UnitPoint(x: 0.82, y: glowCenter.y + 0.04),
                        startRadius: 0,
                        endRadius: glowRadius * 0.95
                    )
                    ImmersiveAlbumFlowFloor(
                        tint: primaryTint,
                        shelfHeight: shelfHeight,
                        glint: runsAmbience ? sweep : nil
                    )
                    .frame(
                        width: geometry.size.width,
                        height: max(geometry.size.height - baseline, 0)
                    )
                    .offset(y: baseline)
                }
            }
        }
        .allowsHitTesting(false)
    }
}

private struct ImmersiveAlbumFlowFloor: View {
    let tint: Color
    var shelfHeight: CGFloat = 0
    var glint: Double? = nil

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .top) {
                LinearGradient(
                    colors: [
                        .white.opacity(0.08),
                        tint.opacity(0.20),
                        .black.opacity(0.18),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
                if shelfHeight > 0 {
                    LinearGradient(
                        colors: [.white.opacity(0.18), tint.opacity(0.08), .clear],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .frame(height: shelfHeight * 1.35)
                    .mask {
                        LinearGradient(
                            stops: [
                                .init(color: .clear, location: 0),
                                .init(color: .black, location: 0.12),
                                .init(color: .black, location: 0.88),
                                .init(color: .clear, location: 1),
                            ],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                    }
                }
                LinearGradient(
                    colors: [.white.opacity(0.04), .white.opacity(0.36), .white.opacity(0.04)],
                    startPoint: .leading,
                    endPoint: .trailing
                )
                .frame(height: 1)
                if let glint {
                    let width = geometry.size.width * 0.34
                    let x = (glint * 1.4 - 0.2) * geometry.size.width
                    Ellipse()
                        .fill(
                            RadialGradient(
                                colors: [.white.opacity(0.20), tint.opacity(0.10), .clear],
                                center: .center,
                                startRadius: 0,
                                endRadius: width / 2
                            )
                        )
                        .frame(width: width, height: width * 0.15)
                        .position(x: x, y: 0)
                    LinearGradient(
                        colors: [.white.opacity(0), .white.opacity(0.62), .white.opacity(0)],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                    .frame(width: width, height: 1.2)
                    .position(x: x, y: 0.5)
                }
            }
        }
        .allowsHitTesting(false)
    }
}

struct ImmersiveAlbumFlowBob: ViewModifier {
    @Environment(\.immersiveFrameRate) private var frameRate
    @Environment(\.immersiveMotionIntensity) private var motion
    let amplitude: CGFloat
    let isAnimating: Bool

    private static let period = 6.8

    func body(content: Content) -> some View {
        let runsBob = isAnimating && !ImmersiveDeviceConditions.shared.capsFastLayers
        let interval = max(frameRate.minimumInterval(base: 1.0 / 20, televisionFloor: 1.0 / 20) ?? (1.0 / 24), 1.0 / 24)
        TimelineView(.animation(minimumInterval: interval, paused: !runsBob)) { context in
            let time = context.date.timeIntervalSinceReferenceDate * motion.speed
            let wave = runsBob ? sin(time / Self.period * 2 * .pi) * motion.amplitude : 0
            content.offset(y: CGFloat(wave) * amplitude)
        }
    }
}

struct ImmersiveAlbumFlowFloorShadow: View {
    let width: CGFloat
    var tint: Color = .black

    var body: some View {
        Ellipse()
            .fill(
                RadialGradient(
                    colors: [.black.opacity(0.36), tint.opacity(0.22), .clear],
                    center: .center,
                    startRadius: 0,
                    endRadius: width / 2
                )
            )
            .frame(width: width, height: width * 0.13)
            .allowsHitTesting(false)
    }
}

struct ImmersiveAlbumFlowHintView: View {
    let hint: ImmersiveAlbumFlowHint
    let fontSize: CGFloat

    var body: some View {
        HStack(spacing: fontSize * 1.1) {
            ForEach(hint.items) { item in
                Label {
                    Text(verbatim: item.text)
                } icon: {
                    Image(systemName: item.symbol)
                }
            }
        }
        .font(.system(size: fontSize, weight: .medium))
        .foregroundStyle(ImmersiveStagePalette.text.opacity(0.94))
        .lineLimit(1)
        .minimumScaleFactor(0.7)
        .padding(.horizontal, fontSize * 1.05)
        .padding(.vertical, fontSize * 0.55)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay { Capsule().strokeBorder(.white.opacity(0.22), lineWidth: 0.9) }
    }
}

#if !os(tvOS)
/// 顶栏快速切换封面流三种陈列样式的菜单项。
struct ImmersiveAlbumFlowStyleMenu: View {
    @Binding var style: AlbumFlowStyle
    var onSelect: ((AlbumFlowStyle) -> Void)? = nil

    var body: some View {
        ForEach(AlbumFlowStyle.allCases) { item in
            Button {
                style = item
                onSelect?(item)
            } label: {
                Label {
                    Text(verbatim: PMString(item.titleKey))
                } icon: {
                    Image(systemName: style == item ? "checkmark" : item.symbol)
                }
            }
        }
    }
}
#endif
