import AVFoundation
import CoreImage
import Foundation

struct FusionFrame: Sendable {
    let image: CGImage
    let arrival: ContinuousClock.Instant
    var osd: ThermalOSD? = nil
    var sourceTime: Double? = nil
    var cameraID: String? = nil

    var size: FusionImageSize { FusionImageSize(width: image.width, height: image.height) }
    var captureTime: Double {
        if let sourceTime, sourceTime.isFinite { return sourceTime }
        let age = arrival.duration(to: .now).components
        return CaptureClock.now - Double(age.seconds) - Double(age.attoseconds) / 1e18
    }
}

enum CaptureClock {
    static var now: Double { CMClockGetTime(CMClockGetHostTimeClock()).seconds }

    static func time(_ time: CMTime, from clock: CMClock?) -> CMTime {
        guard time.isNumeric, let clock else { return .invalid }
        return CMSyncConvertTime(time, from: clock, to: CMClockGetHostTimeClock())
    }
}

final class RearCameraFeed: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    struct Capabilities: Equatable, Sendable {
        let focus: Bool
        let exposure: ClosedRange<Float>?
    }

    enum Update: Sendable {
        case frame(FusionFrame, Capabilities)
        case waiting(String)
        case failure(String)
    }

    // The session, delegate and notification handlers all use this queue.
    private let queue = DispatchQueue(label: "com.jiangnangenius.tb4117.rear-camera", qos: .userInitiated)
    private let session = AVCaptureSession()
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let minimumInterval: Duration
    private var continuation: AsyncStream<Update>.Continuation?
    private var observers: [NSObjectProtocol] = []
    private var lastFrame: ContinuousClock.Instant?
    private var camera: AVCaptureDevice?
    private var capabilities = Capabilities(focus: false, exposure: nil)

    private init(_ continuation: AsyncStream<Update>.Continuation, minimumInterval: Duration) {
        self.continuation = continuation
        self.minimumInterval = minimumInterval
    }

    static func requestAccess() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: .video)
        default: return false
        }
    }

    static func updates(minimumInterval: Duration) -> (feed: RearCameraFeed, stream: AsyncStream<Update>) {
        let (stream, continuation) = AsyncStream<Update>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let feed = RearCameraFeed(continuation, minimumInterval: minimumInterval)
        continuation.onTermination = { _ in feed.queue.async { feed.stop() } }
        feed.queue.async { feed.start() }
        return (feed, stream)
    }

    func focus(at point: CGPoint) {
        guard (0...1).contains(point.x), (0...1).contains(point.y) else { return }
        queue.async {
            guard let camera = self.camera, (try? camera.lockForConfiguration()) != nil else { return }
            defer { camera.unlockForConfiguration() }
            if camera.isFocusPointOfInterestSupported && camera.isFocusModeSupported(.autoFocus) {
                camera.focusPointOfInterest = point
                camera.focusMode = .autoFocus
            }
            if camera.isExposurePointOfInterestSupported && camera.isExposureModeSupported(.continuousAutoExposure) {
                camera.exposurePointOfInterest = point
                camera.exposureMode = .continuousAutoExposure
            }
        }
    }

    func exposureBias(_ bias: Float) {
        queue.async {
            guard bias.isFinite, let range = self.capabilities.exposure, let camera = self.camera,
                  (try? camera.lockForConfiguration()) != nil else { return }
            defer { camera.unlockForConfiguration() }
            camera.setExposureTargetBias(min(range.upperBound, max(range.lowerBound, bias)), completionHandler: nil)
        }
    }

    private func start() {
        guard continuation != nil else { return }
        guard let camera = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back) else {
            fail("未找到可用的后置摄像头。")
            return
        }
        do {
            try configure(for: camera)
            self.camera = camera
            let range = camera.minExposureTargetBias...camera.maxExposureTargetBias
            capabilities = Capabilities(focus: (camera.isFocusPointOfInterestSupported && camera.isFocusModeSupported(.autoFocus)) ||
                (camera.isExposurePointOfInterestSupported && camera.isExposureModeSupported(.continuousAutoExposure)),
                exposure: range.lowerBound < range.upperBound ? range : nil)
        } catch {
            fail(error.localizedDescription)
            return
        }

        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: AVCaptureSession.wasInterruptedNotification,
                                            object: session, queue: nil) { [weak self] _ in
            guard let self else { return }
            self.queue.async {
                self.lastFrame = nil
                self.continuation?.yield(.waiting("后置摄像头暂时中断，等待恢复。"))
            }
        })
        observers.append(center.addObserver(forName: AVCaptureSession.runtimeErrorNotification,
                                            object: session, queue: nil) { [weak self] _ in
            guard let self else { return }
            self.queue.async { self.fail("后置摄像头停止，请重试。") }
        })

        session.startRunning()
        if !session.isRunning && !session.isInterrupted {
            fail("无法启动后置摄像头，请重试。")
        }
    }

    private func configure(for camera: AVCaptureDevice) throws {
        let input = try AVCaptureDeviceInput(device: camera)
        let output = AVCaptureVideoDataOutput()
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: queue)
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        guard session.canAddInput(input) else { throw SetupError.unavailable }
        session.addInput(input)

        if session.canSetSessionPreset(.vga640x480) {
            session.sessionPreset = .vga640x480
        }
        if session.isMultitaskingCameraAccessSupported {
            session.isMultitaskingCameraAccessEnabled = true
        }
        guard session.canAddOutput(output) else { throw SetupError.unavailable }
        session.addOutput(output)
        if let connection = output.connection(with: .video) {
            // Keep the sensor orientation fixed when the window rotates.
            if connection.isVideoRotationAngleSupported(0) { connection.videoRotationAngle = 0 }
            if connection.isVideoMirroringSupported {
                connection.automaticallyAdjustsVideoMirroring = false
                connection.isVideoMirrored = false
            }
            if connection.isVideoStabilizationSupported { connection.preferredVideoStabilizationMode = .off }
        }
    }

    private func fail(_ message: String) {
        continuation?.yield(.failure(message))
        stop()
    }

    private func stop() {
        guard let active = continuation else { return }
        continuation = nil
        camera = nil
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers.removeAll()
        if session.isRunning { session.stopRunning() }
        active.finish()
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sample: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard continuation != nil, let pixels = CMSampleBufferGetImageBuffer(sample) else { return }
        let arrival = ContinuousClock.now
        let captured = CaptureClock.time(sample.presentationTimeStamp, from: session.synchronizationClock)
        let hostArrival = CaptureClock.now
        let time = captured.isNumeric && abs(captured.seconds - hostArrival) < 2 ? captured.seconds : hostArrival
        if let lastFrame, lastFrame.duration(to: arrival) < minimumInterval { return }
        let source = CIImage(cvPixelBuffer: pixels)
        // Limit conversion cost if the camera falls back to a larger preset.
        let maxSide = max(source.extent.width, source.extent.height)
        guard maxSide > 0 else { return }
        let shrink = min(1, 800 / maxSide)
        let resized = source.transformed(by: CGAffineTransform(scaleX: shrink, y: shrink))
        guard let image = context.createCGImage(resized, from: resized.extent.integral) else { return }
        lastFrame = arrival
        continuation?.yield(.frame(FusionFrame(image: image, arrival: arrival, sourceTime: time, cameraID: camera?.uniqueID), capabilities))
    }

    private enum SetupError: LocalizedError {
        case unavailable

        var errorDescription: String? { "无法配置后置摄像头。" }
    }
}
