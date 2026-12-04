import SwiftUI
import UIKit

struct ThermalAlignment: View {
    let session: ThermalSession
    let width: CGFloat
    let height: CGFloat
    let orientation: ThermalOrientation
    let uprightOSD: Bool
    @Binding var useMountPreset: Bool
    let hardwareFlip: Int?
    let onStartThermal: () -> Void
    let onSettings: () -> Void
    var onFusion: () -> Void = {}

    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var dynamicType
    @AppStorage("tb4117.fusionCalibration") private var saved = ""
    @AppStorage("tb4117.savedCalibrationFlip") private var savedCalibrationFlip: Int?
    @AppStorage("tb4117.mountReferenceFlip") private var mountReferenceFlip: Int?
    @AppStorage("tb4117.mountAlignmentDistance") private var mountDistance = FusionMountDistance.room
    @AppStorage("tb4117.automaticThermalLag") private var automaticLag: Int?
    @AppStorage("tb4117.manualThermalLag") private var manualLag: Int?
    @State private var rearRequested = false
    @State private var latestRear: FusionFrame?
    @State private var rearHistory: [FusionFrame] = []
    @State private var rearStatus = "等待启动后摄。"
    @State private var needsPermission = false
    @State private var frozen: FrozenPair?
    @State private var takingSnapshot = false
    @State private var rearPoints: [FusionPixel] = []
    @State private var thermalPoints: [FusionPixel] = []
    @State private var draft: FusionCalibration?
    @State private var savedFit: FusionCalibration?
    @State private var mirror = false
    @State private var showOverlay = false
    @State private var opacity = 0.50
    @State private var notice: (message: String, failed: Bool)?
    @State private var importing = false
    @State private var importCode = ""

    private struct FrozenPair {
        let rear: FusionFrame
        let thermal: FusionFrame
        let thermalStill: Bool
        var delayMilliseconds = 0

        var timingLabel: String {
            if thermalStill { return "热像来自本次测温快照" }
            let residual = abs((thermal.captureTime - rear.captureTime) * 1000 - Double(delayMilliseconds))
            return "配对残差 \(residual.formatted(.number.precision(.fractionLength(0)))) ms"
        }
    }

    private var rear: FusionFrame? { frozen?.rear ?? latestRear }
    private var thermal: FusionFrame? { frozen?.thermal ?? session.fusionFrame }
    private var usingRear: Bool { rearRequested && frozen == nil }
    private var mountPreset: FusionCalibration? {
        useMountPreset && (mountReferenceFlip == nil || hardwareFlip == mountReferenceFlip) ? mountDistance.fit : nil
    }
    private var delay: Int { session.appliedFusionLag }
    private var lagFit: FusionCalibration? {
        usingRear && session.phase == .live && manualLag == nil ? activeFit : nil
    }

