import SwiftUI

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
    @AppStorage("tb4117.mountAlignmentDistance") private var mountDistance = FusionMountDistance.room
    @AppStorage("tb4117.fusionViewMode") private var mode: CameraMode = .fused
    @AppStorage("tb4117.automaticThermalLag") private var automaticLag: Int?
    @AppStorage("tb4117.manualThermalLag") private var manualLag: Int?
    @AppStorage("tb4117.fusionColorStrength") private var colorStrength = 0.65
    @AppStorage("tb4117.fusionColorStyle") private var colorStyle = FusionColorStyle.amber
    @AppStorage("tb4117.microphoneEnabled") private var wantsMicrophone = false
    @AppStorage("tb4117.showCenterTemperature") private var showCenterTemperature = false
    @AppStorage("tb4117.showMaximumTemperature") private var markHotspot = false
    @AppStorage("tb4117.showModuleAnnotations") private var showModuleAnnotations = true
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
    @State private var alignmentTarget: CGPoint?
    @State private var selectingAlignmentTarget = false
    @State private var adjustment = FusionAdjustment()
    @State private var output: CameraFrame?
    @State private var lastGeometry: Geometry?
    @State private var lockedGeometry: Geometry?
    @State private var lockedLag: Int?
    @State private var showControls = false
    @State private var showAlignment = false
    @State private var exportItem: ExportItem?
    @State private var readings: USBPreview.TemperatureReadings?
    @State private var readingsTime: ContinuousClock.Instant?
    @State private var lagAttempt = 0
    @State private var appliedColorStrength: Float = 0.65
    @State private var appliedColorStyle = FusionColorStyle.amber
    @State private var temperatureRequest: UUID?
    @State private var temperatureMap: FusionTemperatureMap?
    @State private var temperatureTap: CGPoint?
    @State private var temperatureNotice: String?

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
        let showModuleAnnotations: Bool
        let colorStrength: Float
        let colorStyle: FusionColorStyle
        let grayPolarity: Float
        let hotspot: ThermalHotspot?
    }

    private struct Work: Sendable {
        let rear: FusionFrame?
        let thermal: FusionFrame?
        let geometry: Geometry?
        let mode: CameraMode
        let orientation: ThermalOrientation
        let uprightOSD: Bool
        let showModuleAnnotations: Bool
        let hotspot: ThermalHotspot?
        let colorStrength: Float
        let colorStyle: FusionColorStyle
        let grayPolarity: Float
        let live: Bool

        func render() -> CameraFrame? {
            switch mode {
            case .fused:
                guard let geometry, let rear, let thermal,
                      let image = FusionRenderer.render(rear: rear, thermal: thermal, calibration: geometry.fit,
                                                        crop: geometry.crop, strength: colorStrength, hotspot: hotspot,
                                                        style: colorStyle, grayPolarity: grayPolarity) else { return nil }
                return CameraFrame(image: image, mode: mode, time: rear.captureTime, arrival: thermal.arrival)
            case .thermal:
                guard let thermal, let image = FusionRenderer.thermalImage(thermal, orientation: orientation,
                                                                           uprightOSD: uprightOSD, hotspot: hotspot,
                                                                           showModuleAnnotations: showModuleAnnotations)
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
        let seeds: [FusionCalibration]
        let orientation: ThermalOrientation
        let focus: CGPoint?
        let grayPolarity: Float
    }

    private struct LagRequest: Equatable {
        let preview: UUID?
        let attempt: Int
    }

    private struct TemperaturePolling: Equatable {
        let preview: UUID?
        let mask: UInt32
    }

    private var active: Bool { running && scenePhase != .background }
    private var presentingLive: Bool { active && temperatureMap == nil }
    private var wantsFusion: Bool { presentingLive && mode == .fused && session.phase == .live }
    private var rearRequest: Int? { active && (mode == .rear || wantsFusion) ? rearRefresh : nil }
    private var temperaturePolling: TemperaturePolling? {
        guard presentingLive, mode != .rear, session.phase == .live, !session.capturing,
              deviceControls.operation == nil else { return nil }
        let mask = (showCenterTemperature ? UInt32(TB4117MeasureCenter) : 0) |
            (markHotspot ? UInt32(TB4117MeasureMaximum) : 0)
        return mask == 0 ? nil : TemperaturePolling(preview: session.previewRequest, mask: mask)
    }
    private var baseLag: Int { lockedLag ?? session.appliedFusionLag }
    private var lagRequest: LagRequest? {
        wantsFusion && manualLag == nil && !media.locked && temperatureRequest == nil ?
            LagRequest(preview: session.previewRequest, attempt: lagAttempt) : nil
    }
    private var currentFlip: Int? { deviceControls.flipValue ?? lastHardwareFlip }
    private var mount: FusionCalibration? {
        guard useMountPreset, !deviceControls.geometryUnconfirmed,
              mountReferenceFlip == nil || currentFlip == mountReferenceFlip else { return nil }
        return mountDistance.fit
    }
    private var savedFit: FusionCalibration? {
        guard !deviceControls.geometryUnconfirmed else { return nil }
        let reference = savedCalibrationFlip ?? mountReferenceFlip
        return reference == nil || reference == currentFlip ? calibration : nil
    }
    private var preferringNearMount: Bool { mountDistance == .near && mount != nil }
    private var preferredFits: [FusionCalibration] {
        (preferringNearMount ? [mount, savedFit] : [savedFit, mount]).compactMap { $0 }
    }
    private var alignmentRequest: AlignmentRequest? {
        guard wantsFusion, !media.locked, temperatureRequest == nil, !showAlignment, automaticAlignment,
              !deviceControls.geometryUnconfirmed, adjustment == FusionAdjustment() else { return nil }
        return AlignmentRequest(preview: session.previewRequest, seeds: preferredFits, orientation: orientation,
                                focus: alignmentTarget, grayPolarity: deviceControls.grayPolarity)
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
        .onChange(of: mountDistance) { _, _ in
            adjustment = FusionAdjustment()
            resetAlignment()
        }
        .onChange(of: automaticAlignment) { _, enabled in
            if !enabled {
                automaticFit = nil
                alignmentTarget = nil
                selectingAlignmentTarget = false
            }
        }
        .onChange(of: mode) { _, _ in
            output = nil
            clearTemperatureMap()
        }
        .onChange(of: colorStrength, initial: true) { _, value in appliedColorStrength = Float(value) }
        .onChange(of: colorStyle, initial: true) { _, value in appliedColorStyle = value }
        .onChange(of: media.phase) { _, phase in
            if phase == .idle { lockedGeometry = nil; lockedLag = nil }
        }
        .onDisappear { media.finish() }
        .task(id: rearRequest) {
            if rearRequest != nil { await receiveRear() } else { rearFrames = []; rearProblem = nil }
        }
        .task(id: presentingLive ? mode : nil) {
            if presentingLive { await presentFrames() } else { output = nil }
        }
        .task(id: alignmentRequest) {
            if let request = alignmentRequest { await trackAlignment(request) }
        }
        .task(id: lagRequest) {
            if let request = lagRequest { await trackLag(request) }
        }
        .task(id: temperatureRequest) {
            if let request = temperatureRequest { await captureTemperatureMap(request) }
        }
        .task(id: temperaturePolling) {
            readings = nil
            readingsTime = nil
            if let request = temperaturePolling { await trackTemperatures(request) }
        }
        .task(id: wantsFusion ? session.previewRequest : nil) {
            if wantsFusion { deviceControls.refreshPalette() }
        }
        .sheet(item: $exportItem) { item in
            CameraFileExport(url: item.url) { media.exportCompleted(item.url) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var header: some View {
        ThermalHeading(title: "相机") {
            if temperatureMap != nil {
                Button("恢复实时", systemImage: "play.fill", action: clearTemperatureMap)
                    .buttonStyle(ThermalActionStyle(prominent: true))
            } else {
                Button(running ? "暂停" : "继续", systemImage: running ? "pause.fill" : "play.fill",
                       action: running ? onStopThermal : onStartThermal)
                    .buttonStyle(ThermalActionStyle())
                    .disabled(media.locked || temperatureRequest != nil)
            }
        }
    }

    private func viewfinder(now: ContinuousClock.Instant) -> some View {
        ZStack {
            ThermalTheme.previewBackground
            if let map = temperatureMap {
                temperatureViewfinder(map)
            } else if let frame = currentOutput(now) {
                if selectingAlignmentTarget, frame.mode == .fused, let geometry = lastGeometry {
                    alignmentTargetView(frame, geometry: geometry)
                } else {
                    Image(decorative: frame.image, scale: 1)
                        .resizable()
                        .scaledToFit()
                        .accessibilityLabel(frame.mode == .fused ? "处理后的融合热像" : "\(frame.mode.rawValue)取景画面")
                        .accessibilityIdentifier("camera.processed-image")
                }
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
        .overlay(alignment: .topTrailing) { temperatureBadges(now) }
    }

    @ViewBuilder
    private func temperatureBadges(_ now: ContinuousClock.Instant) -> some View {
        if active, mode != .rear, showCenterTemperature || markHotspot {
            let current = recentReadings(now)
            let map = temperatureMap?.data
            let center = map.map { $0.sample(x: $0.width / 2, y: $0.height / 2) } ?? current?.center.map { Float($0) }
            let maximum = map?.maximum ?? current?.maximum.map { Float($0.celsius) }
            VStack(alignment: .trailing, spacing: 4) {
                if showCenterTemperature {
                    temperatureBadge("中心温", value: center, identifier: "camera.center-reading")
                }
                if markHotspot {
                    temperatureBadge("最高温", value: maximum, identifier: "camera.maximum-reading")
                }
            }
            .font(.footnote.monospacedDigit().weight(.semibold))
            .padding(10)
            .allowsHitTesting(false)
        }
    }

    private func temperatureBadge(_ title: String, value: Float?, identifier: String) -> some View {
        Text("\(title) \(value.map(celsius) ?? "—")")
            .foregroundStyle(.white)
            .padding(.horizontal, 9).padding(.vertical, 5)
            .background(.black.opacity(0.74), in: Capsule())
            .accessibilityIdentifier(identifier)
    }

    private func alignmentTargetView(_ frame: CameraFrame, geometry: Geometry) -> some View {
        GeometryReader { container in
            let scale = min(container.size.width / CGFloat(frame.image.width), container.size.height / CGFloat(frame.image.height))
            let width = CGFloat(frame.image.width) * scale, height = CGFloat(frame.image.height) * scale
            Image(decorative: frame.image, scale: 1)
                .resizable().frame(width: width, height: height)
                .contentShape(Rectangle())
                .gesture(SpatialTapGesture().onEnded { tap in
                    guard width > 0, height > 0 else { return }
                    let crop = geometry.crop
                    alignmentTarget = CGPoint(x: (crop.minX + tap.location.x * crop.width / width) / Double(geometry.fit.rear.width),
                                              y: (crop.minY + tap.location.y * crop.height / height) / Double(geometry.fit.rear.height))
                    automaticAlignment = true
                    selectingAlignmentTarget = false
                    session.spatialReport = "空间对齐 · 正在匹配所选目标"
                })
                .accessibilityLabel("点选要对准的目标")
                .position(x: container.size.width / 2, y: container.size.height / 2)
        }
    }

    private func temperatureViewfinder(_ map: FusionTemperatureMap) -> some View {
        GeometryReader { geometry in
            let size = map.frame.size
            let scale = min(geometry.size.width / CGFloat(size.width), geometry.size.height / CGFloat(size.height))
            let width = CGFloat(size.width) * scale, height = CGFloat(size.height) * scale
            Image(decorative: map.frame.image, scale: 1)
                .resizable()
                .frame(width: width, height: height)
                .overlay(alignment: .topLeading) {
                    if let point = temperatureTap {
                        Circle().strokeBorder(.white, lineWidth: 1.5).frame(width: 10, height: 10)
                            .shadow(color: .black, radius: 2)
                            .position(x: point.x * width, y: point.y * height)
                            .accessibilityHidden(true)
                    }
                }
                .contentShape(Rectangle())
                .gesture(SpatialTapGesture().onEnded { tap in
                    guard width > 0, height > 0 else { return }
                    let point = CGPoint(x: tap.location.x / width, y: tap.location.y / height)
                    temperatureTap = map.sample(at: point) == nil ? nil : point
                })
                .accessibilityLabel("融合测温快照")
                .position(x: geometry.size.width / 2, y: geometry.size.height / 2)
        }
    }

    private func temperatureReadout(_ map: FusionTemperatureMap) -> some View {
        let colors = map.stops.map { Color(red: Double($0.x), green: Double($0.y), blue: Double($0.z)) }
        let point = temperatureTap.flatMap { map.sample(at: $0) }
        return VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text("温度快照 · \(map.data.width)×\(map.data.height)")
                Spacer(minLength: 4)
                if let point { Text("\(celsius(point.celsius)) · X \(point.x) Y \(point.y)") }
                else { Text("点选读取温度与坐标") }
            }
            HStack(spacing: 8) {
                Text(celsius(map.data.minimum))
                Capsule().fill(.linearGradient(colors: colors, startPoint: .leading, endPoint: .trailing)).frame(height: 4)
                Text(celsius(map.data.maximum))
            }
        }
        .font(.footnote.monospacedDigit())
        .foregroundStyle(ThermalTheme.muted)
        .accessibilityIdentifier("camera.temperature-map")
    }

    private func celsius(_ value: Float) -> String {
        value.formatted(.number.precision(.fractionLength(1))) + " °C"
    }

    private func footer(now: ContinuousClock.Instant) -> some View {
        VStack(spacing: 8) {
            if selectingAlignmentTarget {
                HStack {
                    Text("点画面中要对准的主体").frame(maxWidth: .infinity, alignment: .leading)
                    Button("取消") { selectingAlignmentTarget = false }
                }
                .font(.footnote).foregroundStyle(ThermalTheme.muted)
            } else if let map = temperatureMap {
                temperatureReadout(map)
            } else if temperatureRequest != nil {
                ProgressView("正在读取温度图，请保持场景和 iPad 静止。")
                    .font(.footnote).frame(maxWidth: .infinity, alignment: .leading)
            } else if let temperatureNotice {
                HStack {
                    Text(temperatureNotice).font(.footnote).foregroundStyle(ThermalTheme.muted)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button("关闭测温提示", systemImage: "xmark") { self.temperatureNotice = nil }
                        .labelStyle(.iconOnly)
                }
            } else if let notice = media.notice {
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
            } else if wantsFusion, currentOutput(now) != nil, !media.locked {
                Text(session.manualFusionLag == nil ? session.lagProgress.description : "手动同步 · \(baseLag) ms")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .font(.footnote.monospacedDigit()).foregroundStyle(ThermalTheme.muted)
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
        .disabled(media.locked || temperatureRequest != nil)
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
            .disabled(temperatureRequest != nil || media.phase == .finishing || (media.phase == .idle && frame?.live != true))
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
            if mode != .rear {
                Toggle("中心温", isOn: $showCenterTemperature).accessibilityIdentifier("camera.center-toggle")
                Toggle("最高温", isOn: $markHotspot).accessibilityIdentifier("camera.maximum-toggle")
                Menu("模组灰阶", systemImage: "circle.lefthalf.filled") {
                    Button("白热", systemImage: "sun.max") { selectModuleGrayscale(whiteHot: true) }
                    Button("黑热", systemImage: "moon") { selectModuleGrayscale(whiteHot: false) }
                }
                .disabled(!session.deviceReady || media.locked || session.capturing || deviceControls.operation != nil)
            }
            if mode == .fused {
                Picker("融合配色", selection: $colorStyle) {
                    ForEach(FusionColorStyle.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .disabled(temperatureMap != nil || temperatureRequest != nil)
                Picker("融合上色强度", selection: $colorStrength) {
                    Text("弱").tag(0.42)
                    Text("中").tag(0.65)
                    Text("强").tag(0.85)
                }
                .disabled(temperatureMap != nil || temperatureRequest != nil)
                Button("抓取融合温度图", systemImage: "thermometer.medium") { temperatureRequest = UUID() }
                    .disabled(!wantsFusion || lastGeometry == nil || temperatureRequest != nil || session.capturing || media.locked)
                Button(manualLag == nil ? "重新自动同步" : "改用自动同步", systemImage: "timer") {
                    manualLag = nil
                    automaticLag = nil
                    session.manualFusionLag = nil
                    session.cachedFusionLag = nil
                    session.lagProgress = .waitingForFrames
                    lagAttempt += 1
                }
                .disabled(!wantsFusion || temperatureRequest != nil || media.locked)
                Button("微调对齐", systemImage: "scope") { showAlignment = true }
                    .disabled(media.locked || temperatureMap != nil || temperatureRequest != nil)
                if useMountPreset {
                    Picker("13 英寸安装距离", selection: $mountDistance) {
                        ForEach(FusionMountDistance.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    .disabled(media.locked || temperatureMap != nil || temperatureRequest != nil)
                }
                Button("点选对齐目标", systemImage: "viewfinder") {
                    selectingAlignmentTarget = true
                    adjustment = FusionAdjustment()
                }
                .disabled(media.locked || !wantsFusion || temperatureRequest != nil || lastGeometry == nil)
                if alignmentTarget != nil {
                    Button("取消目标优先", systemImage: "viewfinder.circle") { alignmentTarget = nil; automaticFit = nil }
                        .disabled(media.locked || temperatureRequest != nil)
                }
            } else if mode == .thermal {
                Picker("热像方向", selection: $orientation) {
                    ForEach(ThermalOrientation.allCases, id: \.self) { angle in Text(angle.title).tag(angle) }
                }
                .disabled(media.locked)
                Toggle("显示模组叠字与准星", isOn: $showModuleAnnotations)
                Toggle("模组温度叠字横排", isOn: $uprightOSD).disabled(!showModuleAnnotations)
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

    private func selectModuleGrayscale(whiteHot: Bool) {
        deviceControls.selectGrayscale(whiteHot: whiteHot)
        showControls = true
    }

    private var alignmentPanel: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 13) {
                ThermalPanelTitle(title: "微调对齐", symbol: "scope")
                Toggle("自动微调位置", isOn: $automaticAlignment)
                Toggle("13 英寸安装预置", isOn: $useMountPreset)
                if useMountPreset {
                    Picker("安装预置距离", selection: $mountDistance) {
                        ForEach(FusionMountDistance.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                }
                alignmentSlider("左右", value: $adjustment.horizontal, range: -0.35...0.35)
                alignmentSlider("上下", value: $adjustment.vertical, range: -0.35...0.35)
                alignmentSlider("比例", value: $adjustment.scale, range: 0.8...1.2)
                alignmentSlider("旋转", value: $adjustment.rotation, range: -12...12)
                HStack {
                    Button("恢复对齐") { adjustment = FusionAdjustment(); automaticFit = nil }
                    Button("保存对齐") {
                        if let code = lastGeometry?.fit.code {
                            savedCalibrationFlip = currentFlip
                            savedCode = code
                            mountDistance = .room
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
        alignmentTarget = nil
        selectingAlignmentTarget = false
        output = nil
        lastGeometry = nil
        clearTemperatureMap()
    }

    private func clearTemperatureMap() {
        temperatureRequest = nil
        temperatureMap = nil
        temperatureTap = nil
        temperatureNotice = nil
    }

    private func captureTemperatureMap(_ request: UUID) async {
        defer { if temperatureRequest == request { temperatureRequest = nil } }
        guard wantsFusion, !media.locked, let geometry = lastGeometry, let rear = recentRear(.now) else { return }
        temperatureNotice = nil
        let strength = appliedColorStrength
        let style = appliedColorStyle
        let steadiness = Task {
            while !Task.isCancelled {
                if let current = recentRear(.now) {
                    let stable = await Task.detached(priority: .utility) {
                        FusionMotionHistory.isSteady(rear, current, crop: geometry.crop)
                    }.value
                    if !stable { return false }
                }
                try? await Task.sleep(for: .milliseconds(120))
            }
            return true
        }
        let capture = await session.captureSnapshot()
        steadiness.cancel()
        let heldSteady = await steadiness.value
        guard !Task.isCancelled, temperatureRequest == request, wantsFusion else { return }
        guard let capture else {
            temperatureNotice = session.captureError ?? "模组这次未返回温度矩阵，可以重试。"
            return
        }
        guard heldSteady, let latest = recentRear(.now) else {
            temperatureNotice = "读取期间检测到画面变化。请保持场景静止后再抓取。"
            return
        }
        let rendered = await Task.detached(priority: .userInitiated) {
            guard FusionMotionHistory.isSteady(rear, latest, crop: geometry.crop) else { return (nil as FusionTemperatureMap?, false) }
            return (FusionRenderer.temperatureMap(rear: rear, data: capture.data, fit: geometry.fit,
                                                 crop: geometry.crop, strength: strength, style: style), true)
        }.value
        guard !Task.isCancelled, temperatureRequest == request, wantsFusion else { return }
        guard let map = rendered.0 else {
            temperatureNotice = rendered.1 ? "温度矩阵与当前校准尺寸不一致。" : "读取期间画面变化，请保持静止后再抓取。"
            return
        }
        temperatureMap = map
        temperatureTap = nil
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
                rearFrames.removeAll { $0.arrival.duration(to: frame.arrival) > .seconds(FusionLagEstimator.rearHistorySeconds) }
                if rearFrames.count > 44 { rearFrames.removeFirst(rearFrames.count - 44) }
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
        if let temperatureMap, active, mode == .fused { return temperatureMap.frame }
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
        return preferredFits.first { $0.matches(rear: rear.size, thermal: thermal.size) } ??
            inferred.flatMap { $0.matches(rear: rear.size, thermal: thermal.size) ? $0 : nil }
    }

    private func geometry(rear: FusionFrame, thermal: FusionFrame) -> Geometry? {
        if let lockedGeometry {
            return lockedGeometry.fit.matches(rear: rear.size, thermal: thermal.size) ? lockedGeometry : nil
        }
        guard let base = baseFit(rear: rear, thermal: thermal) else { return nil }
        let adjusted = adjustment.applied(to: base)
        let previous = lastGeometry?.base == adjusted ? lastGeometry?.crop : nil
        if let automaticFit, automaticFit.matches(rear: rear.size, thermal: thermal.size), adjustment == FusionAdjustment(),
           let crop = FusionCrop.fitted(to: automaticFit, retaining: previous) {
            return Geometry(base: adjusted, fit: automaticFit, crop: crop)
        }
        guard let crop = FusionCrop.fitted(to: adjusted, retaining: previous) else { return nil }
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
        let strength = mode == .fused ? appliedColorStrength : 0
        let style = mode == .fused ? appliedColorStyle : .module
        let polarity = mode == .fused ? deviceControls.grayPolarity : 0
        let point = markHotspot && mode != .rear ? recentReadings(now)?.maximum : nil
        let work = Work(rear: rear, thermal: mode == .thermal ? source : thermal, geometry: geometry, mode: mode,
                        orientation: orientation, uprightOSD: uprightOSD, showModuleAnnotations: showModuleAnnotations,
                        hotspot: point, colorStrength: strength,
                        colorStyle: style, grayPolarity: polarity,
                        live: mode != .thermal || thermal != nil)
        return (work, RenderKey(arrival: source.arrival, geometry: geometry, orientation: orientation,
                                uprightOSD: uprightOSD, showModuleAnnotations: showModuleAnnotations,
                                colorStrength: strength, colorStyle: style, grayPolarity: polarity,
                                hotspot: point), residual)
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
                if mode == item.mode, presentingLive, request == session.previewRequest || mode == .rear,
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
                let setting = session.manualFusionLag != nil ? "手动同步 · \(baseLag) ms" : session.lagProgress.description
                session.synchronizationReport = "\(setting) · 当前补偿 \(baseLag) ms · 配对残差 P90 \(jitter) · 未匹配 \(unmatched) · 渲染失败 \(renderDrops)"
                if let geometry = lastGeometry {
                    let crop = geometry.crop
                    let fit = geometry.fit
                    let source = fit != geometry.base ? "自动修正已应用" : (alignmentTarget != nil ? "等待目标匹配" : "基础校准")
                    session.spatialReport = String(format: "空间对齐 · %@ · X %+.1f%% Y %+.1f%% · 裁切 %.0f×%.0f",
                                                   source, fit.x * 100, fit.y * 100, crop.width, crop.height)
                }
                lastStatistics = now
            }
            try? await Task.sleep(for: .milliseconds(7))
        }
    }

    private func trackLag(_ request: LagRequest) async {
        let analysis = FusionMotionHistory()
        while !Task.isCancelled {
            let now = ContinuousClock.now
            if let rear = recentRear(now), let thermal = recentThermal(now),
               let seed = baseFit(rear: rear, thermal: thermal) {
                let fit = adjustment.applied(to: seed)
                guard let crop = (lastGeometry?.base == fit ? lastGeometry?.crop : nil) ??
                    FusionCrop.intersection(FusionTransform(fit)) else {
                    try? await Task.sleep(for: .milliseconds(45))
                    continue
                }
                let (lag, progress) = await analysis.observe(rear: rearFrames, thermal: session.recentThermalFramesForSync(),
                                                              fit: fit, crop: crop)
                guard !Task.isCancelled, lagRequest == request else { return }
                if let lag {
                    let applied = session.storeMeasuredLag(Int((lag * 1000).rounded()))
                    if session.cachedFusionLag != applied {
                        session.cachedFusionLag = applied
                        automaticLag = applied
                    }
                } else if session.lagProgress.milliseconds == nil && session.lagProgress != progress {
                    session.lagProgress = progress
                }
            }
            try? await Task.sleep(for: .milliseconds(22))
        }
    }

    private func trackAlignment(_ request: AlignmentRequest) async {
        var pending: FusionCalibration?
        var lastAccepted = ContinuousClock.now
        while !Task.isCancelled {
            let now = ContinuousClock.now
            if let thermal = recentThermal(now), let rear = matchingRear(thermal) {
                let seed = request.seeds.first { $0.matches(rear: rear.size, thermal: thermal.size) } ??
                    inferred.flatMap { $0.matches(rear: rear.size, thermal: thermal.size) ? $0 : nil }
                let fit = await Task.detached(priority: .utility) {
                    FusionAutoRegistration.estimate(rear: rear, thermal: thermal, seed: seed,
                                                    displayAngle: request.orientation, focus: request.focus,
                                                    grayPolarity: request.grayPolarity)
                }.value?.fit
                guard !Task.isCancelled, alignmentRequest == request else { return }
                if let fit {
                    if let previous = pending, FusionAutoRegistration.fits(previous, fit) {
                        if seed == nil { inferred = fit }
                        let corrected = fit != seed ? fit : nil
                        let belowUpdateThreshold = corrected.flatMap { candidate in
                            automaticFit.map { hypot($0.x - candidate.x, $0.y - candidate.y) < 0.010 }
                        } ?? false
                        if !belowUpdateThreshold, automaticFit != corrected { automaticFit = corrected }
                        lastAccepted = .now
                    }
                    pending = fit
                } else {
                    pending = nil
                    if lastAccepted.duration(to: now) >= .seconds(5) { automaticFit = nil }
                }
            }
            try? await Task.sleep(for: .milliseconds(520))
        }
    }

    private func recentReadings(_ now: ContinuousClock.Instant) -> USBPreview.TemperatureReadings? {
        guard let readingsTime, readingsTime.duration(to: now) <= .seconds(2) else { return nil }
        return readings
    }

    private func trackTemperatures(_ request: TemperaturePolling) async {
        while !Task.isCancelled {
            let result = await Task.detached(priority: .utility) {
                var connection: UInt32 = 0
                let driver = TB4117Connect(&connection)
                defer { TB4117Close(connection) }
                return driver.hostStatus == 0 ? USBPreview.temperatures(connection, mask: request.mask) : nil
            }.value
            guard !Task.isCancelled, temperaturePolling == request else { return }
            readings = result
            readingsTime = .now
            try? await Task.sleep(for: result?.hasReading == true ? .seconds(1) : .seconds(2))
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
