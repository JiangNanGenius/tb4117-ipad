import Foundation

/// Maps a rear point, after the existing similarity transform, into the thermal sensor.
/// All coordinates are centered on the sensor and divided by its width.
struct FusionOptics: Codable, Equatable, Sendable {
    let horizontal: SIMD3<Double>
    let vertical: SIMD3<Double>
    let perspective: SIMD2<Double>
    let radial: Double

    static let identity = Self(horizontal: SIMD3(1, 0, 0), vertical: SIMD3(0, 1, 0), perspective: .zero, radial: 0)

    private var denominator: SIMD3<Double> { SIMD3(perspective.x, perspective.y, 1) }

    var isValid: Bool {
        let coefficients = [horizontal.x, horizontal.y, horizontal.z, vertical.x, vertical.y, vertical.z,
                            perspective.x, perspective.y]
        let determinant = Self.dot(horizontal, Self.cross(vertical, denominator))
        return coefficients.allSatisfy { (-3...3).contains($0) } &&
            1 - 0.85 * abs(perspective.x) - abs(perspective.y) > 0.26 &&
            (0.18...5).contains(determinant) && (-0.18...0.24).contains(radial)
    }

    func sensor(_ point: SIMD2<Double>) -> SIMD2<Double> {
        let homogeneous = SIMD3(point.x, point.y, 1)
        let w = Self.dot(denominator, homogeneous)
        guard w > 0.12 else { return SIMD2(repeating: .nan) }
        let projected = SIMD2(Self.dot(horizontal, homogeneous), Self.dot(vertical, homogeneous)) / w
        return projected * (1 + radial * Self.dot(projected, projected))
    }

    func inverse(_ point: SIMD2<Double>) -> SIMD2<Double> {
        guard let source = Self.undistort(point, radial: radial) else { return SIMD2(repeating: .nan) }
        let homogeneous = Self.cross(vertical, denominator) * source.x +
            Self.cross(denominator, horizontal) * source.y + Self.cross(horizontal, vertical)
        guard abs(homogeneous.z) > 0.12 else { return SIMD2(repeating: .nan) }
        return SIMD2(homogeneous.x, homogeneous.y) / homogeneous.z
    }

    func toward(_ other: Self, by fraction: Double) -> Self {
        let candidate = Self(horizontal: horizontal + (other.horizontal - horizontal) * fraction,
                             vertical: vertical + (other.vertical - vertical) * fraction,
                             perspective: perspective + (other.perspective - perspective) * fraction,
                             radial: radial + (other.radial - radial) * fraction)
        return candidate.isValid ? candidate : (fraction < 0.5 ? self : other)
    }

    private static func dot(_ a: SIMD2<Double>, _ b: SIMD2<Double>) -> Double { a.x * b.x + a.y * b.y }

    private static func dot(_ a: SIMD3<Double>, _ b: SIMD3<Double>) -> Double {
        a.x * b.x + a.y * b.y + a.z * b.z
    }

    private static func cross(_ a: SIMD3<Double>, _ b: SIMD3<Double>) -> SIMD3<Double> {
        SIMD3(a.y * b.z - a.z * b.y, a.z * b.x - a.x * b.z, a.x * b.y - a.y * b.x)
    }

    private static func undistort(_ point: SIMD2<Double>, radial: Double) -> SIMD2<Double>? {
        guard radial != 0 else { return point }
        let distance = hypot(point.x, point.y)
        guard distance.isFinite else { return nil }
        if distance < 1e-8 { return point }
        var radius = min(1.15, distance)
        for _ in 0..<10 {
            let square = radius * radius
            let derivative = 1 + 3 * radial * square
            guard derivative > 0.24 else { return nil }
            radius = min(1.15, max(0, radius - (radius * (1 + radial * square) - distance) / derivative))
        }
        guard abs(radius * (1 + radial * radius * radius) - distance) < 1e-7 else { return nil }
        return point * (radius / distance)
    }

    static func estimate(source: [SIMD2<Double>], target: [SIMD2<Double>], sensorWidth: Int) -> Self? {
        guard source.count == target.count, (4...12).contains(source.count),
              let plain = fit(source: source, target: target, radial: 0) else { return nil }
        func span(_ points: [SIMD2<Double>], _ key: KeyPath<SIMD2<Double>, Double>) -> Double {
            let values = points.map { $0[keyPath: key] }
            return (values.max() ?? 0) - (values.min() ?? 0)
        }
        guard span(target, \.x) >= 0.25 && span(target, \.y) >= 0.27 else { return nil }
        guard source.count >= 9, span(target, \.x) >= 0.65, span(target, \.y) >= 0.75 else { return plain }

        func validationError(_ radial: Double) -> Double {
            var squareError = 0.0
            for index in source.indices {
                var restSource = source, restTarget = target
                let testSource = restSource.remove(at: index), testTarget = restTarget.remove(at: index)
                guard let model = fit(source: restSource, target: restTarget, radial: radial) else { return .infinity }
                let error = model.sensor(testSource) - testTarget
                squareError += dot(error, error)
            }
            let pixels = sqrt(squareError / Double(source.count)) * Double(sensorWidth)
            return pixels.isFinite ? pixels : .infinity
        }
        let baselineError = validationError(0)
        guard baselineError.isFinite else { return plain }
        var best = plain, score = baselineError
        for step in -9...12 where step != 0 {
            let radial = Double(step) * 0.02
            let candidateScore = validationError(radial) + 2 * abs(radial)
            if candidateScore < score, let candidate = fit(source: source, target: target, radial: radial) {
                best = candidate
                score = candidateScore
            }
        }
        return baselineError - score >= max(0.35, baselineError * 0.12) ? best : plain
    }

    private static func fit(source: [SIMD2<Double>], target: [SIMD2<Double>], radial: Double) -> Self? {
        // The input coordinates are already centered and normalized. Accumulate the eight
        // homography equations, then solve with partial pivoting.
        let n = 8
        var system = Array(repeating: Array(repeating: 0.0, count: n + 1), count: n)
        func accumulate(_ row: [Double], _ result: Double) {
            for i in 0..<n {
                for j in 0..<n { system[i][j] += row[i] * row[j] }
                system[i][n] += row[i] * result
            }
        }
        for (point, raw) in zip(source, target) {
            guard let observed = undistort(raw, radial: radial) else { return nil }
            let x = point.x, y = point.y, u = observed.x, v = observed.y
            accumulate([x, y, 1, 0, 0, 0, -u * x, -u * y], u)
            accumulate([0, 0, 0, x, y, 1, -v * x, -v * y], v)
        }
        for column in 0..<n {
            let pivot = (column..<n).max { abs(system[$0][column]) < abs(system[$1][column]) }!
            guard abs(system[pivot][column]) > 1e-8 else { return nil }
            system.swapAt(column, pivot)
            let divisor = system[column][column]
            for j in column...n { system[column][j] /= divisor }
            let row = system[column]
            for i in 0..<n where i != column {
                let factor = system[i][column]
                for j in column...n { system[i][j] -= factor * row[j] }
            }
        }
        let a = system.map { $0[n] }
        let model = Self(horizontal: SIMD3(a[0], a[1], a[2]), vertical: SIMD3(a[3], a[4], a[5]),
                         perspective: SIMD2(a[6], a[7]), radial: radial)
        return model.isValid ? model : nil
    }
}
