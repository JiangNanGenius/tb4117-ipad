import Foundation

struct FusionMotionSample: Sendable {
    let time: Double
    let tiles: [Float]
    let activity: Float

    init(time: Double, tiles: [Float]) {
        self.time = time
        self.tiles = tiles
        let prominent = tiles.sorted(by: >).prefix(2).reduce(0, +) / 2
        activity = 0.7 * prominent + 0.3 * tiles.reduce(0, +) / Float(max(1, tiles.count))
    }
}

enum FusionLagProgress: Equatable, Sendable {
    case waitingForFrames
    case waitingForMotion
    case matching
    case uncertain
    case measured(Int)

    var milliseconds: Int? {
        if case .measured(let value) = self { return value }
        return nil
    }

    var description: String {
        switch self {
        case .waitingForFrames: "自动同步 · 正在收集两路画面"
        case .waitingForMotion: "自动同步 · 请在两路画面内左右移动手掌"
        case .matching: "自动同步 · 正在核对两路动作"
        case .uncertain: "自动同步 · 请短暂停顿，再横向移动一次"
        case .measured(let lag): "自动同步 · 已测得 \(lag) ms"
        }
    }
}

struct FusionLagEstimator: Sendable {
    static let maximumMilliseconds = 800
    static let rearHistorySeconds = 1.4
    private static let tolerance = 0.045
    private static let sampleStep = 0.010
    private static let window = 4.6
    private var rear: [FusionMotionSample] = []
    private var thermal: [FusionMotionSample] = []
    private var lastEstimate = -Double.infinity
    private var candidate: (lag: Double, time: Double)?
    private(set) var progress = FusionLagProgress.waitingForFrames

    mutating func append(_ sample: FusionMotionSample, thermal isThermal: Bool) {
        guard sample.time.isFinite, sample.tiles.count == 9 else { return }
        if isThermal {
            guard sample.time > (thermal.last?.time ?? -.infinity) else { return }
            thermal.append(sample)
            thermal.removeAll { sample.time - $0.time > Self.window }
        } else {
            guard sample.time > (rear.last?.time ?? -.infinity) else { return }
            rear.append(sample)
            rear.removeAll { sample.time - $0.time > Self.window + 1 }
        }
    }

    mutating func estimate() -> Double? {
        guard let end = thermal.last?.time, let start = thermal.first?.time, rear.count >= 18,
              end - start >= 1.0, end - lastEstimate >= 0.38 else { return nil }
        lastEstimate = end
        let activity = thermal.map(\.activity)
        let visibleActivity = rear.map(\.activity)
        guard (activity.max() ?? 0) >= 0.010, (visibleActivity.max() ?? 0) >= 0.010 else {
            if case .measured = progress {} else { progress = .waitingForMotion }
            candidate = nil
            return nil
        }

        var results: [(lag: Double, score: Double)] = []
        for step in 0...(Self.maximumMilliseconds / 10) {
            let lag = Double(step) * Self.sampleStep
            if let score = correlation(lag: lag) { results.append((lag, score)) }
        }
        guard let best = results.max(by: { $0.score < $1.score }),
              best.score >= 0.65,
              best.score - (results.filter { abs($0.lag - best.lag) >= 0.095 }.map(\.score).max() ?? 0) >= 0.055 else {
            if case .measured = progress {} else { progress = .uncertain }
            candidate = nil
            return nil
        }
        defer { candidate = (best.lag, end) }
        guard let candidate, end - candidate.time <= 1.6, abs(candidate.lag - best.lag) <= 0.045 else {
            if case .measured = progress {} else { progress = .matching }
            return nil
        }
        let lag = (candidate.lag + best.lag) / 2
        progress = .measured(Int((lag * 1000).rounded()))
        return lag
    }

    static func nearest(to thermalTime: Double, rearTimes: [Double], lag: Double) -> Int? {
        let target = thermalTime - lag
        guard let index = rearTimes.indices.min(by: { abs(rearTimes[$0] - target) < abs(rearTimes[$1] - target) }),
              abs(rearTimes[index] - target) <= tolerance else { return nil }
        return index
    }

    private struct Moments {
        var x = 0.0, y = 0.0, xx = 0.0, yy = 0.0, xy = 0.0

