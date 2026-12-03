#if os(macOS)
import os
import PrimuseKit
import SwiftUI

/// Native macOS slider that opts out of `isMovableByWindowBackground`.
///
/// SwiftUI's `Slider` can still be treated as draggable window background in
/// borderless/hidden-titlebar windows, which makes volume drags move the whole
/// window. Keeping this as an AppKit control lets the slider own mouse tracking.
struct PMVolumeSlider: NSViewRepresentable {
    @Binding var value: Double
    var range: ClosedRange<Double> = 0...1
    var controlSize: NSControl.ControlSize = .mini
    var isEnabled = true
    var trackThicknessScale: CGFloat? = nil
    /// 已填充那一段的颜色。nil 时 AppKit 用系统强调色，和 app 自己的主题色对不上。
    var fillColor: Color?
    var accessibilityLabel: String = String(localized: "volume")
    var accessibilityHelp: String?
    var allowsScrollWheelAdjustment = false
    var onEditingChanged: (Bool) -> Void = { _ in }

    func makeCoordinator() -> Coordinator {
        Coordinator(value: $value)
    }

    func makeNSView(context: Context) -> PMWindowSafeSlider {
        let slider = PMWindowSafeSlider(
            value: clampedValue,
            minValue: range.lowerBound,
            maxValue: range.upperBound,
            target: context.coordinator,
            action: #selector(Coordinator.valueChanged(_:))
        )
        slider.isContinuous = true
        slider.sliderType = .linear
        slider.sendAction(on: [.leftMouseDown, .leftMouseDragged, .leftMouseUp])
        slider.controlSize = controlSize
        slider.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        slider.setContentHuggingPriority(.defaultLow, for: .horizontal)
        slider.setAccessibilityLabel(accessibilityLabel)
        applyConfiguration(to: slider)
        return slider
    }

    nonisolated func updateNSView(_ nsView: PMWindowSafeSlider, context: Context) {
        nsView.update(self)
    }

    private var clampedValue: Double {
        min(range.upperBound, max(range.lowerBound, value))
    }

    fileprivate func applyConfiguration(to slider: PMWindowSafeSlider) {
        guard let coordinator = slider.target as? Coordinator else { return }
        coordinator.value = $value
        slider.onEditingChanged = onEditingChanged
        if slider.minValue != range.lowerBound { slider.minValue = range.lowerBound }
        if slider.maxValue != range.upperBound { slider.maxValue = range.upperBound }
        if slider.controlSize != controlSize { slider.controlSize = controlSize }
        if slider.isEnabled != isEnabled { slider.isEnabled = isEnabled }
        if slider.allowsScrollWheelAdjustment != allowsScrollWheelAdjustment {
            slider.allowsScrollWheelAdjustment = allowsScrollWheelAdjustment
        }
        let trackFillColor = fillColor.map { NSColor($0) }
        if slider.trackFillColor != trackFillColor { slider.trackFillColor = trackFillColor }
        if slider.trackThicknessScale != trackThicknessScale {
            slider.trackThicknessScale = trackThicknessScale
            slider.needsDisplay = true
        }
        slider.setAccessibilityLabel(accessibilityLabel)
        slider.setAccessibilityHelp(accessibilityHelp)
        coordinator.updateValue(clampedValue, on: slider)
    }

    @MainActor
    final class Coordinator: NSObject {
        var value: Binding<Double>

        init(value: Binding<Double>) {
            self.value = value
        }

        func updateValue(_ value: Double, on slider: NSSlider) {
            // AppKit owns the knob until mouse or scroll tracking finishes. A SwiftUI
            // refresh must not replace its position with an earlier binding.
            if let safeSlider = slider as? PMWindowSafeSlider,
               safeSlider.isTrackingMouse || safeSlider.isScrollEditing {
                return
            }
            if abs(slider.doubleValue - value) > 0.0005 {
                slider.doubleValue = value
            }
        }

        @objc func valueChanged(_ sender: NSSlider) {
            value.wrappedValue = sender.doubleValue
        }
    }
}

