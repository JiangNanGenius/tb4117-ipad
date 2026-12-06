import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// Interpolate inverse projections so every candidate samples inside the shared field of view.
struct FusionRegistrationRange: Equatable, Sendable {
    let far: FusionCalibration
    let near: FusionCalibration
    let fallbackDepth: Float

    init?(far: FusionCalibration, near: FusionCalibration, fallbackDepth: Float) {
        let angle = (far.rotation - near.rotation) * .pi / 180
        guard far.isValid, near.isValid, far.matches(rear: near.rear, thermal: near.thermal),
              far.mirror == near.mirror,
              abs(atan2(sin(angle), cos(angle))) <= .pi / 12,
              (0.75...1.33).contains(near.scale / far.scale), (0...1).contains(fallbackDepth) else { return nil }
        self.far = far
        self.near = near
        self.fallbackDepth = fallbackDepth
    }

    var fits: [FusionCalibration] { [far, near] }

    struct Projection {
        let origin: SIMD2<Float>
        let right: SIMD2<Float>
        let down: SIMD2<Float>

        init(_ fit: FusionCalibration) {
            let transform = FusionTransform(fit)
            func vector(_ point: CGPoint) -> SIMD2<Float> { SIMD2(Float(point.x), Float(point.y)) }
            origin = vector(transform.unproject(.zero))
            right = (vector(transform.unproject(CGPoint(x: 128, y: 0))) - origin) / 128
            down = (vector(transform.unproject(CGPoint(x: 0, y: 128))) - origin) / 128
        }

        private init(origin: SIMD2<Float>, right: SIMD2<Float>, down: SIMD2<Float>) {
            self.origin = origin
            self.right = right
            self.down = down
        }

        func toward(_ other: Self, by depth: Float) -> Self {
            Self(origin: origin + (other.origin - origin) * depth,
                 right: right + (other.right - right) * depth,
                 down: down + (other.down - down) * depth)
        }

        func sensor(_ rear: SIMD2<Float>) -> SIMD2<Float> { origin + right * rear.x + down * rear.y }

        func visible(_ sensor: SIMD2<Float>) -> SIMD2<Float> {
            let p = sensor - origin
            let determinant = right.x * down.y - right.y * down.x
            return SIMD2((down.y * p.x - down.x * p.y) / determinant,
                         (right.x * p.y - right.y * p.x) / determinant)
        }
    }
}

struct FusionLocalMap: Equatable, Sendable {
    static let columns = 21
    static let rows = 16
    static let count = columns * rows
    static let neighbors: [[Int]] = (0..<count).map { index in
        let column = index % columns, row = index / columns
        return (max(0, row - 1)...min(rows - 1, row + 1)).flatMap { y in
            (max(0, column - 1)...min(columns - 1, column + 1)).map { y * columns + $0 }
        }.filter { $0 != index }
    }
    private static let fallbackFar = Array(repeating: SIMD2<Float>(0, 0), count: count)
    private static let fallbackNear = Array(repeating: SIMD2<Float>(1, 0), count: count)

    let range: FusionRegistrationRange
    // x interpolates between the two calibrations. y controls how much rear detail is safe to use.
    let knots: [SIMD2<Float>]

    init(range: FusionRegistrationRange) {
        self.range = range
        if range.fallbackDepth == 0 { self.knots = Self.fallbackFar }
        else if range.fallbackDepth == 1 { self.knots = Self.fallbackNear }
        else { self.knots = Array(repeating: SIMD2(range.fallbackDepth, 0), count: Self.count) }
    }

    init(range: FusionRegistrationRange, estimates: [SIMD2<Float>], measured: [Bool]) {
        self.range = range
        self.knots = Self.limited(estimates, measured: measured, in: range)
    }

    var confidentRegions: Int { knots.filter { $0.y >= 0.16 }.count }

    static func center(_ index: Int, in size: FusionImageSize) -> SIMD2<Float> {
        SIMD2(Float(index % columns) * Float(size.width) / Float(columns - 1),
              Float(index / columns) * Float(size.height) / Float(rows - 1))
    }

