import Foundation

struct FusionRegistrationPlane {
    let width: Int
    let height: Int
    let luma: [UInt8]
    var rgba: [UInt8]? = nil
    var valid: [UInt8]? = nil

    var isUsable: Bool {
        (24...224).contains(width) && (24...224).contains(height) && luma.count == width * height &&
            (rgba.map { $0.count == width * height * 4 } ?? true) && (valid?.count ?? luma.count) == luma.count
    }
}

enum FusionAutoRegistration {
    struct Result: Sendable {
        let fit: FusionCalibration
        let score: Float
    }

    private struct Edge {
        let x: Float
        let y: Float
        let direction: Int
        let region: Int
    }

    private struct Pose {
        var x: Float
        var y: Float
        var scale: Float
        var degrees: Float
        var mirror = false

        init(x: Float, y: Float, scale: Float, degrees: Float, mirror: Bool = false) {
            self.x = x
            self.y = y
            self.scale = scale
            self.degrees = degrees
            self.mirror = mirror
        }

        init(_ fit: FusionCalibration) {
            self.init(x: Float(fit.x), y: Float(fit.y), scale: Float(fit.scale), degrees: Float(fit.rotation),
                      mirror: fit.mirror)
        }
    }

    private struct Candidate {
        let pose: Pose
        let score: Float
    }

    static func fits(_ first: FusionCalibration, _ second: FusionCalibration) -> Bool {
        first.rear == second.rear && first.thermal == second.thermal && first.mirror == second.mirror &&
            abs(first.x - second.x) <= 0.012 && abs(first.y - second.y) <= 0.012 &&
            abs(first.scale - second.scale) <= 0.025 && angleDistance(Float(first.rotation), Float(second.rotation)) <= 2
    }

