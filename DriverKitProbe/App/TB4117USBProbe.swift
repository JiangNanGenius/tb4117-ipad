import Observation
import SwiftUI
import UIKit
import UniformTypeIdentifiers

@main
struct TB4117USBProbeApp: App {
    var body: some Scene {
        WindowGroup { ThermalWorkspace() }
    }
}

enum ThermalPage: String, CaseIterable {
    case camera, alignment, measurement, diagnostics

    var title: String {
        switch self {
        case .camera: "相机"
        case .alignment: "后摄校准"
        case .measurement: "测温快照"
        case .diagnostics: "USB 诊断"
        }
    }

    var shortTitle: String {
        switch self {
        case .camera: "相机"
        case .alignment: "校准"
        case .measurement: "测温"
        case .diagnostics: "诊断"
        }
    }

    var symbol: String {
        switch self {
        case .camera: "camera"
        case .alignment: "scope"
        case .measurement: "thermometer.medium"
        case .diagnostics: "terminal"
        }
    }
}

struct ThermalWorkspace: View {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    @Environment(\.dynamicTypeSize) private var dynamicType
    @AppStorage("tb4117.thermalOrientation") private var thermalOrientationCode: Int?
    @AppStorage("tb4117.useMountPreset") private var mountPresetPreference: Bool?
    @AppStorage("tb4117.uprightOSD") private var uprightOSD = false
    @AppStorage("tb4117.manualThermalLag") private var manualThermalLag: Int?
    @AppStorage("tb4117.automaticThermalLag") private var cachedThermalLag: Int?
    @AppStorage("tb4117.lastHardwareFlip") private var lastHardwareFlip: Int?
    @AppStorage("tb4117.fusionViewMode") private var cameraMode: CameraMode = .thermal
    @State private var page: ThermalPage
    @State private var thermalEnabled = true
    @State private var session = ThermalSession()
    @State private var controls = ThermalControlModel()
    @State private var media = CameraMedia()
    @State private var exportFile: ThermalExport?
    @State private var exporting = false
    @State private var exportError: String?

    private var useMountPreset: Binding<Bool> {
        Binding(get: { mountPresetPreference ?? hasThirteenInchDisplay }, set: { mountPresetPreference = $0 })
    }

    private var hasThirteenInchDisplay: Bool {
        UIApplication.shared.connectedScenes.contains { scene in
            guard let window = scene as? UIWindowScene, window.session.role == .windowApplication else { return false }
            let size = window.screen.nativeBounds.size
            return FusionCalibration.matchesThirteenInchDisplay(width: Int(size.width), height: Int(size.height))
        }
    }

    private var thermalOrientation: ThermalOrientation {
        thermalOrientationCode.flatMap(ThermalOrientation.init(rawValue:)) ??
            (useMountPreset.wrappedValue ? .counterclockwise : .original)
    }

    private var orientationBinding: Binding<ThermalOrientation> {
        Binding(get: { thermalOrientation }, set: { thermalOrientationCode = $0.rawValue })
    }

    private var paletteContext: FusionModulePalette.Context? {
        guard page == .camera, thermalEnabled, scenePhase == .active, session.phase == .live,
              let preview = session.previewRequest, cameraMode != .rear else { return nil }
        return .init(preview: preview, view: cameraMode == .fused ? .fusion : .thermal)
    }

    private var paletteSuspended: Bool { session.capturing || media.locked }

    init(page: ThermalPage = .camera) {
        _page = State(initialValue: page)
    }

