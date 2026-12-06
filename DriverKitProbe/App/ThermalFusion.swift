import SwiftUI

struct FusionViewGeometry: Equatable, Sendable {
    let base: FusionCalibration
    let reference: FusionCalibration
    let fit: FusionCalibration
    let coverage: CGRect
    let crop: CGRect
    let source: String
}

struct FusionViewPair: Sendable {
    let rear: FusionFrame
    let thermal: FusionFrame
    let geometry: FusionViewGeometry?
    let lagMilliseconds: Int
    let residualMilliseconds: Double
}

struct ThermalCamera: View {
    private static let viewfinderHold = Duration.milliseconds(650)

    let session: ThermalSession
    let deviceControls: ThermalControlModel
    let media: CameraMedia
    @Binding var preferredMode: CameraMode
    @Binding var orientation: ThermalOrientation
    @Binding var uprightOSD: Bool
    @Binding var useMountPreset: Bool
    let running: Bool
    let calibrating: Bool
    let width: CGFloat
    let height: CGFloat
    let onStartThermal: () -> Void
    let onStopThermal: () -> Void
    let onCalibration: () -> Void
    let onDiagnostics: () -> Void
    let onFusion: () -> Void
    let onSettings: () -> Void
    let onThermalSnapshot: () -> Void

    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("tb4117.fusionCalibration") private var savedCode = ""
    @AppStorage("tb4117.manualFusionAdjustments") private var adjustmentCode = ""
    @AppStorage("tb4117.mountAlignmentDistance") private var mountDistance = FusionMountDistance.room
    @AppStorage("tb4117.mountPresetRevision") private var mountPresetRevision = 0
    @AppStorage("tb4117.automaticThermalLag") private var automaticLag: Int?
    @AppStorage("tb4117.manualThermalLag") private var manualLag: Int?
    @AppStorage("tb4117.fusionColorStrength") private var colorStrength = 0.65
    @AppStorage("tb4117.fusionColorStyle") private var colorStyle = FusionColorStyle.iron
    @AppStorage("tb4117.thermalInputPalette") private var thermalInput = ThermalInputPalette.automatic
    @AppStorage("tb4117.thermalModuleFeed") private var showOriginalThermal = true
    @AppStorage("tb4117.thermalPreviewFlip") private var thermalPreviewFlip = ThermalPreviewFlip.none
    @AppStorage("tb4117.microphoneEnabled") private var wantsMicrophone = false
    @AppStorage("tb4117.showCenterTemperature") private var showCenterTemperature = false
    @AppStorage("tb4117.showMaximumTemperature") private var markHotspot = false
    @AppStorage("tb4117.showMinimumTemperature") private var showMinimumTemperature = false
    @AppStorage("tb4117.showAverageTemperature") private var showAverageTemperature = false
    @AppStorage("tb4117.showModuleAnnotations") private var showModuleAnnotations = true
    @AppStorage("tb4117.mountReferenceFlip") private var mountReferenceFlip: Int?
    @AppStorage("tb4117.savedCalibrationFlip") private var savedCalibrationFlip: Int?
    @AppStorage("tb4117.lastHardwareFlip") private var lastHardwareFlip: Int?
    @AppStorage("tb4117.fusionDistanceProfile") private var distanceProfileCode = ""
    @AppStorage("tb4117.captureOriginals") private var captureOriginals = false
    @AppStorage("tb4117.previewBrightness") private var previewBrightness = 0.0
    @AppStorage("tb4117.previewContrast") private var previewContrast = 1.0
    @AppStorage("tb4117.cameraZoom") private var zoom = 1.0
    @AppStorage("tb4117.rearExposure") private var rearExposure = 0.0
    @State private var rearFrames: [FusionFrame] = []
    @State private var rearProblem: String?
    @State private var rearNeedsPermission = false
    @State private var rearRefresh = 0
    @State private var calibration: FusionCalibration?
    @State private var distanceProfile: FusionDistanceProfile?
    @State private var adjustments = FusionManualAdjustments()
    @State private var output: CameraFrame?
    @State private var lastGeometry: FusionViewGeometry?
    @State private var presentedPair: FusionViewPair?
    @State private var showControls = false
    @State private var settingsPage = SettingsPage.display
    @State private var showGallery = false
    @State private var rearFeed: RearCameraFeed?
    @State private var rearCapabilities: RearCameraFeed.Capabilities?
    @State private var rearTorch = false
    @State private var changingRearTorch = false
    @State private var focusMark: CGPoint?
    @State private var focusTime: ContinuousClock.Instant?
    @State private var readings: USBPreview.TemperatureReadings?
    @State private var readingsTime: ContinuousClock.Instant?
    @State private var lagAttempt = 0
    @State private var appliedColorStrength: Float = 0.65
    @State private var appliedColorStyle = FusionColorStyle.iron
    @State private var appliedLook = Look(brightness: 0, contrast: 1, zoom: 1)
    @State private var temperatureRequest: UUID?
    @State private var temperatureMap: FusionTemperatureMap?
    @State private var temperatureTap: CGPoint?
    @State private var temperatureNotice: String?

    private enum SettingsPage: String, CaseIterable {
        case display = "成像风格"
        case alignment = "对齐"
        case module = "模组模式"
        case capture = "拍摄"
    }

    private struct Look: Equatable, Sendable {
        let brightness: Double
        let contrast: Double
        let zoom: Double
    }

    private struct RenderKey: Equatable {
        let arrival: ContinuousClock.Instant
        let geometry: FusionViewGeometry?
        let orientation: ThermalOrientation
        let flip: ThermalPreviewFlip
        let uprightOSD: Bool
        let showModuleAnnotations: Bool
        let colorStrength: Float
        let colorStyle: FusionColorStyle
        let grayPolarity: Float
        let thermalInput: ThermalInputPalette
        let showOriginalThermal: Bool
        let hotspot: ThermalHotspot?
        let look: Look
        let annotations: [String]
    }

