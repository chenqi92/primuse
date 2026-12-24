import PrimuseKit
import UIKit
import XCTest

/// 界面画出来的样子，一个点一个像素，给按颜色核对画面的测试用。
struct RenderedPixels {
    let width: Int
    let height: Int
    private let bytes: [UInt8]

    @MainActor
    init(of view: UIView) throws {
        view.layoutIfNeeded()
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = try XCTUnwrap(UIGraphicsImageRenderer(bounds: view.bounds, format: format).image { _ in
            view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)
        }.cgImage)
        let context = try XCTUnwrap(CGContext(
            data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
            space: try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB)), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let start = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        width = image.width
        height = image.height
        bytes = Array(UnsafeBufferPointer(start: start, count: image.width * image.height * 4))
    }

    func color(_ x: Int, _ y: Int) -> LiquidBackdropColor {
        let offset = (y * width + x) * 4
        return LiquidBackdropColor(
            red: Double(bytes[offset]) / 255, green: Double(bytes[offset + 1]) / 255, blue: Double(bytes[offset + 2]) / 255
        )
    }

    /// 差得最多的那个分量差多少，0 是一样。
    static func distance(_ one: LiquidBackdropColor, _ other: LiquidBackdropColor) -> Double {
        max(abs(one.red - other.red), abs(one.green - other.green), abs(one.blue - other.blue))
    }

    /// 画面上和 `color` 差不多的那些点：外框，和占外框的几成。一个都没有时是 nil。
    func patch(of color: LiquidBackdropColor, tolerance: Int = 15) -> (frame: CGRect, share: Double)? {
        // 整页有几十万个点，直接比字节，不逐点换算成颜色。
        let red = Int((color.red * 255).rounded()), green = Int((color.green * 255).rounded()), blue = Int((color.blue * 255).rounded())
        var (left, right, top, bottom, count) = (width, -1, height, -1, 0)
        bytes.withUnsafeBufferPointer { bytes in
            for y in 0..<height {
                for x in 0..<width {
                    let offset = (y * width + x) * 4
                    guard abs(Int(bytes[offset]) - red) <= tolerance, abs(Int(bytes[offset + 1]) - green) <= tolerance,
                          abs(Int(bytes[offset + 2]) - blue) <= tolerance else { continue }
                    left = min(left, x)
                    right = max(right, x)
                    top = min(top, y)
                    bottom = max(bottom, y)
                    count += 1
                }
            }
        }
        guard count > 0 else { return nil }
        let frame = CGRect(x: left, y: top, width: right - left + 1, height: bottom - top + 1)
        return (frame, Double(count) / Double(frame.width * frame.height))
    }
}