    static func find(rear: FusionRegistrationPlane, thermal: FusionRegistrationPlane,
                     outputSize: FusionImageSize, sensorSize: FusionImageSize,
                     seed: FusionCalibration?, displayAngle: ThermalOrientation, focus: CGPoint? = nil,
                     grayPolarity: Float = 0, input: ThermalInputPalette = .automatic,
                     calibratedRange: FusionDistanceProfile? = nil) -> Result? {
        guard rear.isUsable, thermal.isUsable else { return nil }
        let decoded = thermal.rgba.flatMap {
            ThermalSignal.decode($0, width: thermal.width, height: thermal.height, input: input, grayPolarity: grayPolarity)
        }
        let structure = decoded.map {
            FusionRegistrationPlane(width: thermal.width, height: thermal.height, luma: $0.levels, valid: $0.valid)
        } ?? thermal
        let samples = thermalEdges(structure)
        guard samples.count >= 20, samples.filter({ $0.direction % 4 < 2 }).count >= 5,
              samples.filter({ $0.direction % 4 >= 2 }).count >= 5 else { return nil }
        var regionCounts = SIMD16<Int>(repeating: 0)
        for edge in samples { regionCounts[edge.region] += 1 }
        let populated = (0..<12).filter { regionCounts[$0] >= 3 }
        guard populated.count >= (focus == nil ? 4 : 2) else { return nil }
        var regionWeights = SIMD16<Float>(repeating: 0)
        for region in populated { regionWeights[region] = 1 / Float(regionCounts[region] * 255) }
        let rearScores = directionalScores(rear)
        let width = Float(rear.width), height = Float(rear.height)
        let room = FusionCalibration.thirteenInchMount, near = FusionCalibration.thirteenInchNearMount
        let knownMount = seed == room || seed == near
        let measured = calibratedRange.flatMap { profile in
            profile.usable && profile.near.fit.matches(rear: outputSize, thermal: sensorSize) ? profile : nil
        }
        let center = focus ?? CGPoint(x: 0.5, y: 0.5)
        let focusX = Float(center.x) * width, focusY = Float(center.y) * height
        let radiusX = width * 0.26, radiusY = height * 0.30
        let presetSlope = Float((near.y - room.y) / (near.x - room.x))

        func presetY(at x: Float) -> Float { Float(room.y) + (x - Float(room.x)) * presetSlope }

        func score(_ pose: Pose, smooth: Bool = false, global: Bool = false,
                   corroborating original: SIMD16<Float>? = nil) -> (value: Float, regions: SIMD16<Float>, agreeing: Int) {
            let angle = pose.degrees * .pi / 180
            let cosine = cos(angle) * pose.scale * width
            let sine = sin(angle) * pose.scale * width
            let centerX = width * (0.5 + pose.x)
            let centerY = height * 0.5 + width * pose.y
            let orientation = Int((pose.degrees / 45).rounded())
            var score: Float = 0
            var inside = 0
            var nearScore: Float = 0
            var nearWeight: Float = 0
            var directionSupport = SIMD2<Float>(repeating: 0)
            var regions = SIMD16<Float>(repeating: 0)
            for sample in samples {
                let u = pose.mirror ? -sample.x : sample.x
                let x = centerX + u * cosine - sample.y * sine
                let y = centerY + u * sine + sample.y * cosine
                guard x >= 1, y >= 1, x < width - 1, y < height - 1 else { continue }
                inside += 1
                let gradient = pose.mirror ? -sample.direction : sample.direction
                let bin = (gradient + orientation + 16) % 4
                let scoreAtPoint: Float
                if smooth {
                    let px = x - 0.5, py = y - 0.5
                    let ix = Int(px), iy = Int(py)
                    let dx = px - Float(ix), dy = py - Float(iy)
                    let i = (iy * rear.width + ix) * 4 + bin, row = rear.width * 4
                    let upper = Float(rearScores[i]) * (1 - dx) + Float(rearScores[i + 4]) * dx
                    let lower = Float(rearScores[i + row]) * (1 - dx) + Float(rearScores[i + row + 4]) * dx
                    scoreAtPoint = upper * (1 - dy) + lower * dy
                } else {
                    scoreAtPoint = Float(rearScores[(Int(y) * rear.width + Int(x)) * 4 + bin])
                }
                score += scoreAtPoint
                regions[sample.region] += scoreAtPoint
                if focus != nil {
                    let dx = (x - focusX) / radiusX, dy = (y - focusY) / radiusY
                    let weight = max(0, 1 - dx * dx - dy * dy)
                    nearScore += scoreAtPoint * weight
                    nearWeight += weight
                    if scoreAtPoint >= 120 { directionSupport[bin < 2 ? 0 : 1] += weight }
                }
            }
            let empty = (Float(0), SIMD16<Float>(repeating: 0), 0)
            guard inside * 10 >= samples.count * (seed == nil ? 8 : 7) else { return empty }
            let overall = score / Float(samples.count * 255)
            regions *= regionWeights
            var consensus: Float = 0
            var agreeing = 0
            for region in populated {
                let support = regions[region]
                consensus += min(0.64, support)
                if support >= 0.30 && (original.map { support >= $0[region] + 0.017 } ?? true) { agreeing += 1 }
            }
            let distributed = overall * 0.52 + 0.48 * consensus / Float(populated.count)
            if global || focus == nil { return (distributed, regions, agreeing) }
            guard nearWeight >= 5, min(directionSupport.x, directionSupport.y) >= 1.6 else { return empty }
            let local = nearScore / (nearWeight * 255)
            return (distributed * 0.32 + local * 0.68, regions, agreeing)
        }

        func improve(_ initial: Candidate, shift: Float, zoom: Float, roll: Float, smooth: Bool = false) -> Candidate {
            var best = initial
            for dy in -1...1 {
                for dx in -1...1 {
                    for ds in (zoom == 0 ? 0 : -1)...(zoom == 0 ? 0 : 1) {
                        for dr in (roll == 0 ? 0 : -1)...(roll == 0 ? 0 : 1) {
                            var pose = initial.pose
                            pose.x += Float(dx) * shift
                            pose.y += Float(dy) * shift
                            pose.scale += Float(ds) * zoom
                            pose.degrees += Float(dr) * roll
                            let value = score(pose, smooth: smooth).value
                            if value > best.score { best = Candidate(pose: pose, score: value) }
                        }
                    }
                }
            }
            return best
        }

        let best: Candidate
        if let seed, seed.rear == outputSize, seed.thermal == sensorSize {
            let original = Pose(seed)
            let baseline = score(original).value
            var candidates = [Candidate(pose: original, score: baseline)]
            if let measured {
                let first = Pose(measured.far.fit), last = Pose(measured.near.fit)
                for step in 0...8 {
                    let t = Float(step) / 8
                    let anchor = Pose(x: first.x + (last.x - first.x) * t, y: first.y + (last.y - first.y) * t,
                                      scale: first.scale + (last.scale - first.scale) * t,
                                      degrees: wrapped(first.degrees + wrapped(last.degrees - first.degrees) * t),
                                      mirror: first.mirror)
                    for dy in -2...2 {
                        for dx in -2...2 {
                            var pose = anchor
                            pose.x += Float(dx) * 0.013
                            pose.y += Float(dy) * 0.013
                            candidates.append(Candidate(pose: pose, score: score(pose).value))
                        }
                    }
                }
            }
            let range = knownMount ? 13 : (focus == nil ? 3 : 6)
            for dy in -range...range {
                for dx in -range...range {
                    var pose = original
                    pose.x += Float(dx) * 0.023
                    pose.y += Float(dy) * 0.023
                    if knownMount {
                        let travel = pose.x - Float(room.x)
                        let expectedY = presetY(at: pose.x)
                        guard (-0.062...0.30).contains(travel), abs(pose.y - expectedY) <= 0.042 else { continue }
                    }
                    candidates.append(Candidate(pose: pose, score: score(pose).value))
                }
            }
            let peaks = candidates.sorted { $0.score > $1.score }
            guard let first = peaks.first else { return nil }
            var finalists = [improve(first, shift: 0.012, zoom: 0, roll: 0)]
            for candidate in peaks.dropFirst() where finalists.allSatisfy({ distance($0.pose, candidate.pose) >= 0.049 }) {
                finalists.append(improve(candidate, shift: 0.012, zoom: 0, roll: 0))
                if finalists.count == 5 { break }
            }
            guard let winning = finalists.max(by: { $0.score < $1.score }) else { return nil }
            let refined = improve(winning, shift: 0.005, zoom: 0, roll: 0)
            if knownMount {
                let travel = refined.pose.x - Float(room.x)
                guard (-0.070...0.307).contains(travel),
                      abs(refined.pose.y - presetY(at: refined.pose.x)) <= 0.046 else { return nil }
            }
            let alternative = finalists.filter { distance($0.pose, refined.pose) >= 0.037 }.map(\.score).max() ?? 0
            let shift = distance(original, refined.pose)
            let neededGain: Float = shift > 0.025 ? 0.021 + 0.23 * shift : 0.008
            let minimumScore: Float = focus != nil ? 0.34 : (shift > 0.034 && measured == nil ? 0.36 : 0.275)
            guard refined.score >= minimumScore,
                  refined.score >= alternative + (shift > 0.025 ? 0.024 : 0.012) else { return nil }
            if shift > 0.025, refined.score < baseline + neededGain { return nil }
            let coarse = refined.score >= baseline + neededGain ? refined.pose : original
            let start = Candidate(pose: coarse, score: score(coarse, smooth: true).value)
            let translated = improve(improve(start, shift: 0.004, zoom: 0, roll: 0, smooth: true),
                                     shift: 0.0013, zoom: 0, roll: 0, smooth: true)
            let shaped = improve(translated, shift: 0.0013, zoom: 0.009, roll: 0.8, smooth: true)
            let shapeSupported = shaped.score >= translated.score + 0.009 &&
                score(shaped.pose, smooth: true, global: true).value >= score(translated.pose, smooth: true, global: true).value + 0.004
            let fine = shapeSupported ? shaped : translated
            let originalScore = score(original, smooth: true)
            let checked = score(fine.pose, smooth: true, corroborating: originalScore.regions)
            let moved = distance(original, fine.pose)
            let minimumRegions = focus == nil ? (moved > 0.025 ? max(4, populated.count / 2) : 3) : 2
            let lost = populated.filter { originalScore.regions[$0] >= 0.30 &&
                originalScore.regions[$0] - checked.regions[$0] > 0.038 }.count
            guard checked.value >= originalScore.value + 0.005, checked.agreeing >= minimumRegions,
                  focus != nil || lost <= max(1, checked.agreeing / 3) else {
                return originalScore.agreeing >= 4 ? Result(fit: seed, score: baseline) : nil
            }
            best = fine
        } else {
            let hint: Float
            switch displayAngle {
            case .original: hint = 0
            case .clockwise: hint = 90
            case .upsideDown: hint = 180
            case .counterclockwise: hint = -90
            }
            var candidates: [Candidate] = []
            for mirror in [false, true] {
                for degrees in [hint, hint - 90, hint + 90, hint + 180].map({ wrapped($0) }) {
                    for scale in [Float(0.38), 0.46, 0.54, 0.62, 0.70] {
                        for y in -3...3 {
                            for x in -4...4 {
                                let pose = Pose(x: Float(x) * 0.05, y: Float(y) * 0.05, scale: scale,
                                                degrees: degrees, mirror: mirror)
                                candidates.append(Candidate(pose: pose, score: score(pose).value))
                            }
                        }
                    }
                }
            }
            let sorted = candidates.sorted { $0.score > $1.score }
            guard let peak = sorted.first, peak.score >= 0.31 else { return nil }
            var refined = [improve(peak, shift: 0.025, zoom: 0.04, roll: 3)]
            for candidate in sorted.dropFirst() {
                if refined.allSatisfy({ distinct($0.pose, candidate.pose) }) {
                    refined.append(improve(candidate, shift: 0.025, zoom: 0.04, roll: 3))
                    if refined.count == 4 { break }
                }
            }
            guard let strongest = refined.max(by: { $0.score < $1.score }) else { return nil }
            best = improve(strongest, shift: 0.009, zoom: 0.013, roll: 1.5)
            let runnerUp = refined.filter { distinct($0.pose, best.pose) }.map(\.score).max() ?? 0
            guard best.score >= 0.47, best.score >= runnerUp + 0.055, score(best.pose).agreeing >= 5 else { return nil }
        }

        return Result(fit: FusionCalibration(rear: outputSize, thermal: sensorSize,
                                             scale: Double(best.pose.scale), rotation: Double(wrapped(best.pose.degrees)),
                                             x: Double(best.pose.x), y: Double(best.pose.y), mirror: best.pose.mirror),
                      score: best.score)
    }

