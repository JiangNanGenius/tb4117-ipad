import Foundation

struct FusionImageSize: Codable, Equatable, Sendable {
    let width: Int
    let height: Int

    var label: String { "\(width) × \(height)" }

    fileprivate var isValid: Bool { (1...8192).contains(width) && (1...8192).contains(height) }

    func hasSameAspect(as other: Self) -> Bool {
        isValid && other.isValid && width * other.height == height * other.width
    }

    fileprivate func centered(_ pixel: FusionPixel) -> SIMD2<Double>? {
        guard isValid, (0..<width).contains(pixel.x), (0..<height).contains(pixel.y) else { return nil }
        let units = Double(width)
        return SIMD2((Double(pixel.x) + 0.5 - units / 2) / units,
                     (Double(pixel.y) + 0.5 - Double(height) / 2) / units)
    }
}

struct RearCameraFraming: Equatable, Sendable {
    let widthFraction: Double
    let heightFraction: Double

    static let unchanged = Self(widthFraction: 1, heightFraction: 1)

    static func matching(_ reference: FusionImageSize, fieldOfView: Double, source: FusionImageSize,
                         sourceFieldOfView: Double) -> Self? {
        guard reference.isValid, source.isValid, (10...140).contains(fieldOfView),
              (10...140).contains(sourceFieldOfView) else { return nil }
        let width = tan(fieldOfView * .pi / 360) / tan(sourceFieldOfView * .pi / 360)
        let height = Double(source.width) * width * Double(reference.height) / Double(reference.width * source.height)
        // Small format/FOV rounding at the boundary is safe; a sensor crop cannot reveal a wider field.
        guard width <= 1.005, height <= 1.005 else { return nil }
        return Self(widthFraction: min(1, width), heightFraction: min(1, height))
    }

    func rect(in source: CGRect) -> CGRect {
        let width = source.width * widthFraction, height = source.height * heightFraction
        return CGRect(x: source.midX - width / 2, y: source.midY - height / 2, width: width, height: height)
    }

    func sourcePoint(_ displayed: CGPoint) -> CGPoint {
        CGPoint(x: (1 - widthFraction) / 2 + displayed.x * widthFraction,
                y: (1 - heightFraction) / 2 + displayed.y * heightFraction)
    }
}

struct FusionPixel: Equatable, Sendable {
    let x: Int
    let y: Int

    var label: String { "(\(x), \(y))" }
}

enum FusionTiming {
    static func isRecent(_ arrival: ContinuousClock.Instant, now: ContinuousClock.Instant) -> Bool {
        arrival.duration(to: now) <= .milliseconds(500)
    }

    static func closest(to reference: ContinuousClock.Instant, candidates: [ContinuousClock.Instant],
                        now: ContinuousClock.Instant) -> Int? {
        var best: Int?
        var limit = Duration.milliseconds(100)
        for (index, candidate) in candidates.enumerated() where isRecent(candidate, now: now) {
            let distance = gap(reference, candidate)
            if distance <= limit {
                limit = distance
                best = index
            }
        }
        return best
    }

    static func gap(_ first: ContinuousClock.Instant, _ second: ContinuousClock.Instant) -> Duration {
        min(first, second).duration(to: max(first, second))
    }
}

struct FusionAdjustment: Codable, Equatable, Sendable {
    var horizontal = 0.0
    var vertical = 0.0
    var scale = 1.0
    var rotation = 0.0

    var isValid: Bool {
        (-0.2...0.2).contains(horizontal) && (-0.2...0.2).contains(vertical) &&
            (0.8...1.2).contains(scale) && (-8...8).contains(rotation)
    }

    static func between(base: FusionCalibration, target: FusionCalibration) -> Self? {
        guard base.thermal == target.thermal, base.rear.hasSameAspect(as: target.rear),
              base.mirror == target.mirror, base.optics == target.optics else { return nil }
        let aspect = Double(base.rear.height) / Double(base.rear.width)
        let angle = (target.rotation - base.rotation + 540).truncatingRemainder(dividingBy: 360) - 180
        let delta = Self(horizontal: target.x - base.x, vertical: (target.y - base.y) / aspect,
                         scale: target.scale / base.scale, rotation: angle)
        return delta.isValid ? delta : nil
    }

