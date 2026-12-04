import Observation
import SwiftUI

fileprivate enum CameraField: UInt32, CaseIterable, Sendable {
    case brightness, contrast, palette, flip, overlayMax, overlayMin, overlayAverage, overlayStream, overlayCenter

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
        }
    }
}

@MainActor
@Observable
final class ThermalControlModel {
    struct Notice {
        let text: String
        let isError: Bool
    }

    fileprivate var values: [CameraField: UInt32] = [:]
    var brightness = 50.0
    var contrast = 50.0
    private(set) var operation: String?
    private(set) var notice: Notice?
    @ObservationIgnored private var generation = UUID()

    func reset() {
        generation = UUID()
        values = [:]
        brightness = 50
        contrast = 50
        operation = nil
        notice = nil
    }

    func load() {
        perform("正在读取设备设置…") {
            var connection: UInt32 = 0
            let driver = TB4117Connect(&connection)
            defer { TB4117Close(connection) }
            return CameraField.allCases.map { field in
                let value = driver.hostStatus == 0 ? TB4117ReadSetting(connection, field.selector) :
                    TB4117SettingResult(status: driver.hostStatus, value: 0)
                return (field, value)
            }
        } complete: { results in
            var issues: [String] = []
            for (field, result) in results {
                if result.status == 0 {
                    self.store(field, value: result.value)
                } else {
                    self.values[field] = nil
                    let optionalOverlay = field == .overlayStream || field == .overlayCenter
                    if !optionalOverlay || result.status != 0xE00002C7 { // kIOReturnUnsupported
                        issues.append("\(field.title) \(Self.hex(result.status))")
                    }
                }
            }
            self.notice = issues.isEmpty ? Notice(text: "已读取设备设置", isError: false) :
                Notice(text: "读取失败 · " + issues.joined(separator: " · "), isError: true)
        }
    }

    fileprivate func write(_ field: CameraField, value: UInt32) {
        perform("正在写入\(field.title)…") {
            Self.writeSetting(field.selector, value: value)
        } complete: { result in
            if result.status == 0 {
                self.store(field, value: result.value)
                let confirmation = result.value == value ? "\(field.title)已写入并读回" : "\(field.title)读回值为 \(result.value)"
                self.notice = Notice(text: confirmation, isError: false)
            } else {
                self.values[field] = nil
                self.notice = Notice(text: "\(field.title)写入未确认 · \(Self.hex(result.status))，请重新读取设置",
                                     isError: true)
            }
        }
    }

    func calibrate(background: Bool) {
        let title = background ? "背景校正" : "手动校正"
        let selector = UInt32(background ? TB4117CalibrateBackground : TB4117CalibrateManually)
        perform("正在执行\(title)…") {
            Self.writeSetting(selector, value: 1)
        } complete: { result in
            self.notice = result.status == 0 ? Notice(text: "模组已接受\(title)", isError: false) :
                Notice(text: "\(title)未确认 · \(Self.hex(result.status))", isError: true)
        }
    }

    private func perform<Value: Sendable>(_ description: String, work: @escaping @Sendable () -> Value,
                                          complete: @escaping (Value) -> Void) {
        guard operation == nil else { return }
        notice = nil
        operation = description
        let currentGeneration = generation
        Task {
            let result = await Task.detached(priority: .userInitiated, operation: work).value
            guard generation == currentGeneration else { return }
            complete(result)
            operation = nil
        }
    }

    private func store(_ field: CameraField, value: UInt32) {
        values[field] = value
        if field == .brightness { brightness = Double(min(value, 100)) }
        if field == .contrast { contrast = Double(min(value, 100)) }
    }

    private nonisolated static func writeSetting(_ selector: UInt32, value: UInt32) -> TB4117SettingResult {
        var connection: UInt32 = 0
        let driver = TB4117Connect(&connection)
        defer { TB4117Close(connection) }
        guard driver.hostStatus == 0 else { return TB4117SettingResult(status: driver.hostStatus, value: 0) }
        return TB4117WriteSetting(connection, selector, value)
    }

    private static func hex(_ status: UInt32) -> String {
        String(format: "0x%08X", status)
    }
}

struct ThermalControls: View {
    @Bindable var model: ThermalControlModel
    let enabled: Bool
    let deviceReady: Bool
    let wide: Bool
    let onPreview: () -> Void

