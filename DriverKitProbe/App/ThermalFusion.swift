import SwiftUI

private actor CameraMotionAnalysis {
    private var history = FusionMotionHistory()

    func observe(rear: FusionFrame, thermal: FusionFrame, fit: FusionCalibration, crop: CGRect) -> Double? {
        history.observe(rear: rear, thermal: thermal, transform: FusionTransform(fit), crop: crop)
    }
}

struct ThermalCamera: View {
    let session: ThermalSession
    let deviceControls: ThermalControlModel
    let media: CameraMedia
    @Binding var orientation: ThermalOrientation
    @Binding var uprightOSD: Bool
    @Binding var useMountPreset: Bool
    let running: Bool
    let onStartThermal: () -> Void
    let onStopThermal: () -> Void
    let onCalibration: () -> Void
    let onDiagnostics: () -> Void
    let onSettings: () -> Void

    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("tb4117.fusionCalibration") private var savedCode = ""
    @AppStorage("tb4117.automaticAlignment") private var automaticAlignment = true
    @AppStorage("tb4117.fusionViewMode") private var mode: CameraMode = .fused
    @AppStorage("tb4117.automaticThermalLag") private var automaticLag: Int?
    @AppStorage("tb4117.manualThermalLag") private var manualLag: Int?
    @AppStorage("tb4117.microphoneEnabled") private var wantsMicrophone = false
    @AppStorage("tb4117.mountReferenceFlip") private var mountReferenceFlip: Int?
    @AppStorage("tb4117.savedCalibrationFlip") private var savedCalibrationFlip: Int?
    @AppStorage("tb4117.lastHardwareFlip") private var lastHardwareFlip: Int?
    @State private var rearFrames: [FusionFrame] = []
    @State private var rearProblem: String?
    @State private var rearNeedsPermission = false
    @State private var rearRefresh = 0
    @State private var calibration: FusionCalibration?
    @State private var inferred: FusionCalibration?
    @State private var automaticFit: FusionCalibration?
    @State private var adjustment = FusionAdjustment()
    @State private var output: CameraFrame?
    @State private var lastGeometry: Geometry?
    @State private var lockedGeometry: Geometry?
    @State private var lockedLag: Int?
    @State private var showControls = false
    @State private var showAlignment = false
    @State private var exportItem: ExportItem?
    @State private var markHotspot = false
    @State private var hotspot: ThermalHotspot?
    @State private var hotspotTime: ContinuousClock.Instant?
    @State private var hotspotUnavailable = false

    private struct Geometry: Equatable, Sendable {
        let base: FusionCalibration
        let fit: FusionCalibration
        let crop: CGRect
    }

    private struct RenderKey: Equatable {
        let arrival: ContinuousClock.Instant
        let geometry: Geometry?
        let orientation: ThermalOrientation
        let uprightOSD: Bool
    }

    private struct Work: Sendable {
        let rear: FusionFrame?
        let thermal: FusionFrame?
        let geometry: Geometry?
        let mode: CameraMode
        let orientation: ThermalOrientation
        let uprightOSD: Bool
        let hotspot: ThermalHotspot?
        let detail: Float
        let live: Bool

        func render() -> CameraFrame? {
            switch mode {
            case .fused:
                guard let geometry, let rear, let thermal,
                      let image = FusionRenderer.render(rear: rear, thermal: thermal, calibration: geometry.fit,
                                                        crop: geometry.crop, detail: detail, hotspot: hotspot) else { return nil }
                return CameraFrame(image: image, mode: mode, time: rear.captureTime, arrival: thermal.arrival)
            case .thermal:
                guard let thermal, let image = FusionRenderer.thermalImage(thermal, orientation: orientation, uprightOSD: uprightOSD)
                else { return nil }
                return CameraFrame(image: image, mode: mode, time: thermal.captureTime, arrival: thermal.arrival, live: live)
            case .rear:
                guard let rear else { return nil }
                return CameraFrame(image: rear.image, mode: mode, time: rear.captureTime, arrival: rear.arrival)
            }
        }
    }

