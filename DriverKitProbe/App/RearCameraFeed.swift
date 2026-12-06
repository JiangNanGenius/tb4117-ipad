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
    private static let maximumWidth = 1440

    struct Capabilities: Equatable, Sendable {
        let focus: Bool
        let exposure: ClosedRange<Float>?
        let torch: Bool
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
    private var framing = RearCameraFraming.unchanged
    private var usesMatchedFormat = false
    private var capabilities = Capabilities(focus: false, exposure: nil, torch: false)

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
            let sensorPoint = self.framing.sourcePoint(point)
            if camera.isFocusPointOfInterestSupported && camera.isFocusModeSupported(.autoFocus) {
                camera.focusPointOfInterest = sensorPoint
                camera.focusMode = .autoFocus
            }
            if camera.isExposurePointOfInterestSupported && camera.isExposureModeSupported(.continuousAutoExposure) {
                camera.exposurePointOfInterest = sensorPoint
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

    func setTorch(_ enabled: Bool) async -> Bool {
        await withCheckedContinuation { result in
            queue.async {
                guard let camera = self.camera, camera.hasTorch,
                      (try? camera.lockForConfiguration()) != nil else {
                    result.resume(returning: false)
                    return
                }
                defer { camera.unlockForConfiguration() }
                if enabled {
                    if camera.isTorchAvailable && camera.isTorchModeSupported(.on) { try? camera.setTorchModeOn(level: 0.3) }
                } else if camera.isTorchModeSupported(.off) {
                    camera.torchMode = .off
                }
                result.resume(returning: camera.torchMode == .on)
            }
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
                exposure: range.lowerBound < range.upperBound ? range : nil, torch: camera.hasTorch)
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
        guard session.canAddInput(input) else {
            session.commitConfiguration()
            throw SetupError.unavailable
        }
        session.addInput(input)

        if session.canSetSessionPreset(.vga640x480) {
            session.sessionPreset = .vga640x480
        }
        if session.isMultitaskingCameraAccessSupported {
            session.isMultitaskingCameraAccessEnabled = true
        }
        guard session.canAddOutput(output) else {
            session.commitConfiguration()
            throw SetupError.unavailable
        }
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
        session.commitConfiguration()
        preferMatchedHighResolution(camera, output: output)
    }

    private func preferMatchedHighResolution(_ camera: AVCaptureDevice, output: AVCaptureVideoDataOutput) {
        let baseline = camera.activeFormat
        let reference = Self.size(of: baseline)
        let original = FusionImageSize(width: 640, height: 480)
        let geometricCorrection = camera.isGeometricDistortionCorrectionEnabled
        func fieldOfView(_ format: AVCaptureDevice.Format) -> Double {
            Double(geometricCorrection ? format.geometricDistortionCorrectedVideoFieldOfView : format.videoFieldOfView)
        }
        let baselineFOV = fieldOfView(baseline)
        let matches = camera.formats.compactMap { format -> (format: AVCaptureDevice.Format, framing: RearCameraFraming,
                                                            quality: Int, pixels: Int, fps: Int32, minimumFPS: Double)? in
            let size = Self.size(of: format)
            guard reference.hasSameAspect(as: original), size.width >= 1200,
                  !format.unsupportedCaptureOutputClasses.contains(where: { $0 == AVCaptureVideoDataOutput.self }),
                  let normal = RearCameraFraming.matching(reference, fieldOfView: baselineFOV, source: size,
                                                         sourceFieldOfView: fieldOfView(format)) else { return nil }
            let effectiveWidth = Int(Double(size.width) * normal.widthFraction)
            guard effectiveWidth >= 1200,
                  let range = format.videoSupportedFrameRateRanges.first(where: { $0.minFrameRate <= 25 && $0.maxFrameRate >= 25 })
            else { return nil }
            let fps: Int32 = range.maxFrameRate >= 30 ? 30 : 25
            return (format, normal, min(effectiveWidth, Self.maximumWidth), size.width * size.height,
                    fps, range.minFrameRate)
        }
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        guard (try? camera.lockForConfiguration()) != nil else { return }
        defer { camera.unlockForConfiguration() }
        if let best = matches.max(by: { ($0.quality, -$0.pixels) < ($1.quality, -$1.pixels) }) {
            camera.activeFormat = best.format
            let interval = CMTime(value: 1, timescale: best.fps)
            camera.activeVideoMinFrameDuration = interval
            camera.activeVideoMaxFrameDuration = CMTime(value: 1, timescale: best.minimumFPS <= 24 ? 24 : 25)
            output.automaticallyConfiguresOutputBufferDimensions = false
            output.deliversPreviewSizedOutputBuffers = false
            output.videoSettings = [:]
            framing = best.framing
            usesMatchedFormat = true
        }
        if camera.isLowLightBoostSupported { camera.automaticallyEnablesLowLightBoostWhenAvailable = true }
    }

    private static func size(of format: AVCaptureDevice.Format) -> FusionImageSize {
        let dimensions = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
        return FusionImageSize(width: Int(dimensions.width), height: Int(dimensions.height))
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
        let bounds = framing.rect(in: source.extent)
        let maxSide = max(bounds.width, bounds.height)
        guard maxSide > 0 else { return }
        let size: CGSize
        if usesMatchedFormat {
            let width = min(Self.maximumWidth, Int(bounds.width)) / 8 * 8
            size = CGSize(width: width, height: width * 3 / 4)
        } else {
            let shrink = min(1, Double(Self.maximumWidth) / maxSide)
            size = CGSize(width: floor(bounds.width * shrink), height: floor(bounds.height * shrink))
        }
        guard size.width > 0, size.height > 0 else { return }
        let aligned = source.cropped(to: bounds)
            .transformed(by: CGAffineTransform(translationX: -bounds.minX, y: -bounds.minY))
            .transformed(by: CGAffineTransform(scaleX: size.width / bounds.width, y: size.height / bounds.height))
        guard let image = context.createCGImage(aligned, from: CGRect(origin: .zero, size: size)) else { return }
        lastFrame = arrival
        continuation?.yield(.frame(FusionFrame(image: image, arrival: arrival, sourceTime: time, cameraID: camera?.uniqueID), capabilities))
    }

    private enum SetupError: LocalizedError {
        case unavailable

        var errorDescription: String? { "无法配置后置摄像头。" }
    }
}
