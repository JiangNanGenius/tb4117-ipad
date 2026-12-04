import SwiftUI

struct ThermalFusion: View {
    let session: ThermalSession
    let orientation: ThermalOrientation
    let uprightOSD: Bool
    @Binding var useMountPreset: Bool
    let height: CGFloat
    let running: Bool
    let onStartThermal: () -> Void
    let onStopThermal: () -> Void
    let onCalibration: () -> Void
    let onSettings: () -> Void
    let onSaveFusion: (CGImage) -> Void
    let onSaveThermal: () -> Void

    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("tb4117.fusionCalibration") private var savedCode = ""
    @AppStorage("tb4117.fusionOpacity") private var opacity = 0.55
    @AppStorage("tb4117.fusionEnhancement") private var enhanced = false
    @AppStorage("tb4117.automaticAlignment") private var automaticAlignment = true
    @AppStorage("tb4117.fusionViewMode") private var mode: Mode = .fused
    @State private var rearFrames: [FusionFrame] = []
    @State private var rearStatus = "正在启动 iPad 后摄…"
    @State private var rearNeedsPermission = false
    @State private var rearFailed = false
    @State private var rearRefresh = 0
    @State private var calibration: FusionCalibration?
    @State private var inferredAnchor: FusionCalibration?
    @State private var automaticFit: FusionCalibration?
    @State private var hasSearchedForAlignment = false
    @State private var adjustment = FusionAdjustment()
    @State private var showAdjustment = false
    @State private var rendered: Rendered?
    @State private var markHotspot = false
    @State private var hotspot: ThermalHotspot?
    @State private var hotspotTime: ContinuousClock.Instant?
    @State private var hotspotStatus: String?

    private enum Mode: String, CaseIterable {
        case fused = "融合"
        case rear = "后摄"
        case thermal = "热像"
    }

    private struct RenderKey: Equatable, Sendable {
        let rear: ContinuousClock.Instant
        let thermal: ContinuousClock.Instant
        let calibration: FusionCalibration
        let adjustment: FusionAdjustment
        let opacity: Double
        let enhanced: Bool
        let hotspot: ThermalHotspot?
    }

    private struct Rendered {
        let image: CGImage
        let key: RenderKey
    }

    private struct FramePair {
        let rear: FusionFrame
        let thermal: FusionFrame
    }

    private struct AlignmentRequest: Equatable {
        let connection: UUID?
        let calibration: FusionCalibration?
        let mountPreset: FusionCalibration?
        let orientation: ThermalOrientation
    }