    private static func distance(_ first: Pose, _ second: Pose) -> Float {
        hypot(first.x - second.x, first.y - second.y)
    }

    private static func distinct(_ first: Pose, _ second: Pose) -> Bool {
        first.mirror != second.mirror || distance(first, second) >= 0.075 || abs(first.scale - second.scale) >= 0.095 ||
            angleDistance(first.degrees, second.degrees) >= 12
    }

    private static func wrapped(_ degrees: Float) -> Float {
        (degrees + 540).truncatingRemainder(dividingBy: 360) - 180
    }

    private static func angleDistance(_ first: Float, _ second: Float) -> Float { abs(wrapped(first - second)) }

    private static func gradient(_ plane: FusionRegistrationPlane, _ pixel: Int) -> (Float, Float) {
        let w = plane.width
        let left = Int(plane.luma[pixel - 1]) * 2 + Int(plane.luma[pixel - w - 1]) + Int(plane.luma[pixel + w - 1])
        let right = Int(plane.luma[pixel + 1]) * 2 + Int(plane.luma[pixel - w + 1]) + Int(plane.luma[pixel + w + 1])
        let top = Int(plane.luma[pixel - w]) * 2 + Int(plane.luma[pixel - w - 1]) + Int(plane.luma[pixel - w + 1])
        let bottom = Int(plane.luma[pixel + w]) * 2 + Int(plane.luma[pixel + w - 1]) + Int(plane.luma[pixel + w + 1])
        return (Float(right - left) / 4, Float(bottom - top) / 4)
    }

