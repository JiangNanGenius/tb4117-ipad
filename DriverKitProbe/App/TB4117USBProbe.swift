import ImageIO
import SwiftUI
import UIKit
import UniformTypeIdentifiers

@main
struct TB4117USBProbeApp: App {
    var body: some Scene {
        WindowGroup { USBPreviewView() }
    }
}

private struct USBPreviewView: View {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    @State private var requested = false
    @State private var frame: CGImage?
    @State private var liveJPEG: Data?
    @State private var snapshot: ThermalSnapshot?
    @State private var snapshotImage: CGImage?
    @State private var snapshotMode = false
    @State private var spot: Float?
    @State private var capturing = false
    @State private var captureMessage = ""
    @State private var zoom = 1
    @State private var sessionID = UUID()
    @State private var exportFile: ThermalExport?
    @State private var exporting = false
    @State private var message = "连接模组后开始预览"
    @State private var report = ""

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if snapshotMode {
                        Text(message).foregroundStyle(.secondary)
                    } else {
                        ZStack {
                            Color.black
                            if let frame {
                                Image(decorative: frame, scale: 1, orientation: .up)
                                    .resizable()
                                    .interpolation(.none)
                                    .scaledToFit()
                                    .scaleEffect(CGFloat(zoom))
                                    .accessibilityLabel("实时热像")
                            } else {
                                Text(message)
                                    .multilineTextAlignment(.center)
                                    .foregroundStyle(.white)
                                    .padding()
                            }
                        }
                        .aspectRatio(1, contentMode: .fit)
                        .clipShape(.rect(cornerRadius: 12))
                    }

                    HStack {
                        Button(requested ? "停止预览" : "开始预览",
                               systemImage: requested ? "stop.fill" : "play.fill") {
                            if requested {
                                stopPreview()
                            } else {
                                sessionID = UUID()
                                liveJPEG = nil
                                snapshotMode = false
                                snapshot = nil
                                snapshotImage = nil
                                captureMessage = ""
                                requested = true
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        Button("复制诊断", systemImage: "doc.on.doc") {
                            UIPasteboard.general.string = report.isEmpty ? USBPreview.installationReport() : report
                        }
                        .buttonStyle(.bordered)
                    }

                    if frame != nil {
                        Picker("预览缩放", selection: $zoom) {
                            ForEach([1, 2, 4], id: \.self) { Text("\($0)×").tag($0) }
                        }
                        .pickerStyle(.segmented)
                    }

                    if frame != nil || snapshotMode {
                        HStack {
                            if let liveJPEG {
                                Button("保存预览帧", systemImage: "square.and.arrow.down") {
                                    save(liveJPEG, type: .jpeg, title: "TB4117-Preview")
                                }
                            }
                            Button(snapshotMode ? "刷新测温快照" : "获取测温快照",
                                   systemImage: "thermometer.medium") {
                                captureSnapshot()
                            }
                            .disabled(capturing)
                        }
                        .buttonStyle(.bordered)

                        ThermalControls(enabled: (requested || snapshotMode) && !capturing)
                            .id(sessionID)
                    }
                    if capturing {
                        ProgressView("正在从模组读取温度矩阵…")
                    }
                    if !captureMessage.isEmpty {
                        Text(captureMessage).font(.footnote).foregroundStyle(.secondary)
                    }
                    if let snapshot, let snapshotImage {
                        ThermalSnapshotView(snapshot: snapshot, image: snapshotImage, spot: $spot) {
                            save(snapshot.jpeg, type: .jpeg, title: "TB4117-Thermal")
                        } saveCSV: {
                            save(snapshot.csv(), type: .commaSeparatedText, title: "TB4117-Temperatures")
                        }
                    }

                    if frame == nil && !snapshotMode {
                        Button("打开驱动设置", systemImage: "gearshape") {
                            if let settings = URL(string: UIApplication.openSettingsURLString) {
                                openURL(settings)
                            }
                        }
                        Text("在 App 的系统设置里打开「驱动程序」，启用 TB4117 后重新插入模组。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    if !report.isEmpty {
                        Text(report)
                            .font(.system(.footnote, design: .monospaced))
                            .textSelection(.enabled)
                    }
                }
                .frame(maxWidth: 540)
                .padding()
                .frame(maxWidth: .infinity)
            }
            .navigationTitle("TB‑4117 热像")
        }
        .task(id: requested) {
            guard requested else { return }
            frame = nil
            report = ""
            message = "正在连接 USB 视频驱动…"
            for await update in USBPreview.updates() {
                guard !Task.isCancelled else { return }
                if let thermal = update.snapshot, let image = update.image {
                    snapshot = thermal
                    snapshotImage = image
                    spot = nil
                } else if let image = update.image {
                    frame = image
                    liveJPEG = update.jpeg
                }
                if let diagnostic = update.report { report = diagnostic }
                if let state = update.message { message = state }
                if update.finished {
                    snapshotMode = update.snapshotMode
                    frame = nil
                    liveJPEG = nil
                    requested = false
                }
            }
        }
        .fileExporter(isPresented: $exporting, document: exportFile,
                      contentType: exportFile?.type ?? .jpeg,
                      defaultFilename: exportFile?.title ?? "TB4117") { result in
            if case .failure(let error) = result {
                captureMessage = "无法导出文件 · \(error.localizedDescription)"
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background && requested { stopPreview() }
        }
    }

