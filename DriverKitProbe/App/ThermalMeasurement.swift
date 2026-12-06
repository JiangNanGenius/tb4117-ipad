import SwiftUI
import UniformTypeIdentifiers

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

struct ThermalPoint {
    let x: Int
    let y: Int
    let celsius: Float

    var pixel: FusionPixel { FusionPixel(x: x, y: y) }
}

struct ThermalMeasurement: View {
    let session: ThermalSession
    let orientation: ThermalOrientation
    let uprightOSD: Bool
    let wide: Bool
    let height: CGFloat
    let onPreview: () -> Void
    let onCapture: () -> Void
    let onExport: (Data, UTType) -> Void
    @State private var mode: ThermalSamplingMode = .point
    @State private var selection: ThermalSampleSelection?
    @AppStorage("snapshotTemperatureUnit") private var unit: SnapshotTemperatureUnit = .celsius
    @State private var regionMode: ThermalSamplingMode = .area
    @State private var regionSelection: ThermalSampleSelection?
    @State private var regionRequest: ThermalSampleSelection?
    @State private var regionReading: ThermalHotspot?
    @State private var regionStatus: UInt32?

    private static let regionSize = FusionImageSize(width: ThermalHotspot.width, height: ThermalHotspot.height)

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            ThermalHeading(title: "测温快照") {
                let hasImage = session.capture != nil || session.previewStill != nil
                Button(hasImage ? "重新测温" : "获取快照",
                       systemImage: hasImage ? "arrow.clockwise" : "viewfinder", action: onCapture)
                    .buttonStyle(ThermalActionStyle(prominent: true))
                    .disabled(!session.deviceReady || session.capturing || regionRequest != nil)
            }
            if let error = session.captureError {
                if session.capture == nil, session.previewStill != nil {
                    ThermalNotice(message: "已保留原始热像。模组这次未返回温度矩阵。", isError: false)
                    DisclosureGroup("USB 测温详情") {
                        Text(error).font(.footnote.monospaced()).foregroundStyle(ThermalTheme.muted)
                    }
                } else {
                    ThermalNotice(message: error, isError: true)
                }
            }
            if session.capturing {
                ProgressView("正在从模组读取温度矩阵…")
                    .font(.subheadline)
                    .tint(ThermalTheme.accent)
                    .padding(.vertical, 5)
            }

