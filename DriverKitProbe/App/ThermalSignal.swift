import Foundation

enum ThermalInputPalette: Int, CaseIterable, Sendable {
    case automatic, whiteHot, blackHot, iron

    var title: String {
        switch self {
        case .automatic: "自动识别"
        case .whiteHot: "白热"
        case .blackHot: "黑热"
        case .iron: "铁红／蓝紫"
        }
    }
}

struct FusionModulePalette {
    static let whiteHot: Int32 = 1
    static let blackHot: Int32 = 2

    enum View: Equatable { case fusion, thermal }

    struct Context: Equatable {
        let preview: UUID
        let view: View
    }

    struct Command: Equatable {
        let context: Context
        let palette: Int32
        let restore: Int32?
    }

    struct Accepted {
        let preview: UUID
        let palette: Int32
        let readBack: Bool
        let settledAt: ContinuousClock.Instant
    }

    private(set) var accepted: Accepted?
    private(set) var restore: Int32?

    init(restore: Int32? = nil) {
        self.restore = Self.known(restore)
    }

    static func known(_ value: Int32?) -> Int32? {
        guard let value, value == whiteHot || value == blackHot || (10...22).contains(value) else { return nil }
        return value
    }

    func command(for context: Context, current: Int32?, preferred: Int32?) -> Command? {
        switch context.view {
        case .fusion:
            if accepted?.preview == context.preview, accepted?.palette == Self.whiteHot { return nil }
            let previous = restore ?? Self.known(current) ?? Self.known(preferred)
            return Command(context: context, palette: Self.whiteHot, restore: previous == Self.whiteHot ? nil : previous)
        case .thermal:
            guard let restore else { return nil }
            return Command(context: context, palette: restore, restore: nil)
        }
    }

    mutating func accept(_ command: Command, readBack: Bool, at time: ContinuousClock.Instant) {
        acceptSelection(command.palette, preview: command.context.preview, readBack: readBack, at: time)
        restore = command.restore
    }

    mutating func acceptSelection(_ palette: Int32, preview: UUID, readBack: Bool, at time: ContinuousClock.Instant) {
        accepted = Accepted(preview: preview, palette: palette, readBack: readBack, settledAt: time.advanced(by: .milliseconds(180)))
        restore = nil
    }

    func input(for preview: UUID?, arrival: ContinuousClock.Instant) -> ThermalInputPalette? {
        guard let accepted, accepted.preview == preview else { return nil }
        guard arrival >= accepted.settledAt else { return .automatic }
        switch accepted.palette {
        case Self.whiteHot: return .whiteHot
        case Self.blackHot: return .blackHot
        default: return .automatic
        }
    }
}

struct ThermalSignal: Sendable {
    enum Source: String, Sendable {
        case iron = "JPEG 铁红／蓝紫 · 相对热强度"
        case whiteHot = "JPEG 白热 · 相对热强度"
        case blackHot = "JPEG 黑热 · 相对热强度"
        case radiometric = "模组温度矩阵 · °C"
        case unrecognized = "JPEG 配色待确认"
    }

    let source: Source
    let levels: [UInt8]
    let valid: [UInt8]
    private let displayLow: UInt8
    private let displayHigh: UInt8
    private let neutral: UInt8
    private let hot: UInt8

    private struct Entry {
        let level: UInt8
        let distance: Float
    }

    // Samples along the blue-violet and iron ramps seen in this module family.
    // Their position encodes order along a displayed palette, with no units of temperature.
    private static let blueViolet: [SIMD3<Float>] = [
        SIMD3(3, 2, 11), SIMD3(17, 13, 49), SIMD3(23, 15, 95), SIMD3(33, 16, 120),
        SIMD3(65, 16, 139), SIMD3(124, 16, 149), SIMD3(160, 24, 142), SIMD3(199, 48, 114),
        SIMD3(227, 84, 77), SIMD3(247, 140, 54), SIMD3(254, 193, 91), SIMD3(255, 230, 152),
        SIMD3(255, 247, 222), SIMD3(255, 255, 255)
    ]
    private static let iron: [SIMD3<Float>] = [
        SIMD3(4, 3, 8), SIMD3(26, 11, 52), SIMD3(58, 14, 96), SIMD3(103, 18, 125),
        SIMD3(148, 27, 124), SIMD3(180, 43, 100), SIMD3(209, 63, 77), SIMD3(231, 88, 58),
        SIMD3(247, 121, 48), SIMD3(253, 162, 58), SIMD3(255, 198, 88), SIMD3(255, 225, 135),
        SIMD3(255, 244, 215), SIMD3(255, 255, 255)
    ]
    private static let lookups = [makeLookup(blueViolet), makeLookup(iron)]

