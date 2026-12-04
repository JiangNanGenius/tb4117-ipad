import Foundation

struct FusionMotionSample: Sendable {
    let time: Double
    let tiles: [Float]
}

struct FusionLagEstimator: Sendable {
    static let maximumLag = 0.600
    static let tolerance = 0.040
    private let samplingStep = 0.020
    private var rear: [FusionMotionSample] = []
    private var thermal: [FusionMotionSample] = []
    private var lastEstimate = -Double.infinity
    private var candidate: Double?
    private var candidateUntil = 0.0

    mutating func append(_ sample: FusionMotionSample, thermal isThermal: Bool) {
        if isThermal {
            thermal.append(sample)
            thermal.removeAll { sample.time - $0.time > 3.5 }
        } else {
            rear.append(sample)
            rear.removeAll { sample.time - $0.time > 4.1 }
        }
    }

    mutating func estimate() -> Double? {
        guard let end = thermal.last?.time, end - lastEstimate >= 0.9,
              let start = thermal.first?.time, end - start >= 1.8 else { return nil }
        lastEstimate = end
        var candidates: [(lag: Double, score: Double)] = []
        for index in 0...30 {
            let lag = Double(index) * samplingStep
            if let score = correlation(lag: lag) { candidates.append((lag, score)) }
        }
        guard let best = candidates.max(by: { $0.score < $1.score }), best.score >= 0.67,
              best.score - (candidates.filter { abs($0.lag - best.lag) >= 0.075 }.map(\.score).max() ?? 0) >= 0.075
        else {
            candidate = nil
            return nil
        }
        defer {
            candidate = best.lag
            candidateUntil = end + 2
        }
        if let candidate, end <= candidateUntil, abs(candidate - best.lag) <= 0.04 {
            return (candidate + best.lag) / 2
        }
        return nil
    }

    static func nearest(to thermalTime: Double, rearTimes: [Double], lag: Double) -> Int? {
        let target = thermalTime - lag
        guard let index = rearTimes.indices.min(by: { abs(rearTimes[$0] - target) < abs(rearTimes[$1] - target) }),
              abs(rearTimes[index] - target) <= tolerance else { return nil }
        return index
    }

    private func correlation(lag: Double) -> Double? {
        var count = 0
        var rearSum = [Double](repeating: 0, count: 9)
        var thermalSum = rearSum, rearSquares = rearSum, thermalSquares = rearSum, products = rearSum
        var index = 0
        for sample in thermal {
            let time = sample.time - lag
            while index + 1 < rear.count, abs(rear[index + 1].time - time) <= abs(rear[index].time - time) {
                index += 1
            }
            guard index < rear.count, abs(rear[index].time - time) <= 0.027 else { continue }
            let visible = rear[index].tiles
            for i in 0..<9 {
                let a = Double(visible[i]), b = Double(sample.tiles[i])
                rearSum[i] += a
                thermalSum[i] += b
                rearSquares[i] += a * a
                thermalSquares[i] += b * b
                products[i] += a * b
            }
            count += 1
        }
        guard count >= 25 else { return nil }
        let n = Double(count)
        let tileScores = (0..<9).compactMap { i -> Double? in
            let a = rearSquares[i] - rearSum[i] * rearSum[i] / n
            let b = thermalSquares[i] - thermalSum[i] * thermalSum[i] / n
            guard a / n >= 0.000015, b / n >= 0.000015 else { return nil }
            return (products[i] - rearSum[i] * thermalSum[i] / n) / sqrt(a * b)
        }.sorted()
        guard tileScores.count >= 3 else { return nil }
        return tileScores[tileScores.count / 2]
    }
}

#if canImport(CoreGraphics)
import CoreGraphics

struct FusionMotionHistory: Sendable {
    private var lastRear: (time: Double, pixels: [UInt8])?
    private var lastThermal: (time: Double, pixels: [UInt8])?
    private var estimator = FusionLagEstimator()

    mutating func observe(rear: FusionFrame, thermal: FusionFrame, transform: FusionTransform,
                          crop: CGRect) -> Double? {
        let rearTime = rear.captureTime
        let thermalTime = thermal.captureTime
        if lastRear?.time != rearTime, let sample = Self.grid(rear.image, crop: crop, transform: nil) {
            if let previous = lastRear, let motion = Self.motion(sample, previous.pixels, time: rearTime, previous: previous.time) {
                estimator.append(motion, thermal: false)
            }
            lastRear = (rearTime, sample)
        }
        if lastThermal?.time != thermalTime,
           let sample = Self.grid(thermal.osd?.cleanImage ?? thermal.image, crop: crop, transform: transform) {
            if let previous = lastThermal, let motion = Self.motion(sample, previous.pixels, time: thermalTime, previous: previous.time) {
                estimator.append(motion, thermal: true)
            }
            lastThermal = (thermalTime, sample)
        }
        return estimator.estimate()
    }

    private static let columns = 36
    private static let rows = 27

    private static func grid(_ image: CGImage, crop: CGRect, transform: FusionTransform?) -> [UInt8]? {
        let width = 120
        let height = max(1, width * image.height / image.width)
        guard height <= 240 else { return nil }
        var luma = [UInt8](repeating: 0, count: width * height)
        let drawn = luma.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(data: bytes.baseAddress, width: width, height: height,
                                          bitsPerComponent: 8, bytesPerRow: width,
                                          space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0) else { return false }
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }
        var output = [UInt8]()
        output.reserveCapacity(columns * rows)
        for y in 0..<rows {
            for x in 0..<columns {
                let point = CGPoint(x: crop.minX + (Double(x) + 0.5) * crop.width / Double(columns),
                                    y: crop.minY + (Double(y) + 0.5) * crop.height / Double(rows))
                let source = transform?.unproject(point) ?? point
                let u = min(width - 1, max(0, Int(source.x * Double(width) / Double(image.width))))
                let v = min(height - 1, max(0, Int(source.y * Double(height) / Double(image.height))))
                output.append(luma[v * width + u])
            }
        }
        return output
    }

    private static func motion(_ pixels: [UInt8], _ previousPixels: [UInt8], time: Double,
                               previous: Double) -> FusionMotionSample? {
        let interval = time - previous
        guard (0.014...0.12).contains(interval) else { return nil }
        var tiles = [Float](repeating: 0, count: 9)
        for index in pixels.indices {
            let magnitude = abs(Int(pixels[index]) - Int(previousPixels[index]))
            let tile = (index / columns) / (rows / 3) * 3 + (index % columns) / (columns / 3)
            tiles[tile] += Float(min(48, max(0, magnitude - 3)))
        }
        let scale = Float(1 / (255 * Double(columns * rows / 9))) * Float(0.04 / interval)
        return FusionMotionSample(time: time - interval / 2, tiles: tiles.map { $0 * scale })
    }
}
#endif
