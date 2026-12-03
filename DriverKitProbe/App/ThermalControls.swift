import SwiftUI
import UniformTypeIdentifiers

private enum CameraField: UInt32, CaseIterable, Sendable {
    case brightness, contrast, palette, flip, overlayMax, overlayMin, overlayAverage

    var title: String {
        switch self {
        case .brightness: "亮度"
        case .contrast: "对比度"
        case .palette: "调色板"
        case .flip: "翻转"
        case .overlayMax: "画面显示最高温"
        case .overlayMin: "画面显示最低温"
        case .overlayAverage: "画面显示平均温"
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
        }
    }
}

struct ThermalControls: View {
    let enabled: Bool

    @State private var values: [CameraField: UInt32] = [:]
    @State private var brightness = 50.0
    @State private var contrast = 50.0
    @State private var busy = false
    @State private var message = ""

    private static let palettes: [(UInt32, String)] = [
        (1, "白热"), (2, "黑热"), (10, "融合 1"), (11, "彩虹"),
        (12, "融合 2"), (13, "铁红 1"), (14, "铁红 2"), (15, "深褐色"),
        (16, "彩色 1"), (17, "彩色 2"), (18, "冰火"), (19, "19"),
        (20, "红热"), (21, "绿热"), (22, "深蓝")
    ]

    var body: some View {
        DisclosureGroup("设备画面设置") {
            VStack(alignment: .leading, spacing: 16) {
                Button("读取设备设置", systemImage: "arrow.clockwise") {
                    load()
                }
                if let stored = values[.brightness] {
                    adjustment(.brightness, value: $brightness, stored: stored)
                }
                if let stored = values[.contrast] {
                    adjustment(.contrast, value: $contrast, stored: stored)
                }
                if let palette = values[.palette] {
                    Menu {
                        ForEach(Self.palettes, id: \.0) { pair in
                            Button(pair.1) { write(.palette, value: pair.0) }
                        }
                    } label: {
                        LabeledContent("调色板", value: Self.palettes.first { $0.0 == palette }?.1 ?? String(palette))
                    }
                }
                if let flip = values[.flip] {
                    Button("切换翻转（模式 \(flip)）", systemImage: "rotate.right") {
                        write(.flip, value: (flip + 1) % 4)
                    }
                }
                ForEach([CameraField.overlayMax, .overlayMin, .overlayAverage], id: \.self) { field in
                    if values[field] != nil {
                        Toggle(field.title, isOn: Binding(
                            get: { values[field] == 1 },
                            set: { write(field, value: $0 ? 1 : 0) }
                        ))
                    }
                }
                Menu("校正", systemImage: "viewfinder") {
                    Button("手动校正") { runCalibration(background: false) }
                    Button("背景校正") { runCalibration(background: true) }
                }
                if busy {
                    ProgressView()
                }
                if !message.isEmpty {
                    Text(message).font(.footnote).foregroundStyle(.secondary)
                }
            }
            .padding(.top, 10)
            .disabled(!enabled || busy)
        }
    }

    private func adjustment(_ field: CameraField, value: Binding<Double>, stored: UInt32) -> some View {
        VStack(alignment: .leading) {
            Slider(value: value, in: 0...100, step: 1) {
                Text(field.title)
            }
            HStack {
                Text("\(field.title) \(Int(value.wrappedValue))").monospacedDigit()
                Spacer()
                Button("应用") { write(field, value: UInt32(value.wrappedValue)) }
                    .disabled(UInt32(value.wrappedValue) == stored)
            }
        }
    }

    private func load() {
        busy = true
        Task {
            let results = await Task.detached(priority: .userInitiated) {
                var connection: UInt32 = 0
                let driver = TB4117Connect(&connection)
                defer { TB4117Close(connection) }
                return CameraField.allCases.map { field in
                    let value = driver.hostStatus == 0 ? TB4117ReadSetting(connection, field.selector) :
                        TB4117SettingResult(status: driver.hostStatus, value: 0)
                    return (field, value)
                }
            }.value
            var issues: [String] = []
            for (field, result) in results {
                if result.status == 0 {
                    store(field, value: result.value)
                } else {
                    values[field] = nil
                    issues.append("\(field.title) \(Self.hex(result.status))")
                }
            }
            message = issues.isEmpty ? "已读取设备设置" : "读取失败 · " + issues.joined(separator: " · ")
            busy = false
        }
    }

