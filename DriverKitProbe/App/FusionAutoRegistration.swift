import Foundation

struct FusionRegistrationPlane {
    let width: Int
    let height: Int
    let luma: [UInt8]

    var isUsable: Bool {
        (24...224).contains(width) && (24...224).contains(height) && luma.count == width * height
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
            abs(first.x - second.x) <= 0.018 && abs(first.y - second.y) <= 0.018 &&
            abs(first.scale - second.scale) <= 0.04 && angleDistance(Float(first.rotation), Float(second.rotation)) <= 4
    }

    static func find(rear: FusionRegistrationPlane, thermal: FusionRegistrationPlane,
                     outputSize: FusionImageSize, sensorSize: FusionImageSize,
                     seed: FusionCalibration?, displayAngle: ThermalOrientation) -> Result? {
        guard rear.isUsable, thermal.isUsable else { return nil }
        let samples = thermalEdges(thermal)
        guard samples.count >= 22, samples.filter({ $0.direction % 4 < 2 }).count >= 5,
              samples.filter({ $0.direction % 4 >= 2 }).count >= 5 else { return nil }
        let rearScores = directionalScores(rear)
        let width = Float(rear.width), height = Float(rear.height)

        func score(_ pose: Pose) -> Float {
            let angle = pose.degrees * .pi / 180
            let cosine = cos(angle) * pose.scale * width
            let sine = sin(angle) * pose.scale * width
            let centerX = width * (0.5 + pose.x)
            let centerY = height * 0.5 + width * pose.y
            let orientation = Int((pose.degrees / 45).rounded())
            var score: Float = 0
            var inside = 0
            for sample in samples {
                let u = pose.mirror ? -sample.x : sample.x
                let x = centerX + u * cosine - sample.y * sine
                let y = centerY + u * sine + sample.y * cosine
                guard x >= 1, y >= 1, x < width - 1, y < height - 1 else { continue }
                inside += 1
                let gradient = pose.mirror ? -sample.direction : sample.direction
                let bin = (gradient + orientation + 16) % 4
                score += Float(rearScores[(Int(y) * rear.width + Int(x)) * 4 + bin])
            }
            guard inside * 4 >= samples.count * 3 else { return 0 }
            return score / Float(samples.count * 255)
        }

        func improve(_ initial: Candidate, shift: Float, zoom: Float, roll: Float) -> Candidate {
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
                            let value = score(pose)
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
            let baseline = score(original)
            var candidates: [Candidate] = []
            for dy in -4...4 {
                for dx in -4...4 {
                    var pose = original
                    pose.x += Float(dx) * 0.015
                    pose.y += Float(dy) * 0.015
                    candidates.append(Candidate(pose: pose, score: score(pose)))
                }
            }
            guard let peak = candidates.max(by: { $0.score < $1.score }) else { return nil }
            best = improve(peak, shift: 0.0075, zoom: 0, roll: 0)
            let alternative = candidates.filter { distance($0.pose, best.pose) >= 0.042 }.map(\.score).max() ?? 0
            let neededGain: Float = 0.040 + 0.50 * distance(original, best.pose)
            guard best.score >= 0.38, best.score >= baseline + neededGain,
                  best.score >= alternative + 0.020 else { return nil }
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
                                candidates.append(Candidate(pose: pose, score: score(pose)))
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
            guard best.score >= 0.54, best.score >= runnerUp + 0.065 else { return nil }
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
        let step = max(6, w / 9)
        for top in stride(from: max(2, h / 18), to: h - 3, by: step) {
            for left in stride(from: 3, to: w - 3, by: step) {
                var strength: Float = 12
                var sample: Edge?
                for y in top..<min(top + step, h - 2) {
                    for x in left..<min(left + step, w - 2) where (x + y).isMultiple(of: 2) {
                        let (gx, gy) = gradient(plane, y * w + x)
                        let magnitude = abs(gx) + abs(gy)
                        if magnitude > strength {
                            strength = magnitude
                            let angle = Int((atan2(gy, gx) * (4 / .pi)).rounded())
                            let u = Float(x) + 0.5 - Float(w) / 2
                            let v = Float(y) + 0.5 - Float(h) / 2
                            sample = Edge(x: u / Float(w), y: v / Float(w), direction: (angle + 8) % 4)
                        }
                    }
                }
                if let sample { edges.append(sample) }
            }
        }
        return edges
    }

    private static func directionalScores(_ plane: FusionRegistrationPlane) -> [UInt8] {
        let w = plane.width, h = plane.height
        var scores = [UInt8](repeating: 0, count: w * h * 4)
        for y in 1..<(h - 1) {
            for x in 1..<(w - 1) {
                let pixel = y * w + x
                let (gx, gy) = gradient(plane, pixel)
                let magnitude = gx * gx + gy * gy
                guard magnitude >= 49 else { continue }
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

#if canImport(CoreGraphics)
import CoreGraphics

extension FusionAutoRegistration {
    static func estimate(rear: FusionFrame, thermal: FusionFrame, seed: FusionCalibration?,
                         displayAngle: ThermalOrientation) -> Result? {
        guard let visible = plane(rear.image), let heat = plane(thermal.osd?.cleanImage ?? thermal.image) else { return nil }
        return find(rear: visible, thermal: heat, outputSize: rear.size, sensorSize: thermal.size,
                    seed: seed, displayAngle: displayAngle)
    }

    private static func plane(_ image: CGImage) -> FusionRegistrationPlane? {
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
        return drawn ? FusionRegistrationPlane(width: width, height: height, luma: luma) : nil
    }
}
#endif
