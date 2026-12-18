#if os(iOS)
@preconcurrency import AVFoundation
import Foundation

/// 只接受系统交付的人脸框。会话的创建、读数和释放都在同一串行队列，不接音频和图像输出。
nonisolated final class GramophoneViewpoint: NSObject, AVCaptureMetadataOutputObjectsDelegate, @unchecked Sendable {
    private let queue = DispatchQueue(label: "primuse.gramophone.viewpoint", qos: .userInitiated)
    private var session: AVCaptureSession?
    private var coordinator: AVCaptureDevice.RotationCoordinator?
    private var origin: SIMD2<Float>?
    private var smooth = SIMD2<Float>.zero
    private var lastSent = SIMD2<Float>.zero
    private let receive: @MainActor @Sendable (SIMD2<Float>?) -> Void

    init(receive: @escaping @MainActor @Sendable (SIMD2<Float>?) -> Void) {
        self.receive = receive
    }

    func start() {
        queue.async { [self] in
            guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front),
                  let input = try? AVCaptureDeviceInput(device: device) else { return fail() }
            let capture = AVCaptureSession()
            capture.automaticallyConfiguresApplicationAudioSession = false
            if capture.canSetSessionPreset(.vga640x480) { capture.sessionPreset = .vga640x480 }
            let output = AVCaptureMetadataOutput()
            guard capture.canAddInput(input) else { return fail() }
            capture.addInput(input)
            guard capture.canAddOutput(output) else { return fail() }
            capture.addOutput(output)
            guard output.availableMetadataObjectTypes.contains(.face) else { return fail() }
            output.metadataObjectTypes = [.face]
            output.setMetadataObjectsDelegate(self, queue: queue)
            coordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: nil)
            session = capture
            capture.startRunning()
            if !capture.isRunning { fail() }
        }
    }

    func stop() {
        queue.async { [self] in
            session?.stopRunning()
            session = nil
            coordinator = nil
        }
    }

    private func fail() {
        Task { @MainActor [receive] in receive(nil) }
    }

    func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject],
                        from connection: AVCaptureConnection) {
        guard let coordinator, let rect = objects.max(by: { $0.bounds.width < $1.bounds.width })?.bounds else { return }
        let xy = SIMD2(Float(rect.midX), Float(rect.midY))
        let reference = origin ?? xy
        origin = reference
        let delta = (xy - reference) / max(0.13, Float(rect.width))
        let theta = Float(coordinator.videoRotationAngleForHorizonLevelCapture) * .pi / 180
        let horizontal = delta.x * cos(theta) - delta.y * sin(theta)
        let vertical = delta.x * sin(theta) + delta.y * cos(theta)
        let target = SIMD2<Float>(max(-1, min(1, -horizontal)), max(-1, min(1, -vertical)))
        smooth += (target - smooth) * 0.19
        guard abs(smooth.x - lastSent.x) + abs(smooth.y - lastSent.y) > 0.008 else { return }
        lastSent = smooth
        Task { @MainActor [receive, smooth] in receive(smooth) }
    }
}
#endif