    private var active: Bool { running && scenePhase != .background }
    private var showsFusion: Bool { active && mode == .fused && session.phase == .live }
    private var rearRequest: Int? { active && (mode == .rear || showsFusion) ? rearRefresh : nil }
    private var readsHotspot: Bool { showsFusion && markHotspot }
    private var mountPreset: FusionCalibration? { useMountPreset ? .thirteenInchMount : nil }
    private var alignmentRequest: AlignmentRequest? {
        guard showsFusion, automaticAlignment, !showAdjustment, adjustment == FusionAdjustment() else { return nil }
        return AlignmentRequest(connection: session.previewRequest, calibration: calibration,
                                mountPreset: mountPreset, orientation: orientation)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            ThermalHeading(title: "融合影像") {
                Button(running ? "暂停预览" : "继续预览", systemImage: running ? "pause.fill" : "play.fill",
                       action: running ? onStopThermal : onStartThermal)
                .buttonStyle(ThermalActionStyle(prominent: !running))
            }

            TimelineView(.periodic(from: .now, by: 0.4)) { _ in
                let now = ContinuousClock.now
                VStack(alignment: .leading, spacing: 12) {
                    if running {
                        picture(now: now)
                    } else {
                        ThermalPlaceholder(symbol: "pause", title: "预览已暂停",
                                           detail: "继续预览后会恢复当前显示模式。") { EmptyView() }
                    }
                    controls(now: now)
                }
            }
        }
        .onChange(of: savedCode, initial: true) { _, code in
            calibration = FusionCalibration.parse(code)
            adjustment = FusionAdjustment()
            clearAutomaticAlignment()
        }
        .onChange(of: session.previewRequest) { _, _ in clearAutomaticAlignment() }
        .onChange(of: useMountPreset) { _, _ in
            adjustment = FusionAdjustment()
            clearAutomaticAlignment()
        }
        .onChange(of: orientation) { _, _ in
            if calibration == nil { clearAutomaticAlignment() }
        }
        .task(id: rearRequest) {
            if rearRequest != nil { await receiveRear() } else { resetRearState() }
        }
        .task(id: showsFusion) { if showsFusion { await renderWhileRunning() } else { rendered = nil } }
        .task(id: alignmentRequest) {
            if let request = alignmentRequest { await trackAlignment(request) }
        }
        .task(id: readsHotspot) {
            if readsHotspot {
                await trackHotspot()
            } else {
                hotspot = nil
                hotspotTime = nil
                hotspotStatus = nil
            }
        }
    }

    private func picture(now: ContinuousClock.Instant) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            ZStack {
                ThermalTheme.previewBackground
                if mode == .fused, let frame = currentOutput(now) {
                    Image(decorative: frame.image, scale: 1)
                        .resizable().scaledToFit()
                        .accessibilityLabel("实时融合影像")
                } else if mode != .rear, let thermal = currentThermal(now) {
                    thermalPicture(thermal.image, osd: thermal.osd)
                        .accessibilityLabel("模组热像")
                } else if mode != .rear, session.phase == .snapshot, let capture = session.capture {
                    thermalPicture(capture.image, osd: capture.osd)
                        .accessibilityLabel("最近一次测温快照")
                } else if mode == .rear, let rear = currentRear(now) {
                    Image(decorative: rear.image, scale: 1)
                        .resizable().scaledToFit()
                        .accessibilityLabel("iPad 后摄画面")
                } else {
                    Text(mode == .rear ? rearStatus : session.message)
                        .foregroundStyle(ThermalTheme.muted)
                        .multilineTextAlignment(.center)
                        .padding(18)
                }
            }
            .frame(height: min(690, max(250, height * 0.66)))
            .frame(maxWidth: .infinity)
            .clipShape(.rect(cornerRadius: 12))

            if mode == .fused, currentOutput(now) == nil, currentThermal(now) != nil, !rearFailed {
                if currentRear(now) == nil {
                    statusRow(rearStatus) { EmptyView() }
                } else if let pair = pairedFrames(at: now) {
                    if calibrationFor(rear: pair.rear.size, thermal: pair.thermal.size) == nil {
                        alignmentStatus
                    }
                } else {
                    statusRow("正在等待相近的两路画面。") { EmptyView() }
                }
            }
            if mode != .thermal && rearFailed {
                statusRow(rearStatus) {
                    Button(rearNeedsPermission ? "相机设置" : "重试后摄") {
                        if rearNeedsPermission { onSettings() } else { restartRear() }
                    }
                    .buttonStyle(ThermalActionStyle())
                }
            }
            if mode != .rear, currentThermal(now) == nil, session.previewRequest == nil, session.phase != .idle {
                statusRow(session.message) {
                    Button("重连热像", action: onStartThermal)
                        .buttonStyle(ThermalActionStyle())
                        .disabled(session.capturing)
                    if session.phase == .failed {
                        Button("驱动设置", action: onSettings)
                            .buttonStyle(ThermalActionStyle())
                    }
                }
            }
        }
    }

    private func thermalPicture(_ image: CGImage, osd: ThermalOSD?) -> some View {
        let label = uprightOSD && orientation != .original ? osd?.label : nil
        return ThermalImageSurface(image: label == nil ? image : (osd?.cleanImage ?? image), orientation: orientation)
            .overlay(alignment: .topTrailing) {
                if let label { ThermalOSDBadge(image: label).padding(10) }
            }
    }

    private var alignmentStatus: some View {
        let message = !automaticAlignment ? "需要对齐两路画面后才能融合。" :
            hasSearchedForAlignment ? "暂时找不到足够的共同边缘，正在显示热像。" : "正在自动对齐两路画面。"
        return statusRow(message) { calibrationButton }
    }

    private func controls(now: ContinuousClock.Instant) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("显示画面", selection: $mode) {
                ForEach(Mode.allCases, id: \.self) { option in Text(option.rawValue).tag(option) }
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: 330)

            if mode == .fused {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 18) { alphaControl; saveControl(now: now) }
                    VStack(alignment: .leading, spacing: 9) { alphaControl; saveControl(now: now) }
                }
                Toggle("后摄引导增强", isOn: $enhanced)
                Toggle("标出热点", isOn: $markHotspot)
                DisclosureGroup("微调对齐", isExpanded: $showAdjustment) {
                    alignmentControls(now: now)
                }
                if let frame = currentOutput(now) {
                    let fit = frame.key.calibration
                    let source = fit == calibration ? "已保存校准" : (fit == mountPreset ? "13 英寸预置" : "自动对齐")
                    Text("融合画面 \(frame.image.width) × \(frame.image.height) · \(source)")
                        .font(.footnote.monospacedDigit())
                        .foregroundStyle(ThermalTheme.muted)
                }
                if markHotspot, let hotspot = currentHotspot(now) {
                    Text("热点 \(hotspot.celsius.formatted(.number.precision(.fractionLength(1)))) °C")
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(ThermalTheme.accent)
                } else if markHotspot, let hotspotStatus {
                    Text(hotspotStatus).font(.footnote).foregroundStyle(ThermalTheme.muted)
                }
            } else if mode == .thermal {
                saveControl(now: now)
            }
        }
        .padding(14)
        .thermalPanel()
    }

    private func alignmentControls(now: ContinuousClock.Instant) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Toggle("自动对齐", isOn: $automaticAlignment)
            Toggle("13 英寸安装预置", isOn: $useMountPreset)
            if calibration != nil || mountPreset != nil || automaticFit != nil {
                adjustmentSlider("左右移动", format: signedPercent(adjustment.horizontal), value: $adjustment.horizontal,
                                 range: -0.18...0.18)
                adjustmentSlider("上下移动", format: signedPercent(adjustment.vertical), value: $adjustment.vertical,
                                 range: -0.18...0.18)
                adjustmentSlider("大小", format: adjustment.scale.formatted(.percent.precision(.fractionLength(0))),
                                 value: $adjustment.scale, range: 0.8...1.2)
                adjustmentSlider("旋转", format: String(format: "%+.1f°", adjustment.rotation), value: $adjustment.rotation,
                                 range: -12...12)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 9) { resetAdjustment; saveAdjustment(now: now) }
                    VStack(alignment: .leading, spacing: 8) { resetAdjustment; saveAdjustment(now: now) }
                }
            }
            if let key = currentOutput(now)?.key {
                let gap = FusionTiming.gap(key.rear, key.thermal).components
                let ms = Double(gap.seconds) * 1000 + Double(gap.attoseconds) / 1e15
                Text("收帧间隔 \(ms.formatted(.number.precision(.fractionLength(0)))) ms")
                    .font(.footnote.monospacedDigit())
                    .foregroundStyle(ThermalTheme.muted)
            }
        }
        .padding(.top, 10)
    }

    private func adjustmentSlider(_ title: String, format: String, value: Binding<Double>,
                                  range: ClosedRange<Double>) -> some View {
        HStack(spacing: 10) {
            Text(title).frame(width: 64, alignment: .leading)
            Slider(value: value, in: range) { Text(title) }
            Text(format).monospacedDigit().frame(minWidth: 51, alignment: .trailing)
        }
        .font(.subheadline)
    }

    private func signedPercent(_ value: Double) -> String { String(format: "%+.1f%%", value * 100) }

    private var resetAdjustment: some View {
        Button("恢复基准对齐", systemImage: "arrow.uturn.backward") {
            adjustment = FusionAdjustment()
            automaticFit = inferredAnchor
        }
        .buttonStyle(ThermalActionStyle())
        .disabled(adjustment == FusionAdjustment() && automaticFit == inferredAnchor)
    }

    private func saveAdjustment(now: ContinuousClock.Instant) -> some View {
        Button("保存当前对齐", systemImage: "checkmark.circle") {
            guard let key = currentOutput(.now)?.key, key.adjustment == adjustment,
                  let code = adjustment.applied(to: key.calibration).code else { return }
            savedCode = code
        }
        .buttonStyle(ThermalActionStyle())
        .disabled(currentOutput(now)?.key.adjustment != adjustment ||
                  (adjustment == FusionAdjustment() &&
                   (currentOutput(now)?.key.calibration == calibration || currentOutput(now)?.key.calibration == mountPreset)))
    }

    private var alphaControl: some View {
        HStack(spacing: 9) {
            Text("热像不透明度").fixedSize(horizontal: true, vertical: false)
            Slider(value: $opacity, in: 0...1) { Text("热像不透明度") }.frame(minWidth: 105)
            Text(opacity.formatted(.percent.precision(.fractionLength(0))))
                .monospacedDigit().foregroundStyle(ThermalTheme.muted)
        }
        .font(.subheadline)
    }

    private func saveControl(now: ContinuousClock.Instant) -> some View {
        let hasFusion = mode == .fused && currentOutput(now) != nil
        let canSaveThermal = currentThermal(now) != nil || (session.phase == .snapshot && session.capture != nil)
        return Button(hasFusion ? "保存融合照片" : "保存热像", systemImage: "square.and.arrow.down") {
            if hasFusion {
                if let current = currentOutput(.now) { onSaveFusion(current.image) }
            } else if currentThermal(.now) != nil || (session.phase == .snapshot && session.capture != nil) {
                onSaveThermal()
            }
        }
        .buttonStyle(ThermalActionStyle())
        .disabled(!running || (!hasFusion && !canSaveThermal))
        .fixedSize(horizontal: true, vertical: false)
    }

    private var calibrationButton: some View {
        Button("后摄校准", systemImage: "scope", action: onCalibration)
            .buttonStyle(ThermalActionStyle())
    }

    private func statusRow<Actions: View>(_ message: String, @ViewBuilder actions: () -> Actions) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) { Text(message); actions() }
            VStack(alignment: .leading, spacing: 8) { Text(message); actions() }
        }
        .font(.subheadline)
        .foregroundStyle(ThermalTheme.muted)
    }

    private func resetRearState() {
        rearFrames = []
        rearFailed = false
        rearNeedsPermission = false
        rearStatus = "正在启动 iPad 后摄…"
    }

    private func restartRear() {
        rearRefresh += 1
    }

    private func clearAutomaticAlignment() {
        inferredAnchor = nil
        automaticFit = nil
        hasSearchedForAlignment = false
    }

    private func receiveRear() async {
        resetRearState()
        let allowed = await RearCameraFeed.requestAccess()
        guard !Task.isCancelled else { return }
        guard allowed else {
            rearStatus = "请在设置中允许访问后置摄像头。"
            rearFailed = true
            rearNeedsPermission = true
            return
        }
        for await update in RearCameraFeed.updates(minimumInterval: .milliseconds(28)) {
            guard !Task.isCancelled else { return }
            switch update {
            case .frame(let frame):
                rearFrames.append(frame)
                if rearFrames.count > 5 { rearFrames.removeFirst() }
            case .waiting(let message):
                rearFrames = []
                rearStatus = message
            case .failure(let message):
                rearFrames = []
                rearStatus = message
                rearFailed = true
            }
        }
    }

    private func currentRear(_ now: ContinuousClock.Instant) -> FusionFrame? {
        rearFrames.last { FusionTiming.isRecent($0.arrival, now: now) }
    }

    private func currentThermal(_ now: ContinuousClock.Instant) -> FusionFrame? {
        guard let frame = session.fusionFrame, FusionTiming.isRecent(frame.arrival, now: now) else { return nil }
        return frame
    }

    private func pairedFrames(at now: ContinuousClock.Instant) -> FramePair? {
        guard let thermal = currentThermal(now),
              let index = FusionTiming.closest(to: thermal.arrival, candidates: rearFrames.map(\.arrival), now: now)
        else { return nil }
        return FramePair(rear: rearFrames[index], thermal: thermal)
    }

    private func calibrationFor(rear: FusionImageSize, thermal: FusionImageSize) -> FusionCalibration? {
        [automaticFit, calibration, mountPreset].compactMap { $0 }.first { $0.matches(rear: rear, thermal: thermal) }
    }

    private func currentOutput(_ now: ContinuousClock.Instant) -> Rendered? {
        guard let rendered, showsFusion, let thermal = currentThermal(now), let rear = currentRear(now),
              rendered.key.calibration == calibrationFor(rear: rear.size, thermal: thermal.size),
              FusionTiming.isRecent(rendered.key.thermal, now: now) else { return nil }
        return rendered
    }

    private func currentHotspot(_ now: ContinuousClock.Instant) -> ThermalHotspot? {
        guard markHotspot, let hotspotTime, hotspotTime.duration(to: now) <= .seconds(2) else { return nil }
        return hotspot
    }

    private func renderWhileRunning() async {
        var previous: RenderKey?
        while !Task.isCancelled {
            let now = ContinuousClock.now
            if let pair = pairedFrames(at: now),
               let calibration = calibrationFor(rear: pair.rear.size, thermal: pair.thermal.size) {
                let rear = pair.rear
                let thermal = pair.thermal
                let key = RenderKey(rear: rear.arrival, thermal: thermal.arrival, calibration: calibration,
                                    adjustment: adjustment, opacity: min(1, max(0, opacity)),
                                    enhanced: enhanced, hotspot: currentHotspot(now))
                if key != previous {
                    let image = await Task.detached(priority: .userInitiated) {
                        FusionRenderer.render(rear: rear, thermal: thermal, calibration: key.adjustment.applied(to: calibration),
                                              opacity: key.opacity, enhanced: key.enhanced, hotspot: key.hotspot)
                    }.value
                    guard !Task.isCancelled else { return }
                    rendered = image.map { Rendered(image: $0, key: key) }
                    previous = key
                }
            } else {
                rendered = nil
                previous = nil
            }
            try? await Task.sleep(for: .milliseconds(34))
        }
    }

    private func trackAlignment(_ request: AlignmentRequest) async {
        var pending: FusionCalibration?
        var misses = 0
        while !Task.isCancelled {
            if let pair = pairedFrames(at: .now) {
                let rear = pair.rear
                let thermal = pair.thermal
                let seed = [request.calibration, request.mountPreset, inferredAnchor].compactMap { $0 }.first {
                    $0.matches(rear: rear.size, thermal: thermal.size)
                }
                let fit = await Task.detached(priority: .utility) {
                    FusionAutoRegistration.estimate(rear: rear, thermal: thermal, seed: seed,
                                                    displayAngle: request.orientation)
                }.value?.fit
                guard !Task.isCancelled, alignmentRequest == request else { return }
                if let fit {
                    misses = 0
                    if let pending, FusionAutoRegistration.fits(pending, fit) {
                        if seed == nil { inferredAnchor = fit }
                        if automaticFit == nil || automaticFit.map({ !FusionAutoRegistration.fits($0, fit) }) == true {
                            automaticFit = fit
                        }
                    }
                    pending = fit
                } else {
                    pending = nil
                    misses += 1
                    if misses >= 3 {
                        hasSearchedForAlignment = true
                        automaticFit = inferredAnchor
                    }
                }
            } else {
                pending = nil
            }
            try? await Task.sleep(for: .milliseconds(900))
        }
    }

    private func trackHotspot() async {
        hotspot = nil
        hotspotTime = nil
        hotspotStatus = "正在读取模组热点…"
        var failures = 0
        while !Task.isCancelled {
            if let thermal = currentThermal(.now), thermal.size.width * 4 == thermal.size.height * 3 {
                let requestedAt = ContinuousClock.now
                let result = await Task.detached(priority: .utility) { () -> TB4117HotspotResult in
                    var connection: UInt32 = 0
                    let driver = TB4117Connect(&connection)
                    defer { TB4117Close(connection) }
                    guard driver.hostStatus == 0 else { return TB4117HotspotResult(status: driver.hostStatus, x: 0, y: 0, temperatureTenths: 0) }
                    return TB4117QueryHotspot(connection)
                }.value
                guard !Task.isCancelled else { return }
                let celsius = Double(Int32(bitPattern: result.temperatureTenths)) / 10
                if result.status == 0, (-80...1500).contains(celsius) {
                    hotspot = ThermalHotspot(x: result.x, y: result.y, celsius: celsius)
                    hotspotTime = requestedAt
                    failures = 0
                } else if result.status != 0xE00002D5 { // kIOReturnBusy
                    failures += 1
                    if failures >= 2 || result.status == 0xE00002C7 { // kIOReturnUnsupported
                        hotspot = nil
                        hotspotTime = nil
                        hotspotStatus = "模组热点读取失败，可在测温快照中定位最高温。"
                        return
                    }
                }
            } else {
                hotspot = nil
                hotspotTime = nil
                hotspotStatus = session.phase == .live ? "当前热像尺寸不支持热点定位。" : "等待实时热像。"
            }
            try? await Task.sleep(for: .seconds(1))
        }
    }
}

#Preview("融合空态") { ThermalWorkspace(page: .fusion) }
