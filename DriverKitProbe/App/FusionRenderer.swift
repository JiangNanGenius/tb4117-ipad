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

enum FusionCrop {
    static let width = 960
    static let height = 720
    private static let inset = 2.0

    static func intersection(_ transform: FusionTransform) -> CGRect? {
        let w = Double(transform.thermal.width), h = Double(transform.thermal.height)
        guard w > inset * 2, h > inset * 2 else { return nil }
        var polygon = [CGPoint(x: inset, y: inset), CGPoint(x: w - inset, y: inset),
                       CGPoint(x: w - inset, y: h - inset), CGPoint(x: inset, y: h - inset)].map(transform.project)
        polygon = clip(polygon) { $0.x - inset }
        polygon = clip(polygon) { Double(transform.rear.width) - inset - $0.x }
        polygon = clip(polygon) { $0.y - inset }
        polygon = clip(polygon) { Double(transform.rear.height) - inset - $0.y }
        guard polygon.count >= 3 else { return nil }
        let center = CGPoint(x: polygon.map(\.x).reduce(0, +) / Double(polygon.count),
                             y: polygon.map(\.y).reduce(0, +) / Double(polygon.count))
        var lower = 0.0
        var upper = Double(transform.rear.height) / 2
        for _ in 0..<20 {
            let midpoint = (lower + upper) / 2
            if contains(rect(center: center, halfHeight: midpoint), in: transform) {
                lower = midpoint
            } else {
                upper = midpoint
            }
        }
        guard lower >= 32 else { return nil }
        return rect(center: center, halfHeight: lower * 0.97)
    }

    static func contains(_ crop: CGRect, in transform: FusionTransform) -> Bool {
        guard crop.minX >= inset, crop.minY >= inset,
              crop.maxX <= Double(transform.rear.width) - inset,
              crop.maxY <= Double(transform.rear.height) - inset else { return false }
        let corners = [CGPoint(x: crop.minX, y: crop.minY), CGPoint(x: crop.maxX, y: crop.minY),
                       CGPoint(x: crop.maxX, y: crop.maxY), CGPoint(x: crop.minX, y: crop.maxY)]
        return corners.map(transform.unproject).allSatisfy {
            $0.x >= inset && $0.y >= inset &&
                $0.x <= Double(transform.thermal.width) - inset && $0.y <= Double(transform.thermal.height) - inset
        }
    }

    private static func rect(center: CGPoint, halfHeight: Double) -> CGRect {
        let halfWidth = halfHeight * 4 / 3
        return CGRect(x: center.x - halfWidth, y: center.y - halfHeight, width: 2 * halfWidth, height: 2 * halfHeight)
    }

