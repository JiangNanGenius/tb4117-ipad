import Foundation

struct FusionImageSize: Codable, Equatable, Sendable {
    let width: Int
    let height: Int

    var label: String { "\(width) × \(height)" }

    fileprivate var isValid: Bool { (1...8192).contains(width) && (1...8192).contains(height) }

    fileprivate func centered(_ pixel: FusionPixel) -> SIMD2<Double>? {
        guard isValid, (0..<width).contains(pixel.x), (0..<height).contains(pixel.y) else { return nil }
        let units = Double(width)
        return SIMD2((Double(pixel.x) + 0.5 - units / 2) / units,
                     (Double(pixel.y) + 0.5 - Double(height) / 2) / units)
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

struct FusionAdjustment: Equatable, Sendable {
    var horizontal = 0.0
    var vertical = 0.0
    var scale = 1.0
    var rotation = 0.0

    func applied(to calibration: FusionCalibration) -> FusionCalibration {
        let angle = (calibration.rotation + rotation + 540).truncatingRemainder(dividingBy: 360) - 180
        let aspect = Double(calibration.rear.height) / Double(calibration.rear.width)
        return FusionCalibration(rear: calibration.rear, thermal: calibration.thermal,
                                 scale: min(8, max(0.05, calibration.scale * scale)), rotation: angle,
                                 x: min(2, max(-2, calibration.x + horizontal)),
                                 y: min(2, max(-2, calibration.y + vertical * aspect)), mirror: calibration.mirror)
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

enum FusionMountDistance: String, CaseIterable {
    case room = "室内／已保存"
    case near = "近处参考"

    var fit: FusionCalibration {
        switch self {
        case .room: .thirteenInchMount
        case .near: .thirteenInchNearMount
        }
    }
}

struct FusionCalibration: Codable, Equatable, Sendable {
    static let thirteenInchMount = FusionCalibration(
        rear: FusionImageSize(width: 640, height: 480),
        thermal: FusionImageSize(width: 240, height: 320),
        scale: 0.56780, rotation: -90.84, x: 0.15185, y: 0.03572, mirror: false
    )

    // Same mount geometry with the foreground translation measured from the paired close-range references.
    static let thirteenInchNearMount = FusionCalibration(
        rear: thirteenInchMount.rear, thermal: thirteenInchMount.thermal,
        scale: thirteenInchMount.scale, rotation: thirteenInchMount.rotation, x: 0.278, y: 0.058, mirror: false
    )

    private let version = 1
    let rear: FusionImageSize
    let thermal: FusionImageSize
    let scale: Double
    let rotation: Double
    let x: Double
    let y: Double
    let mirror: Bool

    private enum CodingKeys: String, CodingKey {
        case version, rear, thermal, scale, rotation, x, y, mirror
    }

    init(rear: FusionImageSize, thermal: FusionImageSize, scale: Double, rotation: Double,
         x: Double, y: Double, mirror: Bool) {
        self.rear = rear
        self.thermal = thermal
        self.scale = scale
        self.rotation = rotation
        self.x = x
        self.y = y
        self.mirror = mirror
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
        guard isValid else {
            throw DecodingError.dataCorruptedError(forKey: .scale, in: values,
                                                   debugDescription: "Invalid calibration parameters")
        }
    }

    private var isValid: Bool {
        rear.isValid && thermal.isValid && (0.05...8).contains(scale) &&
            (-180...180).contains(rotation) && (-2...2).contains(x) && (-2...2).contains(y)
    }

    var code: String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return (try? encoder.encode(self)).map { String(decoding: $0, as: UTF8.self) }
    }

    func matches(rear: FusionImageSize, thermal: FusionImageSize) -> Bool {
        self.rear == rear && self.thermal == thermal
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
        guard rearPoints.count == 2, thermalPoints.count == 2,
              let rearFirst = rear.centered(rearPoints[0]), let rearSecond = rear.centered(rearPoints[1]),
              var thermalFirst = thermal.centered(thermalPoints[0]), var thermalSecond = thermal.centered(thermalPoints[1])
        else { return nil }

        if mirror {
            thermalFirst.x.negate()
            thermalSecond.x.negate()
        }
        let source = thermalSecond - thermalFirst
        let target = rearSecond - rearFirst
        let distance = hypot(source.x, source.y)
        let span = hypot(target.x, target.y)
        guard distance >= 0.04, span >= 0.04 else { return nil }

        // The axes point right and down, matching SwiftUI's clockwise rotation.
        let radians = atan2(source.x * target.y - source.y * target.x,
                            source.x * target.x + source.y * target.y)
        let scale = span / distance
        let projectedFirst = SIMD2(cos(radians) * thermalFirst.x - sin(radians) * thermalFirst.y,
                                   sin(radians) * thermalFirst.x + cos(radians) * thermalFirst.y) * scale
        let translation = rearFirst - projectedFirst
        let result = Self(rear: rear, thermal: thermal, scale: scale, rotation: radians * 180 / .pi,
                          x: translation.x, y: translation.y, mirror: mirror)
        return result.isValid ? result : nil
    }
}
