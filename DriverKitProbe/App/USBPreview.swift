import Foundation
import ImageIO
import UniformTypeIdentifiers

enum USBPreview {
    private static let driverReplyLost: UInt32 = 0xFFFFFECC // MIG_SERVER_DIED
    private static let unsupportedRequest: UInt32 = 0xE00002C7 // kIOReturnUnsupported
    private static let deviceBusy: UInt32 = 0xE00002D5 // kIOReturnBusy
    private static let waitTimedOut: UInt32 = 0xE00002D6 // kIOReturnTimeout
    private static let deviceNotResponding: UInt32 = 0xE00002ED // kIOReturnNotResponding

    struct Update: Sendable {
        var image: CGImage?
        var jpeg: Data?
        var report: String?
        var message: String?
        var framesPerSecond: Double?
        var frameArrival: ContinuousClock.Instant?
        var frameTime: Double?
        var osd: ThermalOSD?
        var snapshotMode = false
        var finished = false
    }

    static func updates(beginLinkRecovery: @escaping @MainActor @Sendable () -> Bool) -> AsyncStream<Update> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let worker = Task.detached(priority: .userInitiated) {
                await readVideo(continuation, beginLinkRecovery: beginLinkRecovery)
            }
            continuation.onTermination = { _ in worker.cancel() }
        }
    }

    private struct VideoAttempt {
        let report: String
        let message: String
        let frames: Int
        let payloads: Int
        var connectionLost = false
    }

    struct SnapshotRead: Sendable {
        var snapshot: ThermalSnapshot? = nil
        var image: CGImage? = nil
        let report: String
    }

    private static func readVideo(_ updates: AsyncStream<Update>.Continuation,
                                  beginLinkRecovery: @escaping @MainActor @Sendable () -> Bool) async {
        defer { updates.finish() }
        var replacedService: UInt64?
        var resetReport = ""
        while !Task.isCancelled {
            guard let (connection, opened) = await connectPreview(replacing: replacedService) else {
                if !Task.isCancelled {
                    updates.yield(Update(report: resetReport + "\n复位后未发现重新注册的驱动。",
                                         message: "USB 未恢复，请拔下 TB‑4117，等几秒再直连 iPad。", finished: true))
                }
                return
            }
            defer { TB4117Close(connection) }
            if opened.usbStage == UInt32(TB4117StageResetVideoLink), opened.usbStatus != 0 {
                let report = resetReport + String(format: "\nUSB 总线复位失败 · 0x%08X", opened.usbStatus)
                updates.yield(Update(report: report, message: "USB 未恢复，请拔下 TB‑4117，等几秒再直连 iPad。",
                                     finished: true))
                return
            }
            guard opened.hostStage == UInt32(TB4117HostComplete) else {
                updates.yield(Update(report: describe(opened), message: "无法连接 USB 驱动", finished: true))
                return
            }
            let status = TB4117CopyVideoStatus(connection)
            guard status.hostStage == UInt32(TB4117HostComplete) else {
                updates.yield(Update(report: describe(status), message: "驱动状态读取失败", finished: true))
                return
            }
            guard let failure = await previewConnection(connection, driver: status, recovered: replacedService != nil,
                                                        updates: updates), !Task.isCancelled else { return }
            if replacedService == nil, opened.serviceEntryID != 0,
               status.protocolVersion >= UInt32(TB4117LinkRecoveryProtocolMinimum),
               await beginLinkRecovery(), !Task.isCancelled {
                let resetStatus = TB4117RequestVideoLinkReset(connection)
                if resetStatus == 0 {
                    replacedService = opened.serviceEntryID
                    resetReport = failure + "\n已请求 USB 总线复位。"
                    updates.yield(Update(report: resetReport, message: "正在复位 USB 并重新连接…"))
                    continue
                }
                resetReport = failure + String(format: "\nUSB 总线复位请求失败 · 0x%08X", resetStatus)
            } else {
                resetReport = failure
            }
            updates.yield(Update(report: resetReport, message: "TB‑4117 无响应，请拔下模组，等几秒再直连 iPad。",
                                 finished: true))
            return
        }
    }

    private static func connectPreview(replacing service: UInt64?) async -> (UInt32, TB4117StreamInfo)? {
        let attempts = service == nil ? 9 : 21
        for attempt in 0..<attempts {
            guard !Task.isCancelled else { return nil }
            var connection: UInt32 = 0
            let opened = TB4117Connect(&connection)
            if let service {
                if opened.hostStatus == 0, opened.serviceEntryID != 0 {
                    if opened.serviceEntryID != service { return (connection, opened) }
                    let reset = TB4117CopyVideoStatus(connection)
                    if reset.usbStage == UInt32(TB4117StageResetVideoLink),
                       reset.setupState == UInt32(TB4117SetupFinished), reset.usbStatus != 0 {
                        return (connection, reset)
                    }
                }
            } else if opened.hostStage != UInt32(TB4117HostMatch) || attempt == attempts - 1 {
                return (connection, opened)
            }
            TB4117Close(connection)
            if attempt < attempts - 1 { try? await Task.sleep(for: .milliseconds(400)) }
        }
        return nil
    }

    private static func previewConnection(_ connection: UInt32, driver initial: TB4117StreamInfo, recovered: Bool,
                                          updates: AsyncStream<Update>.Continuation) async -> String? {
        var driver = initial
        var nextProfile: UInt32 = 0
        var committed = false
        var copiedDescriptors = false
        var previousAttempts = recovered ? ["USB 总线复位后已连接新注册的驱动。"] : []
        var report = describe(driver)
        var failure = "无法打开 USB 视频流"
        updates.yield(Update(report: report, message: "正在协商 USB 视频…"))
        while nextProfile < UInt32(TB4117VideoProfileCount), !Task.isCancelled {
            guard let info = await negotiateVideo(connection, profile: nextProfile, previous: driver,
                                                  attempts: previousAttempts, updates: updates) else { return nil }
            driver = info
            if !copiedDescriptors, info.hostStatus == 0, info.configuration != 0,
               info.protocolVersion >= UInt32(TB4117DescriptorProtocolMinimum) {
                previousAttempts.append(contentsOf: describeUVCDescriptors(connection))
                copiedDescriptors = true
            }
            let connectionReport = ([describe(info)] + previousAttempts).joined(separator: "\n")
            guard info.hostStage == UInt32(TB4117HostComplete) else {
                // Keep the last reply in the report and stop calling an unresponsive connection.
                let message = info.hostStatus == driverReplyLost ? "视频协商期间驱动失去响应" : failure
                updates.yield(Update(report: connectionReport, message: message, finished: true))
                return nil
            }
            if info.usbStatus == deviceNotResponding { return connectionReport }
            committed = committed || info.committed != 0
            guard info.usbStage == UInt32(TB4117StageStreaming), info.usbStatus == 0 else {
                report = connectionReport
                break
            }
            guard let attempt = await receiveFrames(connection, report: connectionReport, updates: updates) else {
                return nil
            }
            report = attempt.report
            failure = attempt.message
            if attempt.connectionLost {
                updates.yield(Update(report: report, message: failure, finished: true))
                return nil
            }
            guard attempt.frames == 0 else { break }
            let profile = Int(info.profileIndex) + 1
            previousAttempts.append("已试档位 \(profile) · USB 载荷 \(attempt.payloads) 个 · \(attempt.message)")
            nextProfile = max(nextProfile, info.profileIndex) + 1
        }
        guard !Task.isCancelled else { return nil }

        // Taking a radiometric snapshot sends device commands. Leave it to an explicit capture.
        updates.yield(Update(report: report, message: failure, snapshotMode: committed, finished: true))
        return nil
    }

    private static func negotiateVideo(
        _ connection: UInt32, profile: UInt32, previous: TB4117StreamInfo,
        attempts: [String], updates: AsyncStream<Update>.Continuation
    ) async -> TB4117StreamInfo? {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(23))
        var latest = previous
        for attempt in 0..<4 {
            guard !Task.isCancelled else { return nil }
            let submission = TB4117RequestVideo(connection, profile)
            guard submission == 0 || submission == deviceBusy else {
                latest.hostStage = UInt32(TB4117HostStartVideo)
                latest.hostStatus = submission
                return latest
            }

            while !Task.isCancelled {
                let info = TB4117CopyVideoStatus(connection)
                guard info.hostStage == UInt32(TB4117HostComplete) else {
                    latest.hostStage = info.hostStage
                    latest.hostStatus = info.hostStatus
                    return latest
                }
                let changed = info.usbStage != latest.usbStage || info.operation != latest.operation ||
                    info.profileIndex != latest.profileIndex || info.setupState != latest.setupState
                latest = info
                guard info.setupState == UInt32(TB4117SetupRunning) else { break }
                if changed {
                    updates.yield(Update(report: ([describe(info)] + attempts).joined(separator: "\n")))
                }
                if clock.now >= deadline {
                    latest.hostStage = UInt32(TB4117HostRead)
                    latest.hostStatus = waitTimedOut
                    return latest
                }
                try? await Task.sleep(for: .milliseconds(70))
            }
            guard !Task.isCancelled else { return nil }
            if submission == 0 && latest.usbStatus != deviceBusy { return latest }
            // A previous request or an in-flight read can occupy the driver briefly.
            if attempt < 3 {
                try? await Task.sleep(for: .milliseconds(150))
            }
        }
        latest.usbStatus = deviceBusy
        return latest
    }

    static func readSnapshot(_ connection: UInt32) async -> SnapshotRead {
        var data = Data(count: Int(TB4117ThermalCapacity))
        func request() -> TB4117SnapshotResult {
            data.withUnsafeMutableBytes { TB4117ReadThermal(connection, $0.baseAddress, $0.count) }
        }
        var result = request()
        for _ in 0..<2 where result.status == deviceBusy {
            try? await Task.sleep(for: .milliseconds(140))
            guard !Task.isCancelled else { break }
            result = request()
        }
        guard result.status == 0 else { return SnapshotRead(report: describeSnapshot(result)) }
        guard result.length > 0, result.length <= data.count,
              let snapshot = ThermalSnapshot(payload: Data(data.prefix(Int(result.length)))),
              let image = decodeJPEG(snapshot.jpeg)
        else {
            return SnapshotRead(report: "测温快照 · \(result.length) 字节 · JPEG 或温度矩阵无法解析")
        }
        return SnapshotRead(snapshot: snapshot, image: image,
                            report: "测温快照 · \(snapshot.width)×\(snapshot.height) · \(result.length) 字节")
    }

    private static func describeSnapshot(_ result: TB4117SnapshotResult) -> String {
        let step: String
        switch Int(result.stage) {
        case TB4117SnapshotCheckVersionLength: step = "读取协议版本长度 \(result.detail)"
        case TB4117SnapshotCheckVersion: step = String(format: "读取协议版本 0x%08X", result.detail)
        case TB4117SnapshotSelectCommand: step = "选择抓图命令"
        case TB4117SnapshotSendRequest: step = "发送抓图请求"
        case TB4117SnapshotWaitHeader: step = "等待响应头 · 长度 \(result.detail)"
        case TB4117SnapshotReadHeader: step = "读取响应头 · 返回 \(result.detail)"
        case TB4117SnapshotReadChunks: step = "读取测温分包 · 已收 \(result.detail) 字节"
        case TB4117SnapshotLegacy: step = "旧版驱动接口 · 可拔插 USB 后重试"
        default: step = "调用测温驱动"
        }
        let status = String(format: "0x%08X", result.status)
        let camera = result.deviceError < UInt32.max ? String(format: " · 模组状态 0x%02X", result.deviceError) : ""
        return "测温快照 · \(step) · \(status)\(camera)"
    }

    static func moduleHotspot(_ connection: UInt32) -> ThermalHotspot? {
        let result = TB4117QueryHotspot(connection)
        let celsius = Double(Int32(bitPattern: result.temperatureTenths)) / 10
        guard result.status == 0, (-80...1500).contains(celsius) else { return nil }
        return ThermalHotspot(x: result.x, y: result.y, celsius: celsius)
    }

    static func readRegion(_ selection: ThermalSampleSelection) -> (reading: ThermalHotspot?, status: UInt32) {
        var connection: UInt32 = 0
        let driver = TB4117Connect(&connection)
        defer { TB4117Close(connection) }
        guard driver.hostStatus == 0 else { return (nil, driver.hostStatus) }
        let a = selection.start, b = selection.end
        let x = min(a.x, b.x), y = min(a.y, b.y)
        guard x >= 0, y >= 0, max(a.x, b.x) < ThermalHotspot.width, max(a.y, b.y) < ThermalHotspot.height else {
            return (nil, 0xE00002C2)
        }
        let result = TB4117QueryRegion(connection, UInt32(x), UInt32(y), UInt32(abs(a.x - b.x) + 1), UInt32(abs(a.y - b.y) + 1))
        let celsius = Double(Int32(bitPattern: result.temperatureTenths)) / 10
        guard result.status == 0 else { return (nil, result.status) }
        guard (-80...1500).contains(celsius) else { return (nil, 0xE00002CE) }
        return (ThermalHotspot(x: result.x, y: result.y, celsius: celsius), 0)
    }

    struct TemperatureReadings: Sendable {
        let maximum: ThermalHotspot?
        let center: Double?

        var hasReading: Bool { maximum != nil || center != nil }
    }

    static func temperatures(_ connection: UInt32, mask: UInt32) -> TemperatureReadings {
        let result = TB4117QueryTemperatures(connection, mask)
        guard result.status == 0 else { return TemperatureReadings(maximum: nil, center: nil) }
        let high = Double(Int32(bitPattern: result.maximumTenths)) / 10
        let center = Double(Int32(bitPattern: result.centerTenths)) / 10
        let hasMaximum = result.found & UInt32(TB4117MeasureMaximum) != 0 &&
            result.maximumX < ThermalHotspot.width && result.maximumY < ThermalHotspot.height && (-80...1500).contains(high)
        let hasCenter = result.found & UInt32(TB4117MeasureCenter) != 0 && (-80...1500).contains(center)
        let maximum = hasMaximum ? ThermalHotspot(x: result.maximumX, y: result.maximumY, celsius: high) : nil
        return TemperatureReadings(maximum: maximum, center: hasCenter ? center : nil)
    }

    private static func receiveFrames(
        _ connection: UInt32, report connectionReport: String,
        updates: AsyncStream<Update>.Continuation
    ) async -> VideoAttempt? {
        var buffer = [UInt8](repeating: 0, count: Int(TB4117PayloadCapacity))
        var assembler = UVCJPEGAssembler()
        var payloads = 0
        var frames = 0
        var decodeFailures = 0
        var lastReadSize = 0
        var lastDimensions = ""
        var firstPayload = ""
        var report = connectionReport
        let clock = ContinuousClock()
        var lastFrame = clock.now
        var lastStats = clock.now
        var lastReportFrames = 0

        updates.yield(Update(report: report, message: "正在等待 USB 视频帧…"))
        while !Task.isCancelled {
            let result = buffer.withUnsafeMutableBytes {
                TB4117ReadPayload(connection, $0.baseAddress, $0.count)
            }
            let payloadTime = CaptureClock.now
            if Task.isCancelled { return nil }
            if result.status != 0 && result.retry == 0 {
                let error = String(format: "0x%08X", result.status)
                let lost = result.status == driverReplyLost
                let message = lost ? "读取 USB 视频时驱动失去响应" : "USB 视频读取失败 \(error)"
                return VideoAttempt(report: report + "\n读取错误 \(error)",
                                    message: message, frames: frames, payloads: payloads, connectionLost: lost)
            }

            var image: CGImage?
            var imageJPEG: Data?
            var frameTime: Double?
            if result.length != 0 {
                payloads += 1
                lastReadSize = Int(result.length)
                if firstPayload.isEmpty {
                    firstPayload = buffer.prefix(min(lastReadSize, 16)).map {
                        String(format: "%02X", $0)
                    }.joined(separator: " ")
                }
                let completed = buffer.withUnsafeBytes {
                    assembler.consume(UnsafeRawBufferPointer(rebasing: $0[..<lastReadSize]), receivedAt: payloadTime)
                }
                if let completed {
                    image = decodeJPEG(completed.jpeg)
                    if let image {
                        imageJPEG = completed.jpeg
                        frameTime = completed.receivedAt
                        lastDimensions = "\(image.width)×\(image.height)"
                        frames += 1
                        lastFrame = clock.now
                    } else {
                        decodeFailures += 1
                    }
                }
            } else {
                try? await Task.sleep(for: .milliseconds(25))
            }

            let now = clock.now
            let elapsed = lastStats.duration(to: now)
            let refreshReport = elapsed >= .seconds(1) || (frames == 1 && lastReportFrames == 0)
            var sampledFPS: Double?
            if refreshReport {
                let interval = elapsed.components
                let seconds = Double(interval.seconds) + Double(interval.attoseconds) / 1e18
                sampledFPS = seconds >= 0.9 ? Double(frames - lastReportFrames) / seconds : nil
                let fps = sampledFPS.map { String(format: "%.1f fps", $0) } ?? "测量中"
                report = connectionReport + """

                JPEG 解码 \(frames) 帧 · \(fps)
                USB 载荷 \(payloads) 个 · 最近 \(lastReadSize) 字节
                无效头 \(assembler.invalidHeaders) · 设备 ERR \(assembler.deviceErrorFlags) · 含 UVC PTS 载荷 \(assembler.timestampedPayloads)
                丢弃残帧 \(assembler.discardedFrames) · 解码失败 \(decodeFailures)
                最近读取状态 \(String(format: "0x%08X", result.status))
                首个载荷头 \(firstPayload.isEmpty ? "—" : firstPayload)
                """
                if !lastDimensions.isEmpty {
                    report += "\nJPEG 尺寸 \(lastDimensions)"
                    report += " · 同次读取含下一帧起始 \(assembler.followingJPEGStarts) 次"
                    if !assembler.firstPayloadTail.isEmpty {
                        report += " · 未识别尾部 \(assembler.framesWithPayloadTail) 帧 / 最长 \(assembler.largestPayloadTail) 字节"
                        let bytes = assembler.firstPayloadTail.map { String(format: "%02X", $0) }.joined(separator: " ")
                        report += "\nJPEG 尾部样本 · EOI 后偏移 \(assembler.firstPayloadTailOffset) · \(bytes)"
                    }
                }
                lastStats = now
                lastReportFrames = frames
            }

            if lastFrame.duration(to: now) >= .seconds(frames == 0 ? 4 : 6) {
                let state = if result.status == waitTimedOut, frames > 0 {
                    "USB 视频读取超时，请拔插 TB‑4117 后重试。"
                } else {
                    payloads == 0 ? "未收到 USB 视频载荷" : "未收到可解码的 JPEG 帧"
                }
                return VideoAttempt(report: report, message: state, frames: frames, payloads: payloads)
            }
            if let image {
                // Include the report so the newest frame can replace any queued update.
                updates.yield(Update(image: image, jpeg: imageJPEG, report: report,
                                     framesPerSecond: sampledFPS, frameArrival: lastFrame, frameTime: frameTime,
                                     osd: ThermalOSD.extract(from: image)))
            } else if refreshReport {
                updates.yield(Update(report: report, framesPerSecond: sampledFPS))
            }
        }
        return nil
    }

    static func decodeJPEG(_ data: Data) -> CGImage? {
        let options = [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetType(source) as String? == UTType.jpeg.identifier,
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as NSDictionary?,
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              (1...1280).contains(width), (1...1280).contains(height) else {
            return nil
        }
        return CGImageSourceCreateImageAtIndex(source, 0, options)
    }

    static func installationReport() -> String {
        let bundle = Bundle.main
        let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
        let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "—"
        let driverID = (bundle.bundleIdentifier ?? "com.jiangnangenius.tb4117usbprobe") + ".driver"
        let driverFolder = bundle.bundleURL
            .appendingPathComponent("SystemExtensions", isDirectory: true)
            .appendingPathComponent(driverID + ".dext", isDirectory: true)
        let manifestURL = driverFolder.appendingPathComponent("Info.plist")
        let manifest = try? Data(contentsOf: manifestURL)
        let details = manifest.flatMap {
            (try? PropertyListSerialization.propertyList(from: $0, options: [], format: nil)) as? [String: Any]
        }

        var driverState = "缺少可读取的驱动包"
        if let details {
            if details["CFBundleIdentifier"] as? String != driverID {
                driverState = "驱动包的 Bundle ID 不符"
            } else if let executable = details["CFBundleExecutable"] as? String,
                      FileManager.default.isReadableFile(atPath: driverFolder.appendingPathComponent(executable).path) {
                driverState = "驱动包和可执行文件均可读取"
            } else {
                driverState = "驱动包存在，可执行文件不可读"
            }
        }
        return [
            "TB4117 USB Probe \(version) (\(build))",
            ProcessInfo.processInfo.operatingSystemVersionString,
            driverState
        ].joined(separator: "\n")
    }

    private static func describeUVCDescriptors(_ connection: UInt32) -> [String] {
        let first = TB4117CopyUVCDescriptor(connection, 0)
        guard first.status == 0 else { return [String(format: "USB 描述符读取失败 · 0x%08X", first.status)] }
        var lines = [String(format: "USB 描述符 · bcdDevice 0x%04X · bcdUVC 0x%04X · PU %u bmControls 0x%02X",
                            first.deviceRevision, first.uvcVersion, first.processingUnit, first.processingControls)]
        for index in 0..<min(8, Int(first.unitCount)) {
            let value = index == 0 ? first : TB4117CopyUVCDescriptor(connection, UInt32(index))
            guard value.status == 0 else { break }
            let wireGUID = [value.guidFirst, value.guidLast].flatMap { word in
                (0..<8).map { String(format: "%02X", UInt8(truncatingIfNeeded: word >> ($0 * 8))) }
            }.joined()
            lines.append(String(format: "UVC XU %u · GUID 原始字节 %@ · 控制数 %u · bmControls 0x%0*llX",
                                value.unit, wireGUID, value.declaredControls, min(8, Int(value.controlBytes)) * 2,
                                value.selectors))
        }
        return lines
    }

    private static func describe(_ info: TB4117StreamInfo) -> String {
        let hostStages = ["未找到已注册的驱动服务", "打开 UserClient", "读取运行中驱动的状态",
                          "已打开驱动服务", "提交 USB 视频协商"]
        let usbStages = ["未知", "打开 USB 接口", "查找视频端点", "设置 UVC PROBE",
                         "读取 UVC PROBE", "提交 UVC COMMIT", "分配接收缓冲区",
                         "视频端点已就绪", "从 USB 设备查找视频接口", "打开整个 USB 设备",
                         "读取 USB 配置描述符", "选择视频 USB 配置", "没有更多匹配的视频档位",
                         "选择视频接口备用设置", "查询 UVC PROBE 长度", "读取 UVC PROBE 上限",
                         "等待 USB 协商任务开始", "复位 USB 总线并重新枚举"]
        let operations = ["", "分配 USB 控制缓冲区", "获取控制缓冲区地址", "等待 USB 控制请求返回"]
        var lines = [installationReport(), "USB 2BDF:0101 · 视频接口 1"]

        if info.hostStage != UInt32(TB4117HostComplete) {
            let stage = Int(info.hostStage)
            lines.append(hostStages.indices.contains(stage) ? hostStages[stage] : "宿主状态未知")
            var error = String(format: "IOKit 0x%08X", info.hostStatus)
            switch info.hostStatus {
            case driverReplyLost: error += " · 驱动未返回回复 (MIG_SERVER_DIED)"
            case waitTimedOut: error += " · 等待 USB 协商超时"
            case unsupportedRequest where info.hostStage == UInt32(TB4117HostRead):
                error += " · 当前运行的驱动未返回本版状态协议"
            default: break
            }
            lines.append(error)
        }
        if info.protocolVersion != 0 {
            let stage = Int(info.usbStage)
            let lastReply = info.hostStatus == 0 ? "USB 设备驱动" : "驱动最后一次回应"
            lines.append("\(lastReply) · 协议 \(info.protocolVersion) · \(usbStages.indices.contains(stage) ? usbStages[stage] : "状态未知")")
            let operation = Int(info.operation)
            if operation > 0, operations.indices.contains(operation) {
                lines.append(info.setupState == UInt32(TB4117SetupFinished) && info.operation == UInt32(TB4117OperationSendControlRequest)
                             ? "USB 控制请求已结束" : operations[operation])
            }
            let status = String(format: "0x%08X", info.usbStatus)
            let statusName = switch info.usbStatus {
            case deviceNotResponding: "（设备未响应）"
            case 0xE00002CD: "（未打开）"
            default: ""
            }
            let configuration = info.configuration == 0 ? "尚未选定" : String(info.configuration)
            let endpoint = info.endpoint == 0 ? "尚未选定" : String(format: "0x%02X", info.endpoint)
            lines.append("USB \(status)\(statusName) · 驱动选择的配置 \(configuration) · 端点 \(endpoint)")
            if info.format != 0 {
                lines.append("UVC 格式/帧 \(info.format)/\(info.frame) · 间隔 \(info.interval) × 100 ns")
                lines.append("档位尝试 \(info.profileIndex + 1) · 协商长度 \(info.controlLength) 字节 · 最大载荷 \(info.maxPayload) 字节")
            }
            if info.firstProbeError != 0 {
                lines.append(String(format: "同型号 26 字节协商失败 · 0x%08X", info.firstProbeError))
            }
            if info.hostStatus == 0 && info.setupState == UInt32(TB4117SetupFinished) &&
                info.committed != 0 && info.usbStage != UInt32(TB4117StageStreaming) {
                lines.append("已提交过视频模式，可尝试测温快照")
            }
        }

        if info.hostStatus != 0 || info.usbStatus != 0 {
            var registry = TB4117CheckUSBRegistry()
            if registry.status != 0 {
                lines.append(String(format: "USB 设备查询失败 · 0x%08X", registry.status))
            } else if registry.found == 1 {
                let configuration = registry.configuration == UInt32.max ? "未公开" : String(registry.configuration)
                lines.append("系统 USB 注册表看到了 TB-4117 · 配置 \(configuration)")
                if registry.interfaceQueryStatus == 0 {
                    let videoInterface = registry.videoInterface == 1 ? "接口 1 可见" : "未能确认接口 1"
                    lines.append("App 可见 USB 接口 \(registry.interfaces) 个 · \(videoInterface)")
                    let client = withUnsafeBytes(of: &registry.videoInterfaceClient) {
                        String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self)
                    }
                    if !client.isEmpty {
                        lines.append("接口 1 已发布的子服务类型 \(client)")
                    }
                } else {
                    lines.append(String(format: "USB 接口查询失败 · 0x%08X", registry.interfaceQueryStatus))
                }
            } else {
                lines.append("App 可访问的 USB 注册表未列出 TB-4117")
            }
        }
        return lines.joined(separator: "\n")
    }
}