    private var activeFit: FusionCalibration? {
        guard let rear, let thermal else { return nil }
        let reference = savedCalibrationFlip ?? mountReferenceFlip
        let savedForFlip = reference == nil || reference == hardwareFlip ? savedFit : nil
        let choices = mountDistance == .near ? [draft, mountPreset, savedForFlip] : [draft, savedForFlip, mountPreset]
        return choices.compactMap { $0 }.first {
            $0.matches(rear: rear.size, thermal: thermal.size)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            ThermalHeading(title: "后摄校准") { mainAction }
            if let frozen {
                Text("两路已定格 · \(frozen.timingLabel)")
                    .font(.footnote.monospacedDigit())
                    .foregroundStyle(ThermalTheme.muted)
            } else {
                Text("将模组固定在 iPad 后摄旁，朝向同一个静止目标。")
                    .font(.subheadline)
                    .foregroundStyle(ThermalTheme.muted)
            }
            if let fit = activeFit, let rear, let thermal {
                Picker("显示方式", selection: $showOverlay) {
                    Text("双画面").tag(false)
                    Text("叠加预览").tag(true)
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 320)
                if showOverlay {
                    overlayPanel(rear: rear, thermal: thermal, fit: fit)
                } else {
                    sourcePanels
                }
            } else {
                sourcePanels
            }
            if frozen != nil { calibrationActions }
            if let fit = activeFit { parameters(fit) }
            synchronizationPanel
            if let notice { ThermalNotice(message: notice.message, isError: notice.failed) }
        }
        .task(id: usingRear) {
            if usingRear { await receiveRear() }
        }
        .task(id: lagFit) {
            if let fit = lagFit { await trackLag(fit) }
        }
        .task(id: takingSnapshot) {
            if takingSnapshot { await freezeSnapshot() }
        }
        .onChange(of: saved, initial: true) { _, updated in
            savedFit = FusionCalibration.parse(updated)
        }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .background {
                rearRequested = false
                latestRear = nil
                rearHistory = []
            }
        }
        .sheet(isPresented: $importing) { importSheet }
    }

    @ViewBuilder
    private var mainAction: some View {
        if frozen != nil {
            Button("返回实时", systemImage: "play.fill") {
                frozen = nil
                rearPoints = []
                thermalPoints = []
                start()
            }
            .buttonStyle(ThermalActionStyle())
        } else if rearRequested {
            Button(takingSnapshot ? "正在读取快照…" : "定格双画面", systemImage: "pause.fill", action: freeze)
                .buttonStyle(ThermalActionStyle(prominent: true))
                .disabled(rear == nil || (thermal == nil && session.phase != .snapshot) || session.capturing || takingSnapshot)
        } else {
            Button("开始校准", systemImage: "camera", action: start)
                .buttonStyle(ThermalActionStyle(prominent: true))
        }
    }

    private var sourcePanels: some View {
        let wide = width >= 570 && !dynamicType.isAccessibilitySize
        let layout = wide ? AnyLayout(HStackLayout(alignment: .top, spacing: 12)) :
            AnyLayout(VStackLayout(alignment: .leading, spacing: 12))
        let panelHeight = min(310, max(180, height * (wide ? 0.43 : 0.28)))
        return layout {
            AlignmentSource(title: "iPad 后摄", symbol: "camera", frame: rear, height: panelHeight,
                            status: rearStatus, orientation: .original, uprightOSD: false,
                            points: $rearPoints, marking: frozen != nil) {
                if needsPermission {
                    Button("打开相机设置", systemImage: "gearshape", action: onSettings)
                        .buttonStyle(ThermalActionStyle())
                }
            }
            AlignmentSource(title: "TB‑4117 热像", symbol: "viewfinder", frame: thermal, height: panelHeight,
                            status: session.phase == .snapshot ? "可定格一张测温快照。" : session.message,
                            orientation: orientation, uprightOSD: uprightOSD,
                            points: $thermalPoints, marking: frozen != nil) {
                if rearRequested && session.previewRequest == nil {
                    Button("重试热像", systemImage: "arrow.clockwise", action: onStartThermal)
                        .buttonStyle(ThermalActionStyle())
                        .disabled(session.capturing)
                }
            }
        }
    }

    private func overlayPanel(rear: FusionFrame, thermal: FusionFrame, fit: FusionCalibration) -> some View {
        let transform = FusionTransform(fit)
        return VStack(alignment: .leading, spacing: 13) {
            GeometryReader { geometry in
                let rect = fitImage(rear.size, in: geometry.size)
                let displayScale = rect.width / Double(rear.size.width)
                let layerWidth = displayScale * Double(thermal.size.width) * transform.magnification
                ZStack(alignment: .topLeading) {
                    Color.black
                    Image(decorative: rear.image, scale: 1)
                        .resizable()
                        .frame(width: rect.width, height: rect.height)
                        .position(x: rect.midX, y: rect.midY)
                    ThermalImageSurface(image: thermal.osd?.cleanImage ?? thermal.image, orientation: .original)
                        .frame(width: layerWidth, height: layerWidth * Double(thermal.size.height) / Double(thermal.size.width))
                        .scaleEffect(x: fit.mirror ? -1 : 1, y: 1)
                        .rotationEffect(.degrees(fit.rotation))
                        .opacity(opacity)
                        .position(x: rect.minX + transform.center.x * displayScale,
                                  y: rect.minY + transform.center.y * displayScale)
                }
                .mask {
                    Rectangle()
                        .frame(width: rect.width, height: rect.height)
                        .position(x: rect.midX, y: rect.midY)
                }
            }
            .frame(height: min(490, max(225, height * 0.57)))
            .background(ThermalTheme.inset)
            .clipShape(.rect(cornerRadius: 11))
            .accessibilityLabel("后摄与热像叠加画面")

            HStack(spacing: 12) {
                Text("热像透明度").font(.subheadline)
                Slider(value: $opacity, in: 0...1) { Text("热像透明度") }
                Text(opacity.formatted(.percent.precision(.fractionLength(0))))
                    .font(.subheadline.monospacedDigit())
            }
        }
        .padding(13)
        .thermalPanel()
    }

    private var calibrationActions: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("在两张图上点同一个位置可修正偏移。各点两个相距较远的位置可同时校准比例和角度。")
                .font(.subheadline)
                .foregroundStyle(ThermalTheme.muted)
            Toggle("对齐时镜像热像", isOn: $mirror)
                .font(.subheadline)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 9) {
                    solveButton
                    resetButton
                    reportButton
                }
                VStack(alignment: .leading, spacing: 9) {
                    solveButton
                    resetButton
                    reportButton
                }
            }
            Button("导入校准参数", systemImage: "doc.on.clipboard") {
                importCode = ""
                importing = true
            }
            .buttonStyle(ThermalActionStyle())
        }
        .padding(14)
        .thermalPanel()
    }

    private var solveButton: some View {
        let onePoint = rearPoints.count == 1 && thermalPoints.count == 1 && activeFit?.mirror == mirror
        let twoPoints = rearPoints.count == 2 && thermalPoints.count == 2
        return Button(onePoint ? "按单点对齐" : "按两点校准", systemImage: "scope", action: solve)
            .buttonStyle(ThermalActionStyle(prominent: true))
            .disabled(!onePoint && !twoPoints)
    }

    private var resetButton: some View {
        Button("重选标点", systemImage: "arrow.counterclockwise") {
            rearPoints = []
            thermalPoints = []
            showOverlay = false
            notice = nil
        }
        .buttonStyle(ThermalActionStyle())
    }

    private var reportButton: some View {
        Button("复制校准报告", systemImage: "doc.on.doc") {
            guard let frozen else { return }
            UIPasteboard.general.string = """
            TB4117 后摄校准
            后摄 \(frozen.rear.size.label) · \(pointLabels(rearPoints))
            热像原始尺寸 \(frozen.thermal.size.label) · \(pointLabels(thermalPoints)) · 显示 \(orientation.title)
            \(frozen.timingLabel) · 热像镜像 \(mirror ? "开" : "关")
            \(activeFit?.code ?? "尚未生成对齐参数")
            """
            notice = ("已复制校准报告。", false)
        }
        .buttonStyle(ThermalActionStyle())
    }

    private func parameters(_ fit: FusionCalibration) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            ThermalPanelTitle(title: "对齐参数", symbol: "slider.horizontal.3")
            if mountPreset != nil, draft == nil {
                Picker("13 英寸安装距离", selection: $mountDistance) {
                    ForEach(FusionMountDistance.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 320)
            }
            if fit == mountPreset && savedFit != fit && draft != fit {
                Text(mountDistance == .near ? "13 英寸近处参考" : "13 英寸安装预置")
                    .font(.subheadline)
                    .foregroundStyle(ThermalTheme.accent)
            }
            Text(String(format: "比例 %.3f× · 旋转 %+.1f° · X %+.1f%% · Y %+.1f%%",
                        fit.scale, fit.rotation, fit.x * 100, fit.y * 100))
                .font(.system(.footnote, design: .monospaced))
                .foregroundStyle(ThermalTheme.muted)
                .textSelection(.enabled)
            if draft == fit {
                Button("保存校准", systemImage: "checkmark.circle") {
                    guard let code = fit.code else { return }
                    savedCalibrationFlip = hardwareFlip
                    saved = code
                    savedFit = fit
                    mountDistance = .room
                    draft = nil
                    notice = ("已保存当前两路尺寸的校准。", false)
                }
                .buttonStyle(ThermalActionStyle())
            }
            if savedFit == fit || mountPreset == fit {
                Button("打开实时融合", systemImage: "square.2.layers.3d", action: onFusion)
                    .buttonStyle(ThermalActionStyle(prominent: true))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .thermalPanel()
    }

    private var synchronizationPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            ThermalPanelTitle(title: "双路同步", symbol: "timer")
            Toggle("手动补偿热像延迟", isOn: Binding(
                get: { manualLag != nil },
                set: { enabled in
                    let value = enabled ? delay : nil
                    manualLag = value
                    session.manualFusionLag = value
                }
            ))
            if manualLag != nil {
                Slider(value: Binding(get: { Double(delay) }, set: { value in
                    manualLag = Int(value)
                    session.manualFusionLag = Int(value)
                }),
                       in: 0...Double(FusionLagEstimator.maximumMilliseconds), step: 10) {
                    Text("热像延迟")
                }
            }
            Text(synchronizationLabel)
                .font(.footnote.monospacedDigit())
                .foregroundStyle(ThermalTheme.muted)
        }
        .padding(14)
        .thermalPanel()
    }

    private var synchronizationLabel: String {
        if manualLag != nil { return "手动同步 · \(delay) ms" }
        if usingRear && lagFit == nil { return "自动同步 · 等待两路画面对齐" }
        return session.lagProgress.description
    }

    private var importSheet: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text("粘贴校准参数后可预览对齐。")
                        .font(.subheadline)
                        .foregroundStyle(ThermalTheme.muted)
                    TextEditor(text: $importCode)
                        .font(.system(.body, design: .monospaced))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .frame(minHeight: 120, maxHeight: 230)
                        .accessibilityLabel("校准参数")
                }
                .padding(18)
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("导入校准参数")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { importing = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("导入", action: applyCode)
                        .disabled(importCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }

    private func start() {
        notice = nil
        rearRequested = true
        needsPermission = false
        latestRear = nil
        rearHistory = []
        rearStatus = "正在启动后摄…"
        if session.previewRequest == nil && session.phase != .snapshot { onStartThermal() }
    }

    private func receiveRear() async {
        let allowed = await RearCameraFeed.requestAccess()
        guard !Task.isCancelled else { return }
        guard allowed else {
            needsPermission = true
            rearStatus = "请允许相机权限后重试。"
            rearRequested = false
            return
        }
        for await update in RearCameraFeed.updates(minimumInterval: .milliseconds(28)) {
            guard !Task.isCancelled else { return }
            switch update {
            case .frame(let frame):
                latestRear = frame
                rearHistory.append(frame)
                rearHistory.removeAll { $0.arrival.duration(to: frame.arrival) > .seconds(FusionLagEstimator.rearHistorySeconds) }
                if rearHistory.count > 44 { rearHistory.removeFirst(rearHistory.count - 44) }
            case .waiting(let message):
                latestRear = nil
                rearHistory = []
                rearStatus = message
            case .failure(let message):
                latestRear = nil
                rearHistory = []
                rearStatus = message
                rearRequested = false
            }
        }
    }

    private func trackLag(_ fit: FusionCalibration) async {
        guard let crop = FusionCrop.intersection(FusionTransform(fit)) else { return }
        let history = FusionMotionHistory()
        while !Task.isCancelled {
            let (lag, progress) = await history.observe(rear: rearHistory, thermal: session.recentThermalFramesForSync(),
                                                        fit: fit, crop: crop)
            guard !Task.isCancelled, lagFit == fit else { return }
            if let lag {
                let applied = session.storeMeasuredLag(Int((lag * 1000).rounded()))
                if session.cachedFusionLag != applied {
                    session.cachedFusionLag = applied
                    automaticLag = applied
                }
            } else if session.lagProgress.milliseconds == nil && session.lagProgress != progress {
                session.lagProgress = progress
            }
            try? await Task.sleep(for: .milliseconds(22))
        }
    }

    private func freeze() {
        if session.phase == .snapshot {
            takingSnapshot = true
            return
        }
        let now = ContinuousClock.now
        guard let thermal = session.fusionFrame, thermal.arrival.duration(to: now) <= .milliseconds(400),
              let matched = FusionLagEstimator.nearest(to: thermal.captureTime, rearTimes: rearHistory.map(\.captureTime),
                                                      lag: Double(delay) / 1000) else {
            notice = ("等待两路都收到新的画面，再定格。", true)
            return
        }
        setFrozen(rear: rearHistory[matched], thermal: thermal, thermalStill: false)
    }

    private func freezeSnapshot() async {
        defer { takingSnapshot = false }
        let capture = await session.captureSnapshot()
        guard !Task.isCancelled else { return }
        guard let capture, let latestRear, latestRear.arrival.duration(to: .now) <= .seconds(1) else {
            notice = (session.captureError ?? "未能定格两路，请重试。", true)
            return
        }
        let thermal = FusionFrame(image: capture.image, arrival: .now, osd: capture.osd)
        setFrozen(rear: latestRear, thermal: thermal, thermalStill: true)
    }

    private func setFrozen(rear: FusionFrame, thermal: FusionFrame, thermalStill: Bool) {
        frozen = FrozenPair(rear: rear, thermal: thermal, thermalStill: thermalStill, delayMilliseconds: delay)
        mirror = activeFit?.mirror ?? false
        rearPoints = []
        thermalPoints = []
        showOverlay = false
        notice = nil
    }

    private func solve() {
        guard let frozen else { return }
        let fit: FusionCalibration?
        if rearPoints.count == 1, thermalPoints.count == 1, let base = activeFit, base.mirror == mirror {
            fit = base.aligning(rearPixel: rearPoints[0], thermalPixel: thermalPoints[0])
        } else {
            fit = FusionCalibration.solve(rear: frozen.rear.size, thermal: frozen.thermal.size,
                                          rearPoints: rearPoints, thermalPoints: thermalPoints, mirror: mirror)
        }
        guard let fit else {
            notice = ("标点间距太短或参数超出范围，请重选相距更远的同一对位置。", true)
            return
        }
        draft = fit
        showOverlay = true
        notice = nil
    }

    private func applyCode() {
        importing = false
        guard let frozen, let fit = FusionCalibration.parse(importCode),
              fit.rear == frozen.rear.size, fit.thermal == frozen.thermal.size else {
            notice = ("校准参数格式无效，或分辨率与当前两路画面不一致。", true)
            return
        }
        draft = fit
        mirror = fit.mirror
        showOverlay = true
        notice = nil
    }
}

