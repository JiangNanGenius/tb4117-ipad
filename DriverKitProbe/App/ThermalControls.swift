import Observation
import SwiftUI

fileprivate enum CameraField: UInt32, CaseIterable, Sendable {
    case brightness, contrast, palette, flip, overlayMax, overlayMin, overlayAverage, overlayStream, overlayCenter
    case manualCorrection, backgroundCorrection, streamCoding
    case thermometryEnabled, overlayBackground, overlayAlarmColor, emissivity, temperatureRange, measurementMode

    static let imageValues: [Self] = [.brightness, .contrast, .palette]
    static let overlays: [Self] = [.overlayStream, .overlayCenter, .overlayMax, .overlayMin, .overlayAverage,
                                   .overlayBackground, .overlayAlarmColor]
    static let thermometry: [Self] = [.thermometryEnabled, .emissivity, .temperatureRange] + overlays

    var needsSettingsBlock: Bool { self == .flip || self == .measurementMode || Self.thermometry.contains(self) }
    var minimumDriver: UInt32 {
        if self == .measurementMode { return UInt32(TB4117MeasurementProtocolMinimum) }
        return UInt32(rawValue >= Self.thermometryEnabled.rawValue ? TB4117SettingsProtocolMinimum : TB4117ControlsProtocolMinimum)
    }

    var title: String {
        switch self {
        case .brightness: "亮度"
        case .contrast: "对比度"
        case .palette: "调色板"
        case .flip: "翻转"
        case .overlayMax: "画面显示最高温"
        case .overlayMin: "画面显示最低温"
        case .overlayAverage: "画面显示平均温"
        case .overlayStream: "模组测温叠字"
        case .overlayCenter: "画面显示中心温度"
        case .manualCorrection: "手动校正"
        case .backgroundCorrection: "背景校正"
        case .streamCoding: "模组码流编码编号"
        case .thermometryEnabled: "启用模组测温"
        case .overlayBackground: "测温叠字背景"
        case .overlayAlarmColor: "温度报警颜色"
        case .emissivity: "发射率"
        case .temperatureRange: "测温范围编号"
        case .measurementMode: "模组测温模式"
        }
    }

    var selector: UInt32 {
        switch self {
        case .brightness: UInt32(TB4117Brightness)
        case .contrast: UInt32(TB4117Contrast)
        case .palette: UInt32(TB4117Palette)
        case .flip: UInt32(TB4117Flip)
        case .overlayMax: UInt32(TB4117OverlayMax)
        case .overlayMin: UInt32(TB4117OverlayMin)
        case .overlayAverage: UInt32(TB4117OverlayAverage)
        case .overlayStream: UInt32(TB4117OverlayStream)
        case .overlayCenter: UInt32(TB4117OverlayCenter)
        case .manualCorrection: UInt32(TB4117CalibrateManually)
        case .backgroundCorrection: UInt32(TB4117CalibrateBackground)
        case .streamCoding: UInt32(TB4117StreamCoding)
        case .thermometryEnabled: UInt32(TB4117ThermometryEnabled)
        case .overlayBackground: UInt32(TB4117OverlayBackground)
        case .overlayAlarmColor: UInt32(TB4117OverlayAlarmColor)
        case .emissivity: UInt32(TB4117Emissivity)
        case .temperatureRange: UInt32(TB4117TemperatureRange)
        case .measurementMode: UInt32(TB4117MeasurementMode)
        }
    }
}

private struct PaletteOption: Identifiable {
    let id: UInt32
    let title: String
    let colors: [UInt32]

    init(_ id: UInt32, _ title: String, _ colors: [UInt32]) {
        self.id = id
        self.title = title
        self.colors = colors
    }

    static let all: [Self] = [
        .init(1, "白热", [0x151525, 0x797785, 0xF5F2F1]),
        .init(2, "黑热", [0xF5F2F1, 0x797785, 0x151525]),
        .init(10, "融合 1", [0x201543, 0x993E8E, 0xEC6B51, 0xFFF0A6]),
        .init(11, "彩虹", [0x611AB3, 0x0E9ED8, 0x56C74B, 0xF2D75C, 0xF14948]),
        .init(12, "融合 2", [0x122C61, 0x5040BC, 0xF44B6A, 0xFFF0B6]),
        .init(13, "铁红 1", [0x1F0C31, 0xA32153, 0xF3763F, 0xFFDD8A]),
        .init(14, "铁红 2", [0x241541, 0xB4395A, 0xFFA452, 0xFFF1CF]),
        .init(15, "深褐色", [0x251D2C, 0x794E41, 0xC19162, 0xFFE0A8]),
        .init(16, "彩色 1", [0x252468, 0x148AB1, 0x63CF9C, 0xFCEA73]),
        .init(17, "彩色 2", [0x292742, 0x5D67B0, 0x79D8BB, 0xFFF0D0]),
        .init(18, "冰火", [0x264EF0, 0x5FD7EF, 0xEFE7E5, 0xF9563A]),
        .init(19, "雨", [0x31313E, 0x858391, 0xCECADD]),
        .init(20, "红热", [0x201923, 0x77343E, 0xF85D59]),
        .init(21, "绿热", [0x151D22, 0x33654A, 0xAEF494]),
        .init(22, "深蓝", [0x151739, 0x314F94, 0x90D3F0]),
    ]
}

fileprivate enum ModuleMaintenance: String, Identifiable, Sendable {
    case info = "读取设备信息"
    case clock = "读取模组时间"
    case sync = "同步 iPad 时间"
    case reboot = "重启模组"
    case restore = "恢复模组默认设置"

    var id: Self { self }
    var selector: UInt32 {
        switch self {
        case .info: UInt32(TB4117MaintenanceReadInfo)
        case .clock: UInt32(TB4117MaintenanceReadClock)
        case .sync: UInt32(TB4117MaintenanceWriteClock)
        case .reboot: UInt32(TB4117MaintenanceReboot)
        case .restore: UInt32(TB4117MaintenanceRestoreDefaults)
        }
    }
}

