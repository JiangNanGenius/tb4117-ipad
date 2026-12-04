import SwiftUI
import UIKit
import UniformTypeIdentifiers

enum ThermalTheme {
    static let canvas = Color(0x101014)
    static let sidebar = Color(0x15151B)
    static let panel = Color(0x1C1C24)
    static let inset = Color(0x131318)
    static let raised = Color(0x262630)
    static let text = Color(0xF5F1F5)
    static let muted = Color(0xC1BBC7)
    static let subtle = Color(0xA39CAD)
    static let accent = Color(0xFFC08A)
    static let accentInk = Color(0x28170E)
    static let green = Color(0x9AE2C5)
    static let red = Color(0xFF9C94)
    static let rule = Color.white.opacity(0.085)

    static let previewBackground = RadialGradient(
        colors: [Color(0x2B1D29), Color(0x181720), Color(0x0E0E13)],
        center: .center, startRadius: 6, endRadius: 490
    )
}

extension Color {
    init(_ rgb: UInt32) {
        self.init(red: Double((rgb >> 16) & 255) / 255,
                  green: Double((rgb >> 8) & 255) / 255,
                  blue: Double(rgb & 255) / 255)
    }
}

extension View {
    func thermalPanel() -> some View {
        background(ThermalTheme.panel, in: .rect(cornerRadius: 18))
            .overlay { RoundedRectangle(cornerRadius: 18).strokeBorder(ThermalTheme.rule) }
    }
}

struct ThermalNavigationStyle: ButtonStyle {
    let selected: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(selected ? ThermalTheme.accent : ThermalTheme.muted)
            .background(
                ThermalTheme.accent.opacity(selected ? 0.12 : 0),
                in: .rect(cornerRadius: 11)
            )
            .opacity(configuration.isPressed ? 0.72 : 1)
            .contentShape(.rect(cornerRadius: 11))
    }
}

struct ThermalActionStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    var prominent = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(prominent ? ThermalTheme.accentInk : ThermalTheme.text)
            .multilineTextAlignment(.leading)
            .padding(.horizontal, 15)
            .padding(.vertical, 8)
            .frame(minHeight: 44)
            .background(prominent ? ThermalTheme.accent : ThermalTheme.raised, in: .rect(cornerRadius: 10))
            .overlay {
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(prominent ? .clear : ThermalTheme.rule)
            }
            .opacity(enabled ? (configuration.isPressed ? 0.73 : 1) : 0.42)
            .contentShape(.rect(cornerRadius: 10))
    }
}

struct ThermalHeading<Actions: View>: View {
    let title: String
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 16) {
                heading.fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 0)
                actions().fixedSize(horizontal: true, vertical: false)
            }
            VStack(alignment: .leading, spacing: 12) {
                heading
                actions()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var heading: some View {
        Text(title)
            .font(.largeTitle.weight(.bold))
            .foregroundStyle(ThermalTheme.text)
            .accessibilityAddTraits(.isHeader)
    }
}

struct ThermalPanelTitle: View {
    let title: String
    let symbol: String

    var body: some View {
        Label(title, systemImage: symbol)
            .font(.headline.weight(.semibold))
            .foregroundStyle(ThermalTheme.text)
            .symbolRenderingMode(.monochrome)
            .accessibilityAddTraits(.isHeader)
    }
}

struct ConnectionPill: View {
    let phase: ThermalSession.Phase

    var body: some View {
        HStack(spacing: 7) {
            Circle().fill(phase.tint).frame(width: 6, height: 6).accessibilityHidden(true)
            Text(phase.title).font(.caption.weight(.semibold))
        }
        .foregroundStyle(phase.tint)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(phase.tint.opacity(0.11), in: Capsule())
        .accessibilityElement(children: .combine)
    }
}

struct ThermalPlaceholder<Actions: View>: View {
    let symbol: String
    let title: String
    let detail: String
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        VStack(alignment: .center, spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 29, weight: .light))
                .foregroundStyle(ThermalTheme.accent)
                .frame(width: 60, height: 60)
                .background(ThermalTheme.accent.opacity(0.10), in: .rect(cornerRadius: 17))
                .accessibilityHidden(true)
            Text(title).font(.title3.weight(.semibold))
            Text(detail)
                .font(.subheadline)
                .foregroundStyle(ThermalTheme.muted)
                .frame(maxWidth: 340)
            actions()
        }
        .multilineTextAlignment(.center)
        .padding(22)
        .frame(maxWidth: .infinity, minHeight: 240)
        .thermalPanel()
    }
}

