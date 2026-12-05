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
    var annotations: [String] = []
    var thermalSource: ThermalSignal.Source?

    var size: FusionImageSize { FusionImageSize(width: image.width, height: image.height) }
}

struct CameraOriginals: Sendable {
    let rear: CGImage
    let thermal: CGImage

    func frames(at frame: CameraFrame) -> [CameraFrame] {
        [CameraFrame(image: rear, mode: .rear, time: frame.time, arrival: frame.arrival),
         CameraFrame(image: thermal, mode: .thermal, time: frame.time, arrival: frame.arrival)]
    }
}

struct CameraCaptureGroup: Identifiable, Sendable {
    let id: URL
    let files: [URL]
    let date: Date

    var primary: URL? { files.first { $0.lastPathComponent.hasPrefix("01-") } ?? (files.count == 1 ? files.first : nil) }
    var video: Bool { files.first?.pathExtension == "mp4" }

    static func title(for url: URL) -> String {
        let name = url.deletingPathExtension().lastPathComponent
        if name.hasPrefix("02-") { return "后摄原片" }
        if name.hasPrefix("03-") { return "热像原片" }
        if name.hasPrefix("01-") { return String(name.dropFirst(3)) }
        return "成片"
    }
}

private struct CaptureFolder: Sendable {
    let staging: URL
    let final: URL

    init() throws {
        let name = "TB4117-\(Date.now.formatted(.iso8601.year().month().day().time(includingFractionalSeconds: true).dateSeparator(.omitted).timeSeparator(.omitted)))-\(UUID().uuidString.prefix(8))"
        let root = Self.root
        final = root.appending(path: name, directoryHint: .isDirectory)
        staging = root.appending(path: ".\(name)-pending", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
    }

    static var root: URL { .applicationSupportDirectory.appending(path: "CameraCaptures", directoryHint: .isDirectory) }

    func destinations(mode: CameraMode, ext: String, originals: Bool) -> [URL] {
        let names = originals ? ["01-\(mode.rawValue)成片", "02-后摄原片", "03-热像原片"] : ["01-\(mode.rawValue)成片"]
        return names.map { staging.appending(path: "\($0).\(ext)") }
    }

    func publish() throws -> CameraCaptureGroup {
        try FileManager.default.moveItem(at: staging, to: final)
        guard let item = Self.group(at: final) else { throw CameraMediaError.empty }
        return item
    }

    func discard() { try? FileManager.default.removeItem(at: staging) }

    static func recent() -> [CameraCaptureGroup] {
        let items = try? FileManager.default.contentsOfDirectory(at: root,
            includingPropertiesForKeys: [.isDirectoryKey, .creationDateKey], options: .skipsHiddenFiles)
        return (items ?? []).compactMap(group(at:)).sorted { $0.date > $1.date }
    }

    private static func group(at url: URL) -> CameraCaptureGroup? {
        let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .creationDateKey])
        let created = values?.creationDate ?? .distantPast
        let files: [URL]
        if values?.isDirectory == true {
            files = ((try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil,
                                                                     options: .skipsHiddenFiles)) ?? []).filter(isMedia)
        } else {
            files = isMedia(url) ? [url] : []
        }
        guard !files.isEmpty else { return nil }
        return CameraCaptureGroup(id: url, files: files.sorted { $0.lastPathComponent < $1.lastPathComponent }, date: created)
    }

    private static func isMedia(_ url: URL) -> Bool { url.pathExtension == "jpg" || url.pathExtension == "mp4" }
}

@MainActor
@Observable
final class CameraMedia {
    enum Phase: Equatable { case idle, starting, recording, finishing }

    private(set) var phase = Phase.idle
    private(set) var notice: String?
    private(set) var groups = CaptureFolder.recent()
    private(set) var recordingStarted: ContinuousClock.Instant?
    private(set) var audioActive = false
    private(set) var takingPhoto = false
    private(set) var recordingOriginals = false

    @ObservationIgnored private var movie: MovieRecording?
    @ObservationIgnored private var microphone: CameraMicrophone?
    @ObservationIgnored private var healthCheck: Task<Void, Never>?
    @ObservationIgnored private var request = UUID()

    var locked: Bool { phase != .idle }

    func takePhoto(_ frame: CameraFrame, originals: CameraOriginals? = nil) {
        guard !takingPhoto else { return }
        takingPhoto = true
        notice = nil
        Task {
            defer { takingPhoto = false }
            do {
                let group = try await Task.detached(priority: .userInitiated) {
                    let folder = try CaptureFolder()
                    do {
                        let images = [frame] + (originals?.frames(at: frame) ?? [])
                        for (image, url) in zip(images, folder.destinations(mode: frame.mode, ext: "jpg", originals: originals != nil)) {
                            guard let jpeg = FusionRenderer.jpeg(image.image) else { throw CameraMediaError.image }
                            try jpeg.write(to: url, options: .atomic)
                        }
                        return try folder.publish()
                    } catch {
                        folder.discard()
                        throw error
                    }
                }.value
                await add(group, type: .photo)
            } catch {
                notice = "拍照失败 · \(error.localizedDescription)"
            }
        }
    }

