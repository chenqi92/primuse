#if os(macOS)
import SwiftUI
import XCTest
#if !PRIMUSE_AUDIO_VOLUME_SMOKE
@testable import Primuse
#endif

final class MacVolumeSliderTests: XCTestCase {
    @MainActor
    func testAccessibilityQueueDefersNativeConfigurationAndKeepsTheLatestUpdate() async {
        _ = NSApplication.shared
        let coordinator = PMVolumeSlider.Coordinator(value: .constant(0.2))
        let slider = PMWindowSafeSlider(value: 0.2, minValue: 0, maxValue: 1, target: coordinator, action: nil)
        let configuration = PMVolumeSlider(
            value: .constant(1.4), range: 0...2, controlSize: .small, isEnabled: false,
            trackThicknessScale: 1.8, fillColor: .red, accessibilityLabel: "Output",
            accessibilityHelp: "Adjust output"
        )

        func updateWhileMainIsBusy(_ configuration: PMVolumeSlider) {
            let returned = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                slider.update(configuration)
                returned.signal()
            }
            XCTAssertEqual(returned.wait(timeout: .now() + 2), .success)
        }
        func drainMainQueue() async {
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
        }

        updateWhileMainIsBusy(configuration)
        XCTAssertEqual(slider.doubleValue, 0.2, accuracy: 0.0001)
        await drainMainQueue()
        XCTAssertEqual(slider.doubleValue, 1.4, accuracy: 0.0001)
        XCTAssertEqual(slider.maxValue, 2)
        XCTAssertEqual(slider.controlSize, .small)
        XCTAssertFalse(slider.isEnabled)
        XCTAssertEqual(slider.trackFillColor, NSColor(Color.red))
        XCTAssertTrue(slider.cell is PMThicknessSliderCell)
        XCTAssertEqual(slider.accessibilityLabel(), "Output")
        XCTAssertEqual(slider.accessibilityHelp(), "Adjust output")

        updateWhileMainIsBusy(configuration)
        let newest = PMVolumeSlider(value: .constant(0.6), accessibilityLabel: "Latest")
        slider.update(newest)
        await drainMainQueue()
        XCTAssertEqual(slider.doubleValue, 0.6, accuracy: 0.0001)
        XCTAssertEqual(slider.accessibilityLabel(), "Latest")
        XCTAssertFalse(slider.cell is PMThicknessSliderCell)
        withExtendedLifetime(coordinator) {}
    }

    @MainActor
    func testThicknessChangesTheNativeTrackAndRestoresItsDefaultRendering() throws {
        _ = NSApplication.shared
        let slider = PMWindowSafeSlider(value: 0.6, minValue: 0, maxValue: 1, target: nil, action: nil)
        slider.minValue = 0
        slider.maxValue = 1
        slider.doubleValue = 0.6
        slider.controlSize = .small
        slider.frame = NSRect(x: 0, y: 0, width: 240, height: 24)
        slider.appearance = NSAppearance(named: .aqua)
        slider.trackFillColor = .systemBlue

        func render() throws -> NSBitmapImageRep {
            let image = try XCTUnwrap(slider.bitmapImageRepForCachingDisplay(in: slider.bounds))
            slider.cacheDisplay(in: slider.bounds, to: image)
            return image
        }
        let native = try render().representation(using: .png, properties: [:])
        let original = PMWindowSafeSlider(value: 0.6, minValue: 0, maxValue: 1, target: nil, action: nil)
        original.controlSize = slider.controlSize
        original.frame = slider.frame
        original.appearance = slider.appearance
        original.trackFillColor = slider.trackFillColor
        let originalImage = try XCTUnwrap(original.bitmapImageRepForCachingDisplay(in: original.bounds))
        original.cacheDisplay(in: original.bounds, to: originalImage)
        XCTAssertEqual(native, originalImage.representation(using: .png, properties: [:]))
        slider.trackThicknessScale = 1
        XCTAssertEqual(try render().representation(using: .png, properties: [:]), native)
        slider.trackThicknessScale = 1.8
        let thicker = try render()
        XCTAssertNotEqual(thicker.representation(using: .png, properties: [:]), native)
        slider.isTrackingMouse = true
        let pressed = try render()
        XCTAssertNotEqual(pressed.representation(using: .png, properties: [:]), thicker.representation(using: .png, properties: [:]))
        slider.isTrackingMouse = false
        slider.trackThicknessScale = 1
        XCTAssertEqual(try render().representation(using: .png, properties: [:]), native)
        for (name, bitmap) in [("mac-thick-track", thicker), ("mac-pressed-track", pressed)] {
            let image = NSImage(size: slider.bounds.size)
            image.addRepresentation(bitmap)
            let attachment = XCTAttachment(image: image)
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }

    @MainActor
    func testTrackThicknessKeepsPressedStateLargerWithoutChangingSliderRange() {
        for scale: CGFloat in [0.7, 1, 1.4, 1.8] {
            let resting = PMThicknessSliderCell.trackHeight(base: 4, scale: scale, isActive: false)
            let pressed = PMThicknessSliderCell.trackHeight(base: 4, scale: scale, isActive: true)
            XCTAssertGreaterThan(pressed, resting)
        }
        let slider = PMWindowSafeSlider(value: 0.6, minValue: 0, maxValue: 1, target: nil, action: nil)
        slider.minValue = 0
        slider.maxValue = 1
        slider.doubleValue = 0.6
        let original = slider.cell as! NSSliderCell
        slider.frame = NSRect(x: 0, y: 0, width: 200, height: 24)
        let knobBefore = original.knobRect(flipped: false)
        slider.trackThicknessScale = 1.8
        XCTAssertEqual((slider.cell as! NSSliderCell).knobRect(flipped: false), knobBefore)
        XCTAssertEqual(slider.doubleValue, 0.6, accuracy: 0.0001)
    }

    @MainActor
    func testModelRefreshDoesNotMoveKnobAwayFromPointerDuringTracking() {
        let slider = PMWindowSafeSlider(value: 0.72, minValue: 0, maxValue: 1, target: nil, action: nil)
        let coordinator = PMVolumeSlider.Coordinator(value: .constant(0.2))

        slider.isTrackingMouse = true
        coordinator.updateValue(0.2, on: slider)
        XCTAssertEqual(slider.doubleValue, 0.72, accuracy: 0.0001)

        slider.isTrackingMouse = false
        coordinator.updateValue(0.41, on: slider)
        XCTAssertEqual(slider.doubleValue, 0.41, accuracy: 0.0001)
    }

    @MainActor
    func testNativeActionPublishesTheKnobValueSynchronously() {
        var volume = 0.2
        let slider = PMWindowSafeSlider(value: 0.73, minValue: 0, maxValue: 1, target: nil, action: nil)
        let coordinator = PMVolumeSlider.Coordinator(value: Binding(
            get: { volume },
            set: { volume = $0 }
        ))

        coordinator.valueChanged(slider)

        XCTAssertEqual(volume, 0.73, accuracy: 0.0001)
        XCTAssertEqual(slider.doubleValue, volume, accuracy: 0.0001)
    }
}