    private func save(_ data: Data, type: UTType, title: String) {
        exportFile = ThermalExport(data: data, type: type, title: title)
        exporting = true
    }

    private func captureSnapshot() {
        capturing = true
        captureMessage = ""
        let session = sessionID
        Task {
            let (newSnapshot, status) = await Task.detached(priority: .userInitiated) {
                var connection: UInt32 = 0
                let driver = TB4117Connect(&connection)
                defer { TB4117Close(connection) }
                guard driver.hostStatus == 0 else {
                    return (nil, driver.hostStatus) as (ThermalSnapshot?, UInt32)
                }
                return USBPreview.readSnapshot(connection)
            }.value
            capturing = false
            guard session == sessionID else { return }
            if let newSnapshot, let image = USBPreview.decodeJPEG(newSnapshot.jpeg) {
                snapshot = newSnapshot
                snapshotImage = image
                spot = nil
            } else {
                captureMessage = status == 0 ? "模组返回的测温数据无法解析" :
                    String(format: "读取测温快照失败 · 0x%08X", status)
            }
        }
    }

    private func stopPreview() {
        frame = nil
        message = "预览已停止"
        requested = false
    }
}

private enum USBPreview {
    struct Update: Sendable {
        var image: CGImage?
        var jpeg: Data?
        var report: String?
        var message: String?
        var snapshot: ThermalSnapshot?
        var snapshotMode = false
        var finished = false
    }