    func start(_ frame: CameraFrame, microphone enabled: Bool, originals: CameraOriginals? = nil) {
        guard phase == .idle, frame.live else { return }
        let ticket = UUID()
        request = ticket
        phase = .starting
        notice = nil
        recordingOriginals = originals != nil
        Task {
            let permitted = enabled ? await AVCaptureDevice.requestAccess(for: .audio) : false
            guard request == ticket, phase == .starting else { return }
            do {
                var recording = try MovieRecording(frame: frame, originals: originals, withAudio: permitted)
                var audio: CameraMicrophone?
                if permitted {
                    let input = CameraMicrophone { [weak recording] packet in recording?.offerAudio(packet) }
                    if await input.start() { audio = input }
                    else { input.stop() }
                }
                guard request == ticket, phase == .starting else { audio?.stop(); recording.cancel(); return }
                if permitted && audio == nil {
                    recording.cancel()
                    recording = try MovieRecording(frame: frame, originals: originals, withAudio: false)
                }
                if enabled && audio == nil { notice = "麦克风不可用，正在静音录像。" }
                movie = recording
                microphone = audio
                audioActive = audio != nil
                recordingStarted = .now
                phase = .recording
                if FusionTiming.isRecent(frame.arrival, now: .now) {
                    _ = recording.offer(frame, originals: originals)
                }
                healthCheck = Task {
                    while !Task.isCancelled, phase == .recording {
                        try? await Task.sleep(for: .milliseconds(200))
                        guard !Task.isCancelled, request == ticket, phase == .recording else { return }
                        if let movie, movie.failed || movie.stalled {
                            finish(reason: "画面中断，已结束录像。")
                            return
                        }
                    }
                }
            } catch {
                phase = .idle
                recordingOriginals = false
                notice = "无法开始录像 · \(error.localizedDescription)"
            }
        }
    }

    func offer(_ frame: CameraFrame, originals: CameraOriginals? = nil) {
        guard phase == .recording, frame.live, let movie else { return }
        _ = movie.offer(frame, originals: recordingOriginals ? originals : nil)
        if movie.failed { finish(reason: "录像编码中断。") }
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
        recordingOriginals = false
        guard let recording = movie else { phase = .idle; return }
        movie = nil
        phase = .finishing
        let background = UIApplication.shared.beginBackgroundTask(withName: "保存 TB4117 录像", expirationHandler: nil)
        Task {
            defer {
                phase = .idle
                if background != .invalid { UIApplication.shared.endBackgroundTask(background) }
            }
            do {
                let item = try await recording.finish()
                let prefix = (reason ?? "") + (item.files.count < recording.fileCount ? "已保留成功录制的文件。" : "")
                await add(item, type: .video, prefix: prefix)
            } catch {
                notice = "录像保存失败 · \(error.localizedDescription)"
            }
        }
    }

    private func add(_ group: CameraCaptureGroup, type: PHAssetResourceType, prefix: String = "") async {
        groups.insert(group, at: 0)
        guard let primary = group.primary, primary.lastPathComponent.hasPrefix("01-") else {
            notice = prefix + "已保存到最近拍摄。"
            return
        }
        let authorized = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        if authorized == .authorized || authorized == .limited {
            do {
                try await PHPhotoLibrary.shared().performChanges {
                    PHAssetCreationRequest.forAsset().addResource(with: type, fileURL: primary, options: nil)
                }
                notice = prefix + (group.files.count > 1 ? "成片已存到照片，原片在最近拍摄。" : "已存到照片。")
                return
            } catch {
                notice = prefix + "照片图库保存失败，文件在最近拍摄。"
                return
            }
        }
        notice = prefix + "文件已保留在最近拍摄。"
    }
}

private final class MovieRecording: @unchecked Sendable {
    private let folder: CaptureFolder
    private let queue: DispatchQueue
    private let writers: [MovieFileWriter]
    private let armedAt: Double
    private let guardLock = NSLock()
    private var pending = 0
    private var closed = false
    private var problem = false
    private var newest = -Double.infinity
    private var lastWrite = ContinuousClock.now

    var fileCount: Int { writers.count }
    var failed: Bool { guardLock.withLock { problem } || writers.contains(where: \.failed) }
    var stalled: Bool { guardLock.withLock { lastWrite.duration(to: .now) > .seconds(1) } }

    init(frame: CameraFrame, originals: CameraOriginals?, withAudio: Bool) throws {
        let folder = try CaptureFolder()
        let queue = DispatchQueue(label: "com.jiangnangenius.tb4117.clip", qos: .userInitiated)
        let sources = [frame] + (originals?.frames(at: frame) ?? [])
        let urls = folder.destinations(mode: frame.mode, ext: "mp4", originals: originals != nil)
        do {
            writers = try zip(sources.indices, sources).map { index, source in
                try MovieFileWriter(url: urls[index], mode: source.mode, size: source.size,
                                    withAudio: index == 0 && withAudio, queue: queue)
            }
        } catch {
            folder.discard()
            throw error
        }
        self.folder = folder
        self.queue = queue
        armedAt = frame.time
    }