    private struct ExportItem: Identifiable {
        let url: URL
        var id: URL { url }
    }

    private struct AlignmentRequest: Equatable {
        let preview: UUID?
        let calibration: FusionCalibration?
        let mount: FusionCalibration?
        let orientation: ThermalOrientation
    }

    private var active: Bool { running && scenePhase != .background }
    private var wantsFusion: Bool { active && mode == .fused && session.phase == .live }
    private var rearRequest: Int? { active && (mode == .rear || wantsFusion) ? rearRefresh : nil }
    private var needsHotspot: Bool { wantsFusion && markHotspot }
    private var baseLag: Int { min(600, max(0, lockedLag ?? manualLag ?? automaticLag ?? 0)) }
    private var currentFlip: Int? { deviceControls.flipValue ?? lastHardwareFlip }
    private var mount: FusionCalibration? {
        guard useMountPreset, !deviceControls.geometryUnconfirmed,
              mountReferenceFlip == nil || currentFlip == mountReferenceFlip else { return nil }
        return .thirteenInchMount
    }
    private var savedFit: FusionCalibration? {
        guard !deviceControls.geometryUnconfirmed else { return nil }
        let reference = savedCalibrationFlip ?? mountReferenceFlip
        return reference == nil || reference == currentFlip ? calibration : nil
    }
    private var alignmentRequest: AlignmentRequest? {
        guard wantsFusion, !media.locked, !showAlignment, automaticAlignment,
              !deviceControls.geometryUnconfirmed, adjustment == FusionAdjustment() else { return nil }
        return AlignmentRequest(preview: session.previewRequest, calibration: savedFit,
                                mount: mount, orientation: orientation)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            TimelineView(.periodic(from: .now, by: 0.2)) { _ in
                let now = ContinuousClock.now
                VStack(spacing: 9) {
                    viewfinder(now: now)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    footer(now: now)
                }
            }
        }
        .onChange(of: savedCode, initial: true) { _, code in
            calibration = FusionCalibration.parse(code)
            adjustment = FusionAdjustment()
            resetAlignment()
        }
        .onChange(of: currentFlip, initial: true) { previous, current in
            if let current {
                if mountReferenceFlip == nil { mountReferenceFlip = current }
                lastHardwareFlip = current
            }
            if let previous, previous != current { resetAlignment() }
        }
        .onChange(of: deviceControls.geometryUnconfirmed) { _, uncertain in
            if uncertain { resetAlignment() }
        }
        .onChange(of: session.previewRequest) { _, _ in
            resetAlignment()
            if mode != .rear, media.locked { media.finish(reason: "模组连接中断，已结束录像。") }
        }
        .onChange(of: useMountPreset) { _, _ in
            adjustment = FusionAdjustment()
            resetAlignment()
        }
        .onChange(of: mode) { _, _ in output = nil }
        .onChange(of: media.phase) { _, phase in
            if phase == .idle { lockedGeometry = nil; lockedLag = nil }
        }
        .onDisappear { media.finish() }
        .task(id: rearRequest) {
            if rearRequest != nil { await receiveRear() } else { rearFrames = []; rearProblem = nil }
        }
        .task(id: active) {
            if active { await presentFrames() } else { output = nil }
        }
        .task(id: alignmentRequest) {
            if let request = alignmentRequest { await trackAlignment(request) }
        }
        .task(id: wantsFusion && manualLag == nil && !media.locked) {
            if wantsFusion && manualLag == nil && !media.locked { await trackLag() }
        }
        .task(id: needsHotspot) {
            if needsHotspot { await trackHotspot() } else { hotspot = nil; hotspotUnavailable = false }
        }
        .sheet(item: $exportItem) { item in
            CameraFileExport(url: item.url) { media.exportCompleted(item.url) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var header: some View {
        ThermalHeading(title: "相机") {
            Button(running ? "暂停" : "继续", systemImage: running ? "pause.fill" : "play.fill",
                   action: running ? onStopThermal : onStartThermal)
                .buttonStyle(ThermalActionStyle())
                .disabled(media.locked)
        }
    }

    private func viewfinder(now: ContinuousClock.Instant) -> some View {
        ZStack {
            ThermalTheme.previewBackground
            if let frame = currentOutput(now) {
                Image(decorative: frame.image, scale: 1)
                    .resizable()
                    .scaledToFit()
                    .accessibilityLabel(frame.mode == .fused ? "处理后的融合热像" : "\(frame.mode.rawValue)取景画面")
                    .accessibilityIdentifier("camera.processed-image")
            } else if active, mode == .fused, let thermal = recentThermal(now) {
                ThermalImageSurface(image: thermal.image, orientation: orientation)
                    .accessibilityLabel("正在等待同步的纯热像")
            } else {
                VStack(spacing: 10) {
                    Image(systemName: running ? "viewfinder" : "pause").font(.title2)
                    Text(running ? (mode == .rear ? (rearProblem ?? "正在启动后摄…") : session.message) : "取景已暂停")
                        .multilineTextAlignment(.center)
                    if running, session.phase == .failed, mode != .rear {
                        HStack {
                            Button("重连模组", action: onStartThermal)
                            Button("驱动设置", action: onSettings)
                        }
                        .buttonStyle(ThermalActionStyle())
                    }
                }
                .foregroundStyle(ThermalTheme.muted)
                .padding()
            }
        }
        .clipShape(.rect(cornerRadius: 16))
        .overlay(alignment: .topLeading) {
            if let start = media.recordingStarted {
                Label(recordingDuration(start, now), systemImage: "record.circle.fill")
                    .font(.callout.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 11).padding(.vertical, 7)
                    .background(ThermalTheme.red.opacity(0.9), in: Capsule())
                    .padding(10)
                    .accessibilityLabel("录像计时")
            }
        }
    }

    private func footer(now: ContinuousClock.Instant) -> some View {
        VStack(spacing: 8) {
            if let notice = media.notice {
                Text(notice).font(.footnote).foregroundStyle(ThermalTheme.muted)
                    .lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("camera.capture-notice")
            } else if wantsFusion && currentOutput(now) == nil {
                HStack {
                    let message = deviceControls.geometryUnconfirmed ? "重新读取模组翻转状态后恢复融合。" :
                        rearProblem ?? "等待对齐和同步，当前显示纯热像。"
                    Text(message).font(.footnote).foregroundStyle(ThermalTheme.muted)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if rearNeedsPermission { Button("相机权限", action: onSettings) }
                    else if rearProblem != nil { Button("重试后摄") { rearRefresh += 1 } }
                    else { Button("后摄校准", action: onCalibration).disabled(media.locked) }
                }
            } else if wantsFusion, markHotspot, hotspotUnavailable {
                Text("模组热点暂不可读。").font(.footnote).foregroundStyle(ThermalTheme.muted)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 13) { modePicker; Spacer(minLength: 0); actions(now: now, compact: false) }
                VStack(spacing: 8) {
                    modePicker.frame(maxWidth: .infinity)
                    actions(now: now, compact: true).frame(maxWidth: .infinity)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .thermalPanel()
        }
    }

    private var modePicker: some View {
        Picker("取景模式", selection: $mode) {
            ForEach(CameraMode.allCases, id: \.self) { mode in Text(mode.rawValue).tag(mode) }
        }
        .pickerStyle(.segmented)
        .frame(minWidth: 165, idealWidth: 245, maxWidth: 300)
        .disabled(media.locked)
        .accessibilityIdentifier("camera.mode")
    }

    private func actions(now: ContinuousClock.Instant, compact: Bool) -> some View {
        let frame = currentOutput(now)
        return HStack(spacing: compact ? 7 : 9) {
            Button {
                if let frame = currentOutput(.now) { media.takePhoto(frame) }
            } label: {
                actionLabel("拍照", symbol: "camera", compact: compact)
            }
            .buttonStyle(ThermalActionStyle(prominent: true))
            .disabled(frame == nil || media.takingPhoto)
            .accessibilityIdentifier("camera.photo")

            Button {
                if media.phase == .starting || media.phase == .recording { media.finish() }
                else if let frame = currentOutput(.now), frame.live {
                    lockedGeometry = lastGeometry
                    lockedLag = baseLag
                    media.start(frame, microphone: wantsMicrophone)
                }
            } label: {
                let active = media.phase == .recording || media.phase == .starting
                let title = media.phase == .finishing ? "保存中" : (active ? "停止" : "录像")
                actionLabel(title, symbol: active ? "stop.circle.fill" : "record.circle", compact: compact)
                    .foregroundStyle(media.phase == .recording ? ThermalTheme.red : ThermalTheme.text)
            }
            .buttonStyle(ThermalActionStyle())
            .disabled(media.phase == .finishing || (media.phase == .idle && frame?.live != true))
            .accessibilityIdentifier("camera.record")

            Button {
                showControls.toggle()
            } label: { actionLabel("调参", symbol: "slider.horizontal.3", compact: compact) }
                .buttonStyle(ThermalActionStyle())
                .accessibilityIdentifier("camera.controls")
                .popover(isPresented: $showControls, arrowEdge: .bottom) {
                    ThermalControls(model: deviceControls, deviceReady: session.deviceReady, busy: session.capturing,
                                    recording: media.locked) {
                        showControls = false
                        onDiagnostics()
                    }
                    .presentationCompactAdaptation(.sheet)
                    .presentationDetents([.medium, .large])
                }

            cameraMenu(compact: compact)
        }
    }

    private func actionLabel(_ title: String, symbol: String, compact: Bool) -> some View {
        Label(title, systemImage: symbol)
            .labelStyle(compact ? AnyCameraLabelStyle.icon : AnyCameraLabelStyle.title)
            .fixedSize(horizontal: true, vertical: false)
            .accessibilityLabel(title)
    }

    private func cameraMenu(compact: Bool) -> some View {
        Menu {
            Toggle("麦克风录音", isOn: $wantsMicrophone).disabled(media.locked)
            if mode == .fused {
                Toggle("标出模组热点", isOn: $markHotspot)
                Button("微调对齐", systemImage: "scope") { showAlignment = true }.disabled(media.locked)
            } else if mode == .thermal {
                Picker("热像方向", selection: $orientation) {
                    ForEach(ThermalOrientation.allCases, id: \.self) { angle in Text(angle.title).tag(angle) }
                }
                .disabled(media.locked)
                Toggle("温度叠字横排", isOn: $uprightOSD)
            }
            if !media.exportURLs.isEmpty {
                Menu("存到文件", systemImage: "folder") {
                    ForEach(media.exportURLs, id: \.self) { url in
                        Button(url.lastPathComponent) { exportItem = ExportItem(url: url) }
                    }
                }
            }
        } label: {
            actionLabel("相机设置", symbol: wantsMicrophone ? "mic" : "ellipsis.circle", compact: compact)
        }
        .buttonStyle(ThermalActionStyle())
        .accessibilityIdentifier("camera.options")
        .popover(isPresented: $showAlignment, arrowEdge: .bottom) {
            alignmentPanel.presentationCompactAdaptation(.sheet)
                .presentationDetents([.medium, .large])
        }
    }

    private var alignmentPanel: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 13) {
                ThermalPanelTitle(title: "微调对齐", symbol: "scope")
                Toggle("自动微调位置", isOn: $automaticAlignment)
                Toggle("13 英寸安装预置", isOn: $useMountPreset)
                alignmentSlider("左右", value: $adjustment.horizontal, range: -0.18...0.18)
                alignmentSlider("上下", value: $adjustment.vertical, range: -0.18...0.18)
                alignmentSlider("比例", value: $adjustment.scale, range: 0.8...1.2)
                alignmentSlider("旋转", value: $adjustment.rotation, range: -12...12)
                HStack {
                    Button("恢复对齐") { adjustment = FusionAdjustment(); automaticFit = nil }
                    Button("保存对齐") {
                        if let code = lastGeometry?.fit.code {
                            savedCalibrationFlip = currentFlip
                            savedCode = code
                        }
                    }
                    .disabled(lastGeometry == nil)
                }
                .buttonStyle(ThermalActionStyle())
            }
            .padding(18)
        }
        .frame(idealWidth: 410, minHeight: 310, idealHeight: 450)
        .background(ThermalTheme.canvas)
    }

