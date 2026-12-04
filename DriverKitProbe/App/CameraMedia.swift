import AVFoundation
import Observation
import Photos
import SwiftUI
import UIKit

enum CameraMode: String, CaseIterable, Sendable {
    case fused = "融合"
    case thermal = "热像"
    case rear = "后摄"
}

struct CameraFrame: Sendable {
    let image: CGImage
    let mode: CameraMode
    let time: Double
    let arrival: ContinuousClock.Instant
    var live = true

    var size: FusionImageSize { FusionImageSize(width: image.width, height: image.height) }
}

@MainActor
@Observable
final class CameraMedia {
    enum Phase: Equatable {
        case idle, starting, recording, finishing
    }

    private(set) var phase = Phase.idle
    private(set) var notice: String?
    private(set) var exportURLs: [URL] = CameraMedia.pendingFiles()
    private(set) var recordingStarted: ContinuousClock.Instant?
    private(set) var audioActive = false
    private(set) var takingPhoto = false

    @ObservationIgnored private var movie: MovieFileWriter?
    @ObservationIgnored private var microphone: CameraMicrophone?
    @ObservationIgnored private var healthCheck: Task<Void, Never>?
    @ObservationIgnored private var request = UUID()
    @ObservationIgnored private var lastInput: ContinuousClock.Instant?
    @ObservationIgnored private var lastSceneTime = -Double.infinity

    var locked: Bool { phase != .idle }

    func takePhoto(_ frame: CameraFrame) {
        guard !takingPhoto else { return }
        takingPhoto = true
        notice = nil
        Task {
            defer { takingPhoto = false }
            do {
                let url = try Self.fileURL("jpg")
                try await Task.detached(priority: .userInitiated) {
                    guard let jpeg = FusionRenderer.jpeg(frame.image) else { throw CameraMediaError.image }
                    try jpeg.write(to: url, options: .atomic)
                }.value
                await saveToPhotos(url, type: .photo)
            } catch {
                notice = "拍照失败 · \(error.localizedDescription)"
            }
        }
    }

    func start(_ frame: CameraFrame, microphone enabled: Bool) {
        guard phase == .idle, frame.live else { return }
        let ticket = UUID()
        request = ticket
        phase = .starting
        notice = nil
        Task {
            let permitted = enabled ? await AVCaptureDevice.requestAccess(for: .audio) : false
            guard request == ticket, phase == .starting else { return }
            do {
                let url = try Self.fileURL("mp4")
                let writer = try MovieFileWriter(url: url, mode: frame.mode, size: frame.size, withAudio: permitted)
                var audio: CameraMicrophone?
                if permitted {
                    let mic = CameraMicrophone { [weak writer] packet in writer?.offerAudio(packet) }
                    if await mic.start() {
                        audio = mic
                    } else {
                        mic.stop()
                        notice = "麦克风不可用，正在静音录像。"
                    }
                } else if enabled {
                    notice = "麦克风未授权，正在静音录像。"
                }
                guard request == ticket, phase == .starting else {
                    audio?.stop()
                    writer.cancel()
                    return
                }
                if permitted && audio == nil {
                    writer.cancel()
                    movie = try MovieFileWriter(url: Self.fileURL("mp4"), mode: frame.mode, size: frame.size, withAudio: false)
                } else {
                    movie = writer
                }
                microphone = audio
                audioActive = audio != nil
                recordingStarted = .now
                lastInput = .now
                lastSceneTime = -Double.infinity
                phase = .recording
                healthCheck = Task {
                    while !Task.isCancelled, phase == .recording {
                        try? await Task.sleep(for: .milliseconds(200))
                        guard !Task.isCancelled, request == ticket, phase == .recording else { return }
                        if let lastInput, lastInput.duration(to: .now) > .seconds(1) {
                            finish(reason: "画面中断，已结束录像。")
                            return
                        }
                    }
                }
            } catch {
                phase = .idle
                notice = "无法开始录像 · \(error.localizedDescription)"
            }
        }
    }