        mutating func add(_ a: Float, _ b: Float) {
            let a = Double(a), b = Double(b)
            x += a
            y += b
            xx += a * a
            yy += b * b
            xy += a * b
        }

        func score(_ count: Double, variance: Double) -> Double? {
            let a = xx - x * x / count, b = yy - y * y / count
            guard a >= variance * count, b >= variance * count else { return nil }
            return (xy - x * y / count) / sqrt(a * b)
        }
    }

    private func correlation(lag: Double) -> Double? {
        var count = 0
        var tiles = [Moments](repeating: Moments(), count: 9)
        var scene = Moments()
        var index = 0
        var first: Double?
        var last: Double?
        var lastPairedActivity: Double?
        var pairedBursts = 0
        for sample in thermal {
            let target = sample.time - lag
            while index + 1 < rear.count, rear[index + 1].time < target { index += 1 }
            guard index + 1 < rear.count else { break }
            let a = rear[index], b = rear[index + 1]
            let step = b.time - a.time
            guard target >= a.time, target <= b.time, step > 0, step <= 0.14 else { continue }
            let weight = Float((target - a.time) / step)
            let visible = a.activity + weight * (b.activity - a.activity)
            scene.add(visible, sample.activity)
            if visible >= 0.011, sample.activity >= 0.011 {
                if lastPairedActivity.map({ sample.time - $0 > 0.15 }) ?? true { pairedBursts += 1 }
                lastPairedActivity = sample.time
            }
            for tile in tiles.indices {
                let v = a.tiles[tile] + weight * (b.tiles[tile] - a.tiles[tile])
                tiles[tile].add(v, sample.tiles[tile])
            }
            count += 1
            if first == nil { first = sample.time }
            last = sample.time
        }
        guard count >= 18, pairedBursts >= 2, let first, let last, last - first >= 0.8,
              let temporal = scene.score(Double(count), variance: 0.000006), temporal >= 0.58 else { return nil }
        let local = tiles.compactMap { $0.score(Double(count), variance: 0.000012) }.sorted(by: >)
        guard let strongest = local.first, strongest >= 0.45 else { return nil }
        // A hand may occupy a single tile. Other tiles can move in only one of the cameras.
        let spatial = local.count >= 2 ? 0.72 * strongest + 0.28 * local[1] : strongest
        return temporal * 0.58 + spatial * 0.42
    }
}

#if canImport(CoreGraphics)
import CoreGraphics