    private func alignmentSlider(_ title: String, value: Binding<Double>, range: ClosedRange<Double>) -> some View {
        HStack(spacing: 8) {
            Text(title).frame(width: 42, alignment: .leading)
            Slider(value: value, in: range) { Text(title) }
            Text(value.wrappedValue.formatted(.number.precision(.fractionLength(2))))
                .monospacedDigit().frame(minWidth: 44, alignment: .trailing)
        }
        .font(.subheadline)
        .disabled(lastGeometry == nil)
    }

    private func recordingDuration(_ start: ContinuousClock.Instant, _ now: ContinuousClock.Instant) -> String {
        let seconds = max(0, start.duration(to: now).components.seconds)
        return String(format: "%02lld:%02lld", seconds / 60, seconds % 60)
    }

    private func resetAlignment() {
        inferred = nil
        automaticFit = nil
        output = nil
        lastGeometry = nil
    }

    private func receiveRear() async {
        rearFrames = []
        rearProblem = nil
        rearNeedsPermission = false
        let allowed = await RearCameraFeed.requestAccess()
        guard !Task.isCancelled else { return }
        if !allowed {
            rearNeedsPermission = true
            rearProblem = "请允许访问 iPad 后摄。"
            return
        }
        for await update in RearCameraFeed.updates(minimumInterval: .milliseconds(26)) {
            guard !Task.isCancelled else { return }
            switch update {
            case .frame(let frame):
                if rearProblem != nil { rearProblem = nil }
                rearFrames.append(frame)
                rearFrames.removeAll { $0.arrival.duration(to: frame.arrival) > .seconds(1) }
                if rearFrames.count > 32 { rearFrames.removeFirst(rearFrames.count - 32) }
            case .failure(let detail), .waiting(let detail):
                rearFrames = []
                rearProblem = detail
            }
        }
    }