struct ThermalNotice: View {
    let message: String
    let isError: Bool

    var body: some View {
        Label(message, systemImage: isError ? "exclamationmark.circle" : "checkmark.circle")
            .font(.subheadline)
            .foregroundStyle(isError ? ThermalTheme.red : ThermalTheme.green)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(13)
            .background((isError ? ThermalTheme.red : ThermalTheme.green).opacity(0.09), in: .rect(cornerRadius: 10))
    }
}

extension ThermalOrientation {
    var title: String {
        switch self {
        case .original: "原始方向"
        case .clockwise: "向右转 90°"
        case .upsideDown: "旋转 180°"
        case .counterclockwise: "向左转 90°"
        }
    }

    var imageOrientation: Image.Orientation {
        switch self {
        case .original: .up
        case .clockwise: .right
        case .upsideDown: .down
        case .counterclockwise: .left
        }
    }
}

struct ThermalImageSurface: View {
    let image: CGImage
    let orientation: ThermalOrientation
    let osd: ThermalOSD?

    var body: some View {
        let source = FusionImageSize(width: image.width, height: image.height)
        let display = orientation.displaySize(source)
        Image(decorative: image, scale: 1, orientation: orientation.imageOrientation)
            .resizable()
            .interpolation(.none)
            .aspectRatio(CGFloat(display.width) / CGFloat(display.height), contentMode: .fit)
            .overlay {
                if let bounds = osd?.bounds {
                    GeometryReader { geometry in
                        let first = orientation.displayPixel(FusionPixel(x: bounds.x, y: bounds.y), in: source)
                        let corner = FusionPixel(x: bounds.x + bounds.width - 1, y: bounds.y + bounds.height - 1)
                        let last = orientation.displayPixel(corner, in: source)
                        let xScale = geometry.size.width / CGFloat(display.width)
                        let yScale = geometry.size.height / CGFloat(display.height)
                        ThermalTheme.inset
                            .frame(width: CGFloat(abs(last.x - first.x) + 1) * xScale,
                                   height: CGFloat(abs(last.y - first.y) + 1) * yScale)
                            .position(x: CGFloat(first.x + last.x + 1) * xScale / 2,
                                      y: CGFloat(first.y + last.y + 1) * yScale / 2)
                    }
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
            }
    }
}

struct ThermalOSDBadge: View {
    let osd: ThermalOSD

    var body: some View {
        Image(decorative: osd.glyphs, scale: 1)
            .renderingMode(.template)
            .resizable()
            .interpolation(.none)
            .scaledToFit()
            .frame(height: 15)
            .foregroundStyle(ThermalTheme.green)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(ThermalTheme.inset.opacity(0.94), in: Capsule())
            .allowsHitTesting(false)
            .accessibilityLabel("模组温度叠字")
    }
}

struct ThermalMonitor: View {
    let session: ThermalSession
    @Binding var orientation: ThermalOrientation
    @Binding var uprightOSD: Bool
    let wide: Bool
    let height: CGFloat
    let onPreview: () -> Void
    let onSettings: () -> Void
    let onDiagnostics: () -> Void
    let onSnapshot: () -> Void
    let onSave: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            ThermalHeading(title: "实时预览") {
                Button(action: onPreview) {
                    if session.previewRequest != nil {
                        Label("停止预览", systemImage: "stop.fill")
                    } else {
                        Label(session.phase == .failed ? "重试预览" : "开始预览", systemImage: "play.fill")
                    }
                }
                .buttonStyle(ThermalActionStyle(prominent: session.previewRequest == nil))
                .disabled(session.capturing && session.previewRequest == nil)
            }

