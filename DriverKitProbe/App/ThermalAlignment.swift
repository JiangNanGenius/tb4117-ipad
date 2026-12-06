import SwiftUI
import UIKit

struct ThermalAlignment: View {
    let session: ThermalSession
    let width: CGFloat
    let height: CGFloat
    @Binding var mountDistance: FusionMountDistance
    let orientation: ThermalOrientation
    let uprightOSD: Bool
    let hardwareFlip: Int?
    let running: Bool
    let interpretThermalInput: (ContinuousClock.Instant) -> (ThermalInputPalette, Float)
    let pair: FusionViewPair?
    let processed: CameraFrame?
    let latestRear: FusionFrame?
    let rearProblem: String?
    let needsPermission: Bool
    let onStartThermal: () -> Void
    let onSettings: () -> Void
    let onFusion: () -> Void

    @Environment(\.dynamicTypeSize) private var dynamicType
    @AppStorage("tb4117.fusionCalibration") private var saved = ""
    @AppStorage("tb4117.savedCalibrationFlip") private var savedCalibrationFlip: Int?
    @AppStorage("tb4117.fusionDistanceProfile") private var profileCode = ""
    @AppStorage("tb4117.manualFusionAdjustments") private var adjustmentCode = ""
    @AppStorage("tb4117.fusionColorStrength") private var strength = 0.65
    @AppStorage("tb4117.fusionColorStyle") private var style = FusionColorStyle.iron
    @AppStorage("tb4117.cameraZoom") private var zoom = 1.0
    @AppStorage("tb4117.manualThermalLag") private var manualLag: Int?
    @State private var frozen: FrozenPair?
    @State private var takingSnapshot = false
    @State private var rearPoints: [FusionPixel] = []
    @State private var thermalPoints: [FusionPixel] = []
    @State private var draft: FusionCalibration?
    @State private var draftAnchor: FusionDistanceProfile.Anchor?
    @State private var draftImage: CGImage?
    @State private var fineTuning: FusionAdjustment?
    @State private var checkError: Double?
    @State private var compareGeometry = false
    @State private var stage: DistanceStage?
    @State private var nearAnchor: FusionDistanceProfile.Anchor?
    @State private var calibrationCameraID: String?
    @State private var mirror = false
    @State private var showOverlay = false
    @State private var notice: (message: String, failed: Bool)?
    @State private var importing = false
    @State private var importCode = ""

    private enum DistanceStage {
        case near, far

        var instruction: String {
            switch self {
            case .near: "近处 · 将带有四个清楚轮廓的物体放在约 0.5 米处。"
            case .far: "远处 · 保持模组安装位置，在约 2 米处选取同一物体的四个位置。"
            }
        }
    }

    private struct FrozenPair: Sendable {
        let rear: FusionFrame
        let thermal: FusionFrame
        let geometry: FusionViewGeometry?
        let image: CGImage?
        let residual: Double?
        var measurement: ThermalSnapshot?
    }

    private struct DraftRender: Equatable, Sendable {
        let fit: FusionCalibration
        let comparison: Bool
    }