    func applied(to calibration: FusionCalibration) -> FusionCalibration {
        if self == FusionAdjustment() { return calibration }
        let angle = (calibration.rotation + rotation + 540).truncatingRemainder(dividingBy: 360) - 180
        let aspect = Double(calibration.rear.height) / Double(calibration.rear.width)
        return FusionCalibration(rear: calibration.rear, thermal: calibration.thermal,
                                 scale: min(8, max(0.05, calibration.scale * scale)), rotation: angle,
                                 x: min(2, max(-2, calibration.x + horizontal)),
                                 y: min(2, max(-2, calibration.y + vertical * aspect)), mirror: calibration.mirror,
                                 optics: calibration.optics)
    }
}

struct FusionManualAdjustments: Codable, Sendable {
    private struct Entry: Codable, Sendable {
        let base: FusionCalibration
        let cameraID: String?
        let correction: FusionAdjustment
        let fitted: FusionCalibration?
    }

    private var entries: [Entry] = []

    var isEmpty: Bool { entries.isEmpty }

    func correction(for base: FusionCalibration, cameraID: String?) -> FusionAdjustment {
        let stored = entry(for: base, cameraID: cameraID)?.correction ?? .init()
        return stored.isValid ? stored : .init()
    }

    func fitted(for base: FusionCalibration, cameraID: String?) -> FusionCalibration? {
        entry(for: base, cameraID: cameraID)?.fitted?.matchingFraming(rear: base.rear, thermal: base.thermal)
    }

    private func entry(for base: FusionCalibration, cameraID: String?) -> Entry? {
        entries.last { $0.base == base && $0.cameraID == cameraID }
    }

    mutating func save(_ correction: FusionAdjustment, for base: FusionCalibration, cameraID: String?) {
        guard correction.isValid else { return }
        replace(correction, with: fitted(for: base, cameraID: cameraID), for: base, cameraID: cameraID)
    }

    mutating func saveFit(_ calibration: FusionCalibration, for base: FusionCalibration, cameraID: String?) {
        guard let normalized = calibration.matchingFraming(rear: base.rear, thermal: base.thermal) else { return }
        replace(.init(), with: normalized, for: base, cameraID: cameraID)
    }

    private mutating func replace(_ correction: FusionAdjustment, with fitted: FusionCalibration?,
                                  for base: FusionCalibration, cameraID: String?) {
        entries.removeAll { $0.base == base && $0.cameraID == cameraID }
        if correction != FusionAdjustment() || fitted != nil {
            entries.append(.init(base: base, cameraID: cameraID, correction: correction, fitted: fitted))
        }
        if entries.count > 12 { entries.removeFirst(entries.count - 12) }
    }

    var code: String {
        guard let data = try? JSONEncoder().encode(self) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    static func parse(_ code: String) -> Self {
        guard code.utf8.count <= 16_384, let decoded = try? JSONDecoder().decode(Self.self, from: Data(code.utf8)) else { return Self() }
        return decoded
    }
}

enum ThermalOrientation: Int, CaseIterable {
    case original, clockwise, upsideDown, counterclockwise

    func displaySize(_ source: FusionImageSize) -> FusionImageSize {
        switch self {
        case .original, .upsideDown: source
        case .clockwise, .counterclockwise: FusionImageSize(width: source.height, height: source.width)
        }
    }

    func displayPixel(_ pixel: FusionPixel, in source: FusionImageSize) -> FusionPixel {
        switch self {
        case .original: pixel
        case .clockwise: FusionPixel(x: source.height - 1 - pixel.y, y: pixel.x)
        case .upsideDown: FusionPixel(x: source.width - 1 - pixel.x, y: source.height - 1 - pixel.y)
        case .counterclockwise: FusionPixel(x: pixel.y, y: source.width - 1 - pixel.x)
        }
    }

    func sourcePixel(_ pixel: FusionPixel, in source: FusionImageSize) -> FusionPixel {
        let displayed = displaySize(source)
        switch self {
        case .original: return pixel
        case .clockwise: return Self.counterclockwise.displayPixel(pixel, in: displayed)
        case .upsideDown: return displayPixel(pixel, in: displayed)
        case .counterclockwise: return Self.clockwise.displayPixel(pixel, in: displayed)
        }
    }
}

enum ThermalPreviewFlip: String, CaseIterable, Sendable {
    case none = "关闭"
    case horizontal = "水平"
    case vertical = "垂直"
    case both = "水平与垂直"

    func displayPixel(_ pixel: FusionPixel, in size: FusionImageSize) -> FusionPixel {
        FusionPixel(x: self == .horizontal || self == .both ? size.width - 1 - pixel.x : pixel.x,
                    y: self == .vertical || self == .both ? size.height - 1 - pixel.y : pixel.y)
    }
}

enum FusionMountDistance: String, CaseIterable {
    case room = "室内／已保存"
    case near = "近处参考"
    case far = "远处参考"