    func sample(at point: SIMD2<Float>) -> SIMD2<Float> {
        let size = range.far.rear
        let x = min(Float(Self.columns - 1), max(0, point.x * Float(Self.columns - 1) / Float(size.width)))
        let y = min(Float(Self.rows - 1), max(0, point.y * Float(Self.rows - 1) / Float(size.height)))
        let column = min(Int(x), Self.columns - 2), row = min(Int(y), Self.rows - 2)
        let dx = x - Float(column), dy = y - Float(row)
        let offset = row * Self.columns + column
        let top = knots[offset] * (1 - dx) + knots[offset + 1] * dx
        let bottom = knots[offset + Self.columns] * (1 - dx) + knots[offset + Self.columns + 1] * dx
        return top * (1 - dy) + bottom * dy
    }

    private static func limited(_ estimates: [SIMD2<Float>], measured: [Bool],
                                in range: FusionRegistrationRange) -> [SIMD2<Float>] {
        var depths = estimates.map(\.x)
        var anchors = measured
        for index in estimates.indices where !measured[index] {
            let nearby = neighbors[index].filter { measured[$0] }.map { estimates[$0].x }.sorted(by: >)
            // Let a supported foreground surface extend across one grid interval without inventing detail confidence.
            if let pair = zip(nearby, nearby.dropFirst()).first(where: { $0 - $1 < 0.15 }) {
                depths[index] = (pair.0 + pair.1) * 0.5
                anchors[index] = true
            }
        }
        let far = FusionRegistrationRange.Projection(range.far), near = FusionRegistrationRange.Projection(range.near)
        let size = range.far.rear
        let extent = SIMD2(Float(size.width), Float(size.height))
        var least = SIMD2<Float>.zero, greatest = SIMD2<Float>.zero
        for x in [0, extent.x] {
            for y in [0, extent.y] {
                let p = SIMD2(x, y)
                let shift = far.visible(near.sensor(p)) - p
                least.x = min(least.x, shift.x)
                least.y = min(least.y, shift.y)
                greatest.x = max(greatest.x, shift.x)
                greatest.y = max(greatest.y, shift.y)
            }
        }
        let displacement = SIMD2(max(-least.x, greatest.x), max(-least.y, greatest.y))
        let cells = displacement * SIMD2(Float(columns - 1), Float(rows - 1)) / extent
        let limit = min(1, 0.78 / max(0.78, cells.x + cells.y))
        guard limit < 1 else { return estimates.indices.map { SIMD2(depths[$0], estimates[$0].y) } }
        let right = least.x < 0 ? limit : 1
        let left = greatest.x > 0 ? limit : 1
        let down = least.y < 0 ? limit : 1
        let up = greatest.y > 0 ? limit : 1

        // Limit depth changes that make the sampled coordinate run backwards along an axis.
        // A low-texture region supplies no constraint. The mount preset is the preferred depth within those bounds.
        var low = estimates.indices.map { anchors[$0] ? depths[$0] : 0 }
        var high = estimates.indices.map { anchors[$0] ? depths[$0] : 1 }
        func extend(_ index: Int, from neighbor: Int, rise: Float, fall: Float) {
            low[index] = max(low[index], low[neighbor] - fall)
            high[index] = min(high[index], high[neighbor] + rise)
        }
        for index in estimates.indices {
            if index % columns > 0 { extend(index, from: index - 1, rise: right, fall: left) }
            if index >= columns { extend(index, from: index - columns, rise: down, fall: up) }
        }
        for index in estimates.indices.reversed() {
            if index % columns < columns - 1 { extend(index, from: index + 1, rise: left, fall: right) }
            if index + columns < count { extend(index, from: index + columns, rise: up, fall: down) }
        }
        return estimates.indices.map { index in
            let depth = low[index] <= high[index] ? min(high[index], max(low[index], range.fallbackDepth)) :
                (low[index] + high[index]) * 0.5
            let detail = estimates[index].y * max(0, 1 - abs(estimates[index].x - depth) * 3)
            return SIMD2(depth, detail)
        }
    }

    func sensor(at visible: CGPoint) -> CGPoint {
        let p = SIMD2(Float(visible.x), Float(visible.y))
        let far = FusionRegistrationRange.Projection(range.far)
        let near = FusionRegistrationRange.Projection(range.near)
        let q = far.toward(near, by: sample(at: p).x).sensor(p)
        return CGPoint(x: CGFloat(q.x), y: CGFloat(q.y))
    }

