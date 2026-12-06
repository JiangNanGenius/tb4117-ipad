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

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            ThermalHeading(title: "测温快照") {
                let hasImage = session.capture != nil || session.previewStill != nil
                Button(hasImage ? "重新测温" : "获取快照",
                       systemImage: hasImage ? "arrow.clockwise" : "viewfinder", action: onCapture)
                    .buttonStyle(ThermalActionStyle(prominent: true))
                    .disabled(!session.deviceReady || session.capturing)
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
                layout {
                    snapshotPanel(capture)
                    readings(capture.data).frame(maxWidth: wide ? 288 : .infinity)
                }
            } else if let still = session.previewStill {
                previewStillPanel(still)
            } else if !session.capturing {
                ThermalPlaceholder(symbol: "thermometer.medium", title: "还没有测温快照",
                                   detail: session.deviceReady ?
                                   "获取快照后，点选热像中的任意位置读取温度。" :
                                   "启动预览并连上模组，即可读取热像和逐像素温度。") {
                    if !session.deviceReady {
                        Button("前往预览", systemImage: "arrow.right", action: onPreview)
                            .buttonStyle(ThermalActionStyle())
                    }
                }
            }
        }
    }

    private func previewStillPanel(_ still: ThermalSession.PreviewStill) -> some View {
        let label = uprightOSD && orientation != .original ? still.osd?.label : nil
        let image = label == nil ? still.image : (still.osd?.cleanImage ?? still.image)
        return VStack(alignment: .leading, spacing: 13) {
            ThermalPanelTitle(title: "热像留帧", symbol: "photo")
            ThermalImageSurface(image: image, orientation: orientation)
                .frame(height: min(540, max(235, height * 0.55)))
                .frame(maxWidth: .infinity)
                .background(ThermalTheme.inset)
                .clipShape(.rect(cornerRadius: 12))
                .overlay(alignment: .bottomLeading) {
                    if let label { ThermalOSDBadge(image: label).padding(8) }
                }
                .accessibilityLabel("已保存的热像预览帧")
            if let hotspot = still.hotspot {
                TemperatureReading(title: "模组报告最高温", value: Float(hotspot.celsius), tint: ThermalTheme.accent)
            }
            Text("取得温度矩阵后可点选测温和导出 CSV。")
                .font(.subheadline)
                .foregroundStyle(ThermalTheme.muted)
            Button("导出 JPEG", systemImage: "photo") { onExport(still.jpeg, .jpeg) }
                .buttonStyle(ThermalActionStyle())
        }
        .padding(16)
        .thermalPanel()
    }

    private func snapshotPanel(_ capture: ThermalSession.Capture) -> some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack(spacing: 10) {
                ThermalPanelTitle(title: "点选测温", symbol: "scope")
                Spacer(minLength: 4)
                Text(orientation.displaySize(FusionImageSize(width: capture.data.width, height: capture.data.height)).label)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(ThermalTheme.muted)
            }
            SnapshotImage(capture: capture, orientation: orientation, uprightOSD: uprightOSD, selected: Binding(
                get: { session.selectedPoint },
                set: { session.selectedPoint = $0 }
            ))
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

    private func readings(_ snapshot: ThermalSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 13) {
            ThermalPanelTitle(title: "温度读数", symbol: "thermometer.medium")
            VStack(spacing: 8) {
                if let center = snapshot.sample(x: snapshot.width / 2, y: snapshot.height / 2) {
                    TemperatureReading(title: "中心", value: center, tint: ThermalTheme.text)
                }
                TemperatureReading(title: "最低", value: snapshot.minimum, tint: ThermalTheme.green)
                TemperatureReading(title: "平均", value: snapshot.average, tint: ThermalTheme.text)
                TemperatureReading(title: "最高", value: snapshot.maximum, tint: ThermalTheme.accent)
            }
            Divider().overlay(ThermalTheme.rule)
            Button("定位最高温", systemImage: "smallcircle.filled.circle") {
                let point = snapshot.maximumPixel
                session.selectedPoint = ThermalPoint(x: point.x, y: point.y, celsius: snapshot.maximum)
            }
            .buttonStyle(ThermalActionStyle())
            if let point = session.selectedPoint {
                let size = FusionImageSize(width: snapshot.width, height: snapshot.height)
                let coordinate = orientation.displayPixel(point.pixel, in: size)
                TemperatureReading(title: "选中点", value: point.celsius, tint: ThermalTheme.accent)
                Text("X \(coordinate.x) · Y \(coordinate.y)")
                    .font(.system(.footnote, design: .monospaced))
                    .foregroundStyle(ThermalTheme.muted)
            } else {
                Label("点按热像以查看该处温度", systemImage: "scope")
                    .font(.subheadline)
                    .foregroundStyle(ThermalTheme.muted)
            }
        }
        .padding(16)
        .thermalPanel()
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