fileprivate struct ModuleInfo: Sendable {
    struct Item: Identifiable, Sendable {
        let title: String
        let value: String
        var id: String { title }
    }

    let entries: [Item]

    init?(_ reply: Data) {
        guard reply.count == 484 else { return nil }
        let bytes = [UInt8](reply)
        let fields = [("固件版本", 0, 64), ("编码版本", 64, 64), ("硬件版本", 128, 64),
                      ("设备类型", 192, 64), ("序列号", 260, 64), ("硬件子版本", 324, 64),
                      ("模组 ID", 388, 32), ("设备 ID", 420, 64)]
        let strings = fields.compactMap { title, start, length -> Item? in
            let value = bytes[start..<(start + length)].prefix { $0 != 0 }
            guard let text = String(bytes: value, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !text.isEmpty, !text.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
            return Item(title: title, value: text)
        }
        guard !strings.isEmpty else { return nil }
        let protocolVersion = bytes[256..<260].enumerated().reduce(UInt32(0)) { $0 | (UInt32($1.element) << ($1.offset * 8)) }
        entries = strings + [Item(title: "模组协议版本", value: protocolVersion.formatted())]
    }
}

@MainActor
@Observable
final class ThermalControlModel {
    private static let thermalPaletteKey = "tb4117.selectedModulePalette"
    private static let restorePaletteKey = "tb4117.restoreModulePalette"

    struct Notice {
        let text: String
        let isError: Bool
    }

    fileprivate private(set) var values: [CameraField: TB4117ControlResult] = [:]
    fileprivate private(set) var sentValues: [CameraField: Int32] = [:]
    private(set) var operation: String?
    private(set) var notice: Notice?
    private(set) var loadedSettings = false
    private(set) var changingPaletteAutomatically = false
    private(set) var flipValue: Int?
    private(set) var geometryUnconfirmed = false
    private(set) var channel: TB4117ChannelDiagnostics?
    fileprivate private(set) var moduleInfo: ModuleInfo?
    fileprivate private(set) var moduleClock: Date?
    private var channelAttempts: [String] = []
    private var lastWriteReport: String?
    private var maintenanceReport: String?
    private var restartFrom: UUID?
    private var fusionPalette = FusionModulePalette(restore: ThermalControlModel.savedPalette(ThermalControlModel.restorePaletteKey))
    private var paletteContext: FusionModulePalette.Context?
    private var paletteRequestsSuspended = false
    private var automaticPaletteFailure: String?
    @ObservationIgnored private var generation = UUID()

    var offersWriteOnlyControls: Bool { Self.offersWriteOnlyControls(channel) }

    var automaticPaletteStatus: String {
        if let automaticPaletteFailure { return automaticPaletteFailure }
        if changingPaletteAutomatically { return "正在切换模组调色板…" }
        if let accepted = fusionPalette.accepted, accepted.preview == paletteContext?.preview,
           accepted.palette == FusionModulePalette.whiteHot {
            return accepted.readBack ? "模组已读回白热" : "已发送白热命令"
        }
        return "进入融合时自动切换模组白热。"
    }

    var canRetryAutomaticPalette: Bool {
        paletteContext?.view == .fusion && automaticPaletteFailure != nil && operation == nil && !paletteRequestsSuspended
    }

    func followCameraPalette(_ context: FusionModulePalette.Context?, suspended: Bool) {
        if paletteContext != context { automaticPaletteFailure = nil }
        paletteContext = context
        paletteRequestsSuspended = suspended
        reconcileCameraPalette()
    }

    func retryAutomaticPalette() {
        guard canRetryAutomaticPalette else { return }
        automaticPaletteFailure = nil
        reconcileCameraPalette(retryProbe: true)
    }

    func inputPalette(for preview: UUID?, arrival: ContinuousClock.Instant) -> ThermalInputPalette? {
        fusionPalette.input(for: preview, arrival: arrival)
    }

    private static func savedPalette(_ key: String) -> Int32? {
        FusionModulePalette.known(Int32(exactly: UserDefaults.standard.integer(forKey: key)))
    }

    private func persistPaletteRestoration() {
        if let restore = fusionPalette.restore {
            UserDefaults.standard.set(Int(restore), forKey: Self.restorePaletteKey)
        } else {
            UserDefaults.standard.removeObject(forKey: Self.restorePaletteKey)
        }
    }

    private func reconcileCameraPalette(retryProbe: Bool = false) {
        guard operation == nil, !paletteRequestsSuspended, automaticPaletteFailure == nil, let context = paletteContext else { return }
        let read = values[.palette]
        let current = read.flatMap { $0.status == 0 && $0.stage == UInt32(TB4117ControlComplete) ?
            FusionModulePalette.known($0.value) : nil }
        let preferred = Self.savedPalette(Self.thermalPaletteKey)
        guard let command = fusionPalette.command(for: context, current: current, preferred: preferred) else { return }
        if let read, read.status == 0, read.writable != 0, read.transport != 0 {
            write(.palette, value: command.palette, automatic: command)
        } else {
            prepareCameraPalette(context, retry: retryProbe)
        }
    }

    private func prepareCameraPalette(_ context: FusionModulePalette.Context, retry: Bool) {
        changingPaletteAutomatically = true
        perform("正在识别模组调色板…") {
            var connection: UInt32 = 0
            let driver = TB4117Connect(&connection)
            defer { TB4117Close(connection) }
            guard driver.hostStatus == 0 else {
                return (Self.channelError(driver.hostStatus), Self.connectionError(driver.hostStatus), [String]())
            }
            let route = await Self.probeChannel(connection, retry: retry)
            let palette = route.status == 0 || Self.offersWriteOnlyControls(route)
                ? await Self.request(connection, field: .palette) : Self.connectionError(route.status)
            return (route, palette, Self.controlAttempts(connection))
        } complete: { route, palette, attempts in
            self.changingPaletteAutomatically = false
            self.channel = route
            self.channelAttempts = attempts
            self.store(.palette, palette)
            if self.paletteContext == context, palette.status != 0 || palette.writable == 0 || palette.transport == 0 {
                self.automaticPaletteFailure = palette.status == 0 ? "这台模组未提供可写的调色板。" : Self.describe(.palette, palette)
            }
        }
    }

    private nonisolated static func offersWriteOnlyControls(_ channel: TB4117ChannelDiagnostics?) -> Bool {
        (channel?.flags ?? 0) & UInt32(TB4117ChannelLegacyWriteCandidate) != 0
    }

    var grayPolarity: Float {
        guard let palette = values[.palette], palette.status == 0,
              palette.writable != UInt32(TB4117WriteOnly), palette.stage != UInt32(TB4117ControlSent) else { return 0 }
        return palette.value == FusionModulePalette.whiteHot ? 1 : (palette.value == FusionModulePalette.blackHot ? -1 : 0)
    }

    var report: String {
        guard let channel else { return maintenanceReport ?? "模组控制 · 等待初始化" }
        if channel.stage == UInt32(TB4117SnapshotLegacy) {
            return "模组控制 · 请拔插 TB‑4117 以加载新版驱动"
        }
        var lines: [String] = []
        if channel.flags != 0 {
            let declared = channel.flags & UInt32(TB4117ChannelDeclaredUnit) != 0 ? "描述符已列出" : "描述符未列出"
            let route = channel.flags & UInt32(TB4117ChannelInterfaceTransport) != 0 ? "控制接口" : "设备端点"
            let attempted = channel.flags & UInt32(TB4117ChannelTriedInterface) != 0 ? " · 已尝试控制接口" : ""
            let stage = channel.stage == UInt32(TB4117SnapshotCheckVersion) ? "GET_CUR" : "GET_LEN"
            let strategy = offersWriteOnlyControls ? "Uvc10 兼容控制" : (channel.status == 0 ? "Uvc20" : "待识别")
            lines.append(String(format: "模组控制 %@ · %@ · %@%@ · wIndex 0x%04X · %@ sel4 · 请求 %u 回包 %u 声明 %u · 版本 0x%08X · 首次 0x%08X 最终 0x%08X",
                                strategy, declared, route, attempted, channel.index, stage, channel.requested, channel.received,
                                channel.length, channel.version, channel.firstStatus, channel.status))
            if channel.flags & UInt32(TB4117ChannelWireDetails) != 0 {
                var phases: [String] = []
                if channel.flags & UInt32(TB4117ChannelTriedBeforeCommit) != 0 { phases.append("COMMIT 前") }
                if channel.flags & UInt32(TB4117ChannelTriedAfterCommit) != 0 { phases.append("COMMIT 后") }
                if channel.flags & UInt32(TB4117ChannelTriedWhileStreaming) != 0 { phases.append("出帧后") }
                let versionRead = channel.versionRequested == 0 ? "GET_CUR 未发送" :
                    String(format: "GET_CUR %u/%u 字节 · USB 0x%08X", channel.versionReceived, channel.versionRequested, channel.versionStatus)
                lines.append(String(format: "握手时机 %@ · VC 打开 0x%08X · GET_LEN USB 0x%08X · %@",
                                    phases.joined(separator: "、"), channel.interfaceStatus, channel.lengthStatus, versionRead))
            }
            if channel.flags & UInt32(TB4117ChannelVerifiedVideoReply) != 0 { lines.append("视频 PROBE 回包已验证") }
            lines.append(contentsOf: channelAttempts)
        } else {
            lines.append(String(format: "模组控制 · 0x%08X", channel.status))
        }
        lines.append(contentsOf: CameraField.allCases.compactMap { field in
            values[field].map { Self.describe(field, $0) }
        })
        if let lastWriteReport { lines.append(lastWriteReport) }
        if let automaticPaletteFailure { lines.append("自动切换调色板 · \(automaticPaletteFailure)") }
        if let maintenanceReport { lines.append(maintenanceReport) }
        return lines.joined(separator: "\n")
    }

    func reset() {
        generation = UUID()
        values = [:]
        sentValues = [:]
        operation = nil
        loadedSettings = false
        changingPaletteAutomatically = false
        paletteContext = nil
        automaticPaletteFailure = nil
        if restartFrom == nil { notice = nil; maintenanceReport = nil }
        flipValue = nil
        geometryUnconfirmed = false
        channel = nil
        channelAttempts = []
        lastWriteReport = nil
        moduleInfo = nil
        moduleClock = nil
    }

    func observePreview(_ preview: UUID?) {
        guard let previous = restartFrom, let preview, preview != previous else { return }
        restartFrom = nil
        maintenanceReport = "模组已重新出图，可重新读取设置。"
        notice = Notice(text: maintenanceReport ?? "", isError: false)
    }

    func load() {
        perform("正在读取模组设置…") {
            var connection: UInt32 = 0
            let driver = TB4117Connect(&connection)
            defer { TB4117Close(connection) }
            let probe = driver.hostStatus == 0 ? await Self.probeChannel(connection) :
                Self.channelError(driver.hostStatus)
            var readings: [(CameraField, TB4117ControlResult)] = []
            if probe.status == 0 || Self.offersWriteOnlyControls(probe) {
                for field in CameraField.allCases {
                    let result = driver.protocolVersion < field.minimumDriver
                        ? Self.driverUpdateError() : await Self.request(connection, field: field)
                    readings.append((field, result))
                }
            }
            let attempts = probe.flags & UInt32(TB4117ChannelWireDetails) != 0 ? Self.controlAttempts(connection) : []
            return (probe, readings, attempts)
        } complete: { probe, readings, attempts in
            self.loadedSettings = true
            self.channel = probe
            self.channelAttempts = attempts
            self.values.removeAll()
            for (field, result) in readings { self.store(field, result) }
        }
    }

    fileprivate func readLegacyGroup(_ field: CameraField) {
        let thermometry = field == .thermometryEnabled
        readLegacy([field], refreshing: thermometry ? CameraField.thermometry : [field],
                   title: thermometry ? "模组测温设置" : field.title)
    }

    fileprivate func readLegacyImage() {
        readLegacy(CameraField.imageValues, refreshing: CameraField.imageValues, title: "模组亮度、对比度和伪彩")
    }

    private func readLegacy(_ queries: [CameraField], refreshing fields: [CameraField], title: String) {
        guard offersWriteOnlyControls else { return }
        perform("正在读取\(title)…") {
            () async -> ([(CameraField, TB4117ControlResult)], [(CameraField, TB4117ControlResult)], [String]) in
            var connection: UInt32 = 0
            let driver = TB4117Connect(&connection)
            defer { TB4117Close(connection) }
            guard driver.hostStatus == 0 else { return (queries.map { ($0, Self.connectionError(driver.hostStatus)) }, [], []) }
            guard driver.protocolVersion >= UInt32(TB4117SettingsProtocolMinimum) else {
                return (queries.map { ($0, Self.driverUpdateError()) }, [], [])
            }
            var checked: [(CameraField, TB4117ControlResult)] = []
            for field in queries {
                guard driver.protocolVersion >= field.minimumDriver else {
                    checked.append((field, Self.driverUpdateError()))
                    continue
                }
                let read = await Self.request(connection, field: field, value: -1, transport: UInt32(TB4117ControlThermalLegacy))
                checked.append((field, read))
                if read.status == 0xE00002D6 || read.status == 0xE00002C0 { break }
            }
            var readings: [(CameraField, TB4117ControlResult)] = []
            for field in fields {
                let result = driver.protocolVersion < field.minimumDriver
                    ? Self.driverUpdateError() : await Self.request(connection, field: field)
                readings.append((field, result))
            }
            return (checked, readings, Self.controlAttempts(connection))
        } complete: { checked, readings, attempts in
            if !attempts.isEmpty { self.channelAttempts = attempts }
            for (field, result) in readings { self.store(field, result) }
            let values = checked.filter { $0.1.status == 0 }
            if values.count == queries.count {
                self.notice = Notice(text: "\(title)已读回。", isError: false)
            } else if let (field, failure) = checked.first(where: { $0.1.status != 0 }) {
                let progress = values.isEmpty ? "" : "已读回 \(values.count)/\(queries.count) 项 · "
                self.notice = Notice(text: progress + Self.describe(field, failure), isError: values.isEmpty)
            }
        }
    }

    fileprivate func maintain(_ action: ModuleMaintenance, preview: UUID?) {
        let recentClock = moduleClock
        let now = Date.now
        perform("\(action.rawValue)…") { () async -> (TB4117SnapshotResult, Data, [String]) in
            var connection: UInt32 = 0
            let driver = TB4117Connect(&connection)
            defer { TB4117Close(connection) }
            guard driver.hostStatus == 0 else {
                var result = TB4117SnapshotResult()
                result.status = driver.hostStatus
                return (result, Data(), [])
            }
            let value = action == .sync ? Self.clockWord(now) : 0
            var outcome = Self.maintenance(connection, action, value)
            if outcome.0.status == 0, action == .sync, recentClock != nil {
                let verified = Self.maintenance(connection, .clock, 0)
                if verified.0.status == 0 { outcome.1 = verified.1 }
            }
            return (outcome.0, outcome.1, Self.controlAttempts(connection))
        } complete: { result, bytes, attempts in
            if !attempts.isEmpty { self.channelAttempts = attempts }
            let restarting = action == .reboot || action == .restore
            let awaitingDevice = restarting && (result.status == 0 ||
                (result.stage == UInt32(TB4117SnapshotSendRequest) && result.status == 0xE00002C0))
            var text = "\(action.rawValue) · \(String(format: "USB 0x%08X", result.status))"
            var error = result.status != 0 && !awaitingDevice
            if awaitingDevice {
                self.restartFrom = preview
                self.geometryUnconfirmed = true
                self.moduleClock = nil
                self.values = [:]
                self.sentValues = [:]
                text = "\(action.rawValue)请求已发起，等待模组重新出图。"
            } else if result.status == 0 {
                switch action {
                case .info:
                    self.moduleInfo = ModuleInfo(bytes)
                    error = self.moduleInfo == nil
                    text = error ? "模组返回的设备信息无法解析。" : "设备信息已读回。"
                case .clock:
                    self.moduleClock = Self.date(bytes)
                    error = self.moduleClock == nil
                    text = error ? "模组返回的时间无法解析。" : "模组时间已读回。"
                case .sync:
                    self.moduleClock = Self.date(bytes)
                    if let clock = self.moduleClock, abs(clock.timeIntervalSince(now)) <= 5 {
                        text = "时间已同步并读回。"
                    } else {
                        text = self.moduleClock == nil ? "同步时间命令已发送。" : "模组回传的时间与 iPad 不一致。"
                        error = self.moduleClock != nil
                    }
                case .reboot, .restore: break
                }
            }
            self.maintenanceReport = text
            self.notice = Notice(text: text, isError: error)
        }
    }

    private nonisolated static func maintenance(_ connection: UInt32, _ action: ModuleMaintenance,
                                                _ value: UInt64) -> (TB4117SnapshotResult, Data) {
        var bytes = Data(count: Int(TB4117PayloadCapacity))
        let result = bytes.withUnsafeMutableBytes {
            TB4117DeviceMaintenance(connection, action.selector, value, $0.baseAddress, $0.count)
        }
        return (result, Data(bytes.prefix(Int(result.length))))
    }

    private nonisolated static func clockWord(_ date: Date) -> UInt64 {
        let parts = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let fields = [parts.year, parts.month, parts.day, parts.hour, parts.minute, parts.second]
        let shifts = [0, 16, 24, 32, 40, 48]
        return zip(fields, shifts).reduce(UInt64(0)) { $0 | (UInt64($1.0 ?? 0) << $1.1) }
    }

    private static func date(_ reply: Data) -> Date? {
        guard reply.count == 10 else { return nil }
        let bytes = [UInt8](reply)
        let components = DateComponents(year: Int(bytes[0]) | Int(bytes[1]) << 8, month: Int(bytes[2]),
                                        day: Int(bytes[3]), hour: Int(bytes[4]), minute: Int(bytes[5]), second: Int(bytes[6]))
        let calendar = Calendar(identifier: .gregorian)
        guard let date = calendar.date(from: components) else { return nil }
        let decoded = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        guard decoded.year == components.year, decoded.month == components.month, decoded.day == components.day,
              decoded.hour == components.hour, decoded.minute == components.minute, decoded.second == components.second else { return nil }
        return date
    }

    fileprivate func write(_ field: CameraField, value: Int32, preview: UUID? = nil, automatic: FusionModulePalette.Command? = nil) {
        guard operation == nil, let read = values[field], read.status == 0,
              read.writable != 0, read.transport != 0 else { return }
        let transport = read.transport
        let previousGeometryUncertainty = geometryUnconfirmed
        if automatic != nil { changingPaletteAutomatically = true }
        if field == .flip { geometryUnconfirmed = true }
        perform("正在写入\(field.title)…") {
            var connection: UInt32 = 0
            let driver = TB4117Connect(&connection)
            defer { TB4117Close(connection) }
            guard driver.hostStatus == 0 else { return (Self.connectionError(driver.hostStatus), nil as [String]?) }
            let result = await Self.request(connection, field: field, value: value, transport: transport)
            let attempts = transport == UInt32(TB4117ControlThermalLegacy) ? Self.controlAttempts(connection) : nil
            return (result, attempts)
        } complete: { result, attempts in
            if let attempts { self.channelAttempts = attempts }
            let success = result.status == 0
            let sent = success && result.stage == UInt32(TB4117ControlSent)
            if success {
                self.store(field, result)
                if sent { self.sentValues[field] = value }
                else { self.sentValues.removeValue(forKey: field) }
            } else if result.stage == UInt32(TB4117ControlReadback) ||
                        (transport == UInt32(TB4117ControlThermalLegacy) && field.needsSettingsBlock) {
                if result.stage == UInt32(TB4117ControlReadback), result.writable != 0 {
                    var actual = result
                    actual.status = 0
                    actual.stage = UInt32(TB4117ControlComplete)
                    self.store(field, actual)
                } else {
                    self.values[field] = result
                }
                if field == .flip, result.stage < UInt32(TB4117ControlWrite) {
                    self.geometryUnconfirmed = previousGeometryUncertainty
                }
            } else if field == .flip, result.stage < UInt32(TB4117ControlWrite) {
                self.geometryUnconfirmed = previousGeometryUncertainty
            }
            if let automatic {
                self.changingPaletteAutomatically = false
                if success {
                    self.fusionPalette.accept(automatic, readBack: !sent, at: .now)
                    self.persistPaletteRestoration()
                } else if self.paletteContext == automatic.context {
                    self.automaticPaletteFailure = Self.describe(field, result)
                }
            } else if field == .palette, success, let preview, FusionModulePalette.known(value) != nil {
                UserDefaults.standard.set(Int(value), forKey: Self.thermalPaletteKey)
                self.fusionPalette.acceptSelection(value, preview: preview, readBack: !sent, at: .now)
                self.persistPaletteRestoration()
                self.automaticPaletteFailure = nil
            }
            let origin = automatic.map { $0.context.view == .fusion ? "融合自动切换" : "热像自动恢复" } ?? "最近操作"
            self.lastWriteReport = "\(origin) · 请求值 \(value) · \(Self.describe(field, result))"
            self.notice = Notice(text: sent ? "\(field.title)命令已发送" : success
                ? "\(field.title)已写入并读回" : Self.describe(field, result), isError: !success)
        }
    }

    private func store(_ field: CameraField, _ result: TB4117ControlResult) {
        values[field] = result
        if field == .flip, result.status == 0, result.stage == UInt32(TB4117ControlComplete),
           result.writable != UInt32(TB4117WriteOnly) {
            flipValue = Int(result.value)
            geometryUnconfirmed = false
        }
    }

    private func perform<Value: Sendable>(_ description: String,
                                          work: @escaping @Sendable () async -> Value,
                                          complete: @escaping (Value) -> Void) {
        guard operation == nil else { return }
        notice = nil
        operation = description
        let current = generation
        Task {
            let result = await Task.detached(priority: .utility, operation: work).value
            guard generation == current else { return }
            complete(result)
            operation = nil
            reconcileCameraPalette()
        }
    }

    private nonisolated static func connectionError(_ status: UInt32) -> TB4117ControlResult {
        var result = TB4117ControlResult()
        result.status = status
        result.deviceError = UInt32.max
        return result
    }

    private nonisolated static func driverUpdateError() -> TB4117ControlResult {
        var error = connectionError(0xE00002C7)
        error.stage = UInt32(TB4117ControlOldDriver)
        return error
    }

    private nonisolated static func channelError(_ status: UInt32) -> TB4117ChannelDiagnostics {
        var result = TB4117ChannelDiagnostics()
        result.status = status
        return result
    }

    private nonisolated static func probeChannel(_ connection: UInt32, retry: Bool = true) async -> TB4117ChannelDiagnostics {
        let retryFlag: UInt32 = retry ? 1 : 0
        let result = TB4117CheckThermalChannel(connection, retryFlag)
        guard result.status == 0xE00002D5 else { return result }
        try? await Task.sleep(for: .milliseconds(100))
        return TB4117CheckThermalChannel(connection, retryFlag)
    }

    private nonisolated static func controlAttempts(_ connection: UInt32) -> [String] {
        var lines: [String] = []
        for index in 0..<UInt32(TB4117AttemptCapacity) {
            let wire = TB4117ReadControlAttempt(connection, index)
            guard wire.status == 0 else { break }
            let phase = switch Int(wire.phase) {
            case TB4117AttemptBeforeCommit: "COMMIT 前"
            case TB4117AttemptAfterCommit: "COMMIT 后"
            default: "出帧后"
            }
            let input = wire.type & 0x80 != 0
            let size = min(input ? 8 : 16, Int(input ? min(wire.received, wire.requested) : wire.requested))
            let data = (0..<size).map { index in
                let word = index < 8 ? wire.bytes : wire.moreBytes
                return String(format: "%02X", UInt8(truncatingIfNeeded: word >> (index % 8 * 8)))
            }.joined(separator: " ")
            let reply = input && wire.received > 0 && wire.updated == 0 ? " · 缓冲未更新" : ""
            lines.append(String(format: "%@ · %@ · %02X/%02X %@ %u/%u · %@%@ · USB 0x%08X",
                                phase, wire.viaInterface != 0 ? "VC" : "EP0", wire.type, wire.request,
                                String(format: "0x%04X", wire.selector), wire.received, wire.requested,
                                data.isEmpty ? "—" : data, reply, wire.usbStatus))
        }
        return lines
    }

    private nonisolated static func request(_ connection: UInt32, field: CameraField,
                                            value: Int32 = 0, transport: UInt32 = 0) async -> TB4117ControlResult {
        let result = TB4117ProbeControl(connection, field.selector, value, transport)
        guard result.status == 0xE00002D5 else { return result } // No request ran while the control lock was busy.
        try? await Task.sleep(for: .milliseconds(100))
        return TB4117ProbeControl(connection, field.selector, value, transport)
    }

    private static func stage(_ result: TB4117ControlResult) -> String {
        switch Int(result.stage) {
        case TB4117ControlVersionLength: "读取协议长度"
        case TB4117ControlVersion: "读取协议版本"
        case TB4117ControlSelect: "选择命令"
        case TB4117ControlLength: "查询参数长度或能力"
        case TB4117ControlRead: "读取参数"
        case TB4117ControlLayout: "识别参数格式"
        case TB4117ControlWrite: "发送写入"
        case TB4117ControlReadback: "读回参数"
        case TB4117ControlComplete: "已读取"
        case TB4117ControlOldDriver: "请拔插模组以加载新版驱动"
        case TB4117ControlSent: "命令已发送"
        case TB4117ControlWriteOnlyAvailable: "可尝试发送"
        case TB4117ControlLegacyInitialize: "初始化兼容控制"
        default: "连接或等待模组"
        }
    }

    fileprivate static func describe(_ field: CameraField, _ result: TB4117ControlResult) -> String {
        let transport = switch Int(result.transport) {
        case TB4117ControlUVC: "UVC"
        case TB4117ControlThermalXU: "Uvc20"
        case TB4117ControlThermalLegacy: "Uvc10"
        default: "USB"
        }
        let phase = stage(result)
        let code = String(format: "0x%08X", result.status)
        let sample = result.sample == 0 ? "" : String(format: " · 回包 0x%08X", result.sample)
        let error = result.deviceError == UInt32.max ? "" : String(format: " · 模组 0x%02X", result.deviceError)
        let hasValue = result.status == 0 && field != .manualCorrection && field != .backgroundCorrection &&
            result.writable != UInt32(TB4117WriteOnly)
        let value = hasValue ? " · 值 \(result.value) · \(result.writable == 0 ? "只读" : "可写")" : ""
        return "\(field.title) · \(transport) · \(phase) · \(code)\(value) · 详情 \(result.detail)\(sample)\(error)"
    }

    fileprivate func statusLabel(_ field: CameraField) -> String {
        guard let result = values[field] else {
            if operation != nil { return "读取中" }
            return channel == nil ? "等待读取" : "暂不可用"
        }
        if result.status == 0, result.writable == UInt32(TB4117WriteOnly) { return "未读到当前值" }
        if offersWriteOnlyControls && result.stage == UInt32(TB4117ControlLayout) { return "需要读回模组参数" }
        if result.status == 0 { return result.writable == 0 ? "模组只读 · \(result.value)" : "" }
        return "\(Self.stage(result)) · \(String(format: "0x%08X", result.status))"
    }
}

struct ThermalControls: View {
    let model: ThermalControlModel
    let deviceReady: Bool
    let busy: Bool
    let recording: Bool
    let allowManualPalette: Bool
    let thermalPreview: FusionFrame?
    let orientation: ThermalOrientation
    let previewRequest: UUID?
    let onOriginalThermal: () -> Void
    let onDisplaySettings: () -> Void
    let onMeasurement: () -> Void
    let onDiagnostics: () -> Void
    @State private var maintenanceConfirmation: ModuleMaintenance?
    @State private var panel = Panel.image

    private enum Panel: String, CaseIterable {
        case image = "画面"
        case thermometry = "测温"
        case maintenance = "维护"
    }

    private var canEdit: Bool { deviceReady && !busy && !recording && model.operation == nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                ThermalPanelTitle(title: "模组调参", symbol: "slider.horizontal.3")
                Spacer()
                Button(model.channel == nil ? "检测控制" : "重新检测", systemImage: "arrow.clockwise", action: model.load)
                    .buttonStyle(ThermalActionStyle()).disabled(!canEdit)
            }
            Picker("模组设置分类", selection: $panel) {
                ForEach(Panel.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            controlStatus
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    switch panel {
                    case .image: imagePanel
                    case .thermometry: thermometryPanel
                    case .maintenance: maintenancePanel
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(18)
        .frame(idealWidth: 410, minHeight: 300, idealHeight: 475)
        .background(ThermalTheme.canvas)
        .task(id: canEdit && !model.loadedSettings) {
            if canEdit, !model.loadedSettings { model.load() }
        }
        .scrollDismissesKeyboard(.interactively)
        .confirmationDialog("确认模组操作", isPresented: Binding(
            get: { maintenanceConfirmation != nil },
            set: { if !$0 { maintenanceConfirmation = nil } }
        ), titleVisibility: .visible, presenting: maintenanceConfirmation) { action in
            Button(action.rawValue, role: action == .restore ? .destructive : nil) {
                maintenanceConfirmation = nil
                guard canEdit else { return }
                model.maintain(action, preview: previewRequest)
            }
            Button("取消", role: .cancel) { maintenanceConfirmation = nil }
        } message: { action in
            Text(action == .restore ? "模组内的自定义设置将被清除。" : "重启期间热像会短暂中断。")
        }
    }

    @ViewBuilder
    private var imagePanel: some View {
        if let frame = thermalPreview { originalPreview(frame.image) }
        if model.offersWriteOnlyControls {
            Button("读回亮度、对比度和伪彩", systemImage: "arrow.clockwise", action: model.readLegacyImage)
                .buttonStyle(ThermalActionStyle()).disabled(!canEdit)
        }
        palette
        exposure(.brightness)
        exposure(.contrast)
        flip
        if model.offersWriteOnlyControls {
            Button("读回模组翻转", systemImage: "arrow.clockwise") { model.readLegacyGroup(.flip) }
                .buttonStyle(ThermalActionStyle()).disabled(!canEdit)
        }
        Divider()
        correction(.manualCorrection)
        correction(.backgroundCorrection)
    }

    @ViewBuilder
    private var thermometryPanel: some View {
        if model.offersWriteOnlyControls {
            Button("读回模组测温设置", systemImage: "arrow.clockwise") { model.readLegacyGroup(.thermometryEnabled) }
                .buttonStyle(ThermalActionStyle()).disabled(!canEdit)
        }
        overlay(.thermometryEnabled)
        if let reading = editable(.measurementMode), reading.writable != UInt32(TB4117WriteOnly) {
            Picker("模组测温模式", selection: Binding(get: { reading.value }, set: { model.write(.measurementMode, value: $0) })) {
                Text("普通（1）").tag(Int32(1))
                Text("专家（2）").tag(Int32(2))
                Text("ROI 区域").tag(Int32(3))
            }
            .pickerStyle(.menu).disabled(!canEdit)
            .accessibilityIdentifier("module.measurementMode")
        } else {
            unavailable(.measurementMode)
        }
        if model.offersWriteOnlyControls {
            Button("读回模组测温模式", systemImage: "arrow.clockwise") { model.readLegacyGroup(.measurementMode) }
                .buttonStyle(ThermalActionStyle()).disabled(!canEdit)
        }
        exposure(.emissivity)
        unavailable(.temperatureRange)
        Divider()
        ForEach(CameraField.overlays, id: \.self) { field in overlay(field) }
        Button("本机温度显示与叠字", systemImage: "thermometer.medium", action: onDisplaySettings)
            .buttonStyle(ThermalActionStyle())
        Button("打开点、线、区域测温", systemImage: "scope", action: onMeasurement)
            .buttonStyle(ThermalActionStyle()).disabled(recording || busy || model.operation != nil)
    }

    private var maintenancePanel: some View {
        VStack(alignment: .leading, spacing: 9) {
            Button("读取设备信息", systemImage: "info.circle") { model.maintain(.info, preview: previewRequest) }
                .disabled(!canEdit)
            if let info = model.moduleInfo {
                ForEach(info.entries) { item in
                    LabeledContent(item.title, value: item.value).font(.footnote).textSelection(.enabled)
                }
            }
            if let time = model.moduleClock {
                LabeledContent("模组时间", value: time.formatted(date: .abbreviated, time: .standard)).font(.footnote)
            }
            ViewThatFits(in: .horizontal) {
                HStack { clockButtons }
                VStack(alignment: .leading) { clockButtons }
            }
            .disabled(!canEdit)
            Button("重启模组", systemImage: "power") { maintenanceConfirmation = .reboot }.disabled(!canEdit)
            Button("恢复模组默认设置", systemImage: "arrow.counterclockwise") { maintenanceConfirmation = .restore }
                .disabled(!canEdit)
            Divider()
            unavailable(.streamCoding)
            if model.offersWriteOnlyControls {
                Button("读回码流编码", systemImage: "arrow.clockwise") { model.readLegacyGroup(.streamCoding) }.disabled(!canEdit)
            }
            Button("查看 USB 诊断", systemImage: "terminal", action: onDiagnostics).disabled(recording)
        }
        .buttonStyle(ThermalActionStyle())
    }

    @ViewBuilder
    private var clockButtons: some View {
        Button("读取模组时间", systemImage: "clock") { model.maintain(.clock, preview: previewRequest) }
        Button("同步 iPad 时间", systemImage: "clock.arrow.circlepath") { model.maintain(.sync, preview: previewRequest) }
    }

    private func originalPreview(_ image: CGImage) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            ThermalImageSurface(image: image, orientation: orientation)
                .frame(height: 132)
                .frame(maxWidth: .infinity)
                .background(ThermalTheme.inset)
                .clipShape(.rect(cornerRadius: 10))
                .accessibilityLabel("实时模组原始热像，保留模组叠字")
            Button("全屏查看原始热像", systemImage: "viewfinder", action: onOriginalThermal)
                .buttonStyle(ThermalActionStyle()).disabled(recording || busy)
        }
    }

    @ViewBuilder
    private var controlStatus: some View {
        if let operation = model.operation {
            ProgressView(operation).font(.footnote)
        } else if let notice = model.notice {
            ThermalNotice(message: notice.text, isError: notice.isError)
        } else if !deviceReady {
            Text("等待模组出图。").font(.footnote).foregroundStyle(ThermalTheme.muted)
        } else if model.offersWriteOnlyControls {
            Text("可尝试发送兼容命令。以原始热像和模组叠字的变化核对结果。")
                .font(.footnote).foregroundStyle(ThermalTheme.muted)
        } else if model.channel?.stage == UInt32(TB4117SnapshotLegacy) {
            Text("请拔插 TB‑4117 以加载新版驱动。").font(.footnote).foregroundStyle(ThermalTheme.muted)
        } else if model.channel?.status != 0 {
            Text(model.channel == nil ? "画面出现后可检测模组控制。" : "这次未识别模组控制通道。")
                .font(.footnote).foregroundStyle(ThermalTheme.muted)
        }
    }

    @ViewBuilder
    private func exposure(_ field: CameraField) -> some View {
        if let read = editable(field), read.maximum > read.minimum, read.increment > 0 {
            let value = read.writable == UInt32(TB4117WriteOnly) ? nil : read.value
            DeviceSlider(title: field.title, value: value, lastSent: model.sentValues[field],
                         minimum: read.minimum, maximum: read.maximum, step: read.increment,
                         enabled: canEdit, displayInHundredths: field == .emissivity) { model.write(field, value: $0) }
        } else { unavailable(field) }
    }

    @ViewBuilder
    private var palette: some View {
        if !allowManualPalette {
            LabeledContent("模组伪彩", value: model.automaticPaletteStatus)
                .font(.subheadline)
        } else if let read = editable(.palette) {
            let writeOnly = read.writable == UInt32(TB4117WriteOnly)
            let sent = model.sentValues[.palette]
            let choices = PaletteOption.all.filter { Int32($0.id) >= read.minimum && Int32($0.id) <= read.maximum }
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("模组伪彩")
                    Spacer()
                    if writeOnly {
                        Text(choices.first { Int32($0.id) == sent }.map { "上次发送 · \($0.title)" } ?? "未读到当前模式")
                            .font(.caption).foregroundStyle(ThermalTheme.muted)
                    }
                }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 88), spacing: 7)], spacing: 7) {
                    ForEach(choices) { entry in
                        let confirmed = !writeOnly && read.value == Int32(entry.id)
                        Button { model.write(.palette, value: Int32(entry.id), preview: previewRequest) } label: {
                            HStack(spacing: 5) {
                                Capsule().fill(.linearGradient(colors: entry.colors.map { Color($0) },
                                                               startPoint: .leading, endPoint: .trailing))
                                    .frame(width: 17, height: 7)
                                Text(entry.title).font(.caption)
                                if confirmed { Image(systemName: "checkmark").font(.caption2) }
                            }
                            .frame(maxWidth: .infinity)
                            .frame(minHeight: 27)
                        }
                        .buttonStyle(ThermalActionStyle(prominent: confirmed))
                        .disabled(!canEdit)
                        .accessibilityAddTraits(confirmed ? .isSelected : [])
                    }
                }
            }
        } else { unavailable(.palette) }
    }

    @ViewBuilder
    private var flip: some View {
        if let read = editable(.flip) {
            HStack {
                Text(CameraField.flip.title)
                Spacer()
                Menu {
                    ForEach(0...3, id: \.self) { value in
                        Button("模式 \(value)") { model.write(.flip, value: Int32(value)) }
                    }
                } label: { Text("模式 \(read.value)").font(.subheadline) }
                    .disabled(!canEdit || recording)
            }
        } else { unavailable(.flip) }
    }

    @ViewBuilder
    private func overlay(_ field: CameraField) -> some View {
        if let read = editable(field) {
            if read.writable == UInt32(TB4117WriteOnly) {
                HStack {
                    Text(field.title)
                    Spacer()
                    Button("打开") { model.write(field, value: 1) }
                    Button("关闭") { model.write(field, value: 0) }
                }
                .buttonStyle(ThermalActionStyle()).disabled(!canEdit)
            } else {
                Toggle(field.title, isOn: Binding(get: { read.value == 1 }, set: { model.write(field, value: $0 ? 1 : 0) }))
                    .disabled(!canEdit)
            }
        } else { unavailable(field) }
    }

    @ViewBuilder
    private func correction(_ field: CameraField) -> some View {
        if editable(field) != nil {
            Button(field.title, systemImage: "scope") { model.write(field, value: 1) }
                .buttonStyle(ThermalActionStyle()).disabled(!canEdit || recording)
        } else { unavailable(field) }
    }

    private func editable(_ field: CameraField) -> TB4117ControlResult? {
        guard let reading = model.values[field], reading.status == 0, reading.writable != 0 else { return nil }
        if field.needsSettingsBlock, reading.transport == UInt32(TB4117ControlThermalLegacy),
           reading.writable == UInt32(TB4117WriteOnly) { return nil }
        return reading
    }

    private func unavailable(_ field: CameraField) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(field.title)
            Spacer(minLength: 10)
            let value = model.values[field]
            let label = field == .emissivity && value?.status == 0 && value?.writable == 0
                ? "模组只读 · \((Double(value?.value ?? 0) / 100).formatted(.number.precision(.fractionLength(2))))" : model.statusLabel(field)
            Text(label).font(.caption).foregroundStyle(ThermalTheme.muted)
                .multilineTextAlignment(.trailing)
        }
    }
}