    private var delay: Int { session.appliedFusionLag }
    private var rear: FusionFrame? { frozen?.rear ?? pair?.rear ?? latestRear }
    private var thermal: FusionFrame? { frozen?.thermal ?? pair?.thermal ?? session.fusionFrame }
    private var geometry: FusionViewGeometry? { frozen.map(\.geometry) ?? pair?.geometry }
    private var fineFit: FusionCalibration? {
        guard let frozen, let fineTuning, let reference = frozen.geometry?.reference else { return nil }
        return fineTuning.applied(to: reference).matchingFraming(rear: frozen.rear.size, thermal: frozen.thermal.size)
    }
    private var previewFit: FusionCalibration? { draft ?? fineFit }
    private var activeFit: FusionCalibration? { previewFit ?? geometry?.fit }
    private var draftRender: DraftRender? {
        guard frozen != nil, let fit = compareGeometry ? activeFit : previewFit else { return nil }
        return .init(fit: fit, comparison: compareGeometry)
    }
    private var overlay: CGImage? {
        if draftRender != nil { return draftImage }
        if let frozen { return frozen.image }
        guard let pair, let processed, processed.arrival == pair.thermal.arrival else { return nil }
        return processed.image
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            ThermalHeading(title: "后摄校准") { mainAction }
            if let stage {
                HStack {
                    Text(stage.instruction).foregroundStyle(ThermalTheme.text)
                    Spacer(minLength: 10)
                    Button("取消双距离", action: cancelProfile).buttonStyle(ThermalActionStyle())
                }
            } else {
                Text("将模组固定在 iPad 后摄旁，朝向同一个静止目标。")
                    .font(.subheadline).foregroundStyle(ThermalTheme.muted)
                Picker("对齐距离", selection: $mountDistance) {
                    ForEach(FusionMountDistance.allCases, id: \.self) { Text($0.shortLabel).tag($0) }
                }
                .pickerStyle(.segmented).frame(maxWidth: 320).disabled(frozen != nil)
            }
            Text(pairLabel).font(.footnote.monospacedDigit()).foregroundStyle(ThermalTheme.muted)
            if overlay != nil || showOverlay || draftRender != nil {
                Picker("显示方式", selection: $showOverlay) {
                    Text("双画面").tag(false)
                    Text(compareGeometry ? "叠图对照" : "成片预览").tag(true)
                }
                .pickerStyle(.segmented).frame(maxWidth: 320)
                .accessibilityIdentifier("alignment.display")
            }
            if showOverlay {
                overlayPanel
                if frozen != nil, activeFit != nil {
                    Toggle("显示叠图以检查重影", isOn: $compareGeometry)
                        .font(.subheadline)
                        .accessibilityIdentifier("alignment.comparison")
                }
            } else { sourcePanels }
            if let base = frozen?.geometry?.base, fineTuning != nil { fineTuningPanel(base) }
            else if frozen != nil { calibrationActions }
            if let fit = activeFit { parameters(fit) }
            synchronizationPanel
            if let notice { ThermalNotice(message: notice.message, isError: notice.failed) }
        }
        .task(id: takingSnapshot) {
            if takingSnapshot { await freezeSnapshot() }
        }
        .task(id: draftRender) { await renderDraft() }
        .onChange(of: rearPoints) { _, _ in invalidateFit() }
        .onChange(of: thermalPoints) { _, _ in invalidateFit() }
        .sheet(isPresented: $importing) { importSheet }
    }

    private var pairLabel: String {
        if let frozen {
            return frozen.residual.map { "已定格 · 配对残差 \($0.formatted(.number.precision(.fractionLength(0)))) ms" } ?? "已定格测温快照 · 静止场景"
        }
        guard let pair else { return "等待同步帧" }
        return "同步配对 · 补偿 \(pair.lagMilliseconds) ms · 残差 \(pair.residualMilliseconds.formatted(.number.precision(.fractionLength(0)))) ms"
    }

    @ViewBuilder
    private var mainAction: some View {
        if frozen != nil {
            Button("返回实时", systemImage: "play.fill", action: resumeLive).buttonStyle(ThermalActionStyle())
        } else if running {
            Button(takingSnapshot ? "正在读取快照…" : "定格双画面", systemImage: "pause.fill", action: freeze)
                .buttonStyle(ThermalActionStyle(prominent: true))
                .disabled((pair == nil && (stage != nil || session.phase != .snapshot || latestRear == nil)) ||
                          session.capturing || takingSnapshot)
                .accessibilityIdentifier("alignment.freeze")
        } else {
            Button("开始校准", systemImage: "camera", action: onStartThermal)
                .buttonStyle(ThermalActionStyle(prominent: true))
        }
    }

    private var sourcePanels: some View {
        let wide = width >= 570 && !dynamicType.isAccessibilitySize
        let layout = wide ? AnyLayout(HStackLayout(alignment: .top, spacing: 12)) :
            AnyLayout(VStackLayout(alignment: .leading, spacing: 12))
        let panelHeight = min(310, max(180, height * (wide ? 0.43 : 0.28)))
        let maxPoints = 12
        return layout {
            AlignmentSource(title: "iPad 后摄", symbol: "camera", frame: rear, height: panelHeight,
                            status: rearProblem ?? "等待后摄画面。", orientation: .original, uprightOSD: false,
                            points: $rearPoints, marking: frozen != nil, maximumPoints: maxPoints) {
                if needsPermission {
                    Button("打开相机设置", systemImage: "gearshape", action: onSettings).buttonStyle(ThermalActionStyle())
                }
            }
            AlignmentSource(title: "TB‑4117 热像", symbol: "viewfinder", frame: thermal, height: panelHeight,
                            status: session.message, orientation: orientation, uprightOSD: uprightOSD,
                            points: $thermalPoints, marking: frozen != nil, maximumPoints: maxPoints) {
                if session.previewRequest == nil {
                    Button("重试热像", systemImage: "arrow.clockwise", action: onStartThermal)
                        .buttonStyle(ThermalActionStyle()).disabled(session.capturing)
                }
            }
        }
    }

    private var overlayPanel: some View {
        Group {
            if let overlay {
                Image(decorative: overlay, scale: 1).resizable().scaledToFit()
                    .accessibilityLabel("后摄与热像成片")
                    .accessibilityIdentifier("alignment.processed-image")
            } else {
                ProgressView("等待成片预览")
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: min(490, max(225, height * 0.57)))
        .background(ThermalTheme.inset)
        .clipShape(.rect(cornerRadius: 11))
    }

    private var calibrationActions: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("同一平面上的四个以上标点可校准透视。按相同顺序点两张图，尽量覆盖四周。")
                .font(.subheadline).foregroundStyle(ThermalTheme.muted)
            Text(stage == nil ? "各点一个位置可平移。标满 10 对且分布足够广时，会检查是否需要修正镜头弯曲。" :
                    "在相同安装位置重复标点。标满 10 对且分布足够广时，会检查是否需要修正镜头弯曲。")
                .font(.footnote).foregroundStyle(ThermalTheme.muted)
            if rearPoints.count >= 5 || thermalPoints.count >= 5 {
                Text("最后一对标点用于独立校验。")
                    .font(.footnote).foregroundStyle(ThermalTheme.muted)
            }
            Toggle("镜像热像", isOn: Binding(get: { mirror }, set: { mirror = $0; invalidateFit() }))
                .disabled(stage == .far)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 9) { solveButton; resetButton; reportButton }
                VStack(alignment: .leading, spacing: 9) { solveButton; resetButton; reportButton }
            }
            if stage == nil {
                if frozen?.geometry?.base != nil {
                    Button("微调位置", systemImage: "slider.horizontal.3", action: startFineTuning)
                    .buttonStyle(ThermalActionStyle())
                    .accessibilityIdentifier("alignment.fine-tune")
                }
                Button("导入校准参数", systemImage: "doc.on.clipboard") {
                    importCode = ""
                    importing = true
                }
                .buttonStyle(ThermalActionStyle())
            }
        }
        .padding(14).thermalPanel()
    }

    private var solveButton: some View {
        let countsAgree = rearPoints.count == thermalPoints.count
        let single = stage == nil && rearPoints.count == 1 && activeFit?.mirror == mirror
        let multiple = (stage == nil && rearPoints.count == 2) || (4...12).contains(rearPoints.count)
        let title = single ? "按单点对齐" : (rearPoints.count >= 4 ? "计算镜头校准" : "计算校准")
        return Button(title, systemImage: "scope", action: solve)
            .buttonStyle(ThermalActionStyle(prominent: true)).disabled(!countsAgree || !(single || multiple))
    }

    private func fineTuningPanel(_ base: FusionCalibration) -> some View {
        let width = Double(base.rear.width), height = Double(base.rear.height)
        return VStack(alignment: .leading, spacing: 11) {
            ThermalPanelTitle(title: "微调位置", symbol: "slider.horizontal.3")
            tuningSlider("横移", key: \.horizontal, range: -0.2...0.2, step: 1 / width, units: width, digits: 0, suffix: " px")
            tuningSlider("纵移", key: \.vertical, range: -0.2...0.2, step: 1 / height, units: height, digits: 0, suffix: " px")
            tuningSlider("比例", key: \.scale, range: 0.8...1.2, step: 0.002, units: 100, digits: 1, suffix: "%")
            tuningSlider("旋转", key: \.rotation, range: -8...8, step: 0.1, units: 1, digits: 1, suffix: "°")
            HStack {
                Button("锁定微调", systemImage: "lock", action: saveFineTuning)
                    .buttonStyle(ThermalActionStyle(prominent: true))
                    .disabled(fineFit.flatMap { FusionCrop.intersection(FusionTransform($0)) } == nil)
                Button("恢复初值") { fineTuning = FusionAdjustment() }
                Button("取消") { fineTuning = nil; showOverlay = false }
            }
            .buttonStyle(ThermalActionStyle())
        }
        .padding(14)
        .thermalPanel()
    }

    private func tuningSlider(_ title: String, key: WritableKeyPath<FusionAdjustment, Double>, range: ClosedRange<Double>,
                              step: Double, units: Double, digits: Int, suffix: String) -> some View {
        let value = Binding(
            get: { (fineTuning ?? FusionAdjustment())[keyPath: key] },
            set: { fineTuning?[keyPath: key] = $0 }
        )
        return VStack(alignment: .leading, spacing: 4) {
            LabeledContent(title, value: (value.wrappedValue * units).formatted(.number.precision(.fractionLength(digits))) + suffix)
                .font(.subheadline.monospacedDigit())
            Slider(value: value, in: range, step: step) { Text(title) }
        }
    }

    private func saveFineTuning() {
        guard let frozen, let base = frozen.geometry?.base, let fineTuning else { return }
        var adjustments = FusionManualAdjustments.parse(adjustmentCode)
        adjustments.save(fineTuning, for: base, cameraID: frozen.rear.cameraID)
        adjustmentCode = adjustments.code
        resumeLive()
        notice = ("已锁定本档的微调。", false)
    }

    private func startFineTuning() {
        if frozen == nil { freeze() }
        guard let frozen, let base = frozen.geometry?.base else { return }
        clearDraft()
        fineTuning = FusionManualAdjustments.parse(adjustmentCode).correction(for: base, cameraID: frozen.rear.cameraID)
        showOverlay = true
    }

    private var resetButton: some View {
        Button("重选标点", systemImage: "arrow.counterclockwise", action: clearDraft).buttonStyle(ThermalActionStyle())
    }

    private var reportButton: some View {
        Button("复制校准报告", systemImage: "doc.on.doc") {
            guard let frozen else { return }
            UIPasteboard.general.string = """
            TB4117 后摄校准
            后摄 \(frozen.rear.size.label) · \(pointLabels(rearPoints))
            热像原始尺寸 \(frozen.thermal.size.label) · \(pointLabels(thermalPoints)) · 显示 \(orientation.title)
            \(pairLabel) · \(geometry?.source ?? "手动标点")
            \(activeFit?.code ?? "尚未生成对齐参数")
            \(session.synchronizationReport)
            \(session.spatialReport)
            \(session.report)
            """
            notice = ("已复制校准报告。", false)
        }
        .buttonStyle(ThermalActionStyle())
    }

    private func parameters(_ fit: FusionCalibration) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            ThermalPanelTitle(title: "对齐参数", symbol: "slider.horizontal.3")
            Text(previewFit == nil ? (geometry?.source ?? "当前校准") : "校准预览")
                .font(.subheadline).foregroundStyle(ThermalTheme.accent)
            Text(String(format: "比例 %.3f× · 旋转 %+.2f° · X %+.2f%% · Y %+.2f%%",
                        fit.scale, fit.rotation, fit.x * 100, fit.y * 100))
                .font(.system(.footnote, design: .monospaced)).foregroundStyle(ThermalTheme.muted).textSelection(.enabled)
            if let optics = fit.optics {
                let correction = switch (optics.radial, optics.perspective) {
                case (0, .zero): "横纵比例与画幅偏斜已校准"
                case (0, _): "横纵比例与透视已校准"
                default: "横纵比例、透视与径向畸变已校准"
                }
                Text(correction)
                    .font(.footnote).foregroundStyle(ThermalTheme.muted)
            }
            if let anchor = draftAnchor {
                Text(String(format: "标点均方根误差 %.1f 后摄像素", anchor.errorPixels))
                    .font(.footnote.monospacedDigit())
            }
            if let checkError {
                Text(String(format: "预留点误差 %.1f px（折算到 640 宽）", checkError))
                    .font(.footnote.monospacedDigit())
                    .foregroundStyle(checkError <= 10 ? ThermalTheme.green : ThermalTheme.red)
            }
            if draft != nil {
                Button(stage == .near ? "确认近处" : (stage == .far ? "保存双距离" : "保存校准"),
                       systemImage: "checkmark.circle", action: saveDraft)
                    .buttonStyle(ThermalActionStyle(prominent: true))
                    .disabled((stage != nil && draftAnchor?.usable != true) ||
                              (draftAnchor?.usable == false) || (checkError ?? 0) > 10)
            } else if stage == nil {
                ViewThatFits(in: .horizontal) {
                    HStack { openFusion; quickFineTuning }
                    VStack(alignment: .leading) { openFusion; quickFineTuning }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding(14).thermalPanel()
    }

    private var openFusion: some View {
        Button("打开实时融合", systemImage: "square.2.layers.3d", action: onFusion)
            .buttonStyle(ThermalActionStyle(prominent: true))
    }

    @ViewBuilder
    private var quickFineTuning: some View {
        if frozen == nil, pair?.geometry != nil {
            Button("校正偏移", systemImage: "arrow.left.and.right", action: startFineTuning)
                .buttonStyle(ThermalActionStyle())
        }
    }

    private var synchronizationPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            ThermalPanelTitle(title: "双路同步", symbol: "timer")
            Text(manualLag == nil ? session.lagProgress.description : "手动同步 · \(delay) ms")
                .font(.footnote.monospacedDigit()).foregroundStyle(ThermalTheme.muted)
            if stage == nil {
                Button("双距离校准", systemImage: "scope") { resumeLive(); stage = .near; onStartThermal() }
                    .buttonStyle(ThermalActionStyle()).accessibilityIdentifier("alignment.distance-calibration")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding(14).thermalPanel()
    }

    private var importSheet: some View {
        NavigationStack {
            TextEditor(text: $importCode)
                .font(.system(.body, design: .monospaced)).textInputAutocapitalization(.never).autocorrectionDisabled()
                .padding(18).accessibilityLabel("校准参数")
                .navigationTitle("导入校准参数").navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("取消") { importing = false } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("导入", action: applyCode).disabled(importCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
        }
    }

    private func freeze() {
        if session.phase == .snapshot, stage == nil {
            takingSnapshot = true
            return
        }
        guard let pair, FusionTiming.isRecent(pair.thermal.arrival, now: .now) else {
            notice = ("等待一对新的同步帧，再定格。", true)
            return
        }
        let image = processed.flatMap { $0.arrival == pair.thermal.arrival ? $0.image : nil }
        clearDraft()
        frozen = FrozenPair(rear: pair.rear, thermal: pair.thermal, geometry: pair.geometry,
                            image: image, residual: pair.residualMilliseconds)
        mirror = nearAnchor?.fit.mirror ?? pair.geometry?.fit.mirror ?? false
    }

    private func freezeSnapshot() async {
        defer { takingSnapshot = false }
        let capture = await session.captureSnapshot()
        guard !Task.isCancelled else { return }
        guard let capture, let latestRear, FusionTiming.isRecent(latestRear.arrival, now: .now) else {
            notice = (session.captureError ?? "请固定设备后重试。", true)
            return
        }
        clearDraft()
        let thermal = FusionFrame(image: capture.image, arrival: .now, osd: capture.osd)
        frozen = FrozenPair(rear: latestRear, thermal: thermal, geometry: nil, image: nil, residual: nil, measurement: capture.data)
        mirror = false
    }

    private func clearDraft() {
        rearPoints = []
        thermalPoints = []
        draft = nil
        draftAnchor = nil
        draftImage = nil
        fineTuning = nil
        checkError = nil
        compareGeometry = false
        showOverlay = false
        notice = nil
    }

    private func invalidateFit() {
        guard draft != nil else { return }
        draft = nil
        draftAnchor = nil
        draftImage = nil
        checkError = nil
        compareGeometry = false
        showOverlay = false
        notice = nil
    }

    private func resumeLive() {
        frozen = nil
        clearDraft()
    }

    private func cancelProfile() {
        stage = nil
        nearAnchor = nil
        calibrationCameraID = nil
        resumeLive()
    }

    private func solve() {
        guard let frozen else { return }
        checkError = nil
        if stage == nil, rearPoints.count == 1, thermalPoints.count == 1, let baseline = activeFit, baseline.mirror == mirror {
            draftAnchor = nil
            draft = baseline.aligning(rearPixel: rearPoints[0], thermalPixel: thermalPoints[0])
        } else {
            let count = rearPoints.count
            let used = count > 4 ? count - 1 : count
            let rearMarks = Array(rearPoints.prefix(used)), heatMarks = Array(thermalPoints.prefix(used))
            let result = used == 2 ?
                FusionCalibration.measurement(rear: frozen.rear.size, thermal: frozen.thermal.size,
                                              rearPoints: rearMarks, thermalPoints: heatMarks, mirror: mirror) :
                FusionCalibration.opticalMeasurement(rear: frozen.rear.size, thermal: frozen.thermal.size,
                                                     rearPoints: rearMarks, thermalPoints: heatMarks, mirror: mirror)
            draftAnchor = result
            draft = result?.fit
            if let fit = result?.fit, rearPoints.count > used {
                let transform = FusionTransform(fit)
                let errors = zip(rearPoints.dropFirst(used), thermalPoints.dropFirst(used)).map { rearPoint, thermalPoint in
                    let projected = transform.project(CGPoint(x: Double(thermalPoint.x) + 0.5, y: Double(thermalPoint.y) + 0.5))
                    return hypot(projected.x - (Double(rearPoint.x) + 0.5), projected.y - (Double(rearPoint.y) + 0.5))
                }
                if let error = errors.max(), error.isFinite {
                    checkError = error * 640 / Double(fit.rear.width)
                } else { checkError = .infinity }
            }
        }
        guard draft != nil else {
            notice = ("标点太集中或参数超出范围，请重选分散的共同位置。", true)
            return
        }
        compareGeometry = draft?.optics != nil
        showOverlay = true
        notice = draftAnchor?.usable == false || (checkError ?? 0) > 10
            ? ("校验误差较大。请在同一平面重新选择对应位置。", true) : nil
    }

    private func renderDraft() async {
        guard let frozen, let request = draftRender, let overlap = FusionCrop.intersection(FusionTransform(request.fit)) else {
            draftImage = nil
            return
        }
        let crop = FusionCrop.zoomed(overlap, by: zoom)
        let color = style, amount = Float(strength)
        let (input, polarity) = interpretThermalInput(frozen.thermal.arrival)
        let image = await Task.detached(priority: .userInitiated) {
            if request.comparison {
                return FusionRenderer.registrationPreview(rear: frozen.rear, thermal: frozen.thermal, calibration: request.fit, crop: crop)
            }
            if let data = frozen.measurement {
                return FusionRenderer.temperatureMap(rear: frozen.rear, data: data, fit: request.fit, crop: crop,
                                                      strength: amount, style: color)?.frame.image
            }
            return FusionRenderer.render(rear: frozen.rear, thermal: frozen.thermal, calibration: request.fit,
                                         crop: crop, strength: amount, style: color, grayPolarity: polarity,
                                         input: input, suppressGhosts: true)
        }.value
        guard !Task.isCancelled, draftRender == request else { return }
        draftImage = image
    }

    private func saveDraft() {
        guard let draft, (checkError ?? 0) <= 10, draftAnchor?.usable != false else { return }
        if stage == nil, let frozen, let geometry = frozen.geometry {
            var adjustments = FusionManualAdjustments.parse(adjustmentCode)
            if let correction = FusionAdjustment.between(base: geometry.reference, target: draft) {
                adjustments.save(correction, for: geometry.base, cameraID: frozen.rear.cameraID)
            } else {
                adjustments.saveFit(draft, for: geometry.base, cameraID: frozen.rear.cameraID)
            }
            adjustmentCode = adjustments.code
            resumeLive()
            notice = ("已保存本距离档的标点校准。", false)
            return
        }
        if let stage {
            guard let anchor = draftAnchor, anchor.usable, let frozen else { return }
            if stage == .near {
                nearAnchor = anchor
                calibrationCameraID = frozen.rear.cameraID
                resumeLive()
                self.stage = .far
                return
            }
            guard let nearAnchor, calibrationCameraID == frozen.rear.cameraID else {
                notice = ("两次校准使用了不同的后摄，请重新校准。", true)
                return
            }
            let profile = FusionDistanceProfile(near: nearAnchor, far: anchor, rearCameraID: calibrationCameraID)
            guard let range = FusionRegistrationRange(far: anchor.fit, near: nearAnchor.fit, fallbackDepth: 0),
                  FusionCrop.fitted(to: range, retaining: nil) != nil, let code = profile.code else {
                notice = ("两组画面的方向、比例或共同视野不匹配，请用相同安装位置重新校准。", true)
                return
            }
            profileCode = code
        }
        guard let code = draft.code else { return }
        if stage == nil { profileCode = "" }
        savedCalibrationFlip = hardwareFlip
        saved = code
        mountDistance = .room
        let paired = stage != nil
        cancelProfile()
        notice = (paired ? "已锁定近处与远处的手动校准。" : "已锁定手动校准。", false)
    }

    private func applyCode() {
        importing = false
        guard let frozen, let fit = FusionCalibration.parse(importCode)?
            .matchingFraming(rear: frozen.rear.size, thermal: frozen.thermal.size) else {
            notice = ("参数格式无效，或画幅与当前画面不同。", true)
            return
        }
        draft = fit
        draftAnchor = nil
        checkError = nil
        draftImage = nil
        mirror = fit.mirror
        compareGeometry = fit.optics != nil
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
    let maximumPoints: Int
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
                guard marking, points.count < maximumPoints, rect.width > 0, rect.height > 0 else { return }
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
    (0..<max(2, points.count)).map { index in
        "点\(index + 1) \(points.indices.contains(index) ? points[index].label : "—")"
    }.joined(separator: "　")
}

func fitImage(_ dimensions: FusionImageSize, in container: CGSize) -> CGRect {
    let scale = min(container.width / Double(dimensions.width), container.height / Double(dimensions.height))
    let width = Double(dimensions.width) * scale
    let height = Double(dimensions.height) * scale
    return CGRect(x: (container.width - width) / 2, y: (container.height - height) / 2, width: width, height: height)
}

#Preview("后摄校准") { ThermalWorkspace(page: .alignment) }
