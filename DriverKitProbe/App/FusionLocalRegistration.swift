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
    static let surfaceTolerance: Float = 0.23
    private static let fallbackFar = Array(repeating: SIMD2<Float>(0, 0), count: count)
    private static let fallbackNear = Array(repeating: SIMD2<Float>(1, 0), count: count)

    let range: FusionRegistrationRange
    // x interpolates between the two calibrations. y controls how much rear detail is safe to use.
    let knots: [SIMD2<Float>]

    init(range: FusionRegistrationRange, knots: [SIMD2<Float>]? = nil) {
        self.range = range
        if let knots { self.knots = knots }
        else if range.fallbackDepth == 0 { self.knots = Self.fallbackFar }
        else if range.fallbackDepth == 1 { self.knots = Self.fallbackNear }
        else { self.knots = Array(repeating: SIMD2(range.fallbackDepth, 0), count: Self.count) }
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
        let weights = SIMD4((1 - dx) * (1 - dy), dx * (1 - dy), (1 - dx) * dy, dx * dy)
        var reference = knots[offset + (dx >= 0.5 ? 1 : 0) + (dy >= 0.5 ? Self.columns : 0)]
        if reference.y == 0 {
            var score: Float = 0.06
            for corner in 0..<4 {
                let knot = knots[offset + corner % 2 + (corner / 2) * Self.columns]
                let supported = knot.y * weights[corner]
                if supported > score {
                    reference = knot
                    score = supported
                }
            }
        }
        var sum = SIMD2<Float>.zero, support: Float = 0
        func add(_ index: Int, weight: Float) {
            let knot = knots[index]
            guard abs(knot.x - reference.x) <= Self.surfaceTolerance else { return }
            sum += knot * weight
            support += weight
        }
        add(offset, weight: weights.x)
        add(offset + 1, weight: weights.y)
        add(offset + Self.columns, weight: weights.z)
        add(offset + Self.columns + 1, weight: weights.w)
        // At a depth boundary keep the nearest surface. Reduce optical detail across the boundary.
        return SIMD2(sum.x / max(0.0001, support), sum.y)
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
        var best: CGPoint?, quality: Float = -.infinity
        // A thermal point can be hidden from the rear camera. Test both sides of each surface boundary.
        for step in 0...16 {
            var p = far.toward(near, by: Float(step) / 16).visible(q)
            for _ in 0..<3 { p = far.toward(near, by: sample(at: p).x).visible(q) }
            let point = CGPoint(x: CGFloat(p.x), y: CGFloat(p.y))
            guard crop.contains(point) else { continue }
            let local = sample(at: p)
            let error = far.toward(near, by: local.x).sensor(p) - q
            let penalty = error.x * error.x + error.y * error.y
            guard penalty <= 1 else { continue }
            if local.y - penalty > quality {
                quality = local.y - penalty
                best = point
            }
        }
        return best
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
    private var previous = [FusionLocalRegistration.Match?](repeating: nil, count: FusionLocalMap.count)
    private var misses = [UInt8](repeating: 0, count: FusionLocalMap.count)

    init(range: FusionRegistrationRange) { map = FusionLocalMap(range: range) }

    mutating func observe(_ current: [FusionLocalRegistration.Match?]) {
        guard current.count == FusionLocalMap.count else { return }
        var output = map.knots
        for index in current.indices {
            if let match = current[index], let last = previous[index], abs(match.depth - last.depth) < 0.10 {
                let established = output[index].y > 0.15 && abs(output[index].x - match.depth) <= 0.23
                let depth = (match.depth + last.depth) / 2
                let updated = established ? output[index].x * 0.42 + depth * 0.58 : depth
                output[index] = SIMD2((updated * 192).rounded() / 192, (match.confidence * 8).rounded() / 8)
                misses[index] = 0
            } else {
                misses[index] = min(12, misses[index] + 1)
                if misses[index] >= 3 { output[index].y = max(0, output[index].y - 0.25) }
            }
        }
        previous = current
        // Fill a small low-texture gap only when independent neighbors agree on the same depth.
        var filled = output
        for row in 1..<(FusionLocalMap.rows - 1) {
            for column in 1..<(FusionLocalMap.columns - 1) {
                let i = row * FusionLocalMap.columns + column
                guard output[i].y == 0, current[i] == nil else { continue }
                let neighbors = [output[i - 1], output[i + 1], output[i - FusionLocalMap.columns], output[i + FusionLocalMap.columns]]
                    .filter { $0.y >= 0.38 }
                guard neighbors.count >= 2, let lo = neighbors.map(\.x).min(), let hi = neighbors.map(\.x).max(), hi - lo < 0.13 else { continue }
                filled[i] = SIMD2((hi + lo) / 2, 0.125)
            }
        }
        map = FusionLocalMap(range: map.range, knots: filled)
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
