import ImageIO
import PrimuseKit
import SwiftUI
import UniformTypeIdentifiers

enum RadioDeleteDialogHost: Equatable, Sendable {
    case minimalHeader
    case toolbarMenu
    case page

    static func resolve(isMinimalRoot: Bool, hasVerticalBar: Bool) -> Self {
        if isMinimalRoot { return .minimalHeader }
        return hasVerticalBar ? .page : .toolbarMenu
    }
}

struct RadioBatchDeleteConfirmation: Identifiable, Equatable {
    let id = UUID()
    let stations: [RadioStation]

    var ids: [String] { stations.map(\.id) }
    var hasSubscribed: Bool { stations.contains(where: \.isSubscribed) }
}

enum RadioSwipeDeletePlan: Equatable {
    case none
    case deleteImmediately(ids: [String])
    case confirmSubscribed(RadioStation)
    case confirmBatch([RadioStation])
}

enum RadioOrganizeSelectionPolicy {
    static func reconcile(selection: Set<String>, visibleIDs: Set<String>) -> Set<String> {
        selection.intersection(visibleIDs)
    }

    static func isAllSelected(selection: Set<String>, visibleIDs: Set<String>) -> Bool {
        !visibleIDs.isEmpty && visibleIDs.isSubset(of: selection)
    }

    static func toggleSelectAll(selection: Set<String>, visibleIDs: Set<String>) -> Set<String> {
        isAllSelected(selection: selection, visibleIDs: visibleIDs) ? [] : visibleIDs
    }

    static func editableSelectedStations(
        in visibleStations: [RadioStation],
        selection: Set<String>
    ) -> [RadioStation] {
        visibleStations.filter { selection.contains($0.id) && !$0.isServerMirror }
    }

    static func pinnableStationIDs(
        in visibleStations: [RadioStation],
        selection: Set<String>
    ) -> Set<String> {
        Set(editableSelectedStations(in: visibleStations, selection: selection).map(\.id))
    }

    static func swipeDeletePlan(
        offsets: IndexSet,
        visibleStations: [RadioStation]
    ) -> RadioSwipeDeletePlan {
        let targets = offsets.compactMap { index -> RadioStation? in
            guard visibleStations.indices.contains(index) else { return nil }
            let station = visibleStations[index]
            return station.isServerMirror ? nil : station
        }
        guard !targets.isEmpty else { return .none }
        if targets.contains(where: \.isSubscribed) {
            if targets.count == 1, let only = targets.first {
                return .confirmSubscribed(only)
            }
            return .confirmBatch(targets)
        }
        return .deleteImmediately(ids: targets.map(\.id))
    }
}

/// 导出选中电台为 `.m3u`。带 `#EXTINF` 名字、`group-title` 和 `tvg-logo`，
/// 导回来时 `RadioImportParser` 能连文件夹和台标一起还原，别的播放器也认这两个属性。
struct RadioPlaylistDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.m3uPlaylist, .plainText] }

    var stations: [RadioStation]

    init(stations: [RadioStation] = []) {
        self.stations = stations
    }

    init(configuration: ReadConfiguration) throws {
        stations = []
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        var lines = ["#EXTM3U"]
        for station in stations {
            var attributes = ""
            if let folder = station.assignedFolderName {
                attributes += " group-title=\"\(Self.attributeValue(folder))\""
            }
            if let logo = RadioLogoURLPolicy.normalized(station.remoteLogoURL) {
                attributes += " tvg-logo=\"\(Self.attributeValue(logo))\""
            }
            lines.append("#EXTINF:-1\(attributes),\(Self.attributeValue(station.name))")
            lines.append(station.streamURL)
        }
        let data = Data(lines.joined(separator: "\n").utf8)
        return FileWrapper(regularFileWithContents: data)
    }

    /// 属性值里出现引号或换行会让这一行的结构塌掉，直接去掉。
    private static func attributeValue(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\"", with: "")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespaces)
    }
}

extension UTType {
    /// 系统没有内建 m3u 的常量；从扩展名解析，解不到就退回纯文本。
    static var m3uPlaylist: UTType {
        UTType(filenameExtension: "m3u") ?? .plainText
    }
}

struct SendableRadioArtworkCGImage: @unchecked Sendable {
    let value: CGImage?
}

