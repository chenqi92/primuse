import SwiftUI
import UIKit
import XCTest
@testable import Primuse

/// 缩放转场源的裁剪平时也画在源视图上：圆形头像不能因此整块消失（收藏、快捷访问、艺人列表）。
@MainActor
final class MediaZoomSourceShapeTests: XCTestCase {
    func testCircleClipRadiusIsHalfTheShorterSide() {
        XCTAssertEqual(MediaZoomSourceShape.circleClipRadius(for: CGSize(width: 52, height: 52)), 26)
        XCTAssertEqual(MediaZoomSourceShape.circleClipRadius(for: CGSize(width: 44, height: 60)), 22)
        XCTAssertEqual(MediaZoomSourceShape.circleClipRadius(for: .zero), 0)
    }

    func testRoundSourcesStayVisibleAndRoundAtRest() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive && $0.session.role == .windowApplication })
        let previousWindow = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        let root = UIViewController()
        root.view.backgroundColor = .magenta
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousWindow?.makeKeyAndVisible()
        }

        let frames = ProbeFrames()
        let host = UIHostingController(rootView: ZoomSourceProbe(frames: frames))
        host.view.backgroundColor = .clear
        host.safeAreaRegions = []
        root.addChild(host)
        root.view.addSubview(host.view)
        host.view.frame = root.view.bounds
        host.didMove(toParent: root)
        defer {
            host.willMove(toParent: nil)
            host.view.removeFromSuperview()
            host.removeFromParent()
        }
        root.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(600))

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let snapshot = UIGraphicsImageRenderer(size: root.view.bounds.size, format: format).image { _ in
            root.view.drawHierarchy(in: root.view.bounds, afterScreenUpdates: true)
        }
        let image = try XCTUnwrap(snapshot.cgImage)
        let pixels = try rgbaPixels(image)
        func sample(_ point: CGPoint) -> (r: UInt8, g: UInt8, b: UInt8) {
            let offset = (Int(point.y) * image.width + Int(point.x)) * 4
            return (pixels[offset], pixels[offset + 1], pixels[offset + 2])
        }
        func isGreen(_ p: (r: UInt8, g: UInt8, b: UInt8)) -> Bool { p.g > 150 && p.r < 120 && p.b < 140 }

        XCTAssertEqual(frames.values.count, ZoomSourceProbe.variants.count * ZoomSourceProbe.sides.count)
        for (key, frame) in frames.values.sorted(by: { $0.key < $1.key }) {
            let center = sample(CGPoint(x: frame.midX, y: frame.midY))
            let corner = sample(CGPoint(x: frame.minX + 3, y: frame.minY + 3))
            XCTAssertTrue(isGreen(center), "\(key): the zoom source must stay visible \(center)")
            if key.hasPrefix("circle") {
                XCTAssertFalse(isGreen(corner), "\(key): a round zoom source is clipped round \(corner)")
            }
        }
    }

    private func rgbaPixels(_ image: CGImage) throws -> [UInt8] {
        var pixels = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let context = try XCTUnwrap(CGContext(
            data: &pixels, width: image.width, height: image.height,
            bitsPerComponent: 8, bytesPerRow: image.width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return pixels
    }
}

private final class ProbeFrames {
    var values: [String: CGRect] = [:]
}

/// 每行一种转场源形状，每列一个常见头像尺寸；方块本身是不裁剪的绿色，裁剪只来自转场源。
private struct ZoomSourceProbe: View {
    static let variants = ["circle", "rounded9", "automatic"]
    static let sides: [CGFloat] = [44, 52, 96]
    let frames: ProbeFrames
    @Namespace private var namespace

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 14) {
                ForEach(Self.variants, id: \.self) { variant in
                    HStack(alignment: .top, spacing: 12) {
                        ForEach(Self.sides, id: \.self) { side in
                            tile(variant: variant, side: side)
                        }
                    }
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .toolbar(.hidden, for: .navigationBar)
        }
        .mediaZoomNamespace(namespace)
    }

    @ViewBuilder
    private func tile(variant: String, side: CGFloat) -> some View {
        let key = "\(variant)-\(Int(side))"
        let square = Color.green.frame(width: side, height: side)
        Group {
            switch variant {
            case "circle": square.mediaZoomSource(.artist, id: key, shape: .circle)
            case "rounded9": square.mediaZoomSource(.album, id: key, shape: .roundedRect(9))
            default: square.mediaZoomSource(.playlist, id: key)
            }
        }
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frames.values[key] = $0 }
    }
}