    private func recentRear(_ now: ContinuousClock.Instant) -> FusionFrame? {
        rearFrames.last { $0.arrival.duration(to: now) <= .milliseconds(260) }
    }

    private func recentThermal(_ now: ContinuousClock.Instant) -> FusionFrame? {
        guard let raw = session.fusionFrame, raw.arrival.duration(to: now) <= .milliseconds(250) else { return nil }
        return raw
    }

    private func currentOutput(_ now: ContinuousClock.Instant) -> CameraFrame? {
        guard active, let output, mode == output.mode else { return nil }
        if !output.live { return session.phase == .snapshot ? output : nil }
        return output.arrival.duration(to: now) <= .milliseconds(250) ? output : nil
    }

    private func matchingRear(_ thermal: FusionFrame) -> FusionFrame? {
        guard let index = FusionLagEstimator.nearest(to: thermal.captureTime, rearTimes: rearFrames.map(\.captureTime),
                                                    lag: Double(baseLag) / 1000) else { return nil }
        return rearFrames[index]
    }

    private func baseFit(rear: FusionFrame, thermal: FusionFrame) -> FusionCalibration? {
        guard !deviceControls.geometryUnconfirmed else { return nil }
        return [savedFit, mount, inferred].compactMap { $0 }.first { $0.matches(rear: rear.size, thermal: thermal.size) }
    }