actor FusionMotionHistory {
    private var lastRear: (time: Double, pixels: [UInt8])?
    private var lastThermal: (time: Double, pixels: [UInt8])?
    private var estimator = FusionLagEstimator()
    private var fit: FusionCalibration?
    private var crop: CGRect?

    func observe(rear: [FusionFrame], thermal: [FusionFrame], fit: FusionCalibration, crop: CGRect)
        -> (Double?, FusionLagProgress) {
        // Keep the motion-sampling grid steady across small tracking corrections.
        if requiresNewGrid(fit: fit, crop: crop) {
            self.fit = fit
            self.crop = crop
            lastRear = nil
            lastThermal = nil
            estimator = FusionLagEstimator()
        }
        guard let sampledFit = self.fit, let sampledCrop = self.crop else { return (nil, estimator.progress) }
        let transform = FusionTransform(sampledFit)
        for frame in rear where frame.size == fit.rear {
            let time = frame.captureTime
            guard time > (lastRear?.time ?? -.infinity),
                  let sample = Self.grid(frame.image, crop: sampledCrop, transform: nil) else { continue }
            if let previous = lastRear, let motion = Self.motion(sample, after: previous, time: time) {
                estimator.append(motion, thermal: false)
            }
            lastRear = (time, sample)
        }
        for frame in thermal where frame.size == fit.thermal {
            let time = frame.captureTime
            guard time > (lastThermal?.time ?? -.infinity),
                  let sample = Self.grid(frame.osd?.cleanImage ?? frame.image, crop: sampledCrop, transform: transform) else { continue }
            if let previous = lastThermal, let motion = Self.motion(sample, after: previous, time: time) {
                estimator.append(motion, thermal: true)
            }
            lastThermal = (time, sample)
        }
        let lag = estimator.estimate()
        return (lag, estimator.progress)
    }

    private func requiresNewGrid(fit: FusionCalibration, crop: CGRect) -> Bool {
        guard let lastFit = self.fit, let lastCrop = self.crop else { return true }
        return !fit.matches(rear: lastFit.rear, thermal: lastFit.thermal) || fit.mirror != lastFit.mirror ||
            hypot(fit.x - lastFit.x, fit.y - lastFit.y) > 0.035 || abs(fit.scale - lastFit.scale) > 0.035 ||
            abs(fit.rotation - lastFit.rotation) > 3 ||
            abs(lastCrop.width - crop.width) > lastCrop.width * 0.12 ||
            hypot(lastCrop.midX - crop.midX, lastCrop.midY - crop.midY) > lastCrop.width * 0.12
    }

    static func isSteady(_ reference: FusionFrame, _ current: FusionFrame, crop: CGRect) -> Bool {
        guard reference.size == current.size,
              let original = grid(reference.image, crop: crop, transform: nil),
              let recent = grid(current.image, crop: crop, transform: nil) else { return false }
        let delta = zip(original, recent).map { Int($1) - Int($0) }
        let average = delta.reduce(0, +) / delta.count
        let changes = delta.reduce(0) { $0 + (abs($1 - average) > 22 ? 1 : 0) }
        return changes * 30 < delta.count
    }

    private static let columns = 36
    private static let rows = 27

    private static func grid(_ image: CGImage, crop: CGRect, transform: FusionTransform?) -> [UInt8]? {
        let width = 96
        let height = max(1, width * image.height / image.width)
        guard height <= 195 else { return nil }
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = rgba.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = FusionBitmap.context(data: bytes.baseAddress, width: width, height: height) else { return false }
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }
        var output: [UInt8] = []
        output.reserveCapacity(columns * rows * 3)
        for y in 0..<rows {
            for x in 0..<columns {
                let point = CGPoint(x: crop.minX + (Double(x) + 0.5) * crop.width / Double(columns),
                                    y: crop.minY + (Double(y) + 0.5) * crop.height / Double(rows))
                let source = transform?.unproject(point) ?? point
                let u = min(width - 1, max(0, Int(source.x * Double(width) / Double(image.width))))
                let v = min(height - 1, max(0, Int(source.y * Double(height) / Double(image.height))))
                let offset = (v * width + u) * 4
                output.append(rgba[offset])
                output.append(rgba[offset + 1])
                output.append(rgba[offset + 2])
            }
        }
        return output
    }

    private static func motion(_ pixels: [UInt8], after previous: (time: Double, pixels: [UInt8]),
                               time: Double) -> FusionMotionSample? {
        let interval = time - previous.time
        guard (0.012...0.14).contains(interval) else { return nil }
        // Remove a uniform exposure or thermal-palette shift before accumulating local motion.
        var sum = SIMD3<Int32>(repeating: 0)
        for index in stride(from: 0, to: pixels.count, by: 3) {
            for channel in 0..<3 {
                sum[channel] += Int32(pixels[index + channel]) - Int32(previous.pixels[index + channel])
            }
        }
        let offset = sum / SIMD3<Int32>(repeating: Int32(columns * rows))
        var tiles = [Float](repeating: 0, count: 9)
        for index in 0..<(columns * rows) {
            let start = index * 3
            let r = abs(Int(pixels[start]) - Int(previous.pixels[start]) - Int(offset.x))
            let g = abs(Int(pixels[start + 1]) - Int(previous.pixels[start + 1]) - Int(offset.y))
            let b = abs(Int(pixels[start + 2]) - Int(previous.pixels[start + 2]) - Int(offset.z))
            let tile = (index / columns) / (rows / 3) * 3 + (index % columns) / (columns / 3)
            tiles[tile] += Float(min(64, max(0, max(r, g, b) - 4)))
        }
        let scale = Float(1 / (255 * Double(columns * rows / 9))) * Float(0.04 / interval)
        return FusionMotionSample(time: time - interval / 2, tiles: tiles.map { $0 * scale })
    }
}
#endif