    var body: some View {
        GeometryReader { geometry in
            let sidebar = geometry.size.width >= 970 && !dynamicType.isAccessibilitySize
            let contentWidth = geometry.size.width - (sidebar ? 208 : 0)
            HStack(spacing: 0) {
                if sidebar {
                    navigation(sidebar: true)
                        .frame(width: 207)
                    Rectangle().fill(ThermalTheme.rule).frame(width: 1)
                }
                VStack(spacing: 0) {
                    if !sidebar { compactHeader }
                    if page == .camera || page == .alignment {
                        ThermalCamera(session: session, deviceControls: controls, media: media, preferredMode: $cameraMode,
                                      orientation: orientationBinding,
                                      uprightOSD: $uprightOSD, useMountPreset: useMountPreset, running: thermalEnabled,
                                      calibrating: page == .alignment, width: contentWidth, height: geometry.size.height,
                                      onStartThermal: startThermal, onStopThermal: pauseThermal,
                                      onCalibration: { page = .alignment }, onDiagnostics: { page = .diagnostics },
                                      onFusion: { page = .camera },
                                      onSettings: openDriverSettings,
                                      onThermalSnapshot: {
                                          page = .measurement
                                          requestMeasurement()
                                      })
                            .padding(.horizontal, contentWidth >= 680 ? 22 : 12)
                            .padding(.vertical, contentWidth >= 680 ? 16 : 10)
                    } else {
                        ScrollView {
                            screen(width: contentWidth, height: geometry.size.height)
                                .frame(maxWidth: 1320)
                                .padding(.horizontal, contentWidth >= 720 ? 28 : 16)
                                .padding(.top, contentWidth >= 720 ? 26 : 19)
                                .padding(.bottom, 24)
                                .frame(maxWidth: .infinity)
                        }
                        .id(page)
                        .scrollDismissesKeyboard(.interactively)
                    }
                    if !sidebar { navigation(sidebar: false) }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(ThermalTheme.canvas.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .tint(ThermalTheme.accent)
        .onChange(of: manualThermalLag, initial: true) { _, value in session.manualFusionLag = value }
        .onChange(of: cachedThermalLag, initial: true) { _, value in session.cachedFusionLag = value }
        .onChange(of: paletteContext, initial: true) { _, context in
            controls.followCameraPalette(context, suspended: paletteSuspended)
        }
        .onChange(of: paletteSuspended) { _, suspended in
            controls.followCameraPalette(paletteContext, suspended: suspended)
        }
        .task(id: session.previewRequest) {
            if let request = session.previewRequest { await session.runPreview(request) }
        }
        .onChange(of: session.phase) { _, phase in
            if phase == .live { controls.observePreview(session.previewRequest) }
        }
        .task(id: scenePhase == .active && thermalEnabled) {
            if scenePhase == .active && thermalEnabled { await followUSBDevice() }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background {
                media.finish(reason: "切到后台，已结束录像。")
                if thermalEnabled { session.stopPreview(waitingForUSB: true) }
            }
        }
        .fileExporter(isPresented: $exporting, document: exportFile,
                      contentType: exportFile?.type ?? .jpeg,
                      defaultFilename: exportFile?.title ?? "TB4117") { result in
            if case .failure(let error) = result { exportError = error.localizedDescription }
        }
        .alert("无法导出文件", isPresented: Binding(
            get: { exportError != nil },
            set: { if !$0 { exportError = nil } }
        )) {
            Button("好", role: .cancel) { exportError = nil }
        } message: {
            Text(exportError ?? "")
        }
    }

    @ViewBuilder
    private func screen(width: CGFloat, height: CGFloat) -> some View {
        switch page {
        case .camera, .alignment:
            EmptyView()
        case .measurement:
            ThermalMeasurement(session: session, orientation: thermalOrientation, uprightOSD: uprightOSD,
                               wide: width >= 790 && !dynamicType.isAccessibilitySize,
                               height: height, onPreview: { page = .camera }, onCapture: requestMeasurement) { data, type in
                save(data, type: type, title: type == .jpeg ? "TB4117-Thermal" : "TB4117-Temperatures")
            }
        case .diagnostics:
            ThermalDiagnostics(session: session, controlReport: controls.report, onSettings: openDriverSettings)
        }
    }

    private var compactHeader: some View {
        HStack(spacing: 10) {
            brandMark
            Text("TB‑4117").font(.system(.headline, design: .monospaced).weight(.semibold))
            Spacer()
            if page == .measurement {
                ConnectionPill(phase: session.phase)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(ThermalTheme.sidebar)
        .overlay(alignment: .bottom) { Rectangle().fill(ThermalTheme.rule).frame(height: 1) }
    }

    private var brandMark: some View {
        Image("ThermalMark")
            .resizable()
            .scaledToFit()
            .frame(width: 38, height: 38)
            .clipShape(.rect(cornerRadius: 11))
            .accessibilityHidden(true)
    }

    @ViewBuilder
    private func navigation(sidebar: Bool) -> some View {
        if sidebar {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 11) {
                    brandMark
                    VStack(alignment: .leading, spacing: 3) {
                        Text("TB‑4117").font(.system(.headline, design: .monospaced).weight(.semibold))
                        Text("USB 热成像").font(.caption).foregroundStyle(ThermalTheme.subtle)
                    }
                }
                .padding(.bottom, 23)
                ForEach(ThermalPage.allCases, id: \.self) { destination in
                    navButton(for: destination, sidebar: true)
                }
                Spacer(minLength: 20)
                Rectangle().fill(ThermalTheme.rule).frame(height: 1)
                Button(action: openDriverSettings) {
                    Label("驱动设置", systemImage: "gearshape")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(ThermalTheme.muted)
                        .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .padding(17)
            .frame(maxHeight: .infinity)
            .background(ThermalTheme.sidebar)
        } else {
            HStack(spacing: 4) {
                ForEach(ThermalPage.allCases, id: \.self) { destination in
                    navButton(for: destination, sidebar: false)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(ThermalTheme.sidebar)
            .overlay(alignment: .top) { Rectangle().fill(ThermalTheme.rule).frame(height: 1) }
        }
    }

    private func navButton(for destination: ThermalPage, sidebar: Bool) -> some View {
        let selected = page == destination
        return Button {
            if page == .camera, destination != .camera { media.finish() }
            page = destination
        } label: {
            if sidebar {
                HStack(spacing: 12) {
                    Image(systemName: destination.symbol)
                        .frame(width: 22)
                        .accessibilityHidden(true)
                    Text(destination.title)
                    Spacer(minLength: 0)
                    if selected {
                        Capsule()
                            .fill(ThermalTheme.accent)
                            .frame(width: 2, height: 16)
                            .accessibilityHidden(true)
                    }
                }
                .font(.subheadline.weight(selected ? .semibold : .medium))
                .padding(.horizontal, 11)
                .frame(minHeight: 48)
            } else {
                VStack(spacing: 3) {
                    Image(systemName: destination.symbol)
                        .font(.body.weight(.medium))
                        .accessibilityHidden(true)
                    Text(destination.shortTitle)
                        .font(.caption.weight(selected ? .semibold : .medium))
                }
                .frame(maxWidth: .infinity, minHeight: 48)
            }
        }
        .buttonStyle(ThermalNavigationStyle(selected: selected))
        .accessibilityLabel(destination.title)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func startThermal() {
        thermalEnabled = true
        connectThermal()
    }

    private func pauseThermal() {
        thermalEnabled = false
        session.stopPreview()
    }

    private func connectThermal() {
        guard session.previewRequest == nil, !session.capturing else { return }
        controls.reset()
        session.startPreview()
    }

    private func followUSBDevice() async {
        var attached: UInt64?
        var consecutiveMisses = 0
        while !Task.isCancelled {
            let registry = await Task.detached(priority: .utility) {
                let result = TB4117CheckUSBRegistry()
                return (found: result.found != 0, id: result.entryID, status: result.status)
            }.value
            guard !Task.isCancelled, thermalEnabled, scenePhase == .active else { return }
            if registry.status == 0 {
                if session.recoveringUSBLink {
                    // The current preview waits for the newly registered driver after a bus reset.
                    if registry.found { attached = registry.id }
                    consecutiveMisses = 0
                    if session.phase != .connecting { session.recoveringUSBLink = false }
                } else if registry.found {
                    consecutiveMisses = 0
                    if !session.capturing, attached != registry.id {
                        if let attached, attached != 0, registry.id != 0 {
                            session.stopPreview(waitingForUSB: true)
                        }
                        attached = registry.id
                        connectThermal()
                    }
                } else if attached != nil {
                    consecutiveMisses += 1
                    if consecutiveMisses >= 2 {
                        attached = nil
                        session.stopPreview(waitingForUSB: true)
                    }
                }
            }
            try? await Task.sleep(for: .milliseconds(800))
        }
    }

    private func openDriverSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
    }

    private func requestMeasurement() {
        guard controls.operation == nil, !media.locked else { return }
        Task { await session.captureSnapshot() }
    }

    private func save(_ data: Data, type: UTType, title: String) {
        exportFile = ThermalExport(data: data, type: type, title: title)
        exporting = true
    }


}

@MainActor
@Observable
final class ThermalSession {
    enum Phase {
        case idle, connecting, live, snapshot, failed

        var title: String {
            switch self {
            case .idle: "待连接"
            case .connecting: "连接中"
            case .live: "实时取流"
            case .snapshot: "快照模式"
            case .failed: "连接异常"
            }
        }

        var tint: Color {
            switch self {
            case .idle: ThermalTheme.muted
            case .connecting, .snapshot: ThermalTheme.accent
            case .live: ThermalTheme.green
            case .failed: ThermalTheme.red
            }
        }
    }

    struct Capture: Sendable {
        let id = UUID()
        let data: ThermalSnapshot
        let image: CGImage
        var osd: ThermalOSD? = nil
    }

    struct PreviewStill {
        let image: CGImage
        let jpeg: Data
        let osd: ThermalOSD?
        let hotspot: ThermalHotspot?
    }

    private(set) var previewRequest: UUID?
    fileprivate var recoveringUSBLink = false
    private(set) var phase: Phase = .idle
    private(set) var liveFrame: CGImage?
    private var liveFrameArrival: ContinuousClock.Instant?
    private var liveFrameTime: Double?
    @ObservationIgnored private var thermalFramesForSync: [FusionFrame] = []
    private(set) var liveOSD: ThermalOSD?
    private(set) var liveJPEG: Data?
    private(set) var framesPerSecond: Double?
    private(set) var report = ""
    private static let waitingMessage = "插入 TB‑4117 后会自动连接。"
    private(set) var message = waitingMessage
    private(set) var capture: Capture?
    private(set) var previewStill: PreviewStill?
    private(set) var capturing = false
    private(set) var captureError: String?
    private(set) var snapshotReport = ""
    var synchronizationReport = ""
    var spatialReport = ""
    var thermalSourceReport = ""
    var lagProgress = FusionLagProgress.waitingForFrames
    var manualFusionLag: Int?
    var cachedFusionLag: Int?

    var deviceReady: Bool { phase == .live || phase == .snapshot }

    var appliedFusionLag: Int {
        let measured = lagProgress.milliseconds
        return min(FusionLagEstimator.maximumMilliseconds, max(0, manualFusionLag ?? measured ?? cachedFusionLag ?? 0))
    }

    func storeMeasuredLag(_ value: Int) -> Int {
        let applied: Int
        if let previous = lagProgress.milliseconds {
            let change = min(40, max(-40, value - previous))
            applied = abs(change) >= 10 ? previous + change : previous
        } else {
            applied = value
        }
        if lagProgress != .measured(applied) { lagProgress = .measured(applied) }
        return applied
    }

    var fusionFrame: FusionFrame? {
        guard let liveFrame, let liveFrameArrival else { return nil }
        return FusionFrame(image: liveFrame, arrival: liveFrameArrival, osd: liveOSD, sourceTime: liveFrameTime)
    }

    func recentThermalFramesForSync() -> [FusionFrame] {
        if !thermalFramesForSync.isEmpty { return thermalFramesForSync }
        return fusionFrame.map { [$0] } ?? []
    }

    func startPreview() {
        guard !capturing else { return }
        phase = .connecting
        recoveringUSBLink = false
        liveFrame = nil
        liveFrameArrival = nil
        liveFrameTime = nil
        thermalFramesForSync.removeAll()
        liveOSD = nil
        liveJPEG = nil
        framesPerSecond = nil
        capture = nil
        previewStill = nil
        captureError = nil
        snapshotReport = ""
        synchronizationReport = ""
        spatialReport = ""
        thermalSourceReport = ""
        lagProgress = .waitingForFrames
        report = ""
        message = "正在连接 USB 视频驱动…"
        previewRequest = UUID()
    }

    func stopPreview(waitingForUSB: Bool = false) {
        previewRequest = nil
        recoveringUSBLink = false
        liveFrame = nil
        liveFrameArrival = nil
        liveFrameTime = nil
        thermalFramesForSync.removeAll()
        liveOSD = nil
        liveJPEG = nil
        framesPerSecond = nil
        phase = .idle
        message = waitingForUSB ? Self.waitingMessage : "预览已停止。"
    }

    func runPreview(_ request: UUID) async {
        let updates = USBPreview.updates { [weak self] in
            guard let self, self.previewRequest == request else { return false }
            self.recoveringUSBLink = true
            return true
        }
        for await update in updates {
            guard !Task.isCancelled, previewRequest == request else { return }
            if let text = update.report, report != text { report = text }
            if let stateMessage = update.message, message != stateMessage { message = stateMessage }
            if let fps = update.framesPerSecond { framesPerSecond = fps }
            if let image = update.image {
                liveFrame = image
                liveFrameArrival = update.frameArrival
                liveFrameTime = update.frameTime
                liveOSD = update.osd
                liveJPEG = update.jpeg
                if let arrival = update.frameArrival {
                    thermalFramesForSync.append(FusionFrame(image: image, arrival: arrival, osd: update.osd,
                                                            sourceTime: update.frameTime))
                    if thermalFramesForSync.count > 12 { thermalFramesForSync.removeFirst() }
                }
                if phase != .live { phase = .live }
            }
            if update.finished {
                phase = update.snapshotMode ? .snapshot : .failed
                liveFrame = nil
                liveFrameArrival = nil
                liveFrameTime = nil
                thermalFramesForSync.removeAll()
                liveOSD = nil
                liveJPEG = nil
                framesPerSecond = nil
                previewRequest = nil
                return
            }
        }
    }

    @discardableResult
    func captureSnapshot() async -> Capture? {
        guard deviceReady, !capturing else { return nil }
        capturing = true
        defer { capturing = false }
        captureError = nil
        let activePreview = previewRequest
        let original = recentStill()
        let hasPreview = original != nil
        let (read, hotspot) = await Task.detached(priority: .userInitiated) { () -> (USBPreview.SnapshotRead, ThermalHotspot?) in
            var connection: UInt32 = 0
            let driver = TB4117Connect(&connection)
            defer { TB4117Close(connection) }
            guard driver.hostStatus == 0 else {
                return (USBPreview.SnapshotRead(report: String(format: "测温快照 · 连接驱动 · 0x%08X", driver.hostStatus)), nil)
            }
            let read = await USBPreview.readSnapshot(connection)
            let hotspot = read.snapshot == nil && hasPreview ? USBPreview.moduleHotspot(connection) : nil
            return (read, hotspot)
        }.value
        guard previewRequest == activePreview, deviceReady else { return nil }
        snapshotReport = read.report
        if let snapshot = read.snapshot, let image = read.image {
            let result = Capture(data: snapshot, image: image, osd: ThermalOSD.extract(from: image))
            capture = result
            previewStill = nil
            return result
        }
        captureError = read.report
        if capture == nil, let still = recentStill() ?? original {
            previewStill = PreviewStill(image: still.image, jpeg: still.jpeg, osd: still.osd, hotspot: hotspot)
        }
        return nil
    }

    private func recentStill() -> PreviewStill? {
        guard let frame = fusionFrame, FusionTiming.isRecent(frame.arrival, now: .now), let liveJPEG else { return nil }
        return PreviewStill(image: frame.image, jpeg: liveJPEG, osd: frame.osd, hotspot: nil)
    }
}

#Preview("相机") { ThermalWorkspace() }
#Preview("测温空态") { ThermalWorkspace(page: .measurement) }
#Preview("USB 诊断") { ThermalWorkspace(page: .diagnostics) }