            let layout = wide ? AnyLayout(HStackLayout(alignment: .top, spacing: 16)) :
                AnyLayout(VStackLayout(alignment: .leading, spacing: 16))
            layout {
                monitor
                inspector.frame(maxWidth: wide ? 248 : .infinity)
            }
        }
    }

    private var monitor: some View {
        VStack(spacing: 0) {
            Viewport(session: session, orientation: orientation, uprightOSD: uprightOSD)
                .frame(height: min(640, max(280, height * (wide ? 0.70 : 0.57))))
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 14) {
                    zoomControl.frame(width: 158)
                    Spacer(minLength: 0)
                    orientationControl.fixedSize(horizontal: true, vertical: false)
                    saveControl.fixedSize(horizontal: true, vertical: false)
                }
                VStack(alignment: .leading, spacing: 8) {
                    zoomControl
                    orientationControl
                    saveControl
                }
            }
            .padding(12)
        }
        .frame(maxWidth: .infinity)
        .thermalPanel()
        .clipShape(.rect(cornerRadius: 18))
    }

    private var orientationControl: some View {
        Menu {
            Picker("热像方向", selection: $orientation) {
                ForEach(ThermalOrientation.allCases, id: \.self) { direction in
                    Text(direction.title).tag(direction)
                }
            }
            Divider()
            Toggle("温度叠字横排", isOn: $uprightOSD)
        } label: {
            Label(orientation == .original ? "旋转画面" : orientation.title, systemImage: "rotate.right")
        }
        .buttonStyle(ThermalActionStyle())
        .accessibilityLabel("旋转画面")
        .accessibilityValue(orientation.title)
    }

    private var zoomControl: some View {
        Picker("预览缩放", selection: Binding(get: { session.zoom }, set: { session.zoom = $0 })) {
            ForEach([1, 2, 4], id: \.self) { zoom in Text("\(zoom)×").tag(zoom) }
        }
        .pickerStyle(.segmented)
        .disabled(session.liveFrame == nil)
    }

    private var saveControl: some View {
        Button(action: onSave) {
            Label("保存一帧", systemImage: "square.and.arrow.down")
        }
        .buttonStyle(ThermalActionStyle())
        .disabled(session.liveJPEG == nil)
    }

    private var inspector: some View {
        VStack(alignment: .leading, spacing: 13) {
            ThermalPanelTitle(title: "模组", symbol: "cable.connector")
            Text("TB‑4117")
                .font(.system(.title2, design: .monospaced).weight(.semibold))
            Text("USB 2BDF:0101")
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(ThermalTheme.subtle)
            Divider().overlay(ThermalTheme.rule)
            if session.phase == .live, let frame = session.liveFrame {
                let dimensions = orientation.displaySize(FusionImageSize(width: frame.width, height: frame.height))
                LabeledContent("画面尺寸", value: dimensions.label)
                LabeledContent("实收帧率", value: session.framesPerSecond.map {
                    $0.formatted(.number.precision(.fractionLength(1))) + " fps"
                } ?? "测量中")
            } else {
                Text(session.message)
                    .font(.subheadline)
                    .foregroundStyle(ThermalTheme.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if session.deviceReady {
                Button(action: onSnapshot) {
                    Label("获取测温快照", systemImage: "thermometer.medium")
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(ThermalActionStyle())
                .disabled(session.capturing)
            }
            if session.phase == .idle || session.phase == .failed {
                Button(action: onSettings) {
                    Label("打开驱动设置", systemImage: "gearshape")
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(ThermalActionStyle())
            }
            if session.phase == .failed || session.phase == .snapshot {
                Button(action: onDiagnostics) {
                    Label("查看 USB 诊断", systemImage: "terminal")
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(ThermalActionStyle())
            }
        }
        .font(.subheadline)
        .foregroundStyle(ThermalTheme.text)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(17)
        .thermalPanel()
    }
}

private struct Viewport: View {
    let session: ThermalSession
    let orientation: ThermalOrientation
    let uprightOSD: Bool

    private var osd: ThermalOSD? {
        guard uprightOSD, orientation != .original else { return nil }
        if session.liveFrame != nil { return session.liveOSD }
        return session.phase == .snapshot ? session.capture?.osd : nil
    }

    var body: some View {
        ZStack {
            ThermalTheme.previewBackground
            if let frame = session.liveFrame {
                ThermalImageSurface(image: frame, orientation: orientation, osd: osd)
                    .scaleEffect(CGFloat(session.zoom))
                    .accessibilityLabel("模组实时热像")
            } else if session.phase == .snapshot, let capture = session.capture {
                ThermalImageSurface(image: capture.image, orientation: orientation, osd: osd)
                    .accessibilityLabel("最近一次测温快照")
            } else {
                standby
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
        .overlay {
            ViewfinderCorners()
                .stroke(.white.opacity(0.24), style: StrokeStyle(lineWidth: 1, lineCap: .round))
                .padding(14)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .overlay(alignment: .topLeading) {
            ConnectionPill(phase: session.phase)
                .background(ThermalTheme.inset.opacity(0.94), in: Capsule())
                .padding(21)
        }
        .overlay(alignment: .bottomLeading) {
            if let osd { ThermalOSDBadge(osd: osd).padding(21) }
        }
    }

    private var standby: some View {
        VStack(spacing: 15) {
            ZStack {
                Circle().strokeBorder(ThermalTheme.accent.opacity(0.12)).frame(width: 122, height: 122)
                Circle().strokeBorder(ThermalTheme.accent.opacity(0.22)).frame(width: 88, height: 88)
                if session.phase == .connecting {
                    ProgressView().controlSize(.large).tint(ThermalTheme.accent)
                } else {
                    Image(systemName: session.phase == .failed ? "bolt.slash" : "viewfinder")
                        .font(.system(size: 31, weight: .light))
                        .foregroundStyle(session.phase == .idle ? ThermalTheme.accent : session.phase.tint)
                }
            }
            .accessibilityHidden(true)
            Text(standbyTitle)
                .font(.title2.weight(.semibold))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 18)
        }
        .foregroundStyle(ThermalTheme.text)
    }

    private var standbyTitle: String {
        switch session.phase {
        case .idle: "等待热像输入"
        case .connecting: "正在连接模组"
        case .live: "等待视频帧"
        case .snapshot: "等待测温快照"
        case .failed: "预览未启动"
        }
    }
}

private struct ViewfinderCorners: Shape {
    func path(in rect: CGRect) -> Path {
        let arm = min(rect.width, rect.height, 18)
        var path = Path()
        for x in [rect.minX, rect.maxX] {
            for y in [rect.minY, rect.maxY] {
                path.move(to: CGPoint(x: x, y: y + (y == rect.minY ? arm : -arm)))
                path.addLine(to: CGPoint(x: x, y: y))
                path.addLine(to: CGPoint(x: x + (x == rect.minX ? arm : -arm), y: y))
            }
        }
        return path
    }
}

struct ThermalDiagnostics: View {
    let session: ThermalSession
    let onSettings: () -> Void
    @State private var copied = false

    private var report: String { session.report.isEmpty ? USBPreview.installationReport() : session.report }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            ThermalHeading(title: "USB 诊断") {
                Button {
                    UIPasteboard.general.string = report
                    copied = true
                } label: {
                    Label(copied ? "已复制" : "复制诊断", systemImage: copied ? "checkmark" : "doc.on.doc")
                }
                .buttonStyle(ThermalActionStyle(prominent: !copied))
            }
            VStack(alignment: .leading, spacing: 13) {
                HStack(spacing: 10) {
                    ThermalPanelTitle(title: "诊断日志", symbol: "terminal")
                    Spacer(minLength: 0)
                    ConnectionPill(phase: session.phase)
                }
                if session.report.isEmpty {
                    Text("启动一次实时预览后，这里会显示 USB 协商和画面接收情况。")
                        .font(.subheadline)
                        .foregroundStyle(ThermalTheme.muted)
                }
                Text(report)
                    .font(.system(.footnote, design: .monospaced))
                    .lineSpacing(6)
                    .foregroundStyle(ThermalTheme.text)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
                    .background(ThermalTheme.inset, in: .rect(cornerRadius: 11))
            }
            .padding(17)
            .thermalPanel()

            VStack(alignment: .leading, spacing: 12) {
                ThermalPanelTitle(title: "USB 驱动", symbol: "gearshape")
                Text("在系统设置中启用本 App 的驱动，然后拔插一次模组。")
                    .font(.subheadline)
                    .foregroundStyle(ThermalTheme.muted)
                Button("打开驱动设置", systemImage: "arrow.up.right.square", action: onSettings)
                    .buttonStyle(ThermalActionStyle())
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(17)
            .thermalPanel()
        }
        .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled { copied = false }
        }
    }
}

#Preview("调参空态") { ThermalWorkspace(page: .controls) }