private struct DeviceSlider: View {
    let title: String
    let value: Int32?
    let lastSent: Int32?
    let minimum: Int32
    let maximum: Int32
    let step: UInt32
    let enabled: Bool
    let displayInHundredths: Bool
    let onCommit: (Int32) -> Void
    @State private var staged = 0.0
    private var initialValue: Int32 { value ?? lastSent ?? minimum + (maximum - minimum) / 2 }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(title)
                Spacer()
                if value == nil {
                    Text(lastSent.map { "上次发送 \($0)" } ?? "待设定")
                        .font(.caption).foregroundStyle(ThermalTheme.muted)
                }
                Text(displayInHundredths ? (staged / 100).formatted(.number.precision(.fractionLength(2))) : Int(staged).formatted())
                    .monospacedDigit().foregroundStyle(ThermalTheme.accent)
            }
            HStack {
                Slider(value: $staged, in: Double(minimum)...Double(maximum), step: Double(step)) {
                    Text(title)
                } onEditingChanged: { editing in
                    if !editing, let value, Int32(staged) != value { onCommit(Int32(staged)) }
                }
                if value == nil {
                    Button("发送") { onCommit(Int32(staged)) }
                        .buttonStyle(ThermalActionStyle())
                        .accessibilityLabel("发送\(title)")
                }
            }
            .disabled(!enabled)
        }
        .onChange(of: initialValue, initial: true) { _, current in staged = Double(current) }
    }
}
