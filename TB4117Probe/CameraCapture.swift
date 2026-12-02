import AVFoundation
import CoreGraphics
import CoreImage
import CoreVideo
import Foundation
import QuartzCore

final class CameraCapture: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    enum Event {
        case state(CaptureState, clearFrame: Bool)
        case frame(CGImage?, OutputReading)
    }

    private let queue = DispatchQueue(label: "TB4117Probe.capture", qos: .userInitiated)
    private let session = AVCaptureSession()
    private let context = CIContext()
    private let publish: (Event) -> Void
    private var observers: [NSObjectProtocol] = []
    private var state = CaptureState()
    private var device: AVCaptureDevice?
    private var input: AVCaptureDeviceInput?
    private var output: AVCaptureVideoDataOutput?
    private var wantsCapture = false
    private var requestingAccess = false
    private var runningFrames = false
    private var attemptedResetRecovery = false
    private var windowStart: CFTimeInterval?
    private var windowFrames = 0
    private var measuredFPS: Double?
    private var droppedFrames = 0
    private var lastPresentation: CFTimeInterval = 0

    init(publish: @escaping (Event) -> Void) {
        self.publish = publish
        super.init()
        let center = NotificationCenter.default
        for name in [AVCaptureDevice.wasConnectedNotification, AVCaptureDevice.wasDisconnectedNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                self?.queue.async { [weak self] in self?.discover() }
            })
        }
        observers.append(center.addObserver(
            forName: AVCaptureSession.wasInterruptedNotification, object: session, queue: nil
        ) { [weak self] notice in
            let reason = (notice.userInfo?[AVCaptureSessionInterruptionReasonKey] as? NSNumber)?.intValue
            self?.queue.async { [weak self] in self?.handleInterruption(reason) }
        })
        observers.append(center.addObserver(
            forName: AVCaptureSession.interruptionEndedNotification, object: session, queue: nil
        ) { [weak self] _ in
            self?.queue.async { [weak self] in self?.discover(rebuild: true) }
        })
        observers.append(center.addObserver(
            forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: nil
        ) { [weak self] notice in
            let error = notice.userInfo?[AVCaptureSessionErrorKey] as? NSError
            self?.queue.async { [weak self] in self?.handleRuntimeError(error) }
        })
    }

    deinit {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
    }

    func setActive(_ active: Bool) {
        queue.async { [self] in
            wantsCapture = active
            if active {
                checkPermission()
            } else {
                stopFrames()
                state.status = "采集已暂停"
                state.acceptsModeChanges = false
                sendState(clearFrame: true)
            }
        }
    }

    func retry() {
        queue.async { [self] in
            attemptedResetRecovery = false
            checkPermission(rebuild: true)
        }
    }

    func selectCamera(_ id: String) {
        queue.async { [self] in discover(preferredID: id) }
    }

    func selectMode(_ index: Int, for cameraID: String) {
        queue.async { [self] in
            guard wantsCapture, state.acceptsModeChanges, device?.uniqueID == cameraID,
                  let mode = state.modes.first(where: { $0.id == index }) else { return }
            state.selectedMode = mode
            state.selectedRate = nil
            configure()
        }
    }

    func selectRate(_ id: String?, for cameraID: String, modeIndex: Int) {
        queue.async { [self] in
            guard wantsCapture, state.acceptsModeChanges, device?.uniqueID == cameraID,
                  let mode = state.selectedMode, mode.id == modeIndex else { return }
            let rate = mode.rates.first { $0.id == id }
            guard id == nil || rate != nil else { return }
            state.selectedRate = rate
            configure()
        }
    }

    private func checkPermission(rebuild: Bool = false) {
        guard wantsCapture else { return }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            state.needsSettings = false
            discover(rebuild: rebuild)
        case .notDetermined:
            guard !requestingAccess else { return }
            requestingAccess = true
            AVCaptureDevice.requestAccess(for: .video) { [weak self] _ in
                self?.queue.async { [weak self] in
                    self?.requestingAccess = false
                    self?.checkPermission()
                }
            }
        case .denied, .restricted:
            stopFrames()
            clearSession()
            state.status = "相机权限不可用"
            state.needsSettings = true
            state.acceptsModeChanges = false
            sendState(clearFrame: true)
        @unknown default:
            state.status = "无法识别相机权限状态"
            sendState(clearFrame: true)
        }
    }

    private func discover(preferredID: String? = nil, rebuild: Bool = false) {
        guard wantsCapture, AVCaptureDevice.authorizationStatus(for: .video) == .authorized else { return }
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.external], mediaType: .video, position: .unspecified
        )
        let devices = discovery.devices.filter(\.isConnected)
        state.cameras = devices.map { CameraChoice(id: $0.uniqueID, name: $0.localizedName) }
        let preferred = preferredID ?? device?.uniqueID
        let chosen = devices.first { $0.uniqueID == preferred }
            ?? devices.first { $0.localizedName.localizedCaseInsensitiveContains("HIK") }
            ?? devices.first
        guard let chosen else {
            stopFrames()
            clearSession()
            device = nil
            state.selectedCamera = nil
            state.modes = []
            state.selectedMode = nil
            state.selectedRate = nil
            state.status = "请接入外接 USB 摄像头"
            state.acceptsModeChanges = false
            sendState(clearFrame: true)
            return
        }

        let sameDevice = device?.uniqueID == chosen.uniqueID && device?.isConnected == true
        if !sameDevice {
            device = chosen
            state.selectedCamera = CameraChoice(id: chosen.uniqueID, name: chosen.localizedName)
            state.modes = chosen.formats.enumerated().map { InputMode(index: $0.offset, format: $0.element) }
            state.selectedMode = mode(for: chosen.activeFormat, on: chosen) ?? state.modes.first
            state.selectedRate = nil
            attemptedResetRecovery = false
        }
        if !sameDevice || rebuild || !session.isRunning || (!runningFrames && !session.isInterrupted) {
            configure()
        } else {
            sendState(clearFrame: false)
        }
    }

    private func configure() {
        guard let device, let mode = state.selectedMode else {
            stopFrames()
            clearSession()
            state.status = "摄像头没有公开可选的采集格式"
            state.acceptsModeChanges = false
            sendState(clearFrame: true)
            return
        }

        stopFrames()
        clearSession()
        state.status = "正在配置 \(mode.title)"
        state.acceptsModeChanges = false
        sendState(clearFrame: true)

        do {
            try attach(device, mode: mode, rate: state.selectedRate)
            session.startRunning()
            state.activeMode = self.mode(for: device.activeFormat, on: device)
            let min = device.activeVideoMinFrameDuration.seconds
            let max = device.activeVideoMaxFrameDuration.seconds
            if min.isFinite, max.isFinite, min > 0, max > 0 {
                state.activeRate = min == max
                    ? "\(fpsLabel(1 / min)) fps"
                    : "\(fpsLabel(1 / max))–\(fpsLabel(1 / min)) fps"
            }
            state.availableOutputs = output?.availableVideoPixelFormatTypes ?? []
            state.acceptsModeChanges = true
            runningFrames = session.isRunning && !session.isInterrupted
            state.status = runningFrames ? "采集已启动，等待画面" : "采集未启动，请重试或切换档位"
        } catch {
            clearSession()
            state.status = error.localizedDescription
            state.acceptsModeChanges = true
        }
        sendState(clearFrame: true)
    }

    private func attach(_ device: AVCaptureDevice, mode: InputMode, rate: FrameRateChoice?) throws {
        let formats = device.formats
        guard formats.indices.contains(mode.id) else { throw SetupError.unavailableFormat }
        let format = formats[mode.id]
        let expected = InputMode(index: mode.id, format: format)
        guard expected.width == mode.width, expected.height == mode.height, expected.subtype == mode.subtype else {
            throw SetupError.unavailableFormat
        }
        if let rate, !InputMode.supports(rate.duration, in: format.videoSupportedFrameRateRanges) {
            throw SetupError.unavailableRate
        }
        let input = try AVCaptureDeviceInput(device: device)
        let output = AVCaptureVideoDataOutput()
        output.alwaysDiscardsLateVideoFrames = true
        output.automaticallyConfiguresOutputBufferDimensions = false
        output.deliversPreviewSizedOutputBuffers = false
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        guard session.canAddInput(input) else { throw SetupError.input }
        session.addInput(input)
        self.input = input
        guard session.canAddOutput(output) else { throw SetupError.output }
        session.addOutput(output)
        self.output = output
        output.setSampleBufferDelegate(self, queue: queue)

        try device.lockForConfiguration()
        defer { device.unlockForConfiguration() }
        device.activeFormat = format
        let automaticAdjustmentEnabled: Bool
        if #available(iOS 18.0, *) {
            automaticAdjustmentEnabled = device.isAutoVideoFrameRateEnabled
            if rate != nil, automaticAdjustmentEnabled { device.isAutoVideoFrameRateEnabled = false }
        } else {
            automaticAdjustmentEnabled = false
        }
        if let rate {
            device.activeVideoMinFrameDuration = rate.duration
            device.activeVideoMaxFrameDuration = rate.duration
        } else if !automaticAdjustmentEnabled {
            device.activeVideoMinFrameDuration = .invalid
            device.activeVideoMaxFrameDuration = .invalid
        }
    }

    private func mode(for format: AVCaptureDevice.Format, on device: AVCaptureDevice) -> InputMode? {
        device.formats.firstIndex(of: format).map { InputMode(index: $0, format: format) }
    }

    private func stopFrames() {
        runningFrames = false
        resetMeasurements()
        if session.isRunning { session.stopRunning() }
    }

    private func clearSession() {
        session.beginConfiguration()
        if let output {
            output.setSampleBufferDelegate(nil, queue: nil)
            session.removeOutput(output)
        }
        if let input { session.removeInput(input) }
        session.commitConfiguration()
        output = nil
        input = nil
        state.activeMode = nil
        state.activeRate = "—"
        state.availableOutputs = []
    }

    private func resetMeasurements() {
        windowStart = nil
        windowFrames = 0
        measuredFPS = nil
        droppedFrames = 0
        lastPresentation = 0
    }

    private func handleInterruption(_ reason: Int?) {
        guard wantsCapture, session.isInterrupted else { return }
        runningFrames = false
        resetMeasurements()
        state.status = reason.map { "采集已中断（原因 \($0)）" } ?? "采集已中断"
        state.acceptsModeChanges = false
        sendState(clearFrame: true)
    }

    private func handleRuntimeError(_ error: NSError?) {
        guard wantsCapture, input != nil else { return }
        if error?.domain == AVFoundationErrorDomain,
           error?.code == AVError.Code.mediaServicesWereReset.rawValue, !attemptedResetRecovery {
            attemptedResetRecovery = true
            discover(rebuild: true)
            return
        }
        stopFrames()
        clearSession()
        state.status = error?.localizedDescription ?? "采集发生错误"
        state.acceptsModeChanges = true
        sendState(clearFrame: true)
    }

    private func sendState(clearFrame: Bool) {
        send(.state(state, clearFrame: clearFrame))
    }

    private func send(_ event: Event) {
        DispatchQueue.main.async { [publish] in publish(event) }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput buffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard runningFrames, output === self.output, let pixels = CMSampleBufferGetImageBuffer(buffer) else { return }

        let now = CACurrentMediaTime()
        if let start = windowStart {
            windowFrames += 1
            if now - start >= 1 {
                measuredFPS = Double(windowFrames) / (now - start)
                windowStart = now
                windowFrames = 0
            }
        } else {
            windowStart = now
        }

        let width = CVPixelBufferGetWidth(pixels)
        let height = CVPixelBufferGetHeight(pixels)
        let maxPreviewFPS: Double = width * height > 2_100_000 ? 15 : 30
        guard now - lastPresentation >= 0.9 / maxPreviewFPS else { return }
        lastPresentation = now

        let frame = CIImage(cvPixelBuffer: pixels)
        let image = context.createCGImage(frame, from: frame.extent)
        let reading = OutputReading(
            width: width, height: height, subtype: CVPixelBufferGetPixelFormatType(pixels),
            fps: measuredFPS, dropped: droppedFrames
        )
        send(.frame(image, reading))
    }

    func captureOutput(_ output: AVCaptureOutput, didDrop buffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        if runningFrames, output === self.output { droppedFrames += 1 }
    }
}

private enum SetupError: LocalizedError {
    case input, output, unavailableFormat, unavailableRate

    var errorDescription: String? {
        switch self {
        case .input: "无法将外接摄像头加入采集会话"
        case .output: "无法建立视频输出"
        case .unavailableFormat: "此输入格式已不可用"
        case .unavailableRate: "此帧间隔已不可用"
        }
    }
}
