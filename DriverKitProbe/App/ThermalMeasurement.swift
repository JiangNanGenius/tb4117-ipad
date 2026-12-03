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
}

struct ThermalMeasurement: View {
    let session: ThermalSession
    let wide: Bool
    let height: CGFloat
    let onPreview: () -> Void
    let onCapture: () -> Void
    let onExport: (Data, UTType) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            ThermalHeading(title: "测温快照") {
                Button(session.capture == nil ? "获取快照" : "刷新快照",
                       systemImage: session.capture == nil ? "viewfinder" : "arrow.clockwise", action: onCapture)
                    .buttonStyle(ThermalActionStyle(prominent: true))
                    .disabled(!session.deviceReady || session.capturing)
            }
            if let error = session.captureError { ThermalNotice(message: error, isError: true) }
            if session.capturing {
                ProgressView("正在从模组读取温度矩阵…")
                    .font(.subheadline)
                    .tint(ThermalTheme.accent)
                    .padding(.vertical, 5)
            }

            if let capture = session.capture {
                let layout = wide ? AnyLayout(HStackLayout(alignment: .top, spacing: 16)) :
                    AnyLayout(VStackLayout(alignment: .leading, spacing: 16))
                layout {
                    snapshotPanel(capture)
                    readings(capture.data).frame(maxWidth: wide ? 288 : .infinity)
                }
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

    private func snapshotPanel(_ capture: ThermalSession.Capture) -> some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack(spacing: 10) {
                ThermalPanelTitle(title: "点选测温", symbol: "scope")
                Spacer(minLength: 4)
                Text("\(capture.data.width) × \(capture.data.height)")
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(ThermalTheme.muted)
            }
            SnapshotImage(capture: capture, selected: Binding(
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
                TemperatureReading(title: "最低", value: snapshot.minimum, tint: ThermalTheme.green)
                TemperatureReading(title: "平均", value: snapshot.average, tint: ThermalTheme.text)
                TemperatureReading(title: "最高", value: snapshot.maximum, tint: ThermalTheme.accent)
            }
            Divider().overlay(ThermalTheme.rule)
            if let point = session.selectedPoint {
                TemperatureReading(title: "选中点", value: point.celsius, tint: ThermalTheme.accent)
                Text("X \(point.x) · Y \(point.y)")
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
    @Binding var selected: ThermalPoint?

    var body: some View {
        GeometryReader { geometry in
            let image = capture.image
            let snapshot = capture.data
            let scale = min(geometry.size.width / CGFloat(image.width), geometry.size.height / CGFloat(image.height))
            let width = CGFloat(image.width) * scale
            let height = CGFloat(image.height) * scale
            Image(decorative: image, scale: 1)
                .resizable()
                .interpolation(.none)
                .frame(width: width, height: height)
                .contentShape(Rectangle())
                .gesture(SpatialTapGesture().onEnded { tap in
                    guard width > 0, height > 0 else { return }
                    let x = min(snapshot.width - 1, max(0, Int(tap.location.x * CGFloat(snapshot.width) / width)))
                    let y = min(snapshot.height - 1, max(0, Int(tap.location.y * CGFloat(snapshot.height) / height)))
                    select(x: x, y: y)
                })
                .overlay(alignment: .topLeading) {
                    if let selected {
                        Image(systemName: "scope")
                            .font(.system(size: 23, weight: .semibold))
                            .foregroundStyle(.white)
                            .shadow(color: .black, radius: 2)
                            .position(x: (CGFloat(selected.x) + 0.5) * width / CGFloat(snapshot.width),
                                      y: (CGFloat(selected.y) + 0.5) * height / CGFloat(snapshot.height))
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("热像测温图")
                .accessibilityValue(selected.map {
                    "X \($0.x) · Y \($0.y) · \($0.celsius.formatted(.number.precision(.fractionLength(1)))) °C"
                } ?? "尚未选点")
                .accessibilityAction(named: Text("测量中心点")) {
                    select(x: snapshot.width / 2, y: snapshot.height / 2)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func select(x: Int, y: Int) {
        selected = capture.data.sample(x: x, y: y).map { ThermalPoint(x: x, y: y, celsius: $0) }
    }
}