    func offer(_ frame: CameraFrame, originals: CameraOriginals?) -> Bool {
        guard frame.time.isFinite, frame.time >= armedAt else { return false }
        let sources = [frame] + (originals?.frames(at: frame) ?? [])
        guard sources.count == writers.count, zip(writers, sources).allSatisfy({ $0.accepts($1) }) else { return false }
        return guardLock.withLock {
            guard !closed, !problem, pending < 3, frame.time > newest else { return false }
            newest = frame.time
            pending += 1
            queue.async {
                defer { self.guardLock.withLock { self.pending -= 1 } }
                let time = CMTime(seconds: frame.time, preferredTimescale: 60_000)
                guard self.writers.allSatisfy({ $0.begin(at: time) }) else {
                    self.guardLock.withLock { self.problem = true }
                    return
                }
                var pixels: [CVPixelBuffer] = []
                for (writer, source) in zip(self.writers, sources) {
                    guard let buffer = writer.prepare(source.image, at: time) else { return }
                    pixels.append(buffer)
                }
                // Queue one accepted frame set for all files. Backpressure drops the whole set.
                for (writer, buffer) in zip(self.writers, pixels) {
                    if !writer.append(buffer, at: time) { self.guardLock.withLock { self.problem = true } }
                }
                self.guardLock.withLock { self.lastWrite = .now }
            }
            return true
        }
    }

    func offerAudio(_ packet: CMSampleBuffer) { writers.first?.offerAudio(packet) }

    func finish() async throws -> CameraCaptureGroup {
        guardLock.withLock { closed = true }
        let results = await withTaskGroup(of: Bool.self) { group in
            for writer in writers { group.addTask { (try? await writer.finish()) != nil } }
            var saved = false
            for await result in group { saved = saved || result }
            return saved
        }
        guard results else { folder.discard(); throw CameraMediaError.empty }
        return try folder.publish()
    }

    func cancel() {
        guardLock.withLock { closed = true }
        for writer in writers { writer.cancel() }
        queue.async { self.folder.discard() }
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
    private let queue: DispatchQueue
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

    init(url: URL, mode: CameraMode, size: FusionImageSize, withAudio: Bool,
         queue: DispatchQueue = DispatchQueue(label: "com.jiangnangenius.tb4117.movie-writer", qos: .userInitiated)) throws {
        self.queue = queue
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
        guard accepts(frame), frame.time.isFinite, frame.time >= armedAt else { return false }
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

    fileprivate func accepts(_ frame: CameraFrame) -> Bool {
        (frame.image.width & ~1) == size.width && (frame.image.height & ~1) == size.height && frame.mode == mode
    }

    private func appendVideo(_ frame: CameraFrame) {
        let time = CMTime(seconds: frame.time, preferredTimescale: 60_000)
        if begin(at: time), let pixels = prepare(frame.image, at: time) { _ = append(pixels, at: time) }
    }

    fileprivate func begin(at time: CMTime) -> Bool {
        if firstTime != nil { return true }
        guard writer.startWriting() else {
            gate.withLock { hasError = true }
            return false
        }
        writer.startSession(atSourceTime: time)
        firstTime = time
        return true
    }

    fileprivate func prepare(_ image: CGImage, at time: CMTime) -> CVPixelBuffer? {
        if lastTime.isNumeric, CMTimeCompare(time, lastTime) <= 0 { return nil }
        guard input.isReadyForMoreMediaData, let pool = adaptor.pixelBufferPool else { return nil }
        var pixels: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pixels) == kCVReturnSuccess, let pixels else { return nil }
        CVPixelBufferLockBaseAddress(pixels, [])
        let drawn: Bool
        if let base = CVPixelBufferGetBaseAddress(pixels),
           let canvas = CGContext(data: base, width: size.width, height: size.height, bitsPerComponent: 8,
                                  bytesPerRow: CVPixelBufferGetBytesPerRow(pixels), space: FusionBitmap.colorSpace,
                                  bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue) {
            canvas.draw(image, in: CGRect(x: 0, y: 0, width: size.width, height: size.height))
            drawn = true
        } else {
            drawn = false
        }
        CVPixelBufferUnlockBaseAddress(pixels, [])
        return drawn ? pixels : nil
    }

    fileprivate func append(_ pixels: CVPixelBuffer, at time: CMTime) -> Bool {
        if adaptor.append(pixels, withPresentationTime: time) {
            lastTime = time
            count += 1
            flushAudio(until: time)
            return true
        }
        if writer.status == .failed { gate.withLock { hasError = true } }
        return false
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
    let urls: [URL]
    let onSaved: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onSaved: onSaved) }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forExporting: urls, asCopy: true)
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