    private var canEdit: Bool { enabled && model.operation == nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            ThermalHeading(title: "设备调参") {
                Button("读取设置", systemImage: "arrow.clockwise", action: model.load)
                    .buttonStyle(ThermalActionStyle(prominent: true))
                    .disabled(!canEdit)
            }
            if !deviceReady {
                ThermalPlaceholder(symbol: "slider.horizontal.3", title: "等待模组连接",
                                   detail: "开始预览后便可读取和调整设备参数。") {
                    Button("前往预览", systemImage: "arrow.right", action: onPreview)
                        .buttonStyle(ThermalActionStyle())
                }
            } else {
                if let operation = model.operation {
                    ProgressView(operation)
                        .font(.subheadline)
                        .tint(ThermalTheme.accent)
                        .padding(.vertical, 6)
                }
                if let notice = model.notice {
                    ThermalNotice(message: notice.text, isError: notice.isError)
                }
                if model.values.isEmpty && model.operation == nil && model.notice == nil {
                    ThermalPlaceholder(symbol: "slider.horizontal.3", title: "读取模组设置",
                                       detail: "可以调整亮度、对比度和调色板，也可以设置画面方向和温度叠字。") {}
                }

                let layout = wide ? AnyLayout(HStackLayout(alignment: .top, spacing: 15)) :
                    AnyLayout(VStackLayout(alignment: .leading, spacing: 15))
                layout {
                    if let palette = model.values[.palette] { palettePanel(selected: palette) }
                    VStack(alignment: .leading, spacing: 15) {
                        if model.values[.brightness] != nil || model.values[.contrast] != nil { exposurePanel }
                        if model.values[.flip] != nil || CameraField.overlays.contains(where: { model.values[$0] != nil }) {
                            overlayPanel
                        }
                        calibrationPanel
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .disabled(!canEdit)
            }
        }
    }

    private func palettePanel(selected: UInt32) -> some View {
        VStack(alignment: .leading, spacing: 13) {
            ThermalPanelTitle(title: "调色板", symbol: "paintpalette")
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 84), spacing: 9)], spacing: 9) {
                ForEach(PaletteOption.all) { palette in
                    paletteButton(palette, selected: selected == palette.id)
                }
            }
            if !PaletteOption.all.contains(where: { $0.id == selected }) {
                Text("当前模组返回编号 \(selected)")
                    .font(.footnote)
                    .foregroundStyle(ThermalTheme.muted)
            }
        }
        .padding(16)
        .thermalPanel()
    }

    private func paletteButton(_ palette: PaletteOption, selected: Bool) -> some View {
        Button {
            if !selected { model.write(.palette, value: palette.id) }
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                RoundedRectangle(cornerRadius: 5)
                    .fill(LinearGradient(colors: palette.colors.map { Color($0) },
                                         startPoint: .leading, endPoint: .trailing))
                    .frame(height: 20)
                    .accessibilityHidden(true)
                Text(palette.title)
                    .font(.caption.weight(selected ? .semibold : .medium))
                    .foregroundStyle(selected ? ThermalTheme.accent : ThermalTheme.text)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(selected ? ThermalTheme.accent.opacity(0.10) : ThermalTheme.inset, in: .rect(cornerRadius: 9))
            .overlay {
                RoundedRectangle(cornerRadius: 9)
                    .strokeBorder(selected ? ThermalTheme.accent : ThermalTheme.rule)
            }
            .contentShape(.rect(cornerRadius: 9))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var exposurePanel: some View {
        VStack(alignment: .leading, spacing: 13) {
            ThermalPanelTitle(title: "画面调整", symbol: "sun.max")
            if let stored = model.values[.brightness] {
                adjustment(.brightness, value: $model.brightness, stored: stored)
            }
            if let stored = model.values[.contrast] {
                adjustment(.contrast, value: $model.contrast, stored: stored)
            }
        }
        .padding(16)
        .thermalPanel()
    }

    private func adjustment(_ field: CameraField, value: Binding<Double>, stored: UInt32) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(field.title).font(.subheadline.weight(.medium))
                Spacer()
                Text(Int(value.wrappedValue).formatted()).font(.system(.headline, design: .monospaced))
                    .foregroundStyle(ThermalTheme.accent)
            }
            HStack(spacing: 12) {
                Slider(value: value, in: 0...100, step: 1) { Text(field.title) }
                Button("应用") { model.write(field, value: UInt32(value.wrappedValue)) }
                    .buttonStyle(ThermalActionStyle())
                    .disabled(UInt32(value.wrappedValue) == stored)
                    .accessibilityLabel("应用\(field.title)")
            }
        }
    }

    private var overlayPanel: some View {
        VStack(alignment: .leading, spacing: 13) {
            ThermalPanelTitle(title: "方向与叠字", symbol: "viewfinder")
            if let flip = model.values[.flip] {
                ViewThatFits(in: .horizontal) {
                    HStack {
                        Text("画面翻转")
                        Spacer(minLength: 5)
                        flipMenu(flip)
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        Text("画面翻转")
                        flipMenu(flip)
                    }
                }
            }
            ForEach(CameraField.overlays, id: \.self) { field in
                if model.values[field] != nil {
                    Toggle(field.title, isOn: Binding(
                        get: { model.values[field] == 1 },
                        set: { model.write(field, value: $0 ? 1 : 0) }
                    ))
                    .tint(Color(0xC78C64))
                    .frame(minHeight: 40)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .thermalPanel()
    }

    private func flipMenu(_ current: UInt32) -> some View {
        Menu {
            ForEach(0...3, id: \.self) { mode in
                Button {
                    if current != UInt32(mode) { model.write(.flip, value: UInt32(mode)) }
                } label: {
                    Label("模式 \(mode)", systemImage: current == UInt32(mode) ? "checkmark" : "square")
                }
            }
        } label: {
            Label("模式 \(current)", systemImage: "chevron.up.chevron.down")
                .font(.subheadline.weight(.semibold))
                .padding(10)
                .background(ThermalTheme.raised, in: .rect(cornerRadius: 8))
        }
    }

    private var calibrationPanel: some View {
        VStack(alignment: .leading, spacing: 13) {
            ThermalPanelTitle(title: "模组校正", symbol: "scope")
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    calibrationButton(background: false)
                    calibrationButton(background: true)
                }
                VStack(alignment: .leading, spacing: 8) {
                    calibrationButton(background: false)
                    calibrationButton(background: true)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .thermalPanel()
    }

    private func calibrationButton(background: Bool) -> some View {
        Button(background ? "背景校正" : "手动校正", systemImage: background ? "square.dashed" : "scope") {
            model.calibrate(background: background)
        }
        .buttonStyle(ThermalActionStyle())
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
        .init(19, "模式 19", [0x31313E, 0x858391, 0xCECADD]),
        .init(20, "红热", [0x201923, 0x77343E, 0xF85D59]),
        .init(21, "绿热", [0x151D22, 0x33654A, 0xAEF494]),
        .init(22, "深蓝", [0x151739, 0x314F94, 0x90D3F0]),
    ]
}