final class PMThicknessSliderCell: NSSliderCell {
    override func drawBar(inside rect: NSRect, flipped: Bool) {
        guard let slider = controlView as? PMWindowSafeSlider,
              let scale = slider.trackThicknessScale,
              !isVertical, scale != 1 || slider.isTrackingMouse else {
            super.drawBar(inside: rect, flipped: flipped)
            return
        }
        let height = Self.trackHeight(base: rect.height, scale: scale, isActive: slider.isTrackingMouse)
        let track = NSRect(x: rect.minX, y: rect.midY - height / 2, width: rect.width, height: height)
        let path = NSBezierPath(roundedRect: track, xRadius: height / 2, yRadius: height / 2)
        NSColor.quaternaryLabelColor.setFill()
        path.fill()
        NSGraphicsContext.saveGraphicsState()
        path.addClip()
        let fill = slider.trackFillColor ?? .controlAccentColor
        fill.withAlphaComponent(slider.isEnabled ? 1 : 0.4).setFill()
        let width = min(track.width, max(0, knobRect(flipped: flipped).midX - track.minX))
        NSRect(x: track.minX, y: track.minY, width: width, height: height).fill()
        NSGraphicsContext.restoreGraphicsState()
    }

    static func trackHeight(base: CGFloat, scale: CGFloat, isActive: Bool) -> CGFloat {
        base * scale + (isActive ? min(2, base) : 0)
    }
}

final class PMWindowSafeSlider: NSSlider {
    private nonisolated let configurationRevision = OSAllocatedUnfairLock(initialState: UInt64(0))
    private var systemSliderCell: NSSliderCell?
    private var thicknessSliderCell: PMThicknessSliderCell?
    var trackThicknessScale: CGFloat? {
        didSet { updateTrackDrawing() }
    }
    var isTrackingMouse = false {
        didSet { updateTrackDrawing() }
    }
    var allowsScrollWheelAdjustment = false {
        didSet {
            if !allowsScrollWheelAdjustment {
                endScrollEditingIfNeeded()
            }
        }
    }
    private(set) var isScrollEditing = false
    var onEditingChanged: (Bool) -> Void = { _ in }

    override var isEnabled: Bool {
        didSet {
            if !isEnabled {
                endScrollEditingIfNeeded()
            }
        }
    }

    nonisolated func update(_ configuration: PMVolumeSlider) {
        let revision = configurationRevision.withLock { value in
            value &+= 1
            return value
        }
        if Thread.isMainThread {
            MainActor.assumeIsolated { configuration.applyConfiguration(to: self) }
        } else {
            // An accessibility update can hold SwiftUI's graph lock while the main
            // thread waits for it. Defer AppKit work and discard superseded updates.
            DispatchQueue.main.async { [weak self] in
                guard let self, configurationRevision.withLock({ $0 == revision }) else { return }
                configuration.applyConfiguration(to: self)
            }
        }
    }

    private func updateTrackDrawing() {
        defer { needsDisplay = true }
        guard let current = cell as? NSSliderCell else { return }
        let custom = trackThicknessScale.map { $0 != 1 || isTrackingMouse } ?? false
        guard custom != (current is PMThicknessSliderCell) else { return }
        if systemSliderCell == nil { systemSliderCell = current }
        if custom, thicknessSliderCell == nil { thicknessSliderCell = PMThicknessSliderCell() }
        guard let replacement = custom ? thicknessSliderCell : systemSliderCell else { return }
        let fill = trackFillColor
        let savedAccessibilityLabel = current.accessibilityLabel()
        let savedAccessibilityHelp = current.accessibilityHelp()
        replacement.minValue = current.minValue
        replacement.maxValue = current.maxValue
        replacement.doubleValue = current.doubleValue
        replacement.controlSize = current.controlSize
        replacement.sliderType = current.sliderType
        replacement.isVertical = current.isVertical
        replacement.isEnabled = current.isEnabled
        replacement.isContinuous = current.isContinuous
        replacement.target = current.target
        replacement.action = current.action
        replacement.altIncrementValue = current.altIncrementValue
        replacement.numberOfTickMarks = current.numberOfTickMarks
        replacement.tickMarkPosition = current.tickMarkPosition
        replacement.allowsTickMarkValuesOnly = current.allowsTickMarkValuesOnly
        replacement.setAccessibilityLabel(savedAccessibilityLabel)
        replacement.setAccessibilityHelp(savedAccessibilityHelp)
        cell = replacement
        trackFillColor = fill
        sendAction(on: [.leftMouseDown, .leftMouseDragged, .leftMouseUp])
    }