@MainActor
final class MacPlaybackBarDragHandleVisibilityTests: XCTestCase {
    private struct HostedHandleProbe: View {
        let onPreview: (MacPlaybackBarDrop.Preview?) -> Void

        var body: some View {
            Color.clear
                .frame(width: 320, height: PMSize.bottomBar)
                .overlay(alignment: .top) {
                    HostedDragHandleRepresentable(onPreview: onPreview)
                        .frame(width: 48, height: 12)
                }
        }
    }

    private struct HostedDragHandleRepresentable: NSViewRepresentable {
        let onPreview: (MacPlaybackBarDrop.Preview?) -> Void

        func makeNSView(context: Context) -> MacPlaybackBarDragHandleView {
            MacPlaybackBarDragHandleView(frame: .zero)
        }

        func updateNSView(_ nsView: MacPlaybackBarDragHandleView, context: Context) {
            nsView.onPreview = onPreview
        }
    }

    func testDragHandleDrawsNoVisibleLineWhileKeepingHitTestAndDragBehavior() throws {
        _ = NSApplication.shared
        let placement = MacPlaybackBarPlacement.shared
        placement.set(.docked)
        defer { placement.set(.docked) }

        var latestPreview: MacPlaybackBarDrop.Preview?
        let host = NSHostingView(rootView: HostedHandleProbe { latestPreview = $0 })
        let window = NSWindow(
            contentRect: NSRect(x: 180, y: 160, width: 320, height: 420),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 420))
        host.frame = NSRect(x: 0, y: 0, width: 320, height: PMSize.bottomBar)
        container.addSubview(host)
        window.contentView = container
        host.layoutSubtreeIfNeeded()
        defer {
            window.contentView = nil
            window.close()
        }

        let hitPointInContainer = NSPoint(x: 160, y: PMSize.bottomBar - 6)
        let hitView = container.hitTest(hitPointInContainer)
        let handle = try XCTUnwrap(hitView as? MacPlaybackBarDragHandleView)
        XCTAssertFalse(handle.mouseDownCanMoveWindow)

        for appearanceName in [NSAppearance.Name.aqua, .darkAqua] {
            handle.appearance = NSAppearance(named: appearanceName)
            let bitmap = try XCTUnwrap(handle.bitmapImageRepForCachingDisplay(in: handle.bounds))
            handle.cacheDisplay(in: handle.bounds, to: bitmap)
            for y in 0..<bitmap.pixelsHigh {
                for x in 0..<bitmap.pixelsWide {
                    let alpha = bitmap.colorAt(x: x, y: y)?.alphaComponent ?? 0
                    XCTAssertEqual(alpha, 0, accuracy: 0.001, "Expected no visible grip pixel at (\(x), \(y)) in \(appearanceName.rawValue)")
                }
            }
        }

        func mouseEvent(_ type: NSEvent.EventType, y: CGFloat) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(
                with: type,
                location: CGPoint(x: 160, y: y),
                modifierFlags: [],
                timestamp: 0,
                windowNumber: window.windowNumber,
                context: nil,
                eventNumber: 0,
                clickCount: 1,
                pressure: 1
            ))
        }

        handle.mouseDown(with: try mouseEvent(.leftMouseDown, y: PMSize.bottomBar - 6))
        handle.mouseDragged(with: try mouseEvent(.leftMouseDragged, y: PMSize.bottomBar + 40))
        XCTAssertEqual(latestPreview?.mode, .floating)
        handle.mouseUp(with: try mouseEvent(.leftMouseUp, y: PMSize.bottomBar + 40))
        XCTAssertNil(latestPreview)
        XCTAssertEqual(placement.mode, .floating)
    }
}
#endif