    private struct Work: Sendable {
        let rear: FusionFrame?
        let thermal: FusionFrame?
        let geometry: FusionViewGeometry?
        let mode: CameraMode
        let orientation: ThermalOrientation
        let flip: ThermalPreviewFlip
        let uprightOSD: Bool
        let showModuleAnnotations: Bool
        let hotspot: ThermalHotspot?
        let colorStrength: Float
        let colorStyle: FusionColorStyle
        let grayPolarity: Float
        let thermalInput: ThermalInputPalette
        let showOriginalThermal: Bool
        let measurement: ThermalSnapshot?
        let look: Look
        let annotations: [String]
        let live: Bool

        func render() -> CameraFrame? {
            switch mode {
            case .fused:
                guard let geometry, let rear, let thermal else { return nil }
                let signal = FusionRenderer.liveSignal(thermal, input: thermalInput, grayPolarity: grayPolarity)
                guard let image = FusionRenderer.fuse(rear: rear, thermal: thermal, signal: signal, calibration: geometry.fit,
                                                       crop: geometry.crop, strength: colorStrength, hotspot: hotspot,
                                                       style: colorStyle, guided: true) else { return nil }
                return CameraFrame(image: tune(image, zoom: 1), mode: mode, time: rear.captureTime, arrival: thermal.arrival,
                                   annotations: annotations, thermalSource: signal?.source ?? .unrecognized)
            case .thermal:
                guard let thermal else { return nil }
                let signal: ThermalSignal?
                if showOriginalThermal { signal = nil }
                else if let measurement, measurement.width == thermal.size.width, measurement.height == thermal.size.height {
                    signal = ThermalSignal.temperatures(measurement.temperatures, minimum: measurement.minimum, maximum: measurement.maximum)
                } else { signal = FusionRenderer.liveSignal(thermal, input: thermalInput, grayPolarity: grayPolarity) }
                let recolored = signal.flatMap { FusionRenderer.colorized($0, size: thermal.size, style: colorStyle) }
                guard let image = FusionRenderer.thermalImage(thermal, orientation: orientation, flip: flip,
                                                               uprightOSD: uprightOSD, hotspot: hotspot,
                                                               showModuleAnnotations: showModuleAnnotations, recolored: recolored,
                                                               brightness: look.brightness, contrast: look.contrast, zoom: look.zoom)
                else { return nil }
                return CameraFrame(image: FusionRenderer.annotated(image, with: annotations),
                                   mode: mode, time: thermal.captureTime, arrival: thermal.arrival,
                                   live: live, annotations: annotations,
                                   thermalSource: showOriginalThermal ? nil : signal?.source ?? .unrecognized)
            case .rear:
                guard let rear else { return nil }
                return CameraFrame(image: tune(rear.image, zoom: look.zoom), mode: mode, time: rear.captureTime, arrival: rear.arrival)
            }
        }

        private func tune(_ image: CGImage, zoom: Double) -> CGImage {
            let adjusted = FusionRenderer.adjusted(image, brightness: look.brightness, contrast: look.contrast, zoom: zoom)
            return FusionRenderer.annotated(adjusted, with: annotations)
        }
    }

    private struct LagRequest: Equatable {
        let preview: UUID?
        let attempt: Int
    }

    private struct TemperaturePolling: Equatable {
        let preview: UUID?
        let mask: UInt32
    }

    private struct FramePresentation: Equatable {
        let mode: CameraMode
        let mountDistance: FusionMountDistance?
        let useMountPreset: Bool
    }