private struct TemperatureReading: View {
    let title: String
    let value: Float
    let tint: Color

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title).font(.subheadline.weight(.medium)).foregroundStyle(ThermalTheme.muted)
            Spacer(minLength: 8)
            Text(value.formatted(.number.precision(.fractionLength(1))))
                .font(.system(.title3, design: .monospaced).weight(.semibold))
                .foregroundStyle(tint)
            Text("°C").font(.footnote.weight(.medium)).foregroundStyle(ThermalTheme.muted)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(ThermalTheme.inset, in: .rect(cornerRadius: 8))
        .accessibilityElement(children: .combine)
    }
}

private struct SnapshotImage: View {
    let capture: ThermalSession.Capture
    let orientation: ThermalOrientation
    let uprightOSD: Bool
    @Binding var selected: ThermalPoint?

    var body: some View {
        GeometryReader { geometry in
            let image = capture.image
            let matrixSize = FusionImageSize(width: capture.data.width, height: capture.data.height)
            let displayedMatrix = orientation.displaySize(matrixSize)
            let displayedImage = orientation.displaySize(FusionImageSize(width: image.width, height: image.height))
            let scale = min(geometry.size.width / CGFloat(displayedImage.width),
                            geometry.size.height / CGFloat(displayedImage.height))
            let width = CGFloat(displayedImage.width) * scale
            let height = CGFloat(displayedImage.height) * scale
            let label = uprightOSD && orientation != .original ? capture.osd?.label : nil
            ThermalImageSurface(image: image, orientation: orientation)
                .frame(width: width, height: height)
                .contentShape(Rectangle())
                .gesture(SpatialTapGesture().onEnded { tap in
                    guard width > 0, height > 0 else { return }
                    let x = min(displayedMatrix.width - 1, max(0, Int(tap.location.x * CGFloat(displayedMatrix.width) / width)))
                    let y = min(displayedMatrix.height - 1, max(0, Int(tap.location.y * CGFloat(displayedMatrix.height) / height)))
                    select(orientation.sourcePixel(FusionPixel(x: x, y: y), in: matrixSize))
                })
                .overlay(alignment: .topLeading) {
                    if let selected {
                        let point = orientation.displayPixel(selected.pixel, in: matrixSize)
                        Circle()
                            .strokeBorder(.white, lineWidth: 1.4)
                            .frame(width: 12, height: 12)
                            .foregroundStyle(.white)
                            .shadow(color: .black, radius: 2)
                            .position(x: (CGFloat(point.x) + 0.5) * width / CGFloat(displayedMatrix.width),
                                      y: (CGFloat(point.y) + 0.5) * height / CGFloat(displayedMatrix.height))
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
                .overlay(alignment: .bottomLeading) {
                    if let label { ThermalOSDBadge(image: label).padding(8) }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("热像测温图")
                .accessibilityValue(selected.map {
                    let point = orientation.displayPixel($0.pixel, in: matrixSize)
                    return "X \(point.x) · Y \(point.y) · \($0.celsius.formatted(.number.precision(.fractionLength(1)))) °C"
                } ?? "尚未选点")
                .accessibilityAction(named: Text("测量中心点")) {
                    let center = FusionPixel(x: displayedMatrix.width / 2, y: displayedMatrix.height / 2)
                    select(orientation.sourcePixel(center, in: matrixSize))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func select(_ point: FusionPixel) {
        selected = capture.data.sample(x: point.x, y: point.y).map {
            ThermalPoint(x: point.x, y: point.y, celsius: $0)
        }
    }
}