    func offer(_ frame: CameraFrame) {
        guard phase == .recording, let movie, frame.live, frame.mode == movie.mode,
              frame.time > lastSceneTime else { return }
        if movie.offerVideo(frame) {
            lastSceneTime = frame.time
            lastInput = .now
        } else if movie.failed {
            finish()
        }
    }

    func finish(reason: String? = nil) {
        guard phase == .starting || phase == .recording else { return }
        request = UUID()
        healthCheck?.cancel()
        healthCheck = nil
        microphone?.stop()
        microphone = nil
        recordingStarted = nil
        audioActive = false
        guard let writer = movie else {
            phase = .idle
            return
        }
        movie = nil
        phase = .finishing
        let background = UIApplication.shared.beginBackgroundTask(withName: "保存 TB4117 录像", expirationHandler: nil)
        Task {
            defer {
                phase = .idle
                if background != .invalid { UIApplication.shared.endBackgroundTask(background) }
            }
            do {
                let url = try await writer.finish()
                await saveToPhotos(url, type: .video, prefix: reason)
            } catch {
                notice = "录像保存失败 · \(error.localizedDescription)"
            }
        }
    }

    func exportCompleted(_ source: URL) {
        try? FileManager.default.removeItem(at: source)
        exportURLs = Self.pendingFiles()
        notice = "已存到文件。"
    }

    private func saveToPhotos(_ url: URL, type: PHAssetResourceType, prefix: String? = nil) async {
        let authorized = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        if authorized == .authorized || authorized == .limited {
            do {
                try await PHPhotoLibrary.shared().performChanges {
                    PHAssetCreationRequest.forAsset().addResource(with: type, fileURL: url, options: nil)
                }
                try? FileManager.default.removeItem(at: url)
                notice = (prefix ?? "") + "已存到照片。"
                return
            } catch {
                notice = (prefix ?? "") + "照片保存失败，可从相机页存到文件。"
            }
        } else {
            notice = (prefix ?? "") + "已保留拍摄文件，可从相机页存到文件。"
        }
        exportURLs = Self.pendingFiles()
    }

    static func fileURL(_ ext: String) throws -> URL {
        let folder = URL.applicationSupportDirectory.appending(path: "CameraCaptures", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let stamp = Date.now.formatted(.iso8601.year().month().day().time(includingFractionalSeconds: true)
            .dateSeparator(.omitted).timeSeparator(.omitted))
        return folder.appending(path: "TB4117-\(stamp)-\(UUID().uuidString.prefix(6)).\(ext)")
    }

    private static func pendingFiles() -> [URL] {
        let folder = URL.applicationSupportDirectory.appending(path: "CameraCaptures", directoryHint: .isDirectory)
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil,
                                                                  options: .skipsHiddenFiles)) ?? []
        return files.filter { $0.pathExtension == "jpg" || $0.pathExtension == "mp4" }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
    }
}

enum CameraMediaError: LocalizedError {
    case image, video, empty

    var errorDescription: String? {
        switch self {
        case .image: "无法编码当前照片。"
        case .video: "无法编码或封装视频。"
        case .empty: "尚未录到可用画面。"
        }
    }
}

final class MovieFileWriter: @unchecked Sendable {
    let mode: CameraMode

    private let url: URL
    private let stagingURL: URL
    private let size: FusionImageSize
    private let queue = DispatchQueue(label: "com.jiangnangenius.tb4117.movie-writer", qos: .userInitiated)
    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor
    private let audio: AVAssetWriterInput?
    private let armedAt: Double
    private var audioPackets: [CMSampleBuffer] = []
    private var firstTime: CMTime?
    private var lastTime = CMTime.invalid
    private var lastAudio = CMTime.invalid
    private var count = 0
    private let gate = NSLock()
    private var videoQueueCount = 0
    private var audioQueueCount = 0
    private var sealed = false
    private var hasError = false

    var failed: Bool { gate.withLock { hasError } }