    var shortLabel: String {
        switch self {
        case .near: "近处"
        case .room: "室内"
        case .far: "远处"
        }
    }

    var fit: FusionCalibration {
        switch self {
        case .room: .thirteenInchRoomMount
        case .near: .thirteenInchNearMount
        case .far: .thirteenInchMount
        }
    }

    var previousFits: [FusionCalibration] {
        switch self {
        case .room: [.thirteenInchLegacyRoomMount, .thirteenInchPreviousRoomMount]
        case .near: [.thirteenInchLegacyNearMount, .thirteenInchPreviousNearMount]
        case .far: [.thirteenInchLegacyFarMount]
        }
    }

    func presetBase(using adjustments: FusionManualAdjustments, cameraID: String?) -> FusionCalibration {
        ([fit] + previousFits).first { base in
            adjustments.correction(for: base, cameraID: cameraID) != FusionAdjustment() ||
                adjustments.fitted(for: base, cameraID: cameraID) != nil
        } ?? fit
    }

    func fit(in profile: FusionDistanceProfile) -> FusionCalibration {
        switch self {
        case .near: profile.near.fit
        case .far: profile.far.fit
        case .room: profile.far.fit.interpolated(to: profile.near.fit, fraction: 0.5)
        }
    }
}

struct FusionCalibration: Codable, Equatable, Sendable {
    // Fit the curtain corner, ceiling light, bedside globe and chair in three paired 4:3 views.
    // The relative affine correction is normalized to the thermal sensor width.
    static let thirteenInchRoomMount = FusionCalibration(
        rear: FusionImageSize(width: 640, height: 480),
        thermal: FusionImageSize(width: 240, height: 320),
        scale: 0.5345334, rotation: -88.20697, x: 0.1075520, y: 0.0251049, mirror: false,
        optics: FusionOptics(horizontal: SIMD3(0.9779243, -0.0331167, 0), vertical: SIMD3(-0.0331167, 1.0236955, 0),
                             perspective: .zero, radial: 0)
    )

    // Retain the approximate near-to-far parallax span around the measured indoor pose.
    static let thirteenInchNearMount = FusionAdjustment(horizontal: 0.060, vertical: 0.016).applied(to: thirteenInchRoomMount)
    static let thirteenInchMount = FusionAdjustment(horizontal: -0.024, vertical: -0.006).applied(to: thirteenInchRoomMount)

    static let thirteenInchLegacyFarMount = FusionCalibration(
        rear: thirteenInchRoomMount.rear, thermal: thirteenInchRoomMount.thermal,
        scale: 0.56780, rotation: -90.84, x: 0.15185, y: 0.03572, mirror: false
    )

    static let thirteenInchLegacyNearMount = FusionCalibration(
        rear: thirteenInchLegacyFarMount.rear, thermal: thirteenInchLegacyFarMount.thermal,
        scale: thirteenInchLegacyFarMount.scale, rotation: thirteenInchLegacyFarMount.rotation,
        x: 0.23589, y: 0.05194, mirror: false
    )

    static let thirteenInchLegacyRoomMount = FusionCalibration(
        rear: thirteenInchLegacyFarMount.rear, thermal: thirteenInchLegacyFarMount.thermal,
        scale: thirteenInchLegacyFarMount.scale, rotation: thirteenInchLegacyFarMount.rotation,
        x: 0.08475, y: 0.00774, mirror: false
    )

    static let thirteenInchPreviousRoomMount = FusionCalibration(
        rear: thirteenInchLegacyFarMount.rear, thermal: thirteenInchLegacyFarMount.thermal,
        scale: thirteenInchLegacyFarMount.scale, rotation: thirteenInchLegacyFarMount.rotation,
        x: thirteenInchLegacyFarMount.x + 54.0 / 640, y: thirteenInchLegacyFarMount.y + 10.0 / 640, mirror: false
    )
    static let thirteenInchPreviousNearMount = FusionCalibration(
        rear: thirteenInchLegacyFarMount.rear, thermal: thirteenInchLegacyFarMount.thermal,
        scale: thirteenInchLegacyFarMount.scale, rotation: thirteenInchLegacyFarMount.rotation, x: 0.278, y: 0.058, mirror: false
    )

    private let version = 1
    let rear: FusionImageSize
    let thermal: FusionImageSize
    let scale: Double
    let rotation: Double
    let x: Double
    let y: Double
    let mirror: Bool
    let optics: FusionOptics?

    private enum CodingKeys: String, CodingKey {
        case version, rear, thermal, scale, rotation, x, y, mirror, optics
    }

