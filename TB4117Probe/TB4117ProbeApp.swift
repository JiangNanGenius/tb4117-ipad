import CoreGraphics
import Observation
import SwiftUI
import UIKit
import UniformTypeIdentifiers

@main
struct TB4117ProbeApp: App {
    var body: some Scene {
        WindowGroup { ProbeView() }
    }
}

@MainActor
@Observable
final class ProbeModel {
    private(set) var state = CaptureState()
    private(set) var image: CGImage?
    private(set) var output: OutputReading?
    private(set) var observations: [ModeObservation] = []
    @ObservationIgnored private var capture: CameraCapture?

    var status: String {
        if image != nil { return "正在预览" }
        if output != nil { return "收到了视频缓冲，预览转换失败" }
        return state.status
    }

    init() {
        capture = CameraCapture { [weak self] event in
            MainActor.assumeIsolated { self?.receive(event) }
        }
    }

    func setActive(_ active: Bool) { capture?.setActive(active) }
    func retry() { capture?.retry() }

    func selectCamera(_ id: String?) {
        if let id { capture?.selectCamera(id) }
    }

    func selectMode(_ index: Int?) {
        guard let index, let camera = state.selectedCamera else { return }
        capture?.selectMode(index, for: camera.id)
    }

    func selectRate(_ id: String?) {
        guard let camera = state.selectedCamera, let mode = state.selectedMode else { return }
        capture?.selectRate(id, for: camera.id, modeIndex: mode.id)
    }

    func record(_ verdict: String) {
        guard let camera = state.selectedCamera, let mode = state.selectedMode else { return }
        let requestedRate = state.selectedRate.map { "\($0.title) fps" } ?? "系统默认"
        let actualInput = state.activeMode.map { "\($0.title) · \(state.activeRate)" } ?? "未启动"
        observations.append(ModeObservation(
            camera: camera.name,
            input: "所选 \(mode.title) · \(requestedRate)；生效 \(actualInput)",
            output: output.map { "\($0.formatLabel) · \($0.rateLabel) · 丢帧 \($0.dropped)" } ?? state.status,
            verdict: verdict
        ))
    }

    func diagnosticSummary() -> String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        var lines = [
            "TB4117Probe \(version) | iPadOS \(UIDevice.current.systemVersion)",
            "时间 \(Date().formatted(.iso8601))",
            "状态 \(status)",
            "外接摄像头 \(state.cameras.map(\.name).joined(separator: ", "))",
            "当前摄像头 \(state.selectedCamera?.name ?? "—")",
            "所选输入 \(state.selectedMode?.title ?? "—") · \(state.selectedRate.map { "\($0.title) fps" } ?? "系统默认")",
            "生效输入 \(state.activeMode?.title ?? "—") · \(state.activeRate)",
            "收到的像素缓冲 \(output?.formatLabel ?? "—")",
            "实测速率 \(output?.rateLabel ?? "—") · AVFoundation 丢帧 \(output?.dropped ?? 0)",
            "系统输出像素格式列表 \(state.availableOutputs.map(fourCC).joined(separator: ", "))",
            "",
            "系统公开的采集档位"
        ]
        lines += state.modes.map { "\($0.title) · \($0.rangeLabel)" }
        if !observations.isEmpty {
            lines += ["", "档位测试记录"]
            lines += observations.map { "\($0.time.formatted(.iso8601)) | \($0.summary)" }
        }
        return lines.joined(separator: "\n")
    }

    private func receive(_ event: CameraCapture.Event) {
        switch event {
        case let .state(state, clearFrame):
            self.state = state
            if clearFrame {
                image = nil
                output = nil
            }
        case let .frame(image, output):
            self.image = image
            self.output = output
        }
    }
}

struct FrameFile: FileDocument {
    static let readableContentTypes: [UTType] = [.png]
    let data: Data

    init(data: Data) { self.data = data }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else {
            throw CocoaError(.fileReadCorruptFile)
        }
        self.data = data
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}