    private func geometry(rear: FusionFrame, thermal: FusionFrame) -> Geometry? {
        if let lockedGeometry {
            return lockedGeometry.fit.matches(rear: rear.size, thermal: thermal.size) ? lockedGeometry : nil
        }
        guard let base = baseFit(rear: rear, thermal: thermal) else { return nil }
        let adjusted = adjustment.applied(to: base)
        let sameBase = lastGeometry?.base == adjusted
        guard let crop = (sameBase ? lastGeometry?.crop : nil) ?? FusionCrop.intersection(FusionTransform(adjusted))
        else { return nil }
        if let automaticFit, automaticFit.matches(rear: rear.size, thermal: thermal.size), adjustment == FusionAdjustment(),
           FusionCrop.contains(crop, in: FusionTransform(automaticFit)) {
            return Geometry(base: adjusted, fit: automaticFit, crop: crop)
        }
        return Geometry(base: adjusted, fit: adjusted, crop: crop)
    }

    private func work(at now: ContinuousClock.Instant, still: FusionFrame?) -> (Work, RenderKey, Double?)? {
        let thermal = recentThermal(now)
        let rear: FusionFrame?
        let geometry: Geometry?
        let residual: Double?
        let mode = self.mode
        let source: FusionFrame
        switch mode {
        case .fused:
            guard let thermal, let matched = matchingRear(thermal), let fit = self.geometry(rear: matched, thermal: thermal)
            else { return nil }
            source = thermal
            rear = matched
            geometry = fit
            residual = abs(thermal.captureTime - Double(baseLag) / 1000 - matched.captureTime)
        case .rear:
            guard let visible = recentRear(now) else { return nil }
            source = visible
            rear = visible
            geometry = nil
            residual = nil
        case .thermal:
            guard let visible = thermal ?? still else { return nil }
            source = visible
            rear = nil
            geometry = nil
            residual = nil
        }
        let detail = Float(1 - min(0.7, (residual ?? 0) * 13))
        let point = hotspotTime.map { $0.duration(to: now) < .seconds(2) } == true && markHotspot ? hotspot : nil
        let work = Work(rear: rear, thermal: mode == .thermal ? source : thermal, geometry: geometry, mode: mode,
                        orientation: orientation, uprightOSD: uprightOSD, hotspot: point, detail: detail,
                        live: mode != .thermal || thermal != nil)
        return (work, RenderKey(arrival: source.arrival, geometry: geometry, orientation: orientation, uprightOSD: uprightOSD), residual)
    }

