import SwiftUI

struct FusionViewGeometry: Equatable, Sendable {
    let base: FusionCalibration
    let fit: FusionCalibration
    let coverage: CGRect
    let crop: CGRect
    let source: String
    var warp: FusionLocalMap? = nil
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
    @AppStorage("tb4117.automaticAlignment") private var automaticAlignment = true
    @AppStorage("tb4117.mountAlignmentDistance") private var mountDistance = FusionMountDistance.room
    @AppStorage("tb4117.fusionViewMode") private var preferredMode: CameraMode = .thermal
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
    @State private var inferred: FusionCalibration?
    @State private var automaticFit: FusionCalibration?
    @State private var localAlignment: FusionLocalMap?
    @State private var registrationUncertain = false
    @State private var alignmentTarget: CGPoint?
    @State private var selectingAlignmentTarget = false
    @State private var output: CameraFrame?
    @State private var lastGeometry: FusionViewGeometry?
    @State private var presentedPair: FusionViewPair?
    @State private var showControls = false
    @State private var settingsPage = SettingsPage.display
    @State private var showGallery = false
    @State private var rearFeed: RearCameraFeed?
    @State private var rearCapabilities: RearCameraFeed.Capabilities?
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
                                                       style: colorStyle, guided: true, warp: geometry.warp) else { return nil }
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

    private struct AlignmentRequest: Equatable {
        let preview: UUID?
        let seeds: [FusionCalibration]
        let orientation: ThermalOrientation
        let focus: CGPoint?
        let grayPolarity: Float
        let thermalInput: ThermalInputPalette
        let calibratedRange: FusionDistanceProfile?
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
    private var look: Look { Look(brightness: previewBrightness, contrast: previewContrast, zoom: zoom) }
    private var mode: CameraMode { calibrating ? .fused : preferredMode }
    private var presentingLive: Bool { active && temperatureMap == nil }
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
    private var preferringNearMount: Bool { mountDistance == .near && mount != nil }
    private var preferredFits: [FusionCalibration] {
        if let profile = applicableProfile {
            return mountDistance == .near ? [profile.near.fit, profile.far.fit] : [profile.far.fit, profile.near.fit]
        }
        return (preferringNearMount ? [mount, savedFit] : [savedFit, mount]).compactMap { $0 }
    }

    private var applicableProfile: FusionDistanceProfile? {
        guard let distanceProfile, savedFit == distanceProfile.far.fit else { return nil }
        return distanceProfile
    }
    private var alignmentRequest: AlignmentRequest? {
        guard wantsFusion, temperatureRequest == nil, automaticAlignment,
              !deviceControls.geometryUnconfirmed else { return nil }
        return AlignmentRequest(preview: session.previewRequest, seeds: preferredFits, orientation: orientation,
                                focus: alignmentTarget, grayPolarity: deviceControls.grayPolarity, thermalInput: thermalInput,
                                calibratedRange: applicableProfile)
    }

    var body: some View {
        Group {
            if calibrating {
                ScrollView {
                    ThermalAlignment(session: session, width: width, height: height, orientation: orientation,
                                     uprightOSD: uprightOSD, hardwareFlip: currentFlip, running: running,
                                     thermalInput: thermalInput, grayPolarity: deviceControls.grayPolarity,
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
        .onChange(of: useMountPreset) { _, _ in
            resetAlignment()
        }
        .onChange(of: mountDistance) { _, _ in
            resetAlignment()
        }
        .onChange(of: automaticAlignment) { _, enabled in
            if !enabled {
                automaticFit = nil
                localAlignment = nil
                alignmentTarget = nil
                selectingAlignmentTarget = false
            }
        }
        .onChange(of: mode) { _, _ in
            output = nil
            presentedPair = nil
            clearTemperatureMap()
        }
        .onChange(of: calibrating) { _, enabled in
            if enabled {
                clearTemperatureMap()
                selectingAlignmentTarget = false
            }
        }
        .onChange(of: colorStrength, initial: true) { _, value in appliedColorStrength = Float(value) }
        .onChange(of: colorStyle, initial: true) { _, value in appliedColorStyle = value }
        .onChange(of: look, initial: true) { _, value in appliedLook = value }
        .onChange(of: rearExposure) { _, value in rearFeed?.exposureBias(Float(value)) }
        .onDisappear { media.finish() }
        .task(id: rearRequest) {
            if rearRequest != nil { await receiveRear() }
            else { rearFrames = []; rearProblem = nil; rearFeed = nil; rearCapabilities = nil }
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
                if selectingAlignmentTarget, frame.mode == .fused, let geometry = lastGeometry {
                    alignmentTargetView(frame, geometry: geometry)
                } else {
                    processedView(frame, now: now)
                }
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
        if active, mode != .rear, mode != .thermal || deviceControls.channel?.status == 0, showCenterTemperature || markHotspot,
           currentOutput(now)?.annotations.isEmpty != false {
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

    private func temperatureAnnotations(_ now: ContinuousClock.Instant) -> [String] {
        guard mode != .rear, mode != .thermal || deviceControls.channel?.status == 0 else { return [] }
        let current = recentReadings(now)
        let map = temperatureMap?.data
        let center = map.map { $0.sample(x: $0.width / 2, y: $0.height / 2) } ?? current?.center.map { Float($0) }
        let maximum = map?.maximum ?? current?.maximum.map { Float($0.celsius) }
        return [(showCenterTemperature, "中心温", center), (markHotspot, "最高温", maximum)].compactMap { enabled, title, value in
            enabled ? "\(title) \(value.map(celsius) ?? "—")" : nil
        }
    }

    private func alignmentTargetView(_ frame: CameraFrame, geometry: FusionViewGeometry) -> some View {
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
            } else if wantsFusion, currentOutput(now) != nil, !media.locked {
                Text(session.manualFusionLag == nil ? session.lagProgress.description : "手动同步 · \(baseLag) ms")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .font(.footnote.monospacedDigit()).foregroundStyle(ThermalTheme.muted)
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
                if session.phase == .live, !session.capturing, !media.locked, deviceControls.channel == nil {
                    deviceControls.load()
                }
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
                                recording: media.locked, thermalPreview: session.fusionFrame, orientation: orientation,
                                onOriginalThermal: {
                    showControls = false
                    showOriginalThermal = true
                    showModuleAnnotations = true
                    uprightOSD = false
                    preferredMode = .thermal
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
                Picker("热像输入", selection: $thermalInput) {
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
            }
            if mode != .rear {
                Divider()
                if mode == .fused || deviceControls.channel?.status == 0 {
                    Toggle("实测中心温", isOn: $showCenterTemperature).accessibilityIdentifier("camera.center-toggle")
                    Toggle("实测最高温", isOn: $markHotspot).accessibilityIdentifier("camera.maximum-toggle")
                    if deviceControls.channel?.status != 0, showCenterTemperature || markHotspot {
                        Text("模组返回温度数据后可显示数值。").font(.footnote).foregroundStyle(ThermalTheme.muted)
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
                }
                if mode == .fused {
                    Button("抓取融合温度图", systemImage: "thermometer.medium") {
                        showControls = false
                        temperatureRequest = UUID()
                    }
                    .buttonStyle(ThermalActionStyle())
                    .disabled(!wantsFusion || lastGeometry == nil || temperatureRequest != nil || session.capturing || media.locked)
                }
            }
        }
    }

    private var alignmentSettings: some View {
        VStack(alignment: .leading, spacing: 13) {
            Toggle("自动微调对齐", isOn: $automaticAlignment)
            Text(session.spatialReport.isEmpty ? "等待同步画面" : session.spatialReport)
                .font(.footnote.monospacedDigit()).foregroundStyle(ThermalTheme.muted)
            Toggle("13 英寸安装预置", isOn: $useMountPreset)
            if useMountPreset || applicableProfile != nil {
                Picker("基础校准", selection: $mountDistance) {
                    ForEach(FusionMountDistance.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
            }
            Button("优先对齐画面中的主体", systemImage: "viewfinder") {
                automaticAlignment = true
                showControls = false
                selectingAlignmentTarget = true
            }
            .buttonStyle(ThermalActionStyle()).disabled(!wantsFusion || lastGeometry == nil)
            if alignmentTarget != nil {
                Button("恢复自动选主体", systemImage: "viewfinder.circle") { alignmentTarget = nil }
                    .buttonStyle(ThermalActionStyle())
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
        inferred = nil
        automaticFit = nil
        localAlignment = nil
        registrationUncertain = false
        alignmentTarget = nil
        selectingAlignmentTarget = false
        output = nil
        lastGeometry = nil
        presentedPair = nil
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
                                                 crop: geometry.crop, strength: strength, style: style, warp: geometry.warp), true)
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
                if rearFrames.count > 44 { rearFrames.removeFirst(rearFrames.count - 44) }
            case .failure(let detail), .waiting(let detail):
                rearFrames = []
                rearProblem = detail
                rearCapabilities = nil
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

    private func baseFit(rear: FusionFrame, thermal: FusionFrame) -> FusionCalibration? {
        guard !deviceControls.geometryUnconfirmed else { return nil }
        var candidates = preferredFits
        if let profile = applicableProfile, !profile.matches(rear: rear.size, thermal: thermal.size, cameraID: rear.cameraID) {
            candidates = [mount].compactMap { $0 }
        }
        return candidates.first { $0.matches(rear: rear.size, thermal: thermal.size) } ??
            inferred.flatMap { $0.matches(rear: rear.size, thermal: thermal.size) ? $0 : nil }
    }

    private func localRange(rear: FusionFrame, thermal: FusionFrame, base: FusionCalibration) -> FusionRegistrationRange? {
        let fallback: Float = mountDistance == .near ? 1 : 0
        if let profile = applicableProfile, profile.matches(rear: rear.size, thermal: thermal.size, cameraID: rear.cameraID) {
            return FusionRegistrationRange(far: profile.far.fit, near: profile.near.fit, fallbackDepth: fallback)
        }
        guard base == mount else { return nil }
        return FusionRegistrationRange(far: .thirteenInchMount, near: .thirteenInchNearMount, fallbackDepth: fallback)
    }

    private func geometry(rear: FusionFrame, thermal: FusionFrame) -> FusionViewGeometry? {
        guard let base = baseFit(rear: rear, thermal: thermal) else { return nil }
        let adjusted = base
        let previous = lastGeometry?.base == adjusted ? lastGeometry?.coverage : nil
        if automaticAlignment, let range = localRange(rear: rear, thermal: thermal, base: base),
           let crop = FusionCrop.fitted(to: range, retaining: lastGeometry?.warp?.range == range ? previous : nil) {
            let warp = localAlignment.flatMap { $0.range == range ? $0 : nil } ?? FusionLocalMap(range: range)
            let reference = applicableProfile?.far.fit == range.far ? "双距离校准" : "13 英寸双距离预置"
            let source = "\(reference) · \(warp.confidentRegions) 区共同轮廓"
            return FusionViewGeometry(base: base, fit: base, coverage: crop,
                                      crop: FusionCrop.zoomed(crop, by: appliedLook.zoom), source: source, warp: warp)
        }
        if let automaticFit, automaticFit.matches(rear: rear.size, thermal: thermal.size),
           let crop = FusionCrop.fitted(to: automaticFit, retaining: previous) {
            return FusionViewGeometry(base: adjusted, fit: automaticFit, coverage: crop,
                                      crop: FusionCrop.zoomed(crop, by: appliedLook.zoom),
                                      source: registrationUncertain ? "沿用最近对齐" : "自动微调")
        }
        guard let crop = FusionCrop.fitted(to: adjusted, retaining: previous) else { return nil }
        let source = if applicableProfile != nil && preferredFits.contains(base) { "双距离校准 · \(mountDistance.shortLabel)" }
                     else if base == mount { "13 英寸预置 · \(mountDistance.shortLabel)" }
                     else if base == savedFit { "已保存校准" }
                     else { "自动估计" }
        let description = registrationUncertain ? "\(source) · 共同轮廓不足" : source
        return FusionViewGeometry(base: adjusted, fit: adjusted, coverage: crop,
                                  crop: FusionCrop.zoomed(crop, by: appliedLook.zoom), source: description)
    }

    private func livePair(at now: ContinuousClock.Instant) -> FusionViewPair? {
        guard mode == .fused, let thermal = recentThermal(now), let rear = matchingRear(thermal) else { return nil }
        let lag = baseLag
        return FusionViewPair(rear: rear, thermal: thermal, geometry: geometry(rear: rear, thermal: thermal),
                              lagMilliseconds: lag,
                              residualMilliseconds: abs((thermal.captureTime - rear.captureTime) * 1000 - Double(lag)))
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
        let polarity = deviceControls.grayPolarity
        let point = markHotspot && mode != .rear ? recentReadings(now)?.maximum : nil
        let annotations = temperatureAnnotations(now)
        let work = Work(rear: rear, thermal: mode == .thermal ? source : pair?.thermal, geometry: geometry, mode: mode,
                        orientation: orientation, flip: thermalPreviewFlip, uprightOSD: uprightOSD, showModuleAnnotations: showModuleAnnotations,
                        hotspot: point, colorStrength: strength,
                        colorStyle: style, grayPolarity: polarity, thermalInput: thermalInput,
                        showOriginalThermal: showOriginalThermal, measurement: mode == .thermal && thermal == nil ? session.capture?.data : nil,
                        look: appliedLook, annotations: annotations,
                        live: mode != .thermal || thermal != nil)
        return (work, RenderKey(arrival: source.arrival, geometry: geometry, orientation: orientation, flip: thermalPreviewFlip,
                                uprightOSD: uprightOSD, showModuleAnnotations: showModuleAnnotations,
                                colorStrength: strength, colorStyle: style, grayPolarity: polarity, thermalInput: thermalInput,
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
            let pair = livePair(at: now)
            let requested = work(at: now, still: still, pair: pair)
            if mode == .fused, let stamp = recentThermal(now)?.arrival, stamp != countedThermal {
                countedThermal = stamp
                if requested == nil { unmatched += 1 }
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
                session.synchronizationReport = "\(setting) · 当前补偿 \(baseLag) ms · 配对残差 P90 \(jitter) · 未匹配 \(unmatched) · 渲染失败 \(renderDrops)"
                if let geometry = lastGeometry {
                    let crop = geometry.crop
                    let fit = geometry.fit
                    session.spatialReport = String(format: "空间对齐 · %@ · X %+.2f%% Y %+.2f%% · 比例 %.3f× 旋转 %+.2f° · 裁切 %.0f×%.0f",
                                                   geometry.source, fit.x * 100, fit.y * 100, fit.scale, fit.rotation,
                                                   crop.width, crop.height)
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

    private func trackAlignment(_ request: AlignmentRequest) async {
        var pending: FusionCalibration?
        var tracker: FusionLocalTracker?
        var lastThermal: ContinuousClock.Instant?
        var lastAccepted = ContinuousClock.now
        while !Task.isCancelled {
            let now = ContinuousClock.now
            if let thermal = recentThermal(now), let rear = matchingRear(thermal) {
                let seed = baseFit(rear: rear, thermal: thermal)
                if let seed, let range = localRange(rear: rear, thermal: thermal, base: seed),
                   FusionCrop.fitted(to: range, retaining: lastGeometry?.coverage) != nil {
                    let residual = abs((thermal.captureTime - rear.captureTime) * 1000 - Double(baseLag))
                    if thermal.arrival != lastThermal, residual <= 30 {
                        lastThermal = thermal.arrival
                        let matches = await Task.detached(priority: .utility) {
                            FusionLocalRegistration.estimate(rear: rear, thermal: thermal, range: range,
                                                             input: request.thermalInput, grayPolarity: request.grayPolarity)
                        }.value
                        guard !Task.isCancelled, alignmentRequest == request else { return }
                        if tracker?.map.range != range { tracker = FusionLocalTracker(range: range) }
                        if let matches { tracker?.observe(matches) }
                        if tracker?.map != localAlignment { localAlignment = tracker?.map }
                    }
                    try? await Task.sleep(for: .milliseconds(160))
                    continue
                }
                let fit = await Task.detached(priority: .utility) {
                    FusionAutoRegistration.estimate(rear: rear, thermal: thermal, seed: seed,
                                                    displayAngle: request.orientation, focus: request.focus,
                                                    grayPolarity: request.grayPolarity, input: request.thermalInput,
                                                    calibratedRange: request.calibratedRange)
                }.value?.fit
                guard !Task.isCancelled, alignmentRequest == request else { return }
                if let fit {
                    if let previous = pending, FusionAutoRegistration.fits(previous, fit) {
                        if seed == nil { inferred = fit }
                        let corrected = fit != seed ? fit : nil
                        let belowUpdateThreshold = corrected.flatMap { candidate in
                            automaticFit.map {
                                hypot($0.x - candidate.x, $0.y - candidate.y) < 0.0025 &&
                                    abs($0.scale - candidate.scale) < 0.004 && abs($0.rotation - candidate.rotation) < 0.3
                            }
                        } ?? false
                        if !belowUpdateThreshold, automaticFit != corrected { automaticFit = corrected }
                        registrationUncertain = false
                        lastAccepted = .now
                    }
                    pending = fit
                } else {
                    pending = nil
                    let missing = lastAccepted.duration(to: now)
                    if missing >= .seconds(3) { registrationUncertain = true }
                    if missing >= .seconds(5), request.focus == nil, let seed, let current = automaticFit,
                       hypot(seed.x - current.x, seed.y - current.y) > 0.025 { automaticFit = nil }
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