    private func write(_ field: CameraField, value: UInt32) {
        busy = true
        Task {
            let result = await Task.detached(priority: .userInitiated) {
                var connection: UInt32 = 0
                let driver = TB4117Connect(&connection)
                defer { TB4117Close(connection) }
                guard driver.hostStatus == 0 else {
                    return TB4117SettingResult(status: driver.hostStatus, value: 0)
                }
                return TB4117WriteSetting(connection, field.selector, value)
            }.value
            if result.status == 0 {
                store(field, value: result.value)
                message = result.value == value ? "\(field.title)已写入并读回" : "\(field.title)读回值为 \(result.value)"
            } else {
                message = "\(field.title)写入未确认 · \(Self.hex(result.status))，请重新读取设备设置"
                values[field] = nil
            }
            busy = false
        }
    }

    private func runCalibration(background: Bool) {
        busy = true
        let title = background ? "背景校正" : "手动校正"
        let selector = UInt32(background ? TB4117CalibrateBackground : TB4117CalibrateManually)
        Task {
            let result = await Task.detached(priority: .userInitiated) {
                var connection: UInt32 = 0
                let driver = TB4117Connect(&connection)
                defer { TB4117Close(connection) }
                guard driver.hostStatus == 0 else {
                    return TB4117SettingResult(status: driver.hostStatus, value: 0)
                }
                return TB4117WriteSetting(connection, selector, 1)
            }.value
            message = result.status == 0 ? "模组已接受\(title)" : "\(title)未确认 · \(Self.hex(result.status))"
            busy = false
        }
    }

    private func store(_ field: CameraField, value: UInt32) {
        values[field] = value
        if field == .brightness { brightness = Double(min(value, 100)) }
        if field == .contrast { contrast = Double(min(value, 100)) }
    }

    private static func hex(_ status: UInt32) -> String {
        String(format: "0x%08X", status)
    }
}

struct ThermalExport: FileDocument {
    static var readableContentTypes: [UTType] { [.jpeg, .commaSeparatedText] }

    let data: Data
    let type: UTType
    let title: String

    init(data: Data, type: UTType, title: String) {
        self.data = data
        self.type = type
        self.title = title
    }

    init(configuration: ReadConfiguration) throws {
        guard let bytes = configuration.file.regularFileContents else {
            throw CocoaError(.fileReadCorruptFile)
        }
        data = bytes
        type = configuration.contentType
        title = "TB4117"
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

struct ThermalSnapshotView: View {
    let snapshot: ThermalSnapshot
    let image: CGImage
    @Binding var spot: Float?
    let saveJPEG: () -> Void
    let saveCSV: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("测温快照").font(.headline)
            GeometryReader { geometry in
                let xScale = geometry.size.width / CGFloat(image.width)
                let yScale = geometry.size.height / CGFloat(image.height)
                let scale = min(xScale, yScale)
                let width = CGFloat(image.width) * scale
                let height = CGFloat(image.height) * scale
                Image(decorative: image, scale: 1, orientation: .up)
                    .resizable()
                    .interpolation(.none)
                    .frame(width: width, height: height)
                    .contentShape(.rect)
                    .gesture(SpatialTapGesture().onEnded { tap in
                        guard width > 0, height > 0 else { return }
                        let x = Int(tap.location.x / width * CGFloat(snapshot.width))
                        let y = Int(tap.location.y / height * CGFloat(snapshot.height))
                        spot = snapshot.sample(x: x, y: y)
                    })
                    .accessibilityLabel("测温快照，轻点读取像素温度")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(height: 260)
            .background(.black)
            .clipShape(.rect(cornerRadius: 8))

            ViewThatFits(in: .horizontal) {
                HStack {
                    temperature("最高", snapshot.maximum)
                    temperature("最低", snapshot.minimum)
                    temperature("平均", snapshot.average)
                    temperature("点测", spot)
                }
                VStack(alignment: .leading) {
                    temperature("最高", snapshot.maximum)
                    temperature("最低", snapshot.minimum)
                    temperature("平均", snapshot.average)
                    temperature("点测", spot)
                }
            }
            .font(.subheadline.monospacedDigit())

            HStack {
                Button("保存热像", systemImage: "photo", action: saveJPEG)
                Button("导出温度 CSV", systemImage: "tablecells", action: saveCSV)
            }
            .buttonStyle(.bordered)
        }
    }

    private func temperature(_ title: String, _ value: Float?) -> some View {
        let number = value.map { String(format: "%.1f °C", $0) } ?? "—"
        return Text("\(title) \(number)")
    }
}