    private func presentFrames() async {
        var last: RenderKey?
        var lastMode = mode
        var lastSnapshot: CGImage?
        var still: FusionFrame?
        var lastStatistics = ContinuousClock.now
        var residuals: [Double] = []
        var countedThermal: ContinuousClock.Instant?
        var unmatched = 0
        var renderDrops = 0
        while !Task.isCancelled {
            let now = ContinuousClock.now
            let snapshot = session.phase == .snapshot ? session.capture : nil
            if lastSnapshot !== snapshot?.image {
                lastSnapshot = snapshot?.image
                still = snapshot.map { FusionFrame(image: $0.image, arrival: .now, osd: $0.osd) }
            }
            if lastMode != mode { lastMode = mode; last = nil }
            let requested = work(at: now, still: still)
            if mode == .fused, let stamp = recentThermal(now)?.arrival, stamp != countedThermal {
                countedThermal = stamp
                if requested == nil { unmatched += 1 }
            }
            if let (item, key, residual) = requested, last != key {
                let request = session.previewRequest
                let result = await Task.detached(priority: .userInitiated) { item.render() }.value
                guard !Task.isCancelled else { return }
                if mode == item.mode, active, request == session.previewRequest || mode == .rear,
                   !(mode == .fused && deviceControls.geometryUnconfirmed) {
                    output = result
                    last = key
                    lastGeometry = item.geometry ?? lastGeometry
                    if let result {
                        media.offer(result)
                        if let residual { residuals.append(residual); if residuals.count > 120 { residuals.removeFirst() } }
                    } else {
                        renderDrops += 1
                    }
                }
            } else if requested == nil, currentOutput(now) == nil, output != nil {
                output = nil
            }
            if mode == .fused, lastStatistics.duration(to: now) >= .seconds(1) {
                let sorted = residuals.sorted()
                let jitter = sorted.isEmpty ? "—" : String(format: "%.0f ms", sorted[(sorted.count - 1) * 9 / 10] * 1000)
                let setting = manualLag != nil ? "手动" : (automaticLag != nil ? "自动" : "等待共同运动")
                session.synchronizationReport = "融合同步 · \(setting) \(baseLag) ms · 配对残差 P90 \(jitter) · 未匹配 \(unmatched) · 渲染失败 \(renderDrops)"
                lastStatistics = now
            }
            try? await Task.sleep(for: .milliseconds(7))
        }
    }

