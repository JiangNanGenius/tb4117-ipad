import Observation
import SwiftUI

fileprivate enum CameraField: UInt32, CaseIterable, Sendable {
    case brightness, contrast, palette, flip, overlayMax, overlayMin, overlayAverage, overlayStream, overlayCenter
    case manualCorrection, backgroundCorrection, streamCoding

    static let overlays: [Self] = [.overlayStream, .overlayCenter, .overlayMax, .overlayMin, .overlayAverage]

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

@MainActor
@Observable
final class ThermalControlModel {
    struct Notice {
        let text: String
        let isError: Bool
    }

    fileprivate private(set) var values: [CameraField: TB4117ControlResult] = [:]
    fileprivate private(set) var sentValues: [CameraField: Int32] = [:]
    private(set) var operation: String?
    private(set) var notice: Notice?
    private(set) var flipValue: Int?
    private(set) var geometryUnconfirmed = false
    private(set) var channel: TB4117ChannelDiagnostics?
    private var channelAttempts: [String] = []
    private var lastWriteReport: String?
    @ObservationIgnored private var generation = UUID()

    var offersWriteOnlyControls: Bool { Self.offersWriteOnlyControls(channel) }

    private nonisolated static func offersWriteOnlyControls(_ channel: TB4117ChannelDiagnostics?) -> Bool {
        (channel?.flags ?? 0) & UInt32(TB4117ChannelLegacyWriteCandidate) != 0
    }

    var grayPolarity: Float {
        guard let palette = values[.palette], palette.status == 0,
              palette.writable != UInt32(TB4117WriteOnly), palette.stage != UInt32(TB4117ControlSent) else { return 0 }
        return palette.value == 1 ? 1 : (palette.value == 2 ? -1 : 0)
    }

    var report: String {
        guard let channel else { return "模组控制 · 等待手动读取" }
        if channel.stage == UInt32(TB4117SnapshotLegacy) {
            return "模组控制 · 请拔插 TB‑4117 以加载新版驱动"
        }
        var lines: [String] = []
        if channel.flags != 0 {
            let declared = channel.flags & UInt32(TB4117ChannelDeclaredUnit) != 0 ? "描述符已列出" : "描述符未列出"
            let route = channel.flags & UInt32(TB4117ChannelInterfaceTransport) != 0 ? "控制接口" : "设备端点"
            let attempted = channel.flags & UInt32(TB4117ChannelTriedInterface) != 0 ? " · 已尝试控制接口" : ""
            let stage = channel.stage == UInt32(TB4117SnapshotCheckVersion) ? "GET_CUR" : "GET_LEN"
            let strategy = offersWriteOnlyControls ? "Uvc10 兼容写入待实测" : (channel.status == 0 ? "Uvc20" : "待识别")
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
        return lines.joined(separator: "\n")
    }

    func reset() {
        generation = UUID()
        values = [:]
        sentValues = [:]
        operation = nil
        notice = nil
        flipValue = nil
        geometryUnconfirmed = false
        channel = nil
        channelAttempts = []
        lastWriteReport = nil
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
                    let result = await Self.request(connection, field: field)
                    readings.append((field, result))
                }
            }
            let attempts = probe.flags & UInt32(TB4117ChannelWireDetails) != 0 ? Self.controlAttempts(connection) : []
            return (probe, readings, attempts)
        } complete: { probe, readings, attempts in
            self.channel = probe
            self.channelAttempts = attempts
            self.values.removeAll()
            for (field, result) in readings { self.store(field, result) }
        }
    }

    fileprivate func write(_ field: CameraField, value: Int32) {
        guard operation == nil, let read = values[field], read.status == 0,
              read.writable != 0, read.transport != 0 else { return }
        let transport = read.transport
        let previousGeometryUncertainty = geometryUnconfirmed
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
            } else if field == .flip, result.stage < UInt32(TB4117ControlWrite) {
                self.geometryUnconfirmed = previousGeometryUncertainty
            }
            self.lastWriteReport = "最近操作 · 请求值 \(value) · \(Self.describe(field, result))"
            self.notice = Notice(text: sent ? "\(field.title)命令已发送，请观察原始热像。" : success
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
        }
    }

    private nonisolated static func connectionError(_ status: UInt32) -> TB4117ControlResult {
        var result = TB4117ControlResult()
        result.status = status
        result.deviceError = UInt32.max
        return result
    }

    private nonisolated static func channelError(_ status: UInt32) -> TB4117ChannelDiagnostics {
        var result = TB4117ChannelDiagnostics()
        result.status = status
        return result
    }

    private nonisolated static func probeChannel(_ connection: UInt32) async -> TB4117ChannelDiagnostics {
        let result = TB4117CheckThermalChannel(connection, 1)
        guard result.status == 0xE00002D5 else { return result }
        try? await Task.sleep(for: .milliseconds(100))
        return TB4117CheckThermalChannel(connection, 1)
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
            let size = min(8, Int(input ? min(wire.received, wire.requested) : wire.requested))
            let data = (0..<size).map { String(format: "%02X", UInt8(truncatingIfNeeded: wire.bytes >> ($0 * 8))) }.joined(separator: " ")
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
    let thermalPreview: FusionFrame?
    let orientation: ThermalOrientation
    let onOriginalThermal: () -> Void
    let onDiagnostics: () -> Void

    private var canEdit: Bool { deviceReady && !busy && !recording && model.operation == nil }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    ThermalPanelTitle(title: "模组调参", symbol: "slider.horizontal.3")
                    Spacer()
                    Button(model.channel == nil ? "检测控制" : "重新检测", systemImage: "arrow.clockwise", action: model.load)
                        .buttonStyle(ThermalActionStyle()).disabled(!canEdit)
                }
                if let frame = thermalPreview { originalPreview(frame.image) }
                controlStatus
                palette
                exposure(.brightness)
                exposure(.contrast)
                if editable(.flip) != nil { flip }
                DisclosureGroup("模组测温叠字") {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(CameraField.overlays, id: \.self) { field in overlay(field) }
                    }
                    .padding(.top, 8)
                }
                DisclosureGroup("模组校正") {
                    VStack(alignment: .leading, spacing: 8) {
                        correction(.manualCorrection)
                        correction(.backgroundCorrection)
                    }
                    .padding(.top, 8)
                }
                DisclosureGroup("连接信息") {
                    VStack(alignment: .leading, spacing: 8) {
                        unavailable(.streamCoding)
                        Button("查看 USB 诊断", systemImage: "terminal", action: onDiagnostics)
                            .buttonStyle(ThermalActionStyle()).disabled(recording)
                    }
                    .padding(.top, 8)
                }
            }
            .padding(18)
        }
        .frame(idealWidth: 410, minHeight: 300, idealHeight: 475)
        .background(ThermalTheme.canvas)
        .scrollDismissesKeyboard(.interactively)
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
                         enabled: canEdit) { model.write(field, value: $0) }
        } else { unavailable(field) }
    }

    @ViewBuilder
    private var palette: some View {
        if let read = editable(.palette) {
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
                        Button { model.write(.palette, value: Int32(entry.id)) } label: {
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
        return reading
    }

    private func unavailable(_ field: CameraField) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(field.title)
            Spacer(minLength: 10)
            Text(model.statusLabel(field)).font(.caption).foregroundStyle(ThermalTheme.muted)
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
                Text(Int(staged).formatted()).monospacedDigit().foregroundStyle(ThermalTheme.accent)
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