/// 把台标缩成一张小位图读像素，交给 `RadioLogoBackdropPolicy` 定衬底颜色。
///
/// 电台列表、批量添加候选、两端编辑页都要垫同一块底，取样只写这一份。
enum RadioLogoBackdropSampler {
    static func backdrop(for image: CGImage?) -> RadioLogoBackdrop {
        guard let image else { return RadioLogoBackdropPolicy.light }
        let side = RadioLogoBackdropPolicy.sampleSide
        guard side > 0,
              let context = CGContext(
                  data: nil,
                  width: side,
                  height: side,
                  bitsPerComponent: 8,
                  bytesPerRow: side * 4,
                  space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return RadioLogoBackdropPolicy.light
        }
        // 非正方形台标在这里会被拉成正方形，但最外一圈仍旧是原图的边缘，判色不受影响。
        context.interpolationQuality = .low
        context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
        guard let buffer = context.data else { return RadioLogoBackdropPolicy.light }
        let pixels = Array(UnsafeBufferPointer(
            start: buffer.assumingMemoryBound(to: UInt8.self),
            count: side * side * 4
        ))
        return RadioLogoBackdropPolicy.backdrop(pixels: pixels, width: side, height: side)
    }
}

extension RadioLogoBackdrop {
    /// 衬底故意不带平台颜色类型，画之前在这里转一次。
    var color: Color {
        Color(.sRGB, red: red, green: green, blue: blue)
    }
}

struct RadioEditorDecodedPreview: Sendable {
    let image: SendableRadioArtworkCGImage
    let backdrop: RadioLogoBackdrop
}

/// 编辑页台标预览：解码与衬底取色在后台按 `data` 缓存，打字重算 `body` 不在主线程重复解码。
struct RadioEditorArtwork: View {
    let data: Data?
    var remoteURLString: String?

    @State private var cachedData: Data?
    @State private var cachedPreview: RadioEditorDecodedPreview?

    var body: some View {
        Group {
            if let data, cachedData == data, let cgImage = cachedPreview?.image.value,
               let backdrop = cachedPreview?.backdrop {
                ZStack {
                    backdrop.color
                    Image(decorative: cgImage, scale: 1)
                        .resizable()
                        .scaledToFill()
                }
                .frame(width: 84, height: 84)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            } else if data != nil {
                RadioStationPlaceholderArtwork()
                    .frame(width: 84, height: 84)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            } else if let remoteURLString {
                // 走和列表同一套加载器，矢量台标在这里也能预览；
                // 加载不出来时它自己会显示默认台标。
                RadioCandidateLogoView(urlString: remoteURLString, size: 84, cornerRadius: 14)
            } else {
                RadioStationPlaceholderArtwork()
                    .frame(width: 84, height: 84)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
        }
        .task(id: data) {
            guard let data else {
                cachedData = nil
                cachedPreview = nil
                return
            }
            if cachedData == data, cachedPreview != nil { return }
            let decoded = await Task.detached(priority: .userInitiated) {
                Self.decodePreview(data)
            }.value
            guard !Task.isCancelled else { return }
            cachedData = data
            cachedPreview = decoded
        }
    }

    nonisolated static func decodePreview(_ data: Data) -> RadioEditorDecodedPreview? {
        autoreleasepool {
            let sourceData: Data
            if SVGImageSupport.looksLikeSVG(data) {
                guard let rasterized = SVGArtworkRasterizer.pngData(from: data, maximumPixelSize: 256) else {
                    return nil
                }
                sourceData = rasterized
            } else {
                sourceData = data
            }
            guard let source = CGImageSourceCreateWithData(sourceData as CFData, nil) else {
                return nil
            }
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: 256,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true
            ]
            guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
                return nil
            }
            let backdrop = RadioLogoBackdropSampler.backdrop(for: cgImage)
            return RadioEditorDecodedPreview(
                image: SendableRadioArtworkCGImage(value: cgImage),
                backdrop: backdrop
            )
        }
    }
}

enum RadioLogoProcessor {
    nonisolated static func process(_ data: Data) -> Data? {
        autoreleasepool {
            // 矢量图先栅格化再往下走：`logoData` 会进 CloudKit 同步，被电视端、
            // 小组件和锁屏直接读，那些地方没有矢量解析器。
            if SVGImageSupport.looksLikeSVG(data) {
                guard let rasterized = SVGArtworkRasterizer.pngData(
                    from: data,
                    maximumPixelSize: 512
                ) else { return nil }
                return process(rasterized)
            }
            guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let width = properties[kCGImagePropertyPixelWidth] as? CGFloat,
                  let height = properties[kCGImagePropertyPixelHeight] as? CGFloat,
                  width > 0, height > 0 else {
                return nil
            }
            let maxDimension: CGFloat = 512
            let scale = min(1, maxDimension / max(width, height))
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: max(1, Int(max(width, height) * scale)),
                kCGImageSourceCreateThumbnailWithTransform: true
            ]
            guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
                return nil
            }
            let output = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil) else {
                return nil
            }
            CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.82] as CFDictionary)
            guard CGImageDestinationFinalize(destination),
                  output.length <= RadioStationValidation.maximumLogoBytes else { return nil }
            return output as Data
        }
    }
}