    init(url: URL, mode: CameraMode, size: FusionImageSize, withAudio: Bool) throws {
        let width = size.width & ~1, height = size.height & ~1
        guard width >= 16, height >= 16 else { throw CameraMediaError.video }
        self.url = url
        stagingURL = url.deletingLastPathComponent().appending(path: ".\(url.lastPathComponent)")
        self.size = FusionImageSize(width: width, height: height)
        self.mode = mode
        armedAt = CaptureClock.now
        writer = try AVAssetWriter(outputURL: stagingURL, fileType: .mp4)
        input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: max(320_000, width * height * 5),
                AVVideoExpectedSourceFrameRateKey: 25, AVVideoAllowFrameReorderingKey: false
            ]
        ])
        input.expectsMediaDataInRealTime = true
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true
        ])
        guard writer.canAdd(input) else { throw CameraMediaError.video }
        writer.add(input)
        if withAudio {
            let sound = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 96_000
            ])
            sound.expectsMediaDataInRealTime = true
            guard writer.canAdd(sound) else { throw CameraMediaError.video }
            writer.add(sound)
            audio = sound
        } else {
            audio = nil
        }
    }

    @discardableResult
    func offerVideo(_ frame: CameraFrame) -> Bool {
        guard (frame.image.width & ~1) == size.width, (frame.image.height & ~1) == size.height,
              frame.mode == mode, frame.time.isFinite, frame.time >= armedAt else { return false }
        return gate.withLock {
            guard !sealed, !hasError, videoQueueCount < 3 else { return false }
            videoQueueCount += 1
            queue.async {
                defer { self.gate.withLock { self.videoQueueCount -= 1 } }
                self.appendVideo(frame)
            }
            return true
        }
    }

    func offerAudio(_ packet: CMSampleBuffer) {
        gate.withLock {
            guard !sealed, !hasError, audioQueueCount < 12 else { return }
            audioQueueCount += 1
            queue.async {
                defer { self.gate.withLock { self.audioQueueCount -= 1 } }
                guard self.audio != nil else { return }
                self.audioPackets.append(packet)
                if self.audioPackets.count > 100 { self.audioPackets.removeFirst() }
                self.flushAudio(until: self.lastTime)
            }
        }
    }

    func finish() async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            gate.withLock {
                guard !sealed else { continuation.resume(throwing: CameraMediaError.video); return }
                sealed = true
                queue.async {
                    guard self.writer.status == .writing, self.count > 0 else {
                        let failure = self.writer.error ?? CameraMediaError.empty
                        self.removeStagingFile()
                        continuation.resume(throwing: failure)
                        return
                    }
                    let end = CMTimeAdd(self.lastTime, CMTime(value: 1, timescale: 25))
                    self.flushAudio(until: end)
                    self.writer.endSession(atSourceTime: end)
                    self.input.markAsFinished()
                    self.audio?.markAsFinished()
                    self.writer.finishWriting {
                        do {
                            guard self.writer.status == .completed else { throw self.writer.error ?? CameraMediaError.video }
                            try FileManager.default.moveItem(at: self.stagingURL, to: self.url)
                            continuation.resume(returning: self.url)
                        } catch {
                            self.removeStagingFile()
                            continuation.resume(throwing: error)
                        }
                    }
                }
            }
        }
    }

    func cancel() {
        gate.withLock {
            guard !sealed else { return }
            sealed = true
            queue.async { self.removeStagingFile() }
        }
    }

    private func removeStagingFile() {
        if writer.status == .writing { writer.cancelWriting() }
        try? FileManager.default.removeItem(at: stagingURL)
    }

    private func appendVideo(_ frame: CameraFrame) {
        let time = CMTime(seconds: frame.time, preferredTimescale: 60_000)
        if lastTime.isNumeric, CMTimeCompare(time, lastTime) <= 0 { return }
        if firstTime == nil {
            guard writer.startWriting() else {
                gate.withLock { hasError = true }
                return
            }
            writer.startSession(atSourceTime: time)
            firstTime = time
        }
        guard input.isReadyForMoreMediaData, let pool = adaptor.pixelBufferPool else { return }
        var pixels: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pixels) == kCVReturnSuccess, let pixels else { return }
        CVPixelBufferLockBaseAddress(pixels, [])
        let drawn: Bool
        if let base = CVPixelBufferGetBaseAddress(pixels),
           let canvas = CGContext(data: base, width: size.width, height: size.height, bitsPerComponent: 8,
                                  bytesPerRow: CVPixelBufferGetBytesPerRow(pixels), space: FusionBitmap.colorSpace,
                                  bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue) {
            canvas.draw(frame.image, in: CGRect(x: 0, y: 0, width: size.width, height: size.height))
            drawn = true
        } else {
            drawn = false
        }
        CVPixelBufferUnlockBaseAddress(pixels, [])
        guard drawn else { return }
        if adaptor.append(pixels, withPresentationTime: time) {
            lastTime = time
            count += 1
            flushAudio(until: time)
        } else if writer.status == .failed {
            gate.withLock { hasError = true }
        }
    }

    private func flushAudio(until end: CMTime) {
        guard let audio, let firstTime, end.isNumeric else { return }
        while let packet = audioPackets.first {
            let time = packet.presentationTimeStamp
            if CMTimeCompare(time, firstTime) < 0 || (lastAudio.isNumeric && CMTimeCompare(time, lastAudio) <= 0) {
                audioPackets.removeFirst()
                continue
            }
            let duration = packet.duration.isNumeric ? packet.duration : .zero
            guard CMTimeCompare(CMTimeAdd(time, duration), end) <= 0, audio.isReadyForMoreMediaData else { break }
            audioPackets.removeFirst()
            if audio.append(packet) {
                lastAudio = time
            } else if writer.status == .failed {
                gate.withLock { hasError = true }
                break
            }
        }
    }
}