            if let capture = session.capture {
                if session.captureError != nil {
                    Text("仍显示上次成功读取的测温快照。")
                        .font(.subheadline)
                        .foregroundStyle(ThermalTheme.muted)
                }
                let layout = wide ? AnyLayout(HStackLayout(alignment: .top, spacing: 16)) :
                    AnyLayout(VStackLayout(alignment: .leading, spacing: 16))
                let statistics = capture.data.statistics(for: mode, selection: selection)
                layout {
                    snapshotPanel(capture, hottest: mode == .point ? nil : statistics?.hottest)
                    readings(capture.data, statistics: statistics).frame(maxWidth: wide ? 288 : .infinity)
                }
            } else if let still = session.previewStill {
                previewStillPanel(still)
            } else if !session.capturing {
                ThermalPlaceholder(symbol: "thermometer.medium", title: "还没有测温快照",
                                   detail: session.deviceReady ?
                                   "获取快照后，可测量点、线、区域或全画面。" :
                                   "启动预览并连上模组，即可请求测温快照。") {
                    if !session.deviceReady {
                        Button("前往预览", systemImage: "arrow.right", action: onPreview)
                            .buttonStyle(ThermalActionStyle())
                    }
                }
            }
        }
        .onChange(of: session.capture?.id) { _, _ in selection = nil }
        .onChange(of: session.previewRequest) { _, _ in clearRegion() }
        .task(id: regionRequest) { await readRegion() }
    }

    private func previewStillPanel(_ still: ThermalSession.PreviewStill) -> some View {
        let label = uprightOSD && orientation != .original ? still.osd?.label : nil
        let image = label == nil ? still.image : (still.osd?.cleanImage ?? still.image)
        return VStack(alignment: .leading, spacing: 13) {
            HStack {
                ThermalPanelTitle(title: "模组即时测温", symbol: "photo")
                Spacer(minLength: 8)
                unitPicker
            }
            Picker("模组查询范围", selection: Binding(get: { regionMode }, set: {
                regionMode = $0
                clearRegion()
            })) {
                ForEach([ThermalSamplingMode.point, .area, .full], id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .disabled(regionRequest != nil)
            .accessibilityIdentifier("measurement.region-mode")
            Text("在留帧上选择范围，再向模组查询最高温。取数期间请保持相机和目标静止。")
                .font(.footnote).foregroundStyle(ThermalTheme.muted)
            let hottest = regionReading.map { FusionPixel(x: Int($0.x), y: Int($0.y)) }
            SnapshotImage(image: image, matrixSize: Self.regionSize, orientation: orientation, label: label,
                          mode: regionMode, hottest: hottest, selection: Binding(get: { regionSelection }, set: {
                regionSelection = $0
                regionReading = nil
                regionStatus = nil
            }), onCenter: {
                regionMode = .point
                clearRegion()
                regionSelection = ThermalSampleSelection(FusionPixel(x: Self.regionSize.width / 2, y: Self.regionSize.height / 2))
            })
                .frame(height: min(540, max(235, height * 0.55)))
                .frame(maxWidth: .infinity)
                .background(ThermalTheme.inset)
                .clipShape(.rect(cornerRadius: 12))
                .allowsHitTesting(regionRequest == nil)
            if let reading = regionReading {
                let title = regionMode == .point ? "所选点附近最高温" : "所选范围最高温"
                TemperatureReading(title: title, celsius: Float(reading.celsius), unit: unit, tint: ThermalTheme.accent)
            } else if let hotspot = still.hotspot {
                TemperatureReading(title: "模组报告最高温", celsius: Float(hotspot.celsius), unit: unit, tint: ThermalTheme.accent)
            }
            if let regionStatus {
                ThermalNotice(message: String(format: "模组未返回有效的区域温度 · 0x%08X", regionStatus), isError: true)
            }
            Text("点温、线温、最低温、平均温和 CSV 导出使用温度矩阵。")
                .font(.subheadline)
                .foregroundStyle(ThermalTheme.muted)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 9) { queryButtons(still.jpeg) }
                VStack(alignment: .leading, spacing: 8) { queryButtons(still.jpeg) }
            }
        }
        .padding(16)
        .thermalPanel()
    }

    @ViewBuilder
    private func queryButtons(_ jpeg: Data) -> some View {
        Button(regionRequest == nil ? "查询最高温" : "读取中…", systemImage: "scope", action: requestRegion)
            .buttonStyle(ThermalActionStyle(prominent: true))
            .disabled(session.phase != .live || session.capturing || regionRequest != nil ||
                      (regionMode != .full && regionSelection == nil))
        Button("导出 JPEG", systemImage: "photo") { onExport(jpeg, .jpeg) }
            .buttonStyle(ThermalActionStyle())
    }

    private func clearRegion() {
        regionRequest = nil
        regionSelection = nil
        regionReading = nil
        regionStatus = nil
    }

    private func requestRegion() {
        let width = Self.regionSize.width, height = Self.regionSize.height
        regionReading = nil
        regionStatus = nil
        if regionMode == .full {
            regionRequest = ThermalSampleSelection(FusionPixel(x: 0, y: 0), FusionPixel(x: width - 1, y: height - 1))
        } else if let regionSelection {
            if regionMode == .point {
                let point = regionSelection.start
                regionRequest = ThermalSampleSelection(FusionPixel(x: max(0, point.x - 1), y: max(0, point.y - 1)),
                                                       FusionPixel(x: min(width - 1, point.x + 1), y: min(height - 1, point.y + 1)))
            } else {
                regionRequest = regionSelection
            }
        }
    }

    private func readRegion() async {
        guard let query = regionRequest else { return }
        let result = await Task.detached(priority: .userInitiated) { USBPreview.readRegion(query) }.value
        guard !Task.isCancelled, regionRequest == query else { return }
        regionReading = result.reading
        regionStatus = result.status == 0 ? nil : result.status
        regionRequest = nil
    }

    private func snapshotPanel(_ capture: ThermalSession.Capture, hottest: FusionPixel?) -> some View {
        let label = uprightOSD && orientation != .original ? capture.osd?.label : nil
        let image = label == nil ? capture.image : (capture.osd?.cleanImage ?? capture.image)
        return VStack(alignment: .leading, spacing: 13) {
            HStack(spacing: 10) {
                ThermalPanelTitle(title: "测温区域", symbol: "scope")
                Spacer(minLength: 4)
                Text(orientation.displaySize(FusionImageSize(width: capture.data.width, height: capture.data.height)).label)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(ThermalTheme.muted)
            }
            Picker("测量方式", selection: Binding(get: { mode }, set: {
                if mode != $0 { selection = nil }
                mode = $0
            })) {
                ForEach(ThermalSamplingMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("measurement.mode")
            Text(mode.instruction).font(.footnote).foregroundStyle(ThermalTheme.muted)
            SnapshotImage(image: image, matrixSize: FusionImageSize(width: capture.data.width, height: capture.data.height),
                          orientation: orientation, label: label,
                          mode: mode, hottest: hottest, selection: $selection, onCenter: {
                mode = .point
                selection = ThermalSampleSelection(FusionPixel(x: capture.data.width / 2, y: capture.data.height / 2))
            })
            .frame(height: min(560, max(260, height * (wide ? 0.62 : 0.49))))
            .background(ThermalTheme.inset)
            .clipShape(.rect(cornerRadius: 12))
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 9) {
                    exportJPEG(capture.data)
                    exportCSV(capture.data)
                }
                VStack(alignment: .leading, spacing: 8) {
                    exportJPEG(capture.data)
                    exportCSV(capture.data)
                }
            }
        }
        .padding(16)
        .thermalPanel()
    }

    private func readings(_ snapshot: ThermalSnapshot, statistics: ThermalStatistics?) -> some View {
        let size = FusionImageSize(width: snapshot.width, height: snapshot.height)
        return VStack(alignment: .leading, spacing: 13) {
            HStack {
                ThermalPanelTitle(title: "温度读数", symbol: "thermometer.medium")
                Spacer(minLength: 4)
                unitPicker
            }
            if let statistics {
                if mode == .point {
                    TemperatureReading(title: "选中点", celsius: statistics.maximum, unit: unit, tint: ThermalTheme.accent)
                } else {
                    VStack(spacing: 8) {
                        TemperatureReading(title: "最低", celsius: statistics.minimum, unit: unit, tint: ThermalTheme.green)
                        TemperatureReading(title: "平均", celsius: statistics.average, unit: unit, tint: ThermalTheme.text)
                        TemperatureReading(title: "最高", celsius: statistics.maximum, unit: unit, tint: ThermalTheme.accent)
                    }
                    Text("\(statistics.count) 个有效测温点")
                        .font(.footnote).foregroundStyle(ThermalTheme.muted)
                }
                let coordinate = orientation.displayPixel(statistics.hottest, in: size)
                Text("\(mode == .point ? "" : "最高温 · ")X \(coordinate.x) · Y \(coordinate.y)")
                    .font(.footnote.monospacedDigit()).foregroundStyle(ThermalTheme.muted)
            } else if selection != nil {
                Text("选区内没有有效温度。")
                    .font(.subheadline).foregroundStyle(ThermalTheme.muted)
            }
            Divider().overlay(ThermalTheme.rule)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 7) { locateButtons(snapshot) }
                VStack(alignment: .leading, spacing: 7) { locateButtons(snapshot) }
            }
        }
        .padding(16)
        .thermalPanel()
    }

    private var unitPicker: some View {
        Picker("温度单位", selection: $unit) {
            ForEach(SnapshotTemperatureUnit.allCases, id: \.self) { Text($0.rawValue).tag($0) }
        }
        .labelsHidden().pickerStyle(.menu)
    }

    @ViewBuilder
    private func locateButtons(_ snapshot: ThermalSnapshot) -> some View {
        Button("中心", systemImage: "scope") {
            mode = .point
            selection = ThermalSampleSelection(FusionPixel(x: snapshot.width / 2, y: snapshot.height / 2))
        }
        .buttonStyle(ThermalActionStyle())
        Button("定位最高温", systemImage: "smallcircle.filled.circle") {
            mode = .point
            selection = ThermalSampleSelection(snapshot.maximumPixel)
        }
        .buttonStyle(ThermalActionStyle())
    }

    private func exportJPEG(_ snapshot: ThermalSnapshot) -> some View {
        Button("导出 JPEG", systemImage: "photo") { onExport(snapshot.jpeg, .jpeg) }
            .buttonStyle(ThermalActionStyle())
    }

    private func exportCSV(_ snapshot: ThermalSnapshot) -> some View {
        Button("导出 CSV", systemImage: "tablecells") { onExport(snapshot.csv(), .commaSeparatedText) }
            .buttonStyle(ThermalActionStyle())
    }
}

