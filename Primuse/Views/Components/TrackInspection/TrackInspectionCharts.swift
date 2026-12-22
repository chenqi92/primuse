import SwiftUI
import PrimuseKit

private enum PlotStyle {
    static let ground = Color(red: 0.045, green: 0.067, blue: 0.12)
    static let peak = Color(red: 0.19, green: 0.65, blue: 0.78)
    static let rms = Color(red: 0.59, green: 0.94, blue: 0.87)

    static func marker(_ fraction: Double?, in context: GraphicsContext, size: CGSize) {
        guard let fraction else { return }
        let x = fraction * size.width
        #if os(tvOS)
        let width: CGFloat = 3
        #else
        let width: CGFloat = 1
        #endif
        let line = CGRect(x: x - width / 2, y: 0, width: width, height: size.height)
        context.fill(Path(line.insetBy(dx: -width, dy: 0)), with: .color(.black.opacity(0.4)))
        context.fill(Path(line), with: .color(.white))
    }
}

struct TrackWaveform: View {
    let result: TrackInspection
    let selected: Double?

    var body: some View {
        Canvas { context, size in
            let mid = size.height / 2
            let width = size.width / CGFloat(result.waveform.count)
            var peaks = Path(), rms = Path(), clips = Path()
            for (i, column) in result.waveform.enumerated() {
                let x = (CGFloat(i) + 0.5) * width
                let top = mid * (1 - CGFloat(min(column.high, 1)))
                let bottom = mid * (1 - CGFloat(max(column.low, -1)))
                peaks.move(to: CGPoint(x: x, y: top))
                peaks.addLine(to: CGPoint(x: x, y: bottom))
                let half = mid * CGFloat(min(column.rms, 1))
                rms.move(to: CGPoint(x: x, y: mid - half))
                rms.addLine(to: CGPoint(x: x, y: mid + half))
                if column.suspectedClip {
                    clips.move(to: CGPoint(x: x, y: 0))
                    clips.addLine(to: CGPoint(x: x, y: 6))
                }
            }
            context.stroke(peaks, with: .color(PlotStyle.peak), lineWidth: max(1, width + 0.3))
            context.stroke(rms, with: .color(PlotStyle.rms), lineWidth: max(1, width + 0.3))
            context.fill(Path(CGRect(x: 0, y: mid, width: size.width, height: 0.5)), with: .color(.white.opacity(0.45)))
            context.stroke(clips, with: .color(.orange), lineWidth: max(2, width))
            PlotStyle.marker(selected, in: context, size: size)
            for attack in result.attacks {
                let x = attack.time / result.duration * size.width
                context.fill(Path(ellipseIn: CGRect(x: x - 2, y: size.height - 7, width: 4, height: 4)), with: .color(.white))
            }
        }
        .background(PlotStyle.ground)
        .environment(\.layoutDirection, .leftToRight)
    }
}

struct TrackSpectrogram: View {
    let result: TrackInspection
    let selected: Double?

    private static let colors: [[UInt8]] = [
        [11, 17, 31], [33, 33, 79], [64, 63, 160], [31, 151, 191],
        [66, 223, 202], [255, 233, 143], [255, 252, 236]
    ]

    private static let space: CGColorSpace? = {
        var table: [UInt8] = []
        for i in 0...255 {
            let step = Double(i) / 255 * Double(colors.count - 1)
            let index = min(Int(step), colors.count - 2)
            for channel in 0..<3 {
                let a = Double(colors[index][channel])
                let b = Double(colors[index + 1][channel])
                table.append(UInt8(clamping: Int((a + (b - a) * (step - Double(index))).rounded())))
            }
        }
        return CGColorSpace(indexedBaseSpace: CGColorSpaceCreateDeviceRGB(), last: 255, colorTable: table)
    }()

    private var image: CGImage? {
        let width = result.waveform.count
        guard let space = Self.space, width > 0, let provider = CGDataProvider(data: Data(result.spectrum) as CFData) else {
            return nil
        }
        return CGImage(width: width, height: result.spectrum.count / width,
                       bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: width, space: space,
                       bitmapInfo: [], provider: provider, decode: nil, shouldInterpolate: false,
                       intent: .defaultIntent)
    }

    static var scale: some View {
        HStack(spacing: 5) {
            Text(verbatim: "−100")
            LinearGradient(colors: colors.map {
                Color(red: Double($0[0]) / 255, green: Double($0[1]) / 255, blue: Double($0[2]) / 255)
            }, startPoint: .leading, endPoint: .trailing)
            .frame(width: 68, height: 6).clipShape(Capsule())
            Text(verbatim: "0 dBFS")
        }
        .font(.caption.monospacedDigit())
        .foregroundStyle(.secondary)
        .environment(\.layoutDirection, .leftToRight)
    }

    var body: some View {
        ZStack {
            if let image {
                Image(decorative: image, scale: 1).resizable().interpolation(.none)
            }
            Canvas { context, size in
                PlotStyle.marker(selected, in: context, size: size)
            }
            VStack(alignment: .leading, spacing: 0) {
                tick(result.sampleRate / 2000)
                Spacer()
                tick(result.sampleRate / 4000)
                Spacer()
                tick(0)
            }
            .padding(5).frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(PlotStyle.ground)
        .environment(\.layoutDirection, .leftToRight)
    }

    private func tick(_ frequency: Double) -> some View {
        let text = frequency.formatted(.number.precision(.fractionLength(0...2)))
        return Text(verbatim: "\(text) kHz")
            .font(.caption2.monospacedDigit()).foregroundStyle(.white)
            .padding(.horizontal, 4).padding(.vertical, 1)
            .background(.black.opacity(0.6), in: .rect(cornerRadius: 3))
    }
}

struct TrackAttackPlot: View {
    let attack: TrackInspection.Attack

    var body: some View {
        Canvas { context, size in
            let dx = size.width / CGFloat(attack.envelope.count - 1)
            let maxLevel = CGFloat(attack.envelope.max() ?? 1)
            let height = size.height - 10
            let start = dx * CGFloat(attack.riseStart)
            let end = dx * CGFloat(attack.riseEnd)
            context.fill(Path(CGRect(x: start - 1, y: 0, width: end - start + 2, height: size.height)),
                         with: .color(PlotStyle.peak.opacity(0.4)))
            var path = Path()
            for (i, level) in attack.envelope.enumerated() {
                let point = CGPoint(x: CGFloat(i) * dx, y: 5 + height * (1 - CGFloat(level) / maxLevel))
                if i == 0 { path.move(to: point) } else { path.addLine(to: point) }
            }
            context.stroke(path, with: .color(PlotStyle.rms), style: StrokeStyle(lineWidth: 1.7, lineJoin: .round))
            let peak = CGFloat(attack.peakIndex) * dx
            let y = 5 + height * (1 - CGFloat(attack.envelope[attack.peakIndex]) / maxLevel)
            context.fill(Path(ellipseIn: CGRect(x: peak - 3, y: y - 3, width: 6, height: 6)), with: .color(.white))
        }
        .background(PlotStyle.ground)
        .environment(\.layoutDirection, .leftToRight)
    }
}
