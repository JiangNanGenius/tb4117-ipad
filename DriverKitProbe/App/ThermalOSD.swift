import Foundation

struct ThermalOSDBounds: Equatable, Sendable {
    let x: Int
    let y: Int
    let width: Int
    let height: Int

    static func locate(in rgba: [UInt8], width: Int, height: Int) -> Self? {
        var columns = [Bool](repeating: false, count: width)
        for y in 0..<height {
            for x in 0..<width where green(in: rgba, at: (y * width + x) * 4) >= 28 {
                columns[x] = true
            }
        }

        // Match the module's short green text near the upper-left edge.
        guard let first = columns.firstIndex(of: true), first <= 18 else { return nil }
        var last = first
        var strokes = 1
        for x in (first + 1)..<width where columns[x] {
            if x - last > 14 { break }
            if x - last > 1 { strokes += 1 }
            last = x
        }
        guard strokes >= 3, (18...112).contains(last - first + 1), last < width - 1 else { return nil }

        var top = height
        var bottom = 0
        var count = 0
        for y in 0..<height {
            for x in first...last where green(in: rgba, at: (y * width + x) * 4) >= 28 {
                top = min(top, y)
                bottom = y
                count += 1
            }
        }
        let rows = bottom - top + 1
        guard top <= 5, (5...15).contains(rows), bottom < height - 1,
              count >= 25, count * 2 < rows * (last - first + 1) else { return nil }

        let left = max(0, first - 2)
        let upper = max(0, top - 2)
        return Self(x: left, y: upper, width: min(width, last + 3) - left,
                    height: min(height, bottom + 3) - upper)
    }

    static func green(in rgba: [UInt8], at offset: Int) -> Int {
        let red = Int(rgba[offset])
        let green = Int(rgba[offset + 1])
        let blue = Int(rgba[offset + 2])
        guard green >= 90, green * 10 >= red * 13 else { return 0 }
        return green - max(red, blue)
    }

    static func crosshair(in rgba: [UInt8], width: Int, height: Int) -> Self? {
        guard width >= 9, height >= 9 else { return nil }
        func highlighted(_ x: Int, _ y: Int) -> Bool {
            green(in: rgba, at: (y * width + x) * 4) >= 28
        }
        var columns = [Int](repeating: 0, count: width)
        var rows = [Int](repeating: 0, count: height)
        for y in 0..<height {
            for x in 0..<width where highlighted(x, y) {
                columns[x] += 1
                rows[y] += 1
            }
        }
        guard let x = columns.indices.max(by: { columns[$0] < columns[$1] }),
              let y = rows.indices.max(by: { rows[$0] < rows[$1] }),
              (7...24).contains(columns[x]), (7...24).contains(rows[y]), highlighted(x, y) else { return nil }

        func arm(_ dx: Int, _ dy: Int) -> Int {
            for i in 1...23 {
                let xx = x + i * dx
                let yy = y + i * dy
                guard (0..<width).contains(xx), (0..<height).contains(yy), highlighted(xx, yy) else { return i - 1 }
            }
            return 23
        }
        let left = arm(-1, 0), right = arm(1, 0), top = arm(0, -1), bottom = arm(0, 1)
        guard min(left, right, top, bottom) >= 3, max(left, right, top, bottom) <= 13,
              !highlighted(x - left, y - top), !highlighted(x + right, y - top),
              !highlighted(x - left, y + bottom), !highlighted(x + right, y + bottom) else { return nil }
        let x0 = max(0, x - left - 3), y0 = max(0, y - top - 3)
        return Self(x: x0, y: y0, width: min(width, x + right + 4) - x0,
                    height: min(height, y + bottom + 4) - y0)
    }
}

enum ThermalAnnotationFill {
    private struct Neighbor {
        let pixel: Int
        let weight: Double
    }