    private static func thermalEdges(_ plane: FusionRegistrationPlane) -> [Edge] {
        let w = plane.width, h = plane.height
        var edges: [Edge] = []
        let step = max(5, w / 17)
        for top in stride(from: max(3, h / 20), to: h - 4, by: step) {
            for left in stride(from: max(3, w / 26), to: w - 4, by: step) {
                var strength: Float = 6
                var sample: Edge?
                for y in top..<min(top + step, h - 3) {
                    for x in left..<min(left + step, w - 3) where (x + y).isMultiple(of: 2) {
                        let pixel = y * w + x
                        guard let (gx, gy) = persistentGradient(plane, pixel) else { continue }
                        let magnitude = abs(gx) + abs(gy)
                        if magnitude > strength {
                            strength = magnitude
                            let angle = Int((atan2(gy, gx) * (4 / .pi)).rounded())
                            let u = Float(x) + 0.5 - Float(w) / 2
                            let v = Float(y) + 0.5 - Float(h) / 2
                            let region = (y * 4 / h) * 3 + x * 3 / w
                            sample = Edge(x: u / Float(w), y: v / Float(w), direction: (angle + 8) % 4, region: region)
                        }
                    }
                }
                if let sample { edges.append(sample) }
            }
        }
        return edges
    }

    private static func persistentGradient(_ plane: FusionRegistrationPlane, _ pixel: Int) -> (Float, Float)? {
        let w = plane.width
        if let valid = plane.valid,
           min(valid[pixel], valid[pixel - 2], valid[pixel + 2], valid[pixel - w * 2], valid[pixel + w * 2]) < 160 { return nil }
        let (gx, gy) = gradient(plane, pixel)
        let coarseX = Float(Int(plane.luma[pixel + 2]) - Int(plane.luma[pixel - 2])) * 0.5
        let coarseY = Float(Int(plane.luma[pixel + w * 2]) - Int(plane.luma[pixel - w * 2])) * 0.5
        var best = coherentGradient(gx, gy, coarseX, coarseY)
        if let rgba = plane.rgba {
            let row = w * 4
            for channel in 0..<3 {
                let i = pixel * 4 + channel
                let dx = Float(Int(rgba[i + 4]) - Int(rgba[i - 4]))
                let dy = Float(Int(rgba[i + row]) - Int(rgba[i - row]))
                let widerX = Float(Int(rgba[i + 8]) - Int(rgba[i - 8])) * 0.5
                let widerY = Float(Int(rgba[i + 2 * row]) - Int(rgba[i - 2 * row])) * 0.5
                if let other = coherentGradient(dx, dy, widerX, widerY),
                   abs(other.0) + abs(other.1) > (best.map { abs($0.0) + abs($0.1) } ?? 0) { best = other }
            }
        }
        return best
    }