    static func updates() -> AsyncStream<Update> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let worker = Task.detached(priority: .userInitiated) {
                await readVideo(continuation)
            }
            continuation.onTermination = { _ in worker.cancel() }
        }
    }

    private struct VideoAttempt {
        let report: String
        let message: String
        let frames: Int
        let payloads: Int
    }

    private static func readVideo(_ updates: AsyncStream<Update>.Continuation) async {
        defer { updates.finish() }
        var connection: UInt32 = 0
        var driver = TB4117Connect(&connection)
        defer { TB4117Close(connection) }
        for _ in 0..<8 {
            guard driver.hostStage == UInt32(TB4117HostMatch) else { break }
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            driver = TB4117Connect(&connection)
        }
        guard driver.hostStage == UInt32(TB4117HostComplete) else {
            updates.yield(Update(report: describe(driver), message: "无法连接 USB 驱动", finished: true))
            return
        }

        var nextProfile: UInt32 = 0
        var committed = false
        var previousAttempts: [String] = []
        var report = installationReport()
        var failure = "无法打开 USB 视频流"
        while nextProfile < UInt32(TB4117VideoProfileCount), !Task.isCancelled {
            var info = TB4117NegotiateVideo(connection, nextProfile)
            for _ in 0..<3 {
                guard info.usbStatus == 0xE00002D5 else { break } // kIOReturnBusy
                try? await Task.sleep(for: .milliseconds(200))
                guard !Task.isCancelled else { return }
                info = TB4117NegotiateVideo(connection, nextProfile)
            }
            committed = committed || info.committed != 0
            let connectionReport = ([describe(info)] + previousAttempts).joined(separator: "\n")
            guard info.hostStage == UInt32(TB4117HostComplete),
                  info.usbStage == UInt32(TB4117StageStreaming), info.usbStatus == 0 else {
                report = connectionReport
                break
            }
            guard let attempt = await receiveFrames(connection, report: connectionReport, updates: updates) else {
                return
            }
            report = attempt.report
            failure = attempt.message
            guard attempt.frames == 0 else { break }
            let profile = Int(info.profileIndex) + 1
            previousAttempts.append("已试档位 \(profile) · USB 载荷 \(attempt.payloads) 个 · \(attempt.message)")
            nextProfile = max(nextProfile, info.profileIndex) + 1
        }
        guard !Task.isCancelled else { return }

        if committed {
            updates.yield(Update(report: report, message: "正在尝试读取测温快照…"))
            let (snapshot, status) = readSnapshot(connection)
            guard !Task.isCancelled else { return }
            if let snapshot, let image = decodeJPEG(snapshot.jpeg) {
                report += "\n测温快照 \(snapshot.width)×\(snapshot.height)"
                updates.yield(Update(image: image, report: report,
                                     message: "实时流暂不可用，已显示测温快照。",
                                     snapshot: snapshot, snapshotMode: true, finished: true))
            } else {
                report += "\n测温快照 \(status == 0 ? "数据无法解析" : String(format: "0x%08X", status))"
                updates.yield(Update(report: report, message: failure, snapshotMode: true, finished: true))
            }
        } else {
            updates.yield(Update(report: report, message: failure, finished: true))
        }
    }

    static func readSnapshot(_ connection: UInt32) -> (ThermalSnapshot?, UInt32) {
        var data = Data(count: Int(TB4117ThermalCapacity))
        let result = data.withUnsafeMutableBytes {
            TB4117ReadThermal(connection, $0.baseAddress, $0.count)
        }
        guard result.status == 0, result.length > 0 else { return (nil, result.status) }
        return (ThermalSnapshot(payload: Data(data.prefix(Int(result.length)))), result.status)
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
            if Task.isCancelled { return nil }
            if result.status != 0 && result.retry == 0 {
                let error = String(format: "0x%08X", result.status)
                return VideoAttempt(report: report + "\n读取错误 \(error)",
                                    message: "USB 视频读取失败 \(error)", frames: frames, payloads: payloads)
            }

            var image: CGImage?
            var imageJPEG: Data?
            if result.length != 0 {
                payloads += 1
                lastReadSize = Int(result.length)
                if firstPayload.isEmpty {
                    firstPayload = buffer.prefix(min(lastReadSize, 16)).map {
                        String(format: "%02X", $0)
                    }.joined(separator: " ")
                }
                let jpeg = buffer.withUnsafeBytes {
                    assembler.consume(UnsafeRawBufferPointer(rebasing: $0[..<lastReadSize]))
                }
                if let jpeg {
                    image = decodeJPEG(jpeg)
                    if let image {
                        imageJPEG = jpeg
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
            if refreshReport {
                let interval = elapsed.components
                let seconds = Double(interval.seconds) + Double(interval.attoseconds) / 1e18
                let fps = seconds >= 0.9 ? String(format: "%.1f fps", Double(frames - lastReportFrames) / seconds) : "测量中"
                report = connectionReport + """

                JPEG 解码 \(frames) 帧 · \(fps)
                USB 载荷 \(payloads) 个 · 最近 \(lastReadSize) 字节
                无效头 \(assembler.invalidHeaders) · 设备 ERR \(assembler.deviceErrorFlags)
                丢弃残帧 \(assembler.discardedFrames) · 解码失败 \(decodeFailures)
                最近读取状态 \(String(format: "0x%08X", result.status))
                首个载荷头 \(firstPayload.isEmpty ? "—" : firstPayload)
                """
                if !lastDimensions.isEmpty {
                    report += "\nJPEG 尺寸 \(lastDimensions)"
                }
                lastStats = now
                lastReportFrames = frames
            }

            if lastFrame.duration(to: now) >= .seconds(frames == 0 ? 4 : 6) {
                let state = payloads == 0 ? "未收到 USB 视频载荷" : "未收到可解码的 JPEG 帧"
                return VideoAttempt(report: report, message: state, frames: frames, payloads: payloads)
            }
            if let image {
                // Include the report so the newest frame can replace any queued update.
                updates.yield(Update(image: image, jpeg: imageJPEG, report: report))
            } else if refreshReport {
                updates.yield(Update(report: report))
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

    private static func describe(_ info: TB4117StreamInfo) -> String {
        let hostStages = ["未找到已注册的驱动服务", "打开 UserClient", "读取驱动状态", "已打开驱动服务"]
        let usbStages = ["未知", "打开 USB 接口", "查找视频端点", "设置 UVC PROBE",
                         "读取 UVC PROBE", "提交 UVC COMMIT", "分配接收缓冲区",
                         "视频端点已就绪", "从 USB 设备查找视频接口", "打开整个 USB 设备",
                         "读取 USB 配置描述符", "选择视频 USB 配置", "没有更多匹配的视频档位",
                         "选择视频接口备用设置"]
        var lines = [installationReport(), "USB 2BDF:0101 · 视频接口 1"]

        if info.hostStage != UInt32(TB4117HostComplete) {
            let stage = Int(info.hostStage)
            lines.append(hostStages.indices.contains(stage) ? hostStages[stage] : "宿主状态未知")
            lines.append(String(format: "IOKit 0x%08X", info.hostStatus))
        } else {
            let stage = Int(info.usbStage)
            lines.append("USB 设备驱动 · \(usbStages.indices.contains(stage) ? usbStages[stage] : "状态未知")")
            let status = String(format: "0x%08X", info.usbStatus)
            let statusName = info.usbStatus == 0xE00002CD ? "（未打开）" : ""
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
            if info.committed != 0 && info.usbStage != UInt32(TB4117StageStreaming) {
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
                    lines.append("可读取 USB 接口 \(registry.interfaces) 个 · 接口 1 \(registry.videoInterface == 1 ? "可见" : "未列出")")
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