    override var mouseDownCanMoveWindow: Bool { false }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        let wasMovableByBackground = window?.isMovableByWindowBackground
        window?.isMovableByWindowBackground = false
        isTrackingMouse = true
        onEditingChanged(true)
        defer {
            isTrackingMouse = false
            onEditingChanged(false)
            if let wasMovableByBackground {
                window?.isMovableByWindowBackground = wasMovableByBackground
            }
        }
        super.mouseDown(with: event)
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            endScrollEditingIfNeeded()
        }
    }

    override func scrollWheel(with event: NSEvent) {
        let handled = handleScrollWheel(
            deltaX: Double(event.scrollingDeltaX),
            deltaY: Double(event.scrollingDeltaY),
            phase: event.phase,
            momentumPhase: event.momentumPhase,
            hasPreciseDeltas: event.hasPreciseScrollingDeltas,
            isDirectionInverted: event.isDirectionInvertedFromDevice
        )
        if !handled {
            super.scrollWheel(with: event)
        }
    }

    @discardableResult
    func handleScrollWheel(
        deltaX: Double,
        deltaY: Double,
        phase: NSEvent.Phase,
        momentumPhase: NSEvent.Phase,
        hasPreciseDeltas: Bool,
        isDirectionInverted: Bool
    ) -> Bool {
        guard allowsScrollWheelAdjustment, isEnabled else {
            endScrollEditingIfNeeded()
            return false
        }
        guard momentumPhase.isEmpty else {
            endScrollEditingIfNeeded()
            return false
        }

        if phase.isEmpty {
            let hasDelta = abs(deltaX) > 0.0001 || abs(deltaY) > 0.0001
            guard hasDelta else { return false }
            if let next = adjustedScrollValue(
                deltaX: deltaX,
                deltaY: deltaY,
                hasPreciseDeltas: hasPreciseDeltas,
                isDirectionInverted: isDirectionInverted
            ) {
                let startedHere = !isScrollEditing
                if startedHere {
                    isScrollEditing = true
                    onEditingChanged(true)
                }
                commitScrollValue(next)
                if startedHere {
                    endScrollEditingIfNeeded()
                }
            }
            return true
        }

        if phase.contains(.cancelled) {
            let wasEditing = isScrollEditing
            endScrollEditingIfNeeded()
            return wasEditing
        }

        if phase.contains(.ended) {
            let next = adjustedScrollValue(
                deltaX: deltaX,
                deltaY: deltaY,
                hasPreciseDeltas: hasPreciseDeltas,
                isDirectionInverted: isDirectionInverted
            )
            if isScrollEditing {
                if let next {
                    commitScrollValue(next)
                }
                endScrollEditingIfNeeded()
                return true
            }
            if let next {
                isScrollEditing = true
                onEditingChanged(true)
                commitScrollValue(next)
                endScrollEditingIfNeeded()
                return true
            }
            return false
        }

        if phase.contains(.began) || phase.contains(.changed) {
            if !isScrollEditing {
                isScrollEditing = true
                onEditingChanged(true)
            }
            if let next = adjustedScrollValue(
                deltaX: deltaX,
                deltaY: deltaY,
                hasPreciseDeltas: hasPreciseDeltas,
                isDirectionInverted: isDirectionInverted
            ) {
                commitScrollValue(next)
            }
            return true
        }

        return isScrollEditing
    }

    private func adjustedScrollValue(
        deltaX: Double,
        deltaY: Double,
        hasPreciseDeltas: Bool,
        isDirectionInverted: Bool
    ) -> Double? {
        MacVolumeScrollGesturePolicy.adjustedValue(
            current: doubleValue,
            range: minValue...maxValue,
            deltaX: deltaX,
            deltaY: deltaY,
            hasPreciseDeltas: hasPreciseDeltas,
            isDirectionInverted: isDirectionInverted
        )
    }

    private func commitScrollValue(_ next: Double) {
        doubleValue = next
        if let action {
            sendAction(action, to: target)
        }
    }

    private func endScrollEditingIfNeeded() {
        guard isScrollEditing else { return }
        isScrollEditing = false
        onEditingChanged(false)
    }
}

#endif