    init(rear: FusionImageSize, thermal: FusionImageSize, scale: Double, rotation: Double,
         x: Double, y: Double, mirror: Bool, optics: FusionOptics? = nil) {
        self.rear = rear
        self.thermal = thermal
        self.scale = scale
        self.rotation = rotation
        self.x = x
        self.y = y
        self.mirror = mirror
        self.optics = optics
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        guard try values.decode(Int.self, forKey: .version) == version else {
            throw DecodingError.dataCorruptedError(forKey: .version, in: values,
                                                   debugDescription: "Unsupported calibration version")
        }
        rear = try values.decode(FusionImageSize.self, forKey: .rear)
        thermal = try values.decode(FusionImageSize.self, forKey: .thermal)
        scale = try values.decode(Double.self, forKey: .scale)
        rotation = try values.decode(Double.self, forKey: .rotation)
        x = try values.decode(Double.self, forKey: .x)
        y = try values.decode(Double.self, forKey: .y)
        mirror = try values.decode(Bool.self, forKey: .mirror)
        optics = try values.decodeIfPresent(FusionOptics.self, forKey: .optics)
        guard isValid else {
            throw DecodingError.dataCorruptedError(forKey: .scale, in: values,
                                                   debugDescription: "Invalid calibration parameters")
        }
    }

    var isValid: Bool {
        rear.isValid && thermal.isValid && (0.05...8).contains(scale) &&
            (-180...180).contains(rotation) && (-2...2).contains(x) && (-2...2).contains(y) &&
            optics?.isValid != false
    }

    var code: String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return (try? encoder.encode(self)).map { String(decoding: $0, as: UTF8.self) }
    }

    func matches(rear: FusionImageSize, thermal: FusionImageSize) -> Bool {
        self.rear == rear && self.thermal == thermal
    }

    func matchingFraming(rear: FusionImageSize, thermal: FusionImageSize) -> Self? {
        guard self.thermal == thermal, self.rear.hasSameAspect(as: rear) else { return nil }
        if self.rear == rear { return self }
        return Self(rear: rear, thermal: thermal, scale: scale, rotation: rotation, x: x, y: y, mirror: mirror, optics: optics)
    }

    static func matchesThirteenInchDisplay(width: Int, height: Int) -> Bool {
        switch (min(width, height), max(width, height)) {
        case (2048, 2732), (2064, 2752): true
        default: false
        }
    }

    static func parse(_ code: String) -> Self? {
        guard code.utf8.count <= 4096 else { return nil }
        return try? JSONDecoder().decode(Self.self, from: Data(code.utf8))
    }

    static func solve(
        rear: FusionImageSize, thermal: FusionImageSize,
        rearPoints: [FusionPixel], thermalPoints: [FusionPixel], mirror: Bool
    ) -> Self? {
        measurement(rear: rear, thermal: thermal, rearPoints: rearPoints, thermalPoints: thermalPoints, mirror: mirror)?.fit
    }

    func interpolated(to other: Self, fraction: Double) -> Self {
        if fraction <= 0 { return self }
        if fraction >= 1 { return other }
        let delta = (other.rotation - rotation + 540).truncatingRemainder(dividingBy: 360) - 180
        let angle = (rotation + delta * fraction + 540).truncatingRemainder(dividingBy: 360) - 180
        let lens = optics == nil && other.optics == nil ? nil :
            (optics ?? .identity).toward(other.optics ?? .identity, by: fraction)
        return Self(rear: rear, thermal: thermal, scale: scale + (other.scale - scale) * fraction,
                    rotation: angle, x: x + (other.x - x) * fraction, y: y + (other.y - y) * fraction, mirror: mirror,
                    optics: lens)
    }

