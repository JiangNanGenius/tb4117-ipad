import SwiftUI
import UIKit

@MainActor
struct ProbeView: View {
    @Environment(\.scenePhase) private var scene
    @Environment(\.openURL) private var openURL
    @State private var model = ProbeModel()
    @State private var frameFile: FrameFile?
    @State private var exporting = false
    @State private var feedback: String?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    preview
                    settings
                    observations
                }
                .frame(maxWidth: 780)
                .padding()
                .frame(maxWidth: .infinity)
            }
            .navigationTitle("TB4117Probe")
        }
        .onChange(of: scene, initial: true) { _, phase in
            if phase == .active { model.setActive(true) }
            if phase == .background { model.setActive(false) }
        }
        .fileExporter(isPresented: $exporting, document: frameFile, contentType: .png,
                      defaultFilename: "TB4117-\(Int(Date().timeIntervalSince1970)).png") { result in
            switch result {
            case let .success(url): feedback = "已保存 \(url.lastPathComponent)"
            case let .failure(error): feedback = "保存失败：\(error.localizedDescription)"
            }
        }
    }

    private var preview: some View {
        VStack(alignment: .leading, spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 16).fill(.black)
                if let image = model.image {
                    Image(decorative: image, scale: 1, orientation: .up)
                        .resizable()
                        .interpolation(.none)
                        .scaledToFit()
                        .accessibilityLabel("外接摄像头预览")
                } else {
                    Text(model.status)
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                        .padding()
                }
            }
            .frame(height: 320)
            .clipShape(RoundedRectangle(cornerRadius: 16))

            ViewThatFits(in: .horizontal) {
                HStack { previewActions }
                VStack(alignment: .leading) { previewActions }
            }
            if let feedback {
                Text(feedback).font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private var previewActions: some View {
        Button("保存一帧", systemImage: "square.and.arrow.down", action: exportFrame)
            .disabled(model.image == nil)
        Button("复制诊断", systemImage: "doc.on.doc") {
            UIPasteboard.general.string = model.diagnosticSummary()
            feedback = "已复制诊断"
        }
        Button("重新连接", systemImage: "arrow.clockwise") { model.retry() }
        if model.state.needsSettings {
            Button("打开设置", systemImage: "gearshape") {
                if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
            }
        }
    }

    private var settings: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("采集").font(.headline)

            if !model.state.cameras.isEmpty {
                Picker("外接摄像头", selection: Binding(
                    get: { model.state.selectedCamera?.id },
                    set: { model.selectCamera($0) }
                )) {
                    ForEach(model.state.cameras) { camera in
                        Text(camera.name).tag(Optional(camera.id))
                    }
                }
            }
            if !model.state.modes.isEmpty {
                Group {
                    Picker("输入档位", selection: Binding(
                        get: { model.state.selectedMode?.id },
                        set: { model.selectMode($0) }
                    )) {
                        ForEach(model.state.modes) { mode in
                            Text(mode.title).tag(Optional(mode.id))
                        }
                    }
                    Picker("目标帧率", selection: Binding(
                        get: { model.state.selectedRate?.id },
                        set: { model.selectRate($0) }
                    )) {
                        Text("系统默认").tag(String?.none)
                        ForEach(model.state.selectedMode?.rates ?? []) { rate in
                            Text("\(rate.title) fps").tag(Optional(rate.id))
                        }
                    }
                }
                .disabled(!model.state.acceptsModeChanges)
            }

            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 7) {
                diagnosticRow("会话状态", model.status)
                diagnosticRow("生效输入", model.state.activeMode?.title ?? "—")
                diagnosticRow("生效帧率范围", model.state.activeRate)
                diagnosticRow("输出像素格式", model.output?.formatLabel ?? "—")
                diagnosticRow("实收帧率", model.output?.rateLabel ?? "—")
                diagnosticRow("AVFoundation 丢帧", model.output.map { String($0.dropped) } ?? "—")
            }
            .font(.subheadline)
            .textSelection(.enabled)

            if !model.state.modes.isEmpty {
                DisclosureGroup("所有系统输入档位（\(model.state.modes.count)）") {
                    VStack(alignment: .leading, spacing: 9) {
                        ForEach(model.state.modes) { mode in
                            Text("\(mode.title) · \(mode.rangeLabel)")
                        }
                    }
                    .font(.footnote.monospaced())
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 8)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var observations: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("档位测试").font(.headline)
            ViewThatFits(in: .horizontal) {
                HStack { verdictButtons }
                VStack(alignment: .leading) { verdictButtons }
            }
            ForEach(model.observations.reversed()) { entry in
                Divider()
                Text(entry.verdict).font(.subheadline.weight(.semibold))
                Text(entry.input + "\n" + entry.output).font(.footnote).textSelection(.enabled)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private var verdictButtons: some View {
        Button("正常") { model.record("正常出图") }
            .disabled(model.image == nil)
        Button("花屏") { model.record("花屏") }
            .disabled(model.image == nil)
        Button("无画面") { model.record("无画面") }
            .disabled(model.state.selectedMode == nil || !model.state.acceptsModeChanges || model.image != nil)
    }

    private func diagnosticRow(_ label: String, _ value: String) -> some View {
        GridRow {
            Text(label).foregroundStyle(.secondary)
            Text(value).monospaced()
        }
    }

    private func exportFrame() {
        guard let image = model.image, let data = UIImage(cgImage: image).pngData() else {
            feedback = "无法导出当前帧"
            return
        }
        frameFile = FrameFile(data: data)
        exporting = true
    }
}

#Preview {
    ProbeView()
}