    private func trackLag() async {
        let analysis = CameraMotionAnalysis()
        while !Task.isCancelled {
            let now = ContinuousClock.now
            if let rear = recentRear(now), let thermal = recentThermal(now),
               let fit = baseFit(rear: rear, thermal: thermal),
               let crop = FusionCrop.intersection(FusionTransform(fit)) {
                let lag = await analysis.observe(rear: rear, thermal: thermal, fit: fit, crop: crop)
                guard !Task.isCancelled else { return }
                if let lag {
                    let measured = Int((lag * 1000).rounded())
                    if let previous = automaticLag {
                        let change = min(40, max(-40, measured - previous))
                        if abs(change) >= 10 { automaticLag = previous + change }
                    } else { automaticLag = measured }
                }
            }
            try? await Task.sleep(for: .milliseconds(28))
        }
    }

    private func trackAlignment(_ request: AlignmentRequest) async {
        var pending: FusionCalibration?
        var misses = 0
        while !Task.isCancelled {
            let now = ContinuousClock.now
            if let thermal = recentThermal(now), let rear = matchingRear(thermal) {
                let seed = [request.calibration, request.mount, inferred].compactMap { $0 }.first {
                    $0.matches(rear: rear.size, thermal: thermal.size)
                }
                let fit = await Task.detached(priority: .utility) {
                    FusionAutoRegistration.estimate(rear: rear, thermal: thermal, seed: seed, displayAngle: request.orientation)
                }.value?.fit
                guard !Task.isCancelled, alignmentRequest == request else { return }
                if let fit {
                    misses = 0
                    if let previous = pending, FusionAutoRegistration.fits(previous, fit) {
                        if seed == nil { inferred = fit }
                        if automaticFit.map({ !FusionAutoRegistration.fits($0, fit) }) ?? true { automaticFit = fit }
                    }
                    pending = fit
                } else {
                    pending = nil
                    misses += 1
                    if misses >= 3 { automaticFit = inferred }
                }
            }
            try? await Task.sleep(for: .milliseconds(900))
        }
    }

    private func trackHotspot() async {
        hotspot = nil
        hotspotUnavailable = false
        while !Task.isCancelled {
            let point = await Task.detached(priority: .utility) {
                var connection: UInt32 = 0
                let driver = TB4117Connect(&connection)
                defer { TB4117Close(connection) }
                return driver.hostStatus == 0 ? USBPreview.moduleHotspot(connection) : nil
            }.value
            guard !Task.isCancelled else { return }
            hotspot = point
            hotspotTime = .now
            hotspotUnavailable = point == nil
            if point == nil { return }
            try? await Task.sleep(for: .seconds(1))
        }
    }
}

private enum AnyCameraLabelStyle: LabelStyle {
    case icon, title

    @ViewBuilder
    func makeBody(configuration: Configuration) -> some View {
        switch self {
        case .icon: configuration.icon
        case .title: HStack(spacing: 6) { configuration.icon; configuration.title }
        }
    }
}
