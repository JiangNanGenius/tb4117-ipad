import Foundation

struct FusionTransform {
    let rear: FusionImageSize
    let thermal: FusionImageSize
    let magnification: CGFloat
    let radians: CGFloat
    let mirror: CGFloat
    let center: CGPoint
    private let cosine: CGFloat
    private let sine: CGFloat

    init(_ calibration: FusionCalibration) {
        rear = calibration.rear
        thermal = calibration.thermal
        magnification = calibration.scale * Double(rear.width) / Double(thermal.width)
        radians = calibration.rotation * .pi / 180
        mirror = calibration.mirror ? -1 : 1
        center = CGPoint(x: Double(rear.width) * (0.5 + calibration.x),
                         y: Double(rear.height) * 0.5 + Double(rear.width) * calibration.y)
        cosine = cos(radians)
        sine = sin(radians)
    }

    func project(_ thermalPoint: CGPoint) -> CGPoint {
        let x = (thermalPoint.x - CGFloat(thermal.width) / 2) * mirror
        let y = thermalPoint.y - CGFloat(thermal.height) / 2
        return CGPoint(x: center.x + magnification * (x * cosine - y * sine),
                       y: center.y + magnification * (x * sine + y * cosine))
    }

    func unproject(_ rearPoint: CGPoint) -> CGPoint {
        let x = (rearPoint.x - center.x) / magnification
        let y = (rearPoint.y - center.y) / magnification
        return CGPoint(x: CGFloat(thermal.width) / 2 + (x * cosine + y * sine) * mirror,
                       y: CGFloat(thermal.height) / 2 - x * sine + y * cosine)
    }
}

struct ThermalHotspot: Equatable, Sendable {
    let x: UInt32
    let y: UInt32
    let celsius: Double

    static let width = 480
    static let height = 640

    func position(in size: FusionImageSize) -> CGPoint {
        CGPoint(x: (Double(x) + 0.5) * Double(size.width) / Double(Self.width),
                y: (Double(y) + 0.5) * Double(size.height) / Double(Self.height))
    }
}

enum GuidedThermalUpsampling {
    // Keep some spatial interpolation even at a strong visible edge.
    private static let similarity: [Float] = (0...255).map { value in
        let difference = Float(value) / 22
        return 0.22 + 0.78 * exp(-0.5 * difference * difference)
    }

    static func composite(rear: [UInt8], thermal: [UInt8], transform: FusionTransform, opacity: Float) -> [UInt8] {
        let rw = transform.rear.width, rh = transform.rear.height
        let tw = transform.thermal.width, th = transform.thermal.height
        var result = rear
        var luminance = [Int]()
        luminance.reserveCapacity(rw * rh)
        for pixel in stride(from: 0, to: rear.count, by: 4) {
            let red = 77 * Int(rear[pixel])
            let green = 150 * Int(rear[pixel + 1])
            let blue = 29 * Int(rear[pixel + 2])
            luminance.append((red + green + blue) >> 8)
        }
        var guide = [Int](repeating: 0, count: tw * th)
        for y in 0..<th {
            for x in 0..<tw {
                let p = transform.project(CGPoint(x: Double(x) + 0.5, y: Double(y) + 0.5))
                let ix = min(rw - 1, max(0, Int(p.x)))
                let iy = min(rh - 1, max(0, Int(p.y)))
                guide[y * tw + x] = luminance[iy * rw + ix]
            }
        }

        let origin = transform.unproject(CGPoint(x: 0.5, y: 0.5))
        let right = transform.unproject(CGPoint(x: 1.5, y: 0.5)) - origin
        let down = transform.unproject(CGPoint(x: 0.5, y: 1.5)) - origin
        for y in 0..<rh {
            var px = origin.x + CGFloat(y) * down.x, py = origin.y + CGFloat(y) * down.y
            for x in 0..<rw {
                defer { px += right.x; py += right.y }
                guard px >= 0, py >= 0, px < CGFloat(tw), py < CGFloat(th) else { continue }
                let sx = min(CGFloat(tw - 1), max(0, px - 0.5))
                let sy = min(CGFloat(th - 1), max(0, py - 0.5))
                let x0 = Int(sx), y0 = Int(sy)
                let x1 = min(x0 + 1, tw - 1), y1 = min(y0 + 1, th - 1)
                let fx = Float(sx - CGFloat(x0)), fy = Float(sy - CGFloat(y0))
                let a = y0 * tw + x0, b = y0 * tw + x1, c = y1 * tw + x0, d = y1 * tw + x1
                let luma = luminance[y * rw + x]
                let wa = (1 - fx) * (1 - fy) * similarity[abs(luma - guide[a])]
                let wb = fx * (1 - fy) * similarity[abs(luma - guide[b])]
                let wc = (1 - fx) * fy * similarity[abs(luma - guide[c])]
                let wd = fx * fy * similarity[abs(luma - guide[d])]
                let amount = opacity / (wa + wb + wc + wd)
                let alpha = (Float(thermal[a * 4 + 3]) * wa + Float(thermal[b * 4 + 3]) * wb +
                             Float(thermal[c * 4 + 3]) * wc + Float(thermal[d * 4 + 3]) * wd) * amount / 255
                let target = (y * rw + x) * 4
                for channel in 0..<3 {
                    let sampleA = Float(thermal[a * 4 + channel]) * wa
                    let sampleB = Float(thermal[b * 4 + channel]) * wb
                    let sampleC = Float(thermal[c * 4 + channel]) * wc
                    let sampleD = Float(thermal[d * 4 + channel]) * wd
                    let heat = (sampleA + sampleB + sampleC + sampleD) * amount
                    let offset = target + channel
                    let visible = Float(rear[offset]) * (1 - alpha)
                    let channelValue = (visible + heat).rounded()
                    result[offset] = UInt8(clamping: Int(channelValue))
                }
            }
        }
        return result
    }
}