    func visible(at sensor: CGPoint, in crop: CGRect) -> CGPoint? {
        let q = SIMD2(Float(sensor.x), Float(sensor.y))
        let far = FusionRegistrationRange.Projection(range.far)
        let near = FusionRegistrationRange.Projection(range.near)
        var low: Float = 0, high: Float = 1
        // The interpolated surface is continuous. Find the depth that agrees with its projected position.
        for _ in 0..<14 {
            let depth = (low + high) / 2
            let point = far.toward(near, by: depth).visible(q)
            if sample(at: point).x > depth { low = depth } else { high = depth }
        }
        let p = far.toward(near, by: (low + high) / 2).visible(q)
        let point = CGPoint(x: CGFloat(p.x), y: CGFloat(p.y))
        return crop.contains(point) ? point : nil
    }
}

struct FusionLocalRegistration {
    struct Match: Sendable {
        let depth: Float
        let confidence: Float
    }

    private struct Gradients {
        let width: Int
        let height: Int
        let spacing: SIMD2<Float>
        let values: [SIMD2<Float>]

        init(_ plane: FusionRegistrationPlane, size: FusionImageSize) {
            width = plane.width
            height = plane.height
            spacing = SIMD2(Float(size.width) / Float(width), Float(size.height) / Float(height))
            var gradients = Array(repeating: SIMD2<Float>.zero, count: width * height)
            for y in 1..<(height - 1) {
                for x in 1..<(width - 1) {
                    let i = y * width + x
                    if let valid = plane.valid, min(valid[i], valid[i - 1], valid[i + 1], valid[i - width], valid[i + width]) < 140 {
                        continue
                    }
                    let a = Int(plane.luma[i - 1]), b = Int(plane.luma[i + 1])
                    let c = Int(plane.luma[i - width]), d = Int(plane.luma[i + width])
                    let gx = Float(b - a), gy = Float(d - c)
                    let strength = max(abs(gx), abs(gy))
                    if strength >= 5 {
                        gradients[i] = SIMD2(gx, gy) * (min(strength, 42) / strength) / spacing
                    }
                }
            }
            values = gradients
        }

        func at(_ fullResolution: SIMD2<Float>) -> SIMD2<Float> {
            let p = fullResolution / spacing - 0.5
            guard p.x >= 0, p.y >= 0, p.x < Float(width - 1), p.y < Float(height - 1) else { return .zero }
            let x = Int(p.x), y = Int(p.y)
            let dx = p.x - Float(x), dy = p.y - Float(y), i = y * width + x
            let top = values[i] + (values[i + 1] - values[i]) * dx
            let bottom = values[i + width] + (values[i + width + 1] - values[i + width]) * dx
            return top + (bottom - top) * dy
        }
    }

    static func estimate(rear: FusionRegistrationPlane, thermal: FusionRegistrationPlane,
                         range: FusionRegistrationRange) -> [Match?] {
        guard rear.isUsable, thermal.isUsable else { return Array(repeating: nil, count: FusionLocalMap.count) }
        let visible = Gradients(rear, size: range.far.rear), heat = Gradients(thermal, size: range.far.thermal)
        let far = FusionRegistrationRange.Projection(range.far), near = FusionRegistrationRange.Projection(range.near)
        let steps = (0...12).map { Float($0) / 12 }
        let projections = steps.map { far.toward(near, by: $0) }
        let offsets = stride(from: -5, through: 5, by: 2).flatMap { y in
            stride(from: -5, through: 5, by: 2).map { x in SIMD2(Float(x), Float(y)) * visible.spacing }
        }

        func lengthSquared(_ v: SIMD2<Float>) -> Float { v.x * v.x + v.y * v.y }

        func score(at center: SIMD2<Float>, on projection: FusionRegistrationRange.Projection,
                   reference: [SIMD2<Float>]? = nil) -> Float {
            var aa: Float = 0, bb: Float = 0, agree: Float = 0
            var supported = 0
            for (index, offset) in offsets.enumerated() {
                let position = center + offset
                let a = reference?[index] ?? visible.at(position)
                let g = heat.at(projection.sensor(position))
                let b = SIMD2(g.x * projection.right.x + g.y * projection.right.y,
                              g.x * projection.down.x + g.y * projection.down.y)
                let a2 = lengthSquared(a), b2 = lengthSquared(b)
                aa += a2
                bb += b2
                guard a2 > 0.6, b2 > 0.4 else { continue }
                let dot = a.x * b.x + a.y * b.y
                agree += dot * dot / (a2 * b2).squareRoot()
                supported += 1
            }
            guard supported >= 5, aa >= 7, bb >= 5 else { return 0 }
            return agree / (aa * bb).squareRoot()
        }

        func peak(_ values: [Float], excludingNearbyTo locations: [SIMD2<Float>]) -> Int? {
            guard let best = values.indices.max(by: { values[$0] < values[$1] }), values[best] >= 0.49 else { return nil }
            let alternative = values.indices.filter { lengthSquared(locations[$0] - locations[best]) > 100 }
                .map { values[$0] }.max() ?? 0
            return values[best] >= alternative + 0.05 ? best : nil
        }

        return (0..<FusionLocalMap.count).map { index in
            let p = FusionLocalMap.center(index, in: range.far.rear)
            let reference = offsets.map { visible.at(p + $0) }
            guard reference.lazy.filter({ lengthSquared($0) > 0.6 }).prefix(7).count == 7 else { return nil }
            let scores = projections.map { score(at: p, on: $0, reference: reference) }
            let seedPositions = projections.map { $0.visible(projections[0].sensor(p)) }
            guard let best = peak(scores, excludingNearbyTo: seedPositions) else { return nil }
            let raw = projections[best].sensor(p)
            let reversePositions = projections.map { $0.visible(raw) }
            let reverseScores = zip(reversePositions, projections).map { score(at: $0, on: $1) }
            guard let reverse = peak(reverseScores, excludingNearbyTo: reversePositions),
                  lengthSquared(reversePositions[reverse] - p) <= 64 else { return nil }
            let confidence = min(1, max(0.18, (min(scores[best], reverseScores[reverse]) - 0.42) * 2.2))
            return Match(depth: steps[best], confidence: confidence)
        }
    }
}