    static func measurement(rear: FusionImageSize, thermal: FusionImageSize,
                            rearPoints: [FusionPixel], thermalPoints: [FusionPixel], mirror: Bool)
        -> FusionDistanceProfile.Anchor? {
        let count = rearPoints.count
        guard (count == 2 || (4...12).contains(count)), thermalPoints.count == count else { return nil }
        let visible = rearPoints.compactMap { rear.centered($0) }
        let heat = thermalPoints.compactMap { thermal.centered($0) }.map { SIMD2(mirror ? -$0.x : $0.x, $0.y) }
        guard visible.count == count, heat.count == count else { return nil }

        func hasSpread(_ points: [SIMD2<Double>]) -> Bool {
            guard let first = points.first else { return false }
            let offsets = points.dropFirst().map { $0 - first }
            guard offsets.contains(where: { hypot($0.x, $0.y) >= 0.04 }) else { return false }
            return count == 2 || offsets.contains { a in offsets.contains { abs(a.x * $0.y - a.y * $0.x) >= 0.008 } }
        }
        guard hasSpread(visible), hasSpread(heat) else { return nil }
        let rearCenter = visible.reduce(.zero, +) / Double(count)
        let thermalCenter = heat.reduce(.zero, +) / Double(count)
        var dot = 0.0, cross = 0.0, energy = 0.0
        for (from, to) in zip(heat, visible) {
            let a = from - thermalCenter, b = to - rearCenter
            dot += a.x * b.x + a.y * b.y
            cross += a.x * b.y - a.y * b.x
            energy += a.x * a.x + a.y * a.y
        }
        let cosine = dot / energy, sine = cross / energy
        func project(_ point: SIMD2<Double>) -> SIMD2<Double> {
            SIMD2(cosine * point.x - sine * point.y, sine * point.x + cosine * point.y)
        }
        let translation = rearCenter - project(thermalCenter)
        let fit = Self(rear: rear, thermal: thermal, scale: hypot(cosine, sine), rotation: atan2(sine, cosine) * 180 / .pi,
                       x: translation.x, y: translation.y, mirror: mirror)
        guard fit.isValid else { return nil }
        let errors = zip(heat, visible).map { from, to in
            let delta = project(from) + translation - to
            return hypot(delta.x, delta.y) * Double(rear.width)
        }
        let rms = sqrt(errors.reduce(0) { $0 + $1 * $1 } / Double(count))
        return FusionDistanceProfile.Anchor(fit: fit, errorPixels: rms)
    }

    static func opticalMeasurement(rear: FusionImageSize, thermal: FusionImageSize,
                                   rearPoints: [FusionPixel], thermalPoints: [FusionPixel], mirror: Bool)
        -> FusionDistanceProfile.Anchor? {
        guard rearPoints.count >= 4,
              let base = measurement(rear: rear, thermal: thermal, rearPoints: rearPoints,
                                     thermalPoints: thermalPoints, mirror: mirror)?.fit else { return nil }
        let rough = FusionTransform(base)
        let observed = thermalPoints.compactMap { thermal.centered($0) }
        let visible = rearPoints.map { CGPoint(x: Double($0.x) + 0.5, y: Double($0.y) + 0.5) }
        let projected = visible.map { rough.affineSensor($0) }
        guard let optics = FusionOptics.estimate(source: projected, target: observed, sensorWidth: thermal.width) else { return nil }
        let fit = Self(rear: rear, thermal: thermal, scale: base.scale, rotation: base.rotation, x: base.x, y: base.y,
                       mirror: mirror, optics: optics)
        let transform = FusionTransform(fit)
        guard fit.isValid, FusionCrop.intersection(transform) != nil else { return nil }
        let errors = zip(thermalPoints, visible).map { raw, rearPoint in
            let projected = transform.project(CGPoint(x: Double(raw.x) + 0.5, y: Double(raw.y) + 0.5))
            return hypot(projected.x - rearPoint.x, projected.y - rearPoint.y)
        }
        guard errors.allSatisfy(\.isFinite) else { return nil }
        let rms = sqrt(errors.reduce(0) { $0 + $1 * $1 } / Double(errors.count))
        return .init(fit: fit, errorPixels: rms)
    }
}

struct FusionDistanceProfile: Equatable, Codable, Sendable {
    struct Anchor: Equatable, Codable, Sendable {
        let fit: FusionCalibration
        let errorPixels: Double

        var usable: Bool { errorPixels.isFinite && (0...max(3, Double(fit.rear.width) * 0.009)).contains(errorPixels) }
    }

    let near: Anchor
    let far: Anchor
    var rearCameraID: String? = nil

    func matches(rear: FusionImageSize, thermal: FusionImageSize, cameraID: String?) -> Bool {
        usable && far.fit.matchingFraming(rear: rear, thermal: thermal) != nil && (rearCameraID == nil || rearCameraID == cameraID)
    }

    var usable: Bool {
        near.usable && far.usable && near.fit.matches(rear: far.fit.rear, thermal: far.fit.thermal) && near.fit.mirror == far.fit.mirror
    }

    var code: String? {
        guard usable, let data = try? JSONEncoder().encode(self) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    static func parse(_ code: String) -> Self? {
        guard code.utf8.count <= 8192, let profile = try? JSONDecoder().decode(Self.self, from: Data(code.utf8)),
              profile.usable else { return nil }
        return profile
    }
}