private enum SnapshotTemperatureUnit: String, CaseIterable {
    case celsius = "°C"
    case fahrenheit = "°F"

    func display(_ celsius: Float) -> Float { self == .celsius ? celsius : celsius * 9 / 5 + 32 }
}

private struct TemperatureReading: View {
    let title: String
    let celsius: Float
    let unit: SnapshotTemperatureUnit
    let tint: Color

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title).font(.subheadline.weight(.medium)).foregroundStyle(ThermalTheme.muted)
            Spacer(minLength: 8)
            Text(unit.display(celsius).formatted(.number.precision(.fractionLength(1))))
                .font(.system(.title3, design: .monospaced).weight(.semibold))
                .foregroundStyle(tint)
            Text(unit.rawValue).font(.footnote.weight(.medium)).foregroundStyle(ThermalTheme.muted)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(ThermalTheme.inset, in: .rect(cornerRadius: 8))
        .accessibilityElement(children: .combine)
    }
}

private struct SnapshotImage: View {
    let image: CGImage
    let matrixSize: FusionImageSize
    let orientation: ThermalOrientation
    let label: CGImage?
    let mode: ThermalSamplingMode
    let hottest: FusionPixel?
    @Binding var selection: ThermalSampleSelection?
    let onCenter: () -> Void
    @GestureState private var drag: ThermalSampleSelection?

