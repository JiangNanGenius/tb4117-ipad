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

    var body: some View {
        let source = FusionImageSize(width: image.width, height: image.height)
        let display = orientation.displaySize(source)
        Image(decorative: image, scale: 1, orientation: orientation.imageOrientation)
            .resizable()
            .interpolation(.none)
            .aspectRatio(CGFloat(display.width) / CGFloat(display.height), contentMode: .fit)
    }
}

struct ThermalOSDBadge: View {
    let image: CGImage

    var body: some View {
        Image(decorative: image, scale: 1)
            .resizable()
            .interpolation(.low)
            .scaledToFit()
            .frame(height: 24)
            .clipShape(.rect(cornerRadius: 4))
            .padding(3)
            .background(ThermalTheme.inset, in: RoundedRectangle(cornerRadius: 7))
            .allowsHitTesting(false)
            .accessibilityLabel("模组温度叠字")
    }
}

struct ThermalDiagnostics: View {
    let session: ThermalSession
    let controlReport: String
    let onSettings: () -> Void
    @State private var copied = false

    private var report: String {
        let video = session.report.isEmpty ? USBPreview.installationReport() : session.report
        let signal = session.thermalSourceReport.isEmpty ? "" : "热像来源 · \(session.thermalSourceReport)"
        return [video, session.synchronizationReport, session.spatialReport, signal, session.snapshotReport, controlReport]
            .filter { !$0.isEmpty }.joined(separator: "\n")
    }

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

#Preview("相机空态") { ThermalWorkspace() }