    static func decode(_ rgba: [UInt8], width: Int, height: Int, input: ThermalInputPalette = .automatic,
                       grayPolarity: Float = 0) -> ThermalSignal? {
        guard width >= 8, height >= 8, rgba.count == width * height * 4 else { return nil }
        let count = width * height
        var gray = 0, samples = 0
        let tables = lookups
        var matched = [0, 0]
        var distances: [Float] = [0, 0]
        for y in stride(from: 2, to: height - 2, by: max(1, height / 38)) {
            for x in stride(from: 2, to: width - 2, by: max(1, width / 30)) {
                let p = (y * width + x) * 4
                let r = Int(rgba[p]), g = Int(rgba[p + 1]), b = Int(rgba[p + 2])
                guard rgba[p + 3] > 192 else { continue }
                samples += 1
                if max(r, g, b) - min(r, g, b) <= 12 { gray += 1 }
                let index = lookupIndex(r, g, b)
                for n in tables.indices {
                    let distance = tables[n][index].distance
                    if distance <= 1_850 { matched[n] += 1 }
                    distances[n] += min(distance, 4_000)
                }
            }
        }
        guard samples >= 16 else { return nil }
        let nearlyGray = gray * 100 >= samples * 93
        let polarity: Float = switch input {
        case .whiteHot: 1
        case .blackHot: -1
        case .iron: 0
        case .automatic: grayPolarity
        }
        // A grayscale JPEG alone cannot tell us which end is hot. Use the active palette interpretation.
        if nearlyGray, polarity != 0 {
            var levels = [UInt8](repeating: 0, count: count)
            var valid = levels
            for index in 0..<count {
                let p = index * 4
                let red = Int(rgba[p]) * 54
                let green = Int(rgba[p + 1]) * 183
                let blue = Int(rgba[p + 2]) * 19
                let value = UInt8((red + green + blue) >> 8)
                levels[index] = polarity < 0 ? 255 - value : value
                valid[index] = rgba[p + 3]
            }
            return ThermalSignal(source: polarity < 0 ? .blackHot : .whiteHot, levels: levels, valid: valid)
        }
        guard !nearlyGray else { return nil }
        let selected = distances[0] <= distances[1] ? 0 : 1
        guard matched[selected] * 100 >= samples * (input == .iron ? 58 : 79) else { return nil }
        let table = tables[selected]
        var levels = [UInt8](repeating: 0, count: count)
        var valid = levels
        for index in 0..<count {
            let p = index * 4
            let entry = table[lookupIndex(Int(rgba[p]), Int(rgba[p + 1]), Int(rgba[p + 2]))]
            let reliability = max(0, min(1, (5_400 - entry.distance) / 3_600))
            levels[index] = entry.level
            valid[index] = UInt8((Float(rgba[p + 3]) * reliability).rounded())
        }
        return ThermalSignal(source: .iron, levels: levels, valid: valid)
    }

    static func temperatures(_ values: [Float], minimum: Float, maximum: Float) -> ThermalSignal {
        let range = maximum - minimum
        var levels = [UInt8](repeating: 0, count: values.count)
        var valid = levels
        for (index, value) in values.enumerated() where value.isFinite {
            let normalized = range > 0.05 ? (value - minimum) / range : 0.5
            levels[index] = UInt8((min(1, max(0, normalized)) * 255).rounded())
            valid[index] = 255
        }
        return ThermalSignal(source: .radiometric, levels: levels, valid: valid)
    }

    private init(source: Source, levels: [UInt8], valid: [UInt8]) {
        self.source = source
        self.levels = levels
        self.valid = valid
        var histogram = [Int](repeating: 0, count: 256)
        var count = 0
        for (index, level) in levels.enumerated() where valid[index] >= 192 {
            histogram[Int(level)] += 1
            count += 1
        }
        func percentile(_ fraction: Int) -> Int {
            var remaining = count * fraction / 100
            for (level, frequency) in histogram.enumerated() {
                remaining -= frequency
                if remaining < 0 { return level }
            }
            return 0
        }
        let lo = percentile(4), hi = percentile(97)
        // Keep a minimum span so a nearly even wall does not flicker through the entire palette.
        let span = max(76, hi - lo)
        let start = min(255 - span, max(0, (lo + hi - span) / 2))
        displayLow = source == .radiometric ? 0 : UInt8(start)
        displayHigh = source == .radiometric ? 255 : UInt8(start + span)
        let background = hi - lo < 12 ? 234 : min(185, percentile(40) + 6)
        neutral = UInt8(max(source == .radiometric ? 45 : 61, background))
        hot = UInt8(min(255, max(Int(neutral) + 36, hi)))
    }

    func displayLevel(_ value: UInt8) -> Float {
        min(1, max(0, (Float(value) - Float(displayLow)) / Float(displayHigh - displayLow)))
    }

    func fieldBytes() -> [UInt8] {
        var pixels = [UInt8](repeating: 0, count: levels.count * 4)
        let start = Float(neutral), span = Float(hot - neutral)
        for (index, value) in levels.enumerated() {
            let alpha = Float(valid[index])
            let warm = min(1, max(0, (Float(value) - start) / span))
            pixels[index * 4] = UInt8((displayLevel(value) * alpha).rounded())
            pixels[index * 4 + 1] = UInt8((warm * alpha).rounded())
            pixels[index * 4 + 3] = valid[index]
        }
        return pixels
    }

    private static func lookupIndex(_ red: Int, _ green: Int, _ blue: Int) -> Int {
        (red >> 3) * 1_024 + (green >> 3) * 32 + (blue >> 3)
    }

    private static func makeLookup(_ ramp: [SIMD3<Float>]) -> [Entry] {
        let segments = zip(ramp, ramp.dropFirst()).map { (origin: $0, delta: $1 - $0) }
        return (0..<32_768).map { index in
            let color = SIMD3(Float((index / 1_024) * 8 + 4), Float((index / 32) % 32 * 8 + 4), Float(index % 32 * 8 + 4))
            var best = Float.infinity, level: Float = 0
            for (position, line) in segments.enumerated() {
                let v = color - line.origin, d = line.delta
                let quotient = (v.x * d.x + v.y * d.y + v.z * d.z) / (d.x * d.x + d.y * d.y + d.z * d.z)
                let t = min(1, max(0, quotient))
                let error = v - d * t
                let distance = error.x * error.x + error.y * error.y + error.z * error.z
                if distance < best {
                    best = distance
                    level = (Float(position) + t) / Float(segments.count) * 255
                }
            }
            return Entry(level: UInt8(level.rounded()), distance: best)
        }
    }
}