    var body: some View {
        GeometryReader { geometry in
            let displayedMatrix = orientation.displaySize(matrixSize)
            let displayedImage = orientation.displaySize(FusionImageSize(width: image.width, height: image.height))
            let scale = min(geometry.size.width / CGFloat(displayedImage.width),
                            geometry.size.height / CGFloat(displayedImage.height))
            let size = CGSize(width: CGFloat(displayedImage.width) * scale, height: CGFloat(displayedImage.height) * scale)
            if size.width > 0, size.height > 0 {
                captureSurface(size, matrix: matrixSize, display: displayedMatrix)
                    .overlay { marks(in: size, matrix: matrixSize, display: displayedMatrix) }
                    .overlay(alignment: .bottomLeading) {
                        if let label { ThermalOSDBadge(image: label).padding(8).allowsHitTesting(false) }
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("热像测温图")
                    .accessibilityValue(selection.map { orientation.displayPixel($0.start, in: matrixSize).label } ?? mode.rawValue)
                    .accessibilityAction(named: Text("测量中心点"), onCenter)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    @ViewBuilder
    private func captureSurface(_ size: CGSize, matrix: FusionImageSize, display: FusionImageSize) -> some View {
        let surface = ThermalImageSurface(image: image, orientation: orientation)
            .frame(width: size.width, height: size.height)
            .contentShape(Rectangle())
        if mode == .point {
            surface.gesture(SpatialTapGesture().onEnded { tap in
                selection = ThermalSampleSelection(sourcePixel(tap.location, size: size, matrix: matrix, display: display))
            })
        } else if mode == .line || mode == .area {
            surface.highPriorityGesture(DragGesture(minimumDistance: 0)
                .updating($drag) { event, state, _ in
                    state = sampleDrag(event, size: size, matrix: matrix, display: display)
                }
                .onEnded { event in selection = sampleDrag(event, size: size, matrix: matrix, display: display) })
        } else {
            surface
        }
    }

    private func sourcePixel(_ location: CGPoint, size: CGSize, matrix: FusionImageSize, display: FusionImageSize) -> FusionPixel {
        let x = min(display.width - 1, max(0, Int(location.x * CGFloat(display.width) / size.width)))
        let y = min(display.height - 1, max(0, Int(location.y * CGFloat(display.height) / size.height)))
        return orientation.sourcePixel(FusionPixel(x: x, y: y), in: matrix)
    }

    private func sampleDrag(_ drag: DragGesture.Value, size: CGSize, matrix: FusionImageSize,
                            display: FusionImageSize) -> ThermalSampleSelection {
        ThermalSampleSelection(sourcePixel(drag.startLocation, size: size, matrix: matrix, display: display),
                               sourcePixel(drag.location, size: size, matrix: matrix, display: display))
    }

    private func marks(in size: CGSize, matrix: FusionImageSize, display: FusionImageSize) -> some View {
        func center(_ source: FusionPixel) -> CGPoint {
            let point = orientation.displayPixel(source, in: matrix)
            return CGPoint(x: (CGFloat(point.x) + 0.5) * size.width / CGFloat(display.width),
                           y: (CGFloat(point.y) + 0.5) * size.height / CGFloat(display.height))
        }
        let path = Path { path in
            if let selection = drag ?? selection, mode != .full {
                let a = center(selection.start), b = center(selection.end)
                switch mode {
                case .point:
                    path.addEllipse(in: CGRect(x: a.x - 5, y: a.y - 5, width: 10, height: 10))
                case .line:
                    path.move(to: a)
                    path.addLine(to: b)
                case .area:
                    let dx = size.width / CGFloat(display.width), dy = size.height / CGFloat(display.height)
                    path.addRect(CGRect(x: min(a.x, b.x) - dx / 2, y: min(a.y, b.y) - dy / 2,
                                        width: abs(b.x - a.x) + dx, height: abs(b.y - a.y) + dy))
                case .full:
                    break
                }
            }
            if drag == nil, let hottest {
                let p = center(hottest)
                path.move(to: CGPoint(x: p.x - 4, y: p.y))
                path.addLine(to: CGPoint(x: p.x + 4, y: p.y))
                path.move(to: CGPoint(x: p.x, y: p.y - 4))
                path.addLine(to: CGPoint(x: p.x, y: p.y + 4))
            }
        }
        return path.stroke(.white, lineWidth: 1.25).shadow(color: .black, radius: 2)
            .allowsHitTesting(false).accessibilityHidden(true)
    }
}