struct FusionLocalTracker {
    private(set) var map: FusionLocalMap
    private var estimates: [SIMD2<Float>]
    private var measured = [Bool](repeating: false, count: FusionLocalMap.count)
    private var previous = [FusionLocalRegistration.Match?](repeating: nil, count: FusionLocalMap.count)
    private var misses = [UInt8](repeating: 0, count: FusionLocalMap.count)

    init(range: FusionRegistrationRange) {
        map = FusionLocalMap(range: range)
        estimates = map.knots
    }

    mutating func observe(_ current: [FusionLocalRegistration.Match?]) {
        guard current.count == FusionLocalMap.count else { return }
        let confirmed = zip(current, previous).map { pair -> FusionLocalRegistration.Match? in
            guard let match = pair.0, let last = pair.1, abs(match.depth - last.depth) < 0.10 else { return nil }
            return FusionLocalRegistration.Match(depth: (match.depth + last.depth) / 2, confidence: match.confidence)
        }
        for index in confirmed.indices {
            if let match = confirmed[index], Self.supported(match, at: index, by: confirmed) {
                let established = estimates[index].y > 0.15 && abs(estimates[index].x - match.depth) <= 0.23
                let updated = established ? estimates[index].x * 0.42 + match.depth * 0.58 : match.depth
                estimates[index] = SIMD2((updated * 192).rounded() / 192, (match.confidence * 8).rounded() / 8)
                measured[index] = true
                misses[index] = 0
            } else {
                misses[index] = min(12, misses[index] + 1)
                if misses[index] >= 3 { estimates[index].y = max(0, estimates[index].y - 0.25) }
            }
        }
        previous = current
        map = FusionLocalMap(range: map.range, estimates: estimates, measured: measured)
    }

    private static func supported(_ match: FusionLocalRegistration.Match, at index: Int,
                                  by candidates: [FusionLocalRegistration.Match?]) -> Bool {
        FusionLocalMap.neighbors[index].lazy.filter { other in
            guard let nearby = candidates[other] else { return false }
            return abs(nearby.depth - match.depth) <= 0.18
        }.prefix(2).count == 2
    }
}

#if canImport(CoreGraphics) && !TB4117_HOST_TESTS
extension FusionLocalRegistration {
    static func estimate(rear: FusionFrame, thermal: FusionFrame, range: FusionRegistrationRange,
                         input: ThermalInputPalette, grayPolarity: Float) -> [Match?]? {
        let image = thermal.osd?.cleanImage ?? thermal.image
        guard let visible = FusionAutoRegistration.plane(rear.image),
              let raw = FusionAutoRegistration.plane(image, includeColor: true) else { return nil }
        let signal = raw.rgba.flatMap {
            ThermalSignal.decode($0, width: raw.width, height: raw.height, input: input, grayPolarity: grayPolarity)
        }
        let heat = signal.map { FusionRegistrationPlane(width: raw.width, height: raw.height, luma: $0.levels, valid: $0.valid) } ?? raw
        return estimate(rear: visible, thermal: heat, range: range)
    }
}
#endif