    private static func coherentGradient(_ gx: Float, _ gy: Float, _ wideX: Float, _ wideY: Float) -> (Float, Float)? {
        let energy = (gx * gx + gy * gy) * (wideX * wideX + wideY * wideY)
        guard energy > 16, gx * wideX + gy * wideY >= 0.72 * energy.squareRoot() else { return nil }
        return (gx * 0.65 + wideX * 0.35, gy * 0.65 + wideY * 0.35)
    }

    private static func directionalScores(_ plane: FusionRegistrationPlane) -> [UInt8] {
        let w = plane.width, h = plane.height
        var scores = [UInt8](repeating: 0, count: w * h * 4)
        for y in 1..<(h - 1) {
            for x in 1..<(w - 1) {
                let pixel = y * w + x
                let (gx, gy) = gradient(plane, pixel)
                let magnitude = gx * gx + gy * gy
                guard magnitude >= 25 else { continue }
                let strength = min(Float(255), magnitude.squareRoot() * 7)
                let same = gx + gy, opposite = gy - gx
                // Contrast can reverse across sensors, so compare edge orientation modulo 180 degrees.
                let directions = [gx * gx, same * same / 2, gy * gy, opposite * opposite / 2]
                for bin in 0..<4 {
                    let agreement = directions[bin] / magnitude
                    scores[pixel * 4 + bin] = UInt8(clamping: Int(strength * agreement * agreement))
                }
            }
        }
        var nearby = scores
        for y in 1..<(h - 1) {
            for x in 1..<(w - 1) {
                let offset = (y * w + x) * 4
                for bin in 0..<4 {
                    let p = offset + bin
                    let neighbor = max(scores[p - 4], scores[p + 4], scores[p - w * 4], scores[p + w * 4])
                    nearby[p] = max(scores[p], UInt8(Int(neighbor) * 3 / 4))
                }
            }
        }
        return nearby
    }
}

#if canImport(CoreGraphics) && !TB4117_HOST_TESTS
import CoreGraphics

extension FusionAutoRegistration {
    static func estimate(rear: FusionFrame, thermal: FusionFrame, seed: FusionCalibration?,
                         displayAngle: ThermalOrientation, focus: CGPoint? = nil, grayPolarity: Float = 0,
                         input: ThermalInputPalette = .automatic, calibratedRange: FusionDistanceProfile? = nil) -> Result? {
        let thermalImage = thermal.osd?.cleanImage ?? thermal.image
        guard let visible = plane(rear.image), let heat = plane(thermalImage, includeColor: true) else { return nil }
        return find(rear: visible, thermal: heat, outputSize: rear.size, sensorSize: thermal.size,
                    seed: seed, displayAngle: displayAngle, focus: focus, grayPolarity: grayPolarity, input: input,
                    calibratedRange: calibratedRange)
    }

    static func plane(_ image: CGImage, includeColor: Bool = false) -> FusionRegistrationPlane? {
        let width = min(120, image.width)
        let height = max(1, width * image.height / image.width)
        guard width >= 24, (24...224).contains(height) else { return nil }
        var luma = [UInt8](repeating: 0, count: width * height)
        let drawn = luma.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(data: bytes.baseAddress, width: width, height: height,
                                          bitsPerComponent: 8, bytesPerRow: width,
                                          space: CGColorSpaceCreateDeviceGray(),
                                          bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }
        var plane = FusionRegistrationPlane(width: width, height: height, luma: luma)
        if includeColor {
            var rgba = [UInt8](repeating: 0, count: width * height * 4)
            let colored = rgba.withUnsafeMutableBytes { bytes -> Bool in
                guard let context = FusionBitmap.context(data: bytes.baseAddress, width: width, height: height) else { return false }
                context.interpolationQuality = .medium
                context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
                return true
            }
            if colored { plane.rgba = rgba }
        }
        return plane
    }
}
#endif