private extension CGPoint {
    static func - (lhs: Self, rhs: Self) -> Self { CGPoint(x: lhs.x - rhs.x, y: lhs.y - rhs.y) }
}

#if canImport(CoreGraphics)
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

enum FusionBitmap {
    static let colorSpace = CGColorSpaceCreateDeviceRGB()
    static let bitmap = CGBitmapInfo.byteOrder32Big.union(CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue))

    static func context(data: UnsafeMutableRawPointer? = nil, width: Int, height: Int) -> CGContext? {
        CGContext(data: data, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                  space: colorSpace, bitmapInfo: bitmap.rawValue)
    }

    static func rgba(_ image: CGImage) -> [UInt8]? {
        let width = image.width, height = image.height
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = rgba.withUnsafeMutableBytes { pixels -> Bool in
            guard let target = context(data: pixels.baseAddress, width: width, height: height) else { return false }
            target.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return drawn ? rgba : nil
    }

    static func image(_ bytes: [UInt8], width: Int, height: Int) -> CGImage? {
        guard let provider = CGDataProvider(data: Data(bytes) as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: width * 4, space: colorSpace, bitmapInfo: bitmap, provider: provider,
                       decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}

enum FusionRenderer {
    static func render(rear: FusionFrame, thermal: FusionFrame, calibration: FusionCalibration,
                       opacity: Double, enhanced: Bool, hotspot: ThermalHotspot? = nil) -> CGImage? {
        guard calibration.rear == rear.size, calibration.thermal == thermal.size else { return nil }
        let transform = FusionTransform(calibration)
        let width = rear.size.width, height = rear.size.height
        let rect = CGRect(x: 0, y: 0, width: width, height: height)
        let heat = thermal.osd?.cleanImage ?? thermal.image
        let enhancedImage: CGImage?
        if enhanced, let rearPixels = FusionBitmap.rgba(rear.image), let thermalPixels = FusionBitmap.rgba(heat) {
            let pixels = GuidedThermalUpsampling.composite(rear: rearPixels, thermal: thermalPixels,
                                                          transform: transform, opacity: Float(opacity))
            enhancedImage = FusionBitmap.image(pixels, width: width, height: height)
        } else {
            enhancedImage = nil
        }

        if let enhancedImage, hotspot == nil { return enhancedImage }
        guard let output = FusionBitmap.context(width: width, height: height) else { return nil }
        output.draw(enhancedImage ?? rear.image, in: rect)
        if enhancedImage == nil {
            let size = CGSize(width: CGFloat(thermal.size.width) * transform.magnification,
                              height: CGFloat(thermal.size.height) * transform.magnification)
            output.saveGState()
            output.translateBy(x: transform.center.x, y: CGFloat(height) - transform.center.y)
            output.rotate(by: -transform.radians)
            output.scaleBy(x: transform.mirror, y: 1)
            output.setAlpha(CGFloat(opacity))
            output.interpolationQuality = .high
            output.draw(heat, in: CGRect(x: -size.width / 2, y: -size.height / 2, width: size.width, height: size.height))
            output.restoreGState()
        }
        if let hotspot {
            let point = transform.project(hotspot.position(in: thermal.size))
            let circle = CGRect(x: point.x - 4, y: CGFloat(height) - point.y - 4, width: 8, height: 8)
            output.setStrokeColor(red: 0.13, green: 0.08, blue: 0.04, alpha: 1)
            output.setLineWidth(3)
            output.strokeEllipse(in: circle)
            output.setStrokeColor(red: 1, green: 0.83, blue: 0.56, alpha: 1)
            output.setLineWidth(1.2)
            output.strokeEllipse(in: circle)
        }
        return output.makeImage()
    }

    static func jpeg(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let target = CGImageDestinationCreateWithData(data as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(target, image, [kCGImageDestinationLossyCompressionQuality: 0.94] as CFDictionary)
        return CGImageDestinationFinalize(target) ? data as Data : nil
    }
}
#endif