private final class CameraMicrophone: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.jiangnangenius.tb4117.microphone", qos: .userInitiated)
    private let session = AVCaptureSession()
    private let sink: @Sendable (CMSampleBuffer) -> Void

    init(sink: @escaping @Sendable (CMSampleBuffer) -> Void) { self.sink = sink }

    func start() async -> Bool {
        await withCheckedContinuation { continuation in
            queue.async {
                guard let device = AVCaptureDevice.default(for: .audio),
                      let input = try? AVCaptureDeviceInput(device: device) else {
                    continuation.resume(returning: false)
                    return
                }
                let output = AVCaptureAudioDataOutput()
                guard self.session.canAddInput(input), self.session.canAddOutput(output) else {
                    continuation.resume(returning: false)
                    return
                }
                output.setSampleBufferDelegate(self, queue: self.queue)
                self.session.addInput(input)
                self.session.addOutput(output)
                self.session.startRunning()
                continuation.resume(returning: self.session.isRunning)
            }
        }
    }

    func stop() {
        queue.async { if self.session.isRunning { self.session.stopRunning() } }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput buffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        let hostTime = CaptureClock.time(buffer.presentationTimeStamp, from: session.synchronizationClock)
        guard hostTime.isNumeric, abs(hostTime.seconds - CaptureClock.now) < 2, buffer.numSamples > 0,
              buffer.duration.isNumeric else { return }
        let perSample = CMTimeMultiplyByRatio(buffer.duration, multiplier: 1, divisor: Int32(buffer.numSamples))
        var timing = CMSampleTimingInfo(duration: perSample, presentationTimeStamp: hostTime, decodeTimeStamp: .invalid)
        var adjusted: CMSampleBuffer?
        if CMSampleBufferCreateCopyWithNewTiming(allocator: kCFAllocatorDefault, sampleBuffer: buffer,
                                                 sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                                 sampleBufferOut: &adjusted) == noErr, let adjusted {
            sink(adjusted)
        }
    }
}

struct CameraFileExport: UIViewControllerRepresentable {
    let url: URL
    let onSaved: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onSaved: onSaved) }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forExporting: [url], asCopy: true)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ view: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        private let onSaved: () -> Void
        init(onSaved: @escaping () -> Void) { self.onSaved = onSaved }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            if !urls.isEmpty { onSaved() }
        }
    }
}