    private static func clip(_ polygon: [CGPoint], by distance: (CGPoint) -> Double) -> [CGPoint] {
        guard var previous = polygon.last else { return [] }
        var result: [CGPoint] = []
        for point in polygon {
            let a = distance(previous), b = distance(point)
            if (a < 0) != (b < 0) {
                let weight = a / (a - b)
                result.append(CGPoint(x: previous.x + (point.x - previous.x) * weight,
                                      y: previous.y + (point.y - previous.y) * weight))
            }
            if b >= 0 { result.append(point) }
            previous = point
        }
        return result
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

#if canImport(CoreGraphics)
import CoreGraphics
import CoreImage
import ImageIO
import MetalKit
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
    private static let gpu = MetalFusion()
    private static let context = CIContext(options: [.cacheIntermediates: false])
    private static let detailFilter = CIColorKernel(source: """
        kernel vec4 detail(__sample visible, __sample blur, __sample heat, float gain) {
            vec3 weights = vec3(0.2126, 0.7152, 0.0722);
            float d = clamp(dot(visible.rgb - blur.rgb, weights), -0.13, 0.13) * gain * 0.45;
            vec3 rgb = heat.rgb;
            d = clamp(d, -min(rgb.r, min(rgb.g, rgb.b)), 1.0 - max(rgb.r, max(rgb.g, rgb.b)));
            return vec4(rgb + vec3(d), 1.0);
        }
        """)

    static func render(rear: FusionFrame, thermal: FusionFrame, calibration: FusionCalibration,
                       crop: CGRect, detail: Float, hotspot: ThermalHotspot? = nil) -> CGImage? {
        guard calibration.matches(rear: rear.size, thermal: thermal.size) else { return nil }
        let transform = FusionTransform(calibration)
        guard FusionCrop.contains(crop, in: transform) else { return nil }
        let heat = thermal.osd?.cleanImage ?? thermal.image
        guard let image = gpu?.render(rear: rear.image, thermal: heat, transform: transform, crop: crop, detail: detail) ??
            renderWithCoreImage(rear: rear.image, thermal: heat, transform: transform, crop: crop, detail: detail)
        else { return nil }

        guard let hotspot else { return image }
        let p = transform.project(hotspot.position(in: thermal.size))
        guard crop.contains(p), let marked = FusionBitmap.context(width: image.width, height: image.height) else { return image }
        marked.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let x = (p.x - crop.minX) * Double(image.width) / crop.width
        let y = (crop.maxY - p.y) * Double(image.height) / crop.height
        let marker = CGRect(x: x - 4, y: y - 4, width: 8, height: 8)
        marked.setStrokeColor(red: 0.13, green: 0.08, blue: 0.04, alpha: 1)
        marked.setLineWidth(3)
        marked.strokeEllipse(in: marker)
        marked.setStrokeColor(red: 1, green: 0.83, blue: 0.56, alpha: 1)
        marked.setLineWidth(1.2)
        marked.strokeEllipse(in: marker)
        return marked.makeImage() ?? image
    }

    static func thermalImage(_ frame: FusionFrame, orientation: ThermalOrientation, uprightOSD: Bool) -> CGImage? {
        guard orientation != .original else { return frame.image }
        let exif: CGImagePropertyOrientation = switch orientation {
        case .original: .up
        case .clockwise: .right
        case .upsideDown: .down
        case .counterclockwise: .left
        }
        let label = uprightOSD ? frame.osd?.label : nil
        let source = label == nil ? frame.image : (frame.osd?.cleanImage ?? frame.image)
        let rotated = CIImage(cgImage: source).oriented(exif)
        guard let image = context.createCGImage(rotated, from: rotated.extent) else { return nil }
        guard let label, let canvas = FusionBitmap.context(width: image.width, height: image.height) else { return image }
        canvas.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let scale = min(1, Double(image.width - 12) / Double(label.width))
        let labelWidth = Double(label.width) * scale
        let labelHeight = Double(label.height) * scale
        canvas.draw(label, in: CGRect(x: Double(image.width) - labelWidth - 6, y: Double(image.height) - labelHeight - 6,
                                      width: labelWidth, height: labelHeight))
        return canvas.makeImage() ?? image
    }

    static func jpeg(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let target = CGImageDestinationCreateWithData(data as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(target, image, [kCGImageDestinationLossyCompressionQuality: 0.94] as CFDictionary)
        return CGImageDestinationFinalize(target) ? data as Data : nil
    }

    private static func renderWithCoreImage(rear: CGImage, thermal: CGImage, transform: FusionTransform,
                                            crop: CGRect, detail: Float) -> CGImage? {
        func visiblePosition(_ x: Double, _ y: Double) -> CGPoint {
            let p = transform.project(CGPoint(x: x, y: Double(thermal.height) - y))
            return CGPoint(x: p.x, y: Double(rear.height) - p.y)
        }
        let start = visiblePosition(0, 0), right = visiblePosition(1, 0), up = visiblePosition(0, 1)
        let registration = CGAffineTransform(a: right.x - start.x, b: right.y - start.y,
                                             c: up.x - start.x, d: up.y - start.y, tx: start.x, ty: start.y)
        let bounds = CGRect(x: crop.minX, y: Double(rear.height) - crop.maxY, width: crop.width, height: crop.height)
        let scale = CGAffineTransform(scaleX: Double(FusionCrop.width) / crop.width, y: Double(FusionCrop.height) / crop.height)
        let placement = CGAffineTransform(translationX: -bounds.minX, y: -bounds.minY).concatenating(scale)
        let output = CGRect(x: 0, y: 0, width: FusionCrop.width, height: FusionCrop.height)
        let visible = CIImage(cgImage: rear).transformed(by: placement)
        let blur = visible.clampedToExtent().applyingGaussianBlur(sigma: 2.7).cropped(to: output)
        let heat = CIImage(cgImage: thermal).transformed(by: registration).transformed(by: placement)
        guard let fused = detailFilter?.apply(extent: output, arguments: [visible, blur, heat, NSNumber(value: detail)])
        else { return nil }
        return context.createCGImage(fused, from: output)
    }
}

private final class MetalFusion: @unchecked Sendable {
    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let pipeline: MTLComputePipelineState
    private let loader: MTKTextureLoader

    init?() {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue(),
              let function = device.makeDefaultLibrary()?.makeFunction(name: "renderThermalDetail"),
              let pipeline = try? device.makeComputePipelineState(function: function) else { return nil }
        self.device = device
        self.queue = queue
        self.pipeline = pipeline
        loader = MTKTextureLoader(device: device)
    }

    func render(rear: CGImage, thermal: CGImage, transform: FusionTransform, crop: CGRect, detail: Float) -> CGImage? {
        let width = FusionCrop.width, height = FusionCrop.height
        let stepX = crop.width / Double(width), stepY = crop.height / Double(height)
        let start = transform.unproject(crop.origin)
        let right = transform.unproject(CGPoint(x: crop.minX + stepX, y: crop.minY))
        let below = transform.unproject(CGPoint(x: crop.minX, y: crop.minY + stepY))
        let guide = transform.project(.zero)
        let guideRight = transform.project(CGPoint(x: 1, y: 0))
        let guideDown = transform.project(CGPoint(x: 0, y: 1))
        let geometry: [SIMD4<Float>] = [
            SIMD4(Float(crop.minX), Float(crop.minY), Float(stepX), Float(stepY)),
            SIMD4(Float(start.x), Float(start.y), Float(right.x - start.x), Float(right.y - start.y)),
            SIMD4(Float(below.x - start.x), Float(below.y - start.y), detail, 0),
            SIMD4(Float(guide.x), Float(guide.y), Float(guideRight.x - guide.x), Float(guideRight.y - guide.y)),
            SIMD4(Float(guideDown.x - guide.x), Float(guideDown.y - guide.y), 0, 0)
        ]
        let options: [MTKTextureLoader.Option: Any] = [.SRGB: false, .origin: MTKTextureLoader.Origin.topLeft]
        let destination = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: width,
                                                                   height: height, mipmapped: false)
        destination.storageMode = .shared
        destination.usage = .shaderWrite
        guard let visible = try? loader.newTexture(cgImage: rear, options: options),
              let heat = try? loader.newTexture(cgImage: thermal, options: options),
              let output = device.makeTexture(descriptor: destination),
              let job = queue.makeCommandBuffer(), let encoder = job.makeComputeCommandEncoder() else { return nil }
        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(visible, index: 0)
        encoder.setTexture(heat, index: 1)
        encoder.setTexture(output, index: 2)
        geometry.withUnsafeBytes { bytes in
            if let base = bytes.baseAddress { encoder.setBytes(base, length: bytes.count, index: 0) }
        }
        let tileWidth = pipeline.threadExecutionWidth
        let tileHeight = min(8, pipeline.maxTotalThreadsPerThreadgroup / tileWidth)
        encoder.dispatchThreads(MTLSize(width: width, height: height, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: tileWidth, height: tileHeight, depth: 1))
        encoder.endEncoding()
        job.commit()
        job.waitUntilCompleted()
        guard job.status == .completed else { return nil }
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        bytes.withUnsafeMutableBytes { storage in
            if let address = storage.baseAddress {
                output.getBytes(address, bytesPerRow: width * 4, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
            }
        }
        return FusionBitmap.image(bytes, width: width, height: height)
    }
}
#endif