    private var active: Bool { running && scenePhase != .background }
    private var look: Look { Look(brightness: previewBrightness, contrast: previewContrast, zoom: zoom) }
    private var mode: CameraMode { calibrating ? .fused : preferredMode }
    private var presentingLive: Bool { active && temperatureMap == nil }
    private var framePresentation: FramePresentation? {
        guard presentingLive else { return nil }
        return .init(mode: mode, mountDistance: mode == .fused ? mountDistance : nil,
                     useMountPreset: mode == .fused && useMountPreset)
    }
    private var wantsFusion: Bool { presentingLive && mode == .fused && session.phase == .live }
    private var rearRequest: Int? { active && (calibrating || mode == .rear || wantsFusion) ? rearRefresh : nil }
    private var temperaturePolling: TemperaturePolling? {
        guard presentingLive, mode != .rear, session.phase == .live, !session.capturing,
              deviceControls.channel?.status == 0, deviceControls.operation == nil else { return nil }
        let mask = (showCenterTemperature ? UInt32(TB4117MeasureCenter) : 0) |
            (markHotspot ? UInt32(TB4117MeasureMaximum) : 0)
        return mask == 0 ? nil : TemperaturePolling(preview: session.previewRequest, mask: mask)
    }
    private var baseLag: Int { session.appliedFusionLag }
    private var lagRequest: LagRequest? {
        wantsFusion && manualLag == nil && temperatureRequest == nil ?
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
    private var applicableProfile: FusionDistanceProfile? {
        guard let distanceProfile, savedFit == distanceProfile.far.fit else { return nil }
        return distanceProfile
    }

    var body: some View {
        Group {
            if calibrating {
                ScrollView {
                    ThermalAlignment(session: session, width: width, height: height, mountDistance: $mountDistance,
                                     orientation: orientation, uprightOSD: uprightOSD, hardwareFlip: currentFlip, running: running,
                                     interpretThermalInput: interpretThermalInput,
                                     pair: presentedPair, processed: output, latestRear: rearFrames.last,
                                     rearProblem: rearProblem, needsPermission: rearNeedsPermission,
                                     onStartThermal: onStartThermal, onSettings: onSettings,
                                     onFusion: { preferredMode = .fused; onFusion() })
                        .frame(maxWidth: 1320)
                        .frame(maxWidth: .infinity)
                }
                .scrollDismissesKeyboard(.interactively)
            } else {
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
            }
        }
        .onChange(of: savedCode, initial: true) { _, code in
            calibration = FusionCalibration.parse(code)
            resetAlignment()
        }
        .onChange(of: distanceProfileCode, initial: true) { _, code in
            distanceProfile = FusionDistanceProfile.parse(code)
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
        .onChange(of: useMountPreset, initial: true) { _, enabled in
            if enabled { selectUpdatedPreset() }
            resetAlignment()
        }
        .onChange(of: mountDistance) { _, _ in
            resetAlignment()
        }
        .onChange(of: adjustmentCode, initial: true) { _, code in
            adjustments = FusionManualAdjustments.parse(code)
            resetAlignment()
        }
        .onChange(of: mode) { _, _ in
            output = nil
            presentedPair = nil
            clearTemperatureMap()
        }
        .onChange(of: calibrating) { _, enabled in
            if enabled { clearTemperatureMap() }
        }
        .onChange(of: colorStrength, initial: true) { _, value in appliedColorStrength = Float(value) }
        .onChange(of: colorStyle, initial: true) { _, value in appliedColorStyle = value }
        .onChange(of: look, initial: true) { _, value in appliedLook = value }
        .onChange(of: rearExposure) { _, value in rearFeed?.exposureBias(Float(value)) }
        .onDisappear { media.finish() }
        .task(id: rearRequest) {
            if rearRequest != nil { await receiveRear() }
            else {
                rearFrames = []
                rearProblem = nil
                rearFeed = nil
                rearCapabilities = nil
                rearTorch = false
                changingRearTorch = false
            }
        }
        .task(id: framePresentation) {
            if framePresentation != nil { await presentFrames() } else { output = nil }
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
        .sheet(isPresented: $showGallery) {
            CameraGallery(groups: media.groups)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var header: some View {
        ThermalHeading(title: mode == .thermal ? "热像相机" : "相机") {
            if mode == .thermal {
                Button("测温快照", systemImage: "thermometer.medium", action: onThermalSnapshot)
                    .buttonStyle(ThermalActionStyle())
                    .disabled(!session.deviceReady || media.locked || session.capturing || deviceControls.operation != nil)
                    .accessibilityIdentifier("camera.thermal-snapshot")
            }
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
            } else if let frame = currentOutput(now, maxAge: Self.viewfinderHold) {
                processedView(frame, now: now)
            } else if active, mode == .fused, let thermal = recentThermal(now) {
                ThermalImageSurface(image: thermal.image, orientation: orientation)
                    .accessibilityLabel("正在等待同步的纯热像")
            } else {
                VStack(spacing: 10) {
                    Image(systemName: running ? "viewfinder" : "pause").font(.title2)
                    Text(running ? (mode == .rear ? (rearProblem ?? "正在启动后摄…") : session.message) : "取景已暂停")
                        .multilineTextAlignment(.center)
                    if mode == .rear && rearNeedsPermission {
                        Button("相机权限", action: onSettings).buttonStyle(ThermalActionStyle())
                    } else if mode == .rear && rearProblem != nil {
                        Button("重试后摄") { rearRefresh += 1 }.buttonStyle(ThermalActionStyle())
                    } else if running, session.phase == .failed, mode != .rear {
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

    private func processedView(_ frame: CameraFrame, now: ContinuousClock.Instant) -> some View {
        GeometryReader { container in
            let rect = fitImage(frame.size, in: container.size)
            Image(decorative: frame.image, scale: 1)
                .resizable().frame(width: rect.width, height: rect.height)
                .contentShape(Rectangle())
                .gesture(SpatialTapGesture().onEnded { tap in
                    guard frame.mode != .thermal, rearCapabilities?.focus == true, rect.width > 0, rect.height > 0 else { return }
                    let location = CGPoint(x: tap.location.x / rect.width, y: tap.location.y / rect.height)
                    let optical: CGPoint
                    if frame.mode == .fused, let geometry = presentedPair?.geometry {
                        optical = CGPoint(x: (geometry.crop.minX + location.x * geometry.crop.width) / Double(geometry.fit.rear.width),
                                          y: (geometry.crop.minY + location.y * geometry.crop.height) / Double(geometry.fit.rear.height))
                    } else {
                        let zoom = max(1, appliedLook.zoom)
                        optical = CGPoint(x: 0.5 + (location.x - 0.5) / zoom, y: 0.5 + (location.y - 0.5) / zoom)
                    }
                    rearFeed?.focus(at: optical)
                    focusMark = location
                    focusTime = .now
                })
                .overlay(alignment: .topLeading) {
                    if frame.mode != .thermal, let focusMark, let focusTime, focusTime.duration(to: now) < .seconds(1.2) {
                        RoundedRectangle(cornerRadius: 5).strokeBorder(ThermalTheme.accent, lineWidth: 1.5)
                            .frame(width: 33, height: 33)
                            .position(x: focusMark.x * rect.width, y: focusMark.y * rect.height)
                            .allowsHitTesting(false).accessibilityHidden(true)
                    }
                }
                .position(x: rect.midX, y: rect.midY)
                .accessibilityLabel(([frame.mode == .fused ? "处理后的融合热像" : "\(frame.mode.rawValue)取景画面"] + frame.annotations)
                    .joined(separator: "，"))
                .accessibilityIdentifier("camera.processed-image")
        }
    }

    @ViewBuilder
    private func temperatureBadges(_ now: ContinuousClock.Instant) -> some View {
        if active, mode != .rear, currentOutput(now)?.annotations.isEmpty != false {
            let values = temperatureValues(now)
            VStack(alignment: .trailing, spacing: 4) {
                ForEach(values) { reading in
                    temperatureBadge(reading.title, value: reading.value, identifier: "camera.\(reading.id)-reading")
                }
            }
            .font(.footnote.monospacedDigit().weight(.semibold))
            .padding(10)
            .allowsHitTesting(false)
        }
    }

    private func temperatureBadge(_ title: String, value: Float, identifier: String) -> some View {
        Text("\(title) \(celsius(value))")
            .foregroundStyle(.white)
            .padding(.horizontal, 9).padding(.vertical, 5)
            .background(.black.opacity(0.74), in: Capsule())
            .accessibilityIdentifier(identifier)
    }

    private func temperatureAnnotations(_ now: ContinuousClock.Instant) -> [String] {
        guard mode != .rear else { return [] }
        return temperatureValues(now).map { "\($0.title) \(celsius($0.value))" }
    }

    private struct TemperatureValue: Identifiable {
        let id: String
        let title: String
        let value: Float
    }

    private func temperatureValues(_ now: ContinuousClock.Instant) -> [TemperatureValue] {
        let current = recentReadings(now)
        let map = temperatureMap?.data ?? (session.phase == .snapshot ? session.capture?.data : nil)
        let center = map.map { $0.sample(x: $0.width / 2, y: $0.height / 2) } ?? current?.center.map { Float($0) }
        let maximum = map?.maximum ?? current?.maximum.map { Float($0.celsius) }
        return [(showCenterTemperature, "center", "中心温", center), (markHotspot, "maximum", "最高温", maximum),
                (showMinimumTemperature, "minimum", "最低温", map?.minimum),
                (showAverageTemperature, "average", "平均温", map?.average)].compactMap { enabled, id, title, value in
            guard enabled, let value else { return nil }
            return TemperatureValue(id: id, title: title, value: value)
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
            if let map = temperatureMap {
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
            } else if mode == .thermal, session.deviceReady, let notice = deviceControls.notice {
                Text(notice.text).font(.footnote)
                    .foregroundStyle(notice.isError ? ThermalTheme.red : ThermalTheme.muted)
                    .lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
            } else if currentOutput(now, maxAge: Self.viewfinderHold)?.thermalSource == .unrecognized {
                HStack {
                    Text("请在相机设置中选择与模组一致的热像输入。")
                        .font(.footnote).foregroundStyle(ThermalTheme.muted)
                    Spacer(minLength: 8)
                    Button("热像输入") { settingsPage = .display; showControls = true }
                        .font(.footnote)
                }
            } else if wantsFusion && currentOutput(now) == nil {
                HStack {
                    let message = deviceControls.geometryUnconfirmed ? "重新读取模组翻转状态后恢复融合。" :
                        rearProblem ?? "正在等待下一组同步画面。"
                    Text(message).font(.footnote).foregroundStyle(ThermalTheme.muted)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if rearNeedsPermission { Button("相机权限", action: onSettings) }
                    else if rearProblem != nil { Button("重试后摄") { rearRefresh += 1 } }
                    else { Button("后摄校准", action: onCalibration).disabled(media.locked) }
                }
            } else if wantsFusion, let output = currentOutput(now), !media.locked {
                HStack(spacing: 8) {
                    Text(session.manualFusionLag == nil ? session.lagProgress.description : "手动同步 · \(baseLag) ms")
                        .font(.footnote.monospacedDigit()).foregroundStyle(ThermalTheme.muted)
                    Spacer(minLength: 6)
                    Text(output.size.label).font(.caption.monospacedDigit()).foregroundStyle(ThermalTheme.muted)
                        .accessibilityLabel("融合成片 \(output.size.label)")
                    if applicableProfile != nil || (useMountPreset && savedFit == nil) {
                        Menu {
                            Picker("拍摄距离", selection: $mountDistance) {
                                ForEach(FusionMountDistance.allCases, id: \.self) { Text($0.shortLabel).tag($0) }
                            }
                        } label: {
                            Label(mountDistance.shortLabel, systemImage: "scope").font(.footnote)
                        }
                        .accessibilityLabel("拍摄距离 \(mountDistance.shortLabel)")
                    }
                }
            }

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 13) { modePicker; Spacer(minLength: 0); actions(now: now) }
                VStack(spacing: 8) {
                    modePicker.frame(maxWidth: .infinity)
                    actions(now: now).frame(maxWidth: .infinity)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .thermalPanel()
            .popover(isPresented: $showControls, attachmentAnchor: .point(.trailing), arrowEdge: .bottom) {
                settingsPanel.presentationCompactAdaptation(.sheet).presentationDetents([.large])
            }
        }
    }

    private var modePicker: some View {
        Picker("取景模式", selection: $preferredMode) {
            ForEach(CameraMode.allCases, id: \.self) { mode in Text(mode.rawValue).tag(mode) }
        }
        .pickerStyle(.segmented)
        .frame(minWidth: 165, idealWidth: 245, maxWidth: 300)
        .disabled(media.locked || temperatureRequest != nil)
        .accessibilityIdentifier("camera.mode")
    }

    private func actions(now: ContinuousClock.Instant) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) { captureButton(now); recordButton(now); settingsButton; galleryButton }
            VStack(spacing: 5) {
                HStack(spacing: 8) { captureButton(now); recordButton(now) }
                HStack(spacing: 8) { settingsButton; galleryButton }
            }
        }
    }

    private func captureButton(_ now: ContinuousClock.Instant) -> some View {
        Button {
            guard let frame = capturableOutput(.now) else { return }
            if temperatureMap != nil {
                let image = FusionRenderer.annotated(frame.image, with: temperatureAnnotations(.now))
                media.takePhoto(CameraFrame(image: image, mode: frame.mode, time: frame.time, arrival: frame.arrival, live: false))
            } else {
                media.takePhoto(frame, originals: needsOriginals(frame) ? originalFrames(for: frame) : nil)
            }
        } label: { actionLabel("拍照", symbol: "camera") }
            .buttonStyle(ThermalActionStyle(prominent: true)).disabled(capturableOutput(now) == nil || media.takingPhoto)
            .accessibilityIdentifier("camera.photo")
    }

    private func recordButton(_ now: ContinuousClock.Instant) -> some View {
        let active = media.phase == .recording || media.phase == .starting
        let title = media.phase == .finishing ? "保存中" : (active ? "停止录像" : "录像")
        return Button {
            if active { media.finish() }
            else if let frame = capturableOutput(.now), frame.live {
                media.start(frame, microphone: wantsMicrophone,
                            originals: needsOriginals(frame) ? originalFrames(for: frame) : nil)
            }
        } label: {
            actionLabel(title, symbol: active ? "stop.circle.fill" : "record.circle")
                .foregroundStyle(media.phase == .recording ? ThermalTheme.red : ThermalTheme.text)
        }
        .buttonStyle(ThermalActionStyle())
        .disabled(temperatureRequest != nil || media.phase == .finishing || (!active && capturableOutput(now)?.live != true))
        .accessibilityIdentifier("camera.record")
    }

    private var settingsButton: some View {
        Button {
            if !showControls, mode == .thermal {
                settingsPage = .module
            }
            showControls.toggle()
        } label: {
            actionLabel(mode == .thermal ? "热像设置" : "相机设置", symbol: "slider.horizontal.3")
        }
        .buttonStyle(ThermalActionStyle()).accessibilityIdentifier("camera.options")
    }

    private var galleryButton: some View {
        Button { showGallery = true } label: { actionLabel("最近拍摄", symbol: "photo.on.rectangle") }
            .buttonStyle(ThermalActionStyle()).accessibilityIdentifier("camera.gallery")
    }

    private func actionLabel(_ title: String, symbol: String) -> some View {
        Label(title, systemImage: symbol).fixedSize(horizontal: true, vertical: false)
            .frame(minHeight: 33)
    }

    private func originalFrames(for frame: CameraFrame) -> CameraOriginals? {
        guard frame.mode == .fused, frame.live, let pair = presentedPair, pair.thermal.arrival == frame.arrival else { return nil }
        return CameraOriginals(rear: pair.rear.image, thermal: pair.thermal.image)
    }

    private func needsOriginals(_ frame: CameraFrame) -> Bool {
        captureOriginals && frame.mode == .fused && frame.live
    }

    private func capturableOutput(_ now: ContinuousClock.Instant) -> CameraFrame? {
        guard mode == .rear || !deviceControls.changingPaletteAutomatically else { return nil }
        guard let frame = currentOutput(now), !needsOriginals(frame) || originalFrames(for: frame) != nil else { return nil }
        return frame
    }

    private var settingsPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                ThermalPanelTitle(title: "相机设置", symbol: "slider.horizontal.3")
                Spacer()
                Button("完成") { showControls = false }
                    .buttonStyle(ThermalActionStyle()).accessibilityIdentifier("camera.settings-done")
            }
            .padding(.horizontal, 15).padding(.top, 13)
            Picker("设置分类", selection: $settingsPage) {
                let pages: [SettingsPage] = mode == .thermal ? [.module, .display, .capture] : SettingsPage.allCases
                ForEach(pages, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented).padding(.horizontal, 15)
            .accessibilityIdentifier("camera.settings-section")
            if settingsPage == .module {
                ThermalControls(model: deviceControls, deviceReady: session.phase == .live, busy: session.capturing,
                                recording: media.locked, allowManualPalette: mode != .fused,
                                thermalPreview: session.fusionFrame, orientation: orientation,
                                previewRequest: session.previewRequest,
                                onOriginalThermal: {
                    showControls = false
                    showOriginalThermal = true
                    showModuleAnnotations = true
                    uprightOSD = false
                    preferredMode = .thermal
                }, onDisplaySettings: {
                    settingsPage = .display
                }, onMeasurement: {
                    showControls = false
                    onThermalSnapshot()
                }) {
                    showControls = false
                    onDiagnostics()
                }
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        switch settingsPage {
                        case .display: displaySettings
                        case .alignment: alignmentSettings
                        case .capture: captureSettings
                        case .module: EmptyView()
                        }
                    }
                    .padding(15)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .frame(idealWidth: 420, minHeight: 320, idealHeight: 555, maxHeight: 640)
        .background(ThermalTheme.canvas)
    }

    private var displaySettings: some View {
        VStack(alignment: .leading, spacing: 14) {
            if mode != .rear && (mode == .fused || !showOriginalThermal) {
                let palette = Binding(get: { mode == .thermal && colorStyle == .highlight ? .amber : colorStyle },
                                      set: { colorStyle = $0 })
                let choices = FusionColorStyle.allCases.filter { mode == .fused || $0 != .highlight }
                Picker("伪彩模式", selection: palette) {
                    ForEach(choices, id: \.self) { Text($0.title).tag($0) }
                }
                .disabled(temperatureMap != nil || temperatureRequest != nil)
                .accessibilityIdentifier("camera.palette")
                if mode == .fused {
                    settingSlider(appliedColorStyle == .highlight ? "高亮强度" : "融合强度", value: $colorStrength,
                                  range: 0...1, neutral: 0.65)
                }
                Picker(mode == .fused ? "备用热像输入" : "热像输入", selection: $thermalInput) {
                    ForEach(ThermalInputPalette.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .disabled(temperatureMap != nil || temperatureRequest != nil)
                if let source = output?.thermalSource {
                    Text(source.rawValue).font(.footnote).foregroundStyle(ThermalTheme.muted)
                }
            }
            settingSlider("本地亮度", value: $previewBrightness, range: -0.35...0.35, neutral: 0)
            settingSlider("本地对比度", value: $previewContrast, range: 0.60...1.55, neutral: 1)
            settingSlider("画面缩放", value: $zoom, range: 1...3, neutral: 1)
                .disabled(temperatureMap != nil || temperatureRequest != nil)
            if mode != .thermal {
                if let range = rearCapabilities?.exposure {
                    settingSlider("后摄曝光补偿", value: $rearExposure,
                                  range: Double(range.lowerBound)...Double(range.upperBound), neutral: 0)
                }
                if rearCapabilities?.focus == true {
                    Text("点按取景画面可对焦或测光。").font(.footnote).foregroundStyle(ThermalTheme.muted)
                }
                if rearCapabilities?.torch == true {
                    Toggle("后摄补光", isOn: Binding(get: { rearTorch }, set: toggleRearTorch))
                        .disabled(changingRearTorch)
                }
            }
            if mode != .rear {
                Divider()
                Toggle("本机中心温", isOn: $showCenterTemperature).accessibilityIdentifier("camera.center-toggle")
                Toggle("本机最高温", isOn: $markHotspot).accessibilityIdentifier("camera.maximum-toggle")
                Toggle("本机最低温", isOn: $showMinimumTemperature).accessibilityIdentifier("camera.minimum-toggle")
                Toggle("本机平均温", isOn: $showAverageTemperature).accessibilityIdentifier("camera.average-toggle")
                if showCenterTemperature || markHotspot || showMinimumTemperature || showAverageTemperature {
                    let snapshotNeeded = showMinimumTemperature || showAverageTemperature || deviceControls.channel?.status != 0
                    if snapshotNeeded, temperatureMap == nil {
                        Text("等待实测数据。测温快照提供四项温度。").font(.footnote).foregroundStyle(ThermalTheme.muted)
                    }
                }
                Picker("热像方向", selection: $orientation) {
                    ForEach(ThermalOrientation.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .disabled(media.locked || mode == .fused)
                if mode == .thermal {
                    Picker("本机翻转", selection: $thermalPreviewFlip) {
                        ForEach(ThermalPreviewFlip.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    .disabled(media.locked)
                    Toggle("查看模组原始画面", isOn: $showOriginalThermal)
                    Toggle("显示模组原始叠字", isOn: $showModuleAnnotations)
                    Toggle("模组温度叠字横排", isOn: $uprightOSD).disabled(!showModuleAnnotations)
                } else if mode == .fused {
                    Label(deviceControls.automaticPaletteStatus, systemImage: "circle.lefthalf.filled")
                        .font(.footnote).foregroundStyle(ThermalTheme.muted)
                        .accessibilityIdentifier("camera.automatic-palette")
                    if deviceControls.canRetryAutomaticPalette {
                        Button("重试切换白热", systemImage: "arrow.clockwise", action: deviceControls.retryAutomaticPalette)
                            .buttonStyle(ThermalActionStyle())
                    }
                }
                if mode == .fused {
                    Button("抓取融合温度图", systemImage: "thermometer.medium") {
                        showControls = false
                        temperatureRequest = UUID()
                    }
                    .buttonStyle(ThermalActionStyle())
                    .disabled(!wantsFusion || lastGeometry == nil || temperatureRequest != nil || session.capturing || media.locked ||
                              deviceControls.operation != nil)
                }
            }
        }
    }

    private var alignmentSettings: some View {
        VStack(alignment: .leading, spacing: 13) {
            Text(session.spatialReport.isEmpty ? "等待同步画面" : session.spatialReport)
                .font(.footnote.monospacedDigit()).foregroundStyle(ThermalTheme.muted)
            Toggle("13 英寸安装预置", isOn: $useMountPreset)
            if useMountPreset || applicableProfile != nil {
                Picker("拍摄距离", selection: $mountDistance) {
                    ForEach(FusionMountDistance.allCases, id: \.self) { Text($0.shortLabel).tag($0) }
                }
                .pickerStyle(.segmented).disabled(media.locked)
            }
            Button("后摄校准", systemImage: "scope") { showControls = false; onCalibration() }
                .buttonStyle(ThermalActionStyle()).disabled(media.locked)
            Divider()
            Toggle("手动补偿热像延迟", isOn: Binding(get: { manualLag != nil }, set: { enabled in
                let value = enabled ? baseLag : nil
                manualLag = value
                session.manualFusionLag = value
            }))
            if manualLag != nil {
                Slider(value: Binding(get: { Double(baseLag) }, set: { value in
                    manualLag = Int(value)
                    session.manualFusionLag = Int(value)
                }), in: 0...Double(FusionLagEstimator.maximumMilliseconds), step: 10) { Text("延迟毫秒") }
            }
            Text(manualLag == nil ? session.lagProgress.description : "补偿 \(baseLag) ms")
                .font(.footnote.monospacedDigit()).foregroundStyle(ThermalTheme.muted)
            Button("重新测量延迟", systemImage: "timer") {
                manualLag = nil
                automaticLag = nil
                session.manualFusionLag = nil
                session.cachedFusionLag = nil
                session.lagProgress = .waitingForFrames
                lagAttempt += 1
            }
            .buttonStyle(ThermalActionStyle()).disabled(!wantsFusion || temperatureRequest != nil)
        }
    }

    private var captureSettings: some View {
        VStack(alignment: .leading, spacing: 13) {
            Toggle("录像收音", isOn: $wantsMicrophone).disabled(media.locked)
            Toggle("融合拍摄同时保存原片", isOn: $captureOriginals).disabled(media.locked)
            Text("成片保存到照片。两路整幅原片可在最近拍摄中查看与导出。")
                .font(.footnote).foregroundStyle(ThermalTheme.muted)
        }
    }

    private func settingSlider(_ title: String, value: Binding<Double>, range: ClosedRange<Double>, neutral: Double) -> some View {
        let bounded = Binding(get: { min(range.upperBound, max(range.lowerBound, value.wrappedValue)) },
                              set: { value.wrappedValue = $0 })
        return VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(title)
                Spacer(minLength: 5)
                Button(bounded.wrappedValue.formatted(.number.precision(.fractionLength(2)))) {
                    bounded.wrappedValue = neutral
                }
                .monospacedDigit().accessibilityLabel("重置\(title)")
            }
            Slider(value: bounded, in: range) { Text(title) }
        }
    }

    private func recordingDuration(_ start: ContinuousClock.Instant, _ now: ContinuousClock.Instant) -> String {
        let seconds = max(0, start.duration(to: now).components.seconds)
        return String(format: "%02lld:%02lld", seconds / 60, seconds % 60)
    }

    private func resetAlignment() {
        output = nil
        lastGeometry = nil
        presentedPair = nil
        session.spatialReport = ""
        clearTemperatureMap()
    }

    private func selectUpdatedPreset() {
        guard mountPresetRevision < 2 else { return }
        if FusionCalibration.parse(savedCode) == nil, FusionDistanceProfile.parse(distanceProfileCode) == nil,
           FusionManualAdjustments.parse(adjustmentCode).isEmpty {
            mountDistance = .room
        }
        mountPresetRevision = 2
    }

    private func clearTemperatureMap() {
        temperatureRequest = nil
        temperatureMap = nil
        temperatureTap = nil
        temperatureNotice = nil
    }

    private func captureTemperatureMap(_ request: UUID) async {
        defer { if temperatureRequest == request { temperatureRequest = nil } }
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(1250))
        var reference: FusionViewPair?
        while !Task.isCancelled, wantsFusion, !media.locked, temperatureRequest == request {
            let now = ContinuousClock.now
            if let displayed = presentedPair, displayed.geometry != nil,
               FusionTiming.isRecent(displayed.thermal.arrival, now: now) {
                reference = displayed
                break
            }
            if let current = livePair(at: now), current.geometry != nil {
                reference = current
                break
            }
            if now >= deadline { break }
            try? await Task.sleep(for: .milliseconds(35))
        }
        guard !Task.isCancelled, wantsFusion, !media.locked, temperatureRequest == request else { return }
        guard let pair = reference, let geometry = pair.geometry else {
            temperatureNotice = "未收到同步画面，可以重试温度图。"
            return
        }
        let rear = pair.rear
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
        rearCapabilities = nil
        rearTorch = false
        changingRearTorch = false
        let allowed = await RearCameraFeed.requestAccess()
        guard !Task.isCancelled else { return }
        if !allowed {
            rearNeedsPermission = true
            rearProblem = "请允许访问 iPad 后摄。"
            return
        }
        let (feed, updates) = RearCameraFeed.updates(minimumInterval: .milliseconds(26))
        rearFeed = feed
        defer { if rearFeed === feed { rearFeed = nil } }
        for await update in updates {
            guard !Task.isCancelled else { return }
            switch update {
            case .frame(let frame, let capabilities):
                if capabilities != rearCapabilities {
                    rearCapabilities = capabilities
                    feed.exposureBias(Float(rearExposure))
                }
                if rearProblem != nil { rearProblem = nil }
                rearFrames.append(frame)
                rearFrames.removeAll { $0.arrival.duration(to: frame.arrival) > .seconds(FusionLagEstimator.rearHistorySeconds) }
                if rearFrames.count > 34 { rearFrames.removeFirst(rearFrames.count - 34) }
            case .failure(let detail), .waiting(let detail):
                rearFrames = []
                rearProblem = detail
                rearCapabilities = nil
            }
        }
    }

    private func toggleRearTorch(_ enabled: Bool) {
        guard let feed = rearFeed, !changingRearTorch else { return }
        changingRearTorch = true
        Task {
            let torch = await feed.setTorch(enabled)
            guard rearFeed === feed else { return }
            rearTorch = torch
            changingRearTorch = false
        }
    }

    private func recentRear(_ now: ContinuousClock.Instant) -> FusionFrame? {
        rearFrames.last { $0.arrival.duration(to: now) <= .milliseconds(260) }
    }

    private func recentThermal(_ now: ContinuousClock.Instant) -> FusionFrame? {
        guard let raw = session.fusionFrame, raw.arrival.duration(to: now) <= .milliseconds(250) else { return nil }
        return raw
    }

    private func currentOutput(_ now: ContinuousClock.Instant, maxAge: Duration = .milliseconds(250)) -> CameraFrame? {
        if let temperatureMap, active, mode == .fused { return temperatureMap.frame }
        guard active, let output, mode == output.mode else { return nil }
        if !output.live { return session.phase == .snapshot ? output : nil }
        guard mode == .rear || session.phase == .live else { return nil }
        return output.arrival.duration(to: now) <= maxAge ? output : nil
    }

    private func matchingRear(_ thermal: FusionFrame) -> FusionFrame? {
        guard let index = FusionLagEstimator.nearest(to: thermal.captureTime, rearTimes: rearFrames.map(\.captureTime),
                                                    lag: Double(baseLag) / 1000) else { return nil }
        return rearFrames[index]
    }

    private func geometry(rear: FusionFrame, thermal: FusionFrame) -> FusionViewGeometry? {
        guard !deviceControls.geometryUnconfirmed else { return nil }
        let base: FusionCalibration
        let source: String
        if let profile = applicableProfile,
           profile.matches(rear: rear.size, thermal: thermal.size, cameraID: rear.cameraID) {
            base = mountDistance.fit(in: profile)
            source = "手动双距离 · \(mountDistance.shortLabel)"
        } else if applicableProfile == nil, let savedFit,
                  savedFit.matchingFraming(rear: rear.size, thermal: thermal.size) != nil {
            base = savedFit
            source = "已锁定的标点校准"
        } else if let mount, mount.matchingFraming(rear: rear.size, thermal: thermal.size) != nil {
            base = mountDistance.presetBase(using: adjustments, cameraID: rear.cameraID)
            let preset = base == mount ? "13 英寸安装预置" : "13 英寸已保存的预置"
            source = "\(preset) · \(mountDistance.shortLabel)"
        } else { return nil }
        let reference = adjustments.fitted(for: base, cameraID: rear.cameraID) ?? base
        let correction = adjustments.correction(for: base, cameraID: rear.cameraID)
        guard let fit = correction.applied(to: reference).matchingFraming(rear: rear.size, thermal: thermal.size) else { return nil }
        let previous = lastGeometry?.fit == fit ? lastGeometry?.coverage : nil
        guard let coverage = previous ?? FusionCrop.intersection(FusionTransform(fit)) else { return nil }
        let lens = fit.optics == nil ? "" : " · 画幅已校准"
        let label = source + lens + (correction == FusionAdjustment() ? "" : " · 微调已锁定")
        return FusionViewGeometry(base: base, reference: reference, fit: fit, coverage: coverage,
                                  crop: FusionCrop.zoomed(coverage, by: appliedLook.zoom), source: label)
    }

    private func livePair(at now: ContinuousClock.Instant) -> FusionViewPair? {
        guard mode == .fused, let thermal = recentThermal(now), let rear = matchingRear(thermal) else { return nil }
        let lag = baseLag
        return FusionViewPair(rear: rear, thermal: thermal, geometry: geometry(rear: rear, thermal: thermal),
                              lagMilliseconds: lag,
                              residualMilliseconds: abs((thermal.captureTime - rear.captureTime) * 1000 - Double(lag)))
    }

    private func interpretThermalInput(at arrival: ContinuousClock.Instant) -> (ThermalInputPalette, Float) {
        if let input = deviceControls.inputPalette(for: session.previewRequest, arrival: arrival) {
            return (input, 0)
        }
        return (thermalInput, deviceControls.grayPolarity)
    }

    private func work(at now: ContinuousClock.Instant, still: FusionFrame?, pair: FusionViewPair?) -> (Work, RenderKey)? {
        let thermal = recentThermal(now)
        let rear: FusionFrame?
        let geometry: FusionViewGeometry?
        let mode = self.mode
        let source: FusionFrame
        switch mode {
        case .fused:
            guard let pair, let fit = pair.geometry else { return nil }
            source = pair.thermal
            rear = pair.rear
            geometry = fit
        case .rear:
            guard let visible = recentRear(now) else { return nil }
            source = visible
            rear = visible
            geometry = nil
        case .thermal:
            guard let visible = thermal ?? still else { return nil }
            source = visible
            rear = nil
            geometry = nil
        }
        let strength = mode == .fused ? appliedColorStrength : 0
        let style = mode == .thermal && appliedColorStyle == .highlight ? .amber : appliedColorStyle
        let (input, polarity) = interpretThermalInput(at: source.arrival)
        let point = markHotspot && mode != .rear ? recentReadings(now)?.maximum : nil
        let annotations = temperatureAnnotations(now)
        let work = Work(rear: rear, thermal: mode == .thermal ? source : pair?.thermal, geometry: geometry, mode: mode,
                        orientation: orientation, flip: thermalPreviewFlip, uprightOSD: uprightOSD, showModuleAnnotations: showModuleAnnotations,
                        hotspot: point, colorStrength: strength,
                        colorStyle: style, grayPolarity: polarity, thermalInput: input,
                        showOriginalThermal: showOriginalThermal, measurement: mode == .thermal && thermal == nil ? session.capture?.data : nil,
                        look: appliedLook, annotations: annotations,
                        live: mode != .thermal || thermal != nil)
        return (work, RenderKey(arrival: source.arrival, geometry: geometry, orientation: orientation, flip: thermalPreviewFlip,
                                uprightOSD: uprightOSD, showModuleAnnotations: showModuleAnnotations,
                                colorStrength: strength, colorStyle: style, grayPolarity: polarity, thermalInput: input,
                                showOriginalThermal: showOriginalThermal,
                                hotspot: point, look: appliedLook, annotations: annotations))
    }

    private func presentFrames() async {
        var last: RenderKey?
        var lastMode = mode
        var lastSnapshot: CGImage?
        var still: FusionFrame?
        var lastStatistics = ContinuousClock.now
        var residuals: [Double] = []
        var countedThermal: ContinuousClock.Instant?
        var matches: [Bool] = []
        var renderDrops = 0
        while !Task.isCancelled {
            let now = ContinuousClock.now
            let snapshot = session.phase == .snapshot ? session.capture : nil
            if lastSnapshot !== snapshot?.image {
                lastSnapshot = snapshot?.image
                still = snapshot.map { FusionFrame(image: $0.image, arrival: .now, osd: $0.osd) }
            }
            if lastMode != mode { lastMode = mode; last = nil }
            let pair = livePair(at: now)
            let requested = work(at: now, still: still, pair: pair)
            if mode == .fused, let stamp = recentThermal(now)?.arrival, stamp != countedThermal {
                countedThermal = stamp
                if recentRear(now) != nil {
                    matches.append(pair != nil)
                    if matches.count > 120 { matches.removeFirst() }
                }
            }
            if let (item, key) = requested, last != key {
                let request = session.previewRequest
                let result = await Task.detached(priority: .userInitiated) { item.render() }.value
                guard !Task.isCancelled else { return }
                if mode == item.mode, presentingLive, request == session.previewRequest || mode == .rear,
                   !(mode == .fused && deviceControls.geometryUnconfirmed) {
                    output = result
                    last = key
                    presentedPair = pair
                    lastGeometry = item.geometry ?? lastGeometry
                    if let result {
                        if let source = result.thermalSource, session.thermalSourceReport != source.rawValue {
                            session.thermalSourceReport = source.rawValue
                        }
                        media.offer(result, originals: media.recordingOriginals ? originalFrames(for: result) : nil)
                        if let pair {
                            residuals.append(pair.residualMilliseconds)
                            if residuals.count > 120 { residuals.removeFirst() }
                        }
                    } else {
                        renderDrops += 1
                    }
                }
            } else if requested == nil, currentOutput(now, maxAge: Self.viewfinderHold) == nil {
                if output != nil { output = nil }
                if presentedPair?.thermal.arrival != pair?.thermal.arrival { presentedPair = pair }
            }
            if mode == .fused, lastStatistics.duration(to: now) >= .seconds(1) {
                let sorted = residuals.sorted()
                let jitter = sorted.isEmpty ? "—" : String(format: "%.0f ms", sorted[(sorted.count - 1) * 9 / 10])
                let setting = session.manualFusionLag != nil ? "手动同步 · \(baseLag) ms" : session.lagProgress.description
                let unmatched = matches.count { !$0 }
                let matchReport = matches.isEmpty ? "等待双路取样" : "近 \(matches.count) 个取样帧中 \(unmatched) 个未配对"
                session.synchronizationReport = "\(setting) · 当前补偿 \(baseLag) ms · 配对残差 P90 \(jitter) · \(matchReport) · 渲染失败 \(renderDrops)"
                if let geometry = lastGeometry {
                    let crop = geometry.crop
                    let fit = geometry.fit
                    session.spatialReport = String(format: "空间对齐 · %@ · X %+.2f%% Y %+.2f%% · 比例 %.3f× 旋转 %+.2f° · 裁切 %.0f×%.0f",
                                                   geometry.source, fit.x * 100, fit.y * 100, fit.scale, fit.rotation,
                                                   crop.width, crop.height)
                    if let output, output.mode == .fused {
                        session.spatialReport += "\n融合分辨率 · 后摄 \(fit.rear.label) · 热像 \(fit.thermal.label) · 成片 \(output.size.label)"
                    }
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
               let geometry = self.geometry(rear: rear, thermal: thermal) {
                let (lag, progress) = await analysis.observe(rear: rearFrames, thermal: session.recentThermalFramesForSync(),
                                                              fit: geometry.fit, crop: geometry.crop)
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