    static func fill(_ mask: [UInt8], in rgba: [UInt8], width: Int, height: Int) -> [UInt8] {
        func neighbor(x: Int, y: Int, dx: Int, dy: Int) -> Neighbor? {
            for distance in 1...24 {
                let xx = x + dx * distance, yy = y + dy * distance
                guard (0..<width).contains(xx), (0..<height).contains(yy) else { return nil }
                let index = yy * width + xx
                if mask[index] != 0 { return Neighbor(pixel: index * 4, weight: 1 / Double(distance * distance)) }
            }
            return nil
        }

        func contrast(_ first: Neighbor?, _ second: Neighbor?) -> Int? {
            guard let first, let second else { return nil }
            var difference = 0
            for channel in 0..<3 {
                difference += abs(Int(rgba[first.pixel + channel]) - Int(rgba[second.pixel + channel]))
            }
            return difference
        }

        var result = rgba
        for index in mask.indices where mask[index] == 0 {
            let x = index % width, y = index / width
            let left = neighbor(x: x, y: y, dx: -1, dy: 0)
            let right = neighbor(x: x, y: y, dx: 1, dy: 0)
            let above = neighbor(x: x, y: y, dx: 0, dy: -1)
            let below = neighbor(x: x, y: y, dx: 0, dy: 1)
            var samples = [left, right, above, below]
            if let horizontal = contrast(left, right), let vertical = contrast(above, below) {
                if horizontal + 24 < vertical { samples = [left, right] }
                if vertical + 24 < horizontal { samples = [above, below] }
            }
            let neighbors = samples.compactMap { $0 }
            let total = neighbors.reduce(0.0) { $0 + $1.weight }
            guard total > 0 else { continue }
            for channel in 0..<4 {
                let value = neighbors.reduce(0.0) { $0 + $1.weight * Double(rgba[$1.pixel + channel]) }
                result[index * 4 + channel] = UInt8(clamping: Int((value / total).rounded()))
            }
        }
        return result
    }
}

#if canImport(CoreGraphics)
import CoreGraphics

struct ThermalOSD: Sendable {
    let label: CGImage?
    let cleanImage: CGImage?

    static func extract(from frame: CGImage) -> Self? {
        let strip = Patch(frame: frame, rect: CGRect(x: 0, y: 0, width: min(frame.width, 120),
                                                     height: min(frame.height, 20)))
        let center = Patch(frame: frame, rect: CGRect(x: frame.width * 40 / 100, y: frame.height * 34 / 100,
                                                      width: frame.width * 27 / 100, height: frame.height * 24 / 100))
        // Keep the original full strip for the optional upright reader.
        let text = strip.flatMap { ThermalOSDBounds.locate(in: $0.rgba, width: $0.width, height: $0.height) }
        let cross = center.flatMap { ThermalOSDBounds.crosshair(in: $0.rgba, width: $0.width, height: $0.height) }
        guard text != nil || cross != nil else { return nil }

        // Reconstruct the display pixels covered by the annotations from nearby
        // thermal pixels, so the visible camera does not show through as a dark outline.
        let width = frame.width, height = frame.height
        var mask = [UInt8](repeating: 255, count: width * height)
        if let strip, let text { strip.mark(&mask, bounds: text, stride: width, rows: height) }
        if let center, let cross { center.mark(&mask, bounds: cross, stride: width, rows: height) }
        let clean = FusionBitmap.rgba(frame).flatMap { pixels in
            let filled = ThermalAnnotationFill.fill(mask, in: pixels, width: width, height: height)
            return FusionBitmap.image(filled, width: width, height: height)
        }
        return Self(label: text == nil ? nil : strip?.image, cleanImage: clean)
    }

    private struct Patch {
        let image: CGImage
        let rgba: [UInt8]
        let x: Int
        let y: Int
        var width: Int { image.width }
        var height: Int { image.height }

        init?(frame: CGImage, rect: CGRect) {
            guard rect.width > 0, rect.height > 0, let image = frame.cropping(to: rect),
                  let rgba = FusionBitmap.rgba(image) else { return nil }
            self.image = image
            self.rgba = rgba
            x = Int(rect.minX)
            y = Int(rect.minY)
        }

        func mark(_ mask: inout [UInt8], bounds: ThermalOSDBounds, stride: Int, rows: Int) {
            mask.withUnsafeMutableBufferPointer { pixels in
                for row in bounds.y..<(bounds.y + bounds.height) {
                    for column in bounds.x..<(bounds.x + bounds.width) {
                        let offset = (row * width + column) * 4
                        guard ThermalOSDBounds.green(in: rgba, at: offset) >= 20 else { continue }
                        let mx = x + column, my = y + row
                        for yy in max(0, my - 1)...min(rows - 1, my + 1) {
                            for xx in max(0, mx - 1)...min(stride - 1, mx + 1) {
                                pixels[yy * stride + xx] = 0
                            }
                        }
                    }
                }
            }
        }
    }
}
#endif
