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
}

#if canImport(CoreGraphics)
import CoreGraphics

struct ThermalOSD: Sendable {
    let bounds: ThermalOSDBounds
    let glyphs: CGImage

    static func extract(from frame: CGImage) -> Self? {
        let width = min(frame.width, 120)
        let height = min(frame.height, 20)
        let rect = CGRect(x: 0, y: 0, width: width, height: height)
        guard let strip = frame.cropping(to: rect) else { return nil }

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmap = CGBitmapInfo.byteOrder32Big.union(CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue))
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = rgba.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height,
                                          bitsPerComponent: 8, bytesPerRow: width * 4,
                                          space: colorSpace, bitmapInfo: bitmap.rawValue) else { return false }
            context.draw(strip, in: rect)
            return true
        }
        guard drawn, let region = ThermalOSDBounds.locate(in: rgba, width: width, height: height) else { return nil }

        var glyphs = Data(capacity: region.width * region.height * 4)
        for y in region.y..<(region.y + region.height) {
            for x in region.x..<(region.x + region.width) {
                let excess = ThermalOSDBounds.green(in: rgba, at: (y * width + x) * 4)
                let alpha = UInt8(clamping: (excess - 20) * 4)
                glyphs.append(contentsOf: [alpha, alpha, alpha, alpha])
            }
        }
        guard let data = CGDataProvider(data: glyphs as CFData),
              let image = CGImage(width: region.width, height: region.height, bitsPerComponent: 8,
                                  bitsPerPixel: 32, bytesPerRow: region.width * 4, space: colorSpace,
                                  bitmapInfo: bitmap, provider: data, decode: nil,
                                  shouldInterpolate: false, intent: .defaultIntent) else { return nil }
        return Self(bounds: region, glyphs: image)
    }
}
#endif
