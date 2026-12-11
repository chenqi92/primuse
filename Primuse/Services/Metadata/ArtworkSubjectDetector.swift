import CoreGraphics
import Foundation
import PrimuseKit
import Vision

/// 封面里的人脸和主要物体。锁屏全屏封面合成壁纸(`LockScreenWallpaperLayout`)与播放页的「全屏」封面
/// (`FullScreenArtworkFraming`)按它决定往哪边裁。
enum ArtworkSubjectDetector {
    /// 铺满锁屏时不能裁掉的主体：人脸和主要物体。不用注意力显著性：它的框又松又普遍偏左，
    /// 对称的封面也会被挪歪（#460）。两项检测一次跑完，哪项失败就当那项没找到。
    nonisolated static func subjects(in image: CGImage) -> LockScreenWallpaperSubjects {
        let objectRequest = VNGenerateObjectnessBasedSaliencyImageRequest()
        let faceRequest = VNDetectFaceRectanglesRequest()
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        try? handler.perform([objectRequest, faceRequest])
        // Vision 的框是归一化坐标、原点在左下；取景按原点在左上算。
        func region(_ box: CGRect, confidence: Float) -> LockScreenWallpaperRegion {
            LockScreenWallpaperRegion(
                x: Double(box.minX),
                y: Double(1 - box.maxY),
                width: Double(box.width),
                height: Double(box.height),
                confidence: Double(confidence)
            )
        }
        return LockScreenWallpaperSubjects(
            faces: (faceRequest.results ?? []).map { region($0.boundingBox, confidence: $0.confidence) },
            objects: (objectRequest.results?.first?.salientObjects ?? []).map {
                region($0.boundingBox, confidence: $0.confidence)
            }
        )
    }
}