private struct AlignmentSource<Actions: View>: View {
    let title: String
    let symbol: String
    let frame: FusionFrame?
    let height: CGFloat
    let status: String
    let orientation: ThermalOrientation
    let uprightOSD: Bool
    @Binding var points: [FusionPixel]
    let marking: Bool
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                ThermalPanelTitle(title: title, symbol: symbol)
                Spacer(minLength: 4)
                if let frame {
                    Text(orientation.displaySize(frame.size).label)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(ThermalTheme.muted)
                }
            }
            Group {
                if let frame {
                    GeometryReader { geometry in image(frame, in: geometry.size) }
                } else {
                    VStack(spacing: 10) {
                        Image(systemName: symbol).foregroundStyle(ThermalTheme.accent)
                            .accessibilityHidden(true)
                        Text(status).multilineTextAlignment(.center)
                            .font(.subheadline).foregroundStyle(ThermalTheme.muted)
                        actions()
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(height: height)
            .background(ThermalTheme.inset)
            .clipShape(.rect(cornerRadius: 10))
            if marking, let frame {
                Text(pointLabels(points.map { orientation.displayPixel($0, in: frame.size) }))
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(ThermalTheme.muted)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(12)
        .thermalPanel()
    }

    private func image(_ frame: FusionFrame, in container: CGSize) -> some View {
        let dimensions = orientation.displaySize(frame.size)
        let rect = fitImage(dimensions, in: container)
        let label = uprightOSD && orientation != .original ? frame.osd?.label : nil
        return ThermalImageSurface(image: frame.image, orientation: orientation)
            .frame(width: rect.width, height: rect.height)
            .contentShape(Rectangle())
            .onTapGesture(coordinateSpace: .local) { point in
                guard marking, points.count < 2, rect.width > 0, rect.height > 0 else { return }
                let x = min(dimensions.width - 1, max(0, Int(point.x / rect.width * Double(dimensions.width))))
                let y = min(dimensions.height - 1, max(0, Int(point.y / rect.height * Double(dimensions.height))))
                points.append(orientation.sourcePixel(FusionPixel(x: x, y: y), in: frame.size))
            }
            .overlay(alignment: .topLeading) {
                ForEach(points.indices, id: \.self) { index in
                    let point = orientation.displayPixel(points[index], in: frame.size)
                    let x = (Double(point.x) + 0.5) / Double(dimensions.width) * rect.width
                    let y = (Double(point.y) + 0.5) / Double(dimensions.height) * rect.height
                    Text("\(index + 1)")
                        .font(.caption.weight(.bold).monospacedDigit())
                        .foregroundStyle(.black)
                        .frame(width: 19, height: 19)
                        .background(index == 0 ? ThermalTheme.accent : ThermalTheme.green, in: Circle())
                        .overlay { Circle().strokeBorder(.black, lineWidth: 1) }
                        .position(x: x, y: y)
                        .allowsHitTesting(false)
                }
            }
            .overlay(alignment: .bottomLeading) {
                if let label { ThermalOSDBadge(image: label).padding(8) }
            }
            .position(x: rect.midX, y: rect.midY)
            .accessibilityLabel(title)
    }
}

private func pointLabels(_ points: [FusionPixel]) -> String {
    (0..<2).map { index in
        "点\(index + 1) \(points.indices.contains(index) ? points[index].label : "—")"
    }.joined(separator: "　")
}

private func fitImage(_ dimensions: FusionImageSize, in container: CGSize) -> CGRect {
    let scale = min(container.width / Double(dimensions.width), container.height / Double(dimensions.height))
    let width = Double(dimensions.width) * scale
    let height = Double(dimensions.height) * scale
    return CGRect(x: (container.width - width) / 2, y: (container.height - height) / 2, width: width, height: height)
}

#Preview("后摄校准") { ThermalWorkspace(page: .alignment) }
