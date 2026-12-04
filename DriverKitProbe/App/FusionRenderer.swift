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

    static func sensorPixel(at normalized: CGPoint, crop: CGRect, transform: FusionTransform,
                            size: FusionImageSize) -> FusionPixel? {
        guard (0..<1).contains(normalized.x), (0..<1).contains(normalized.y), size.width > 0, size.height > 0 else { return nil }
        let visible = CGPoint(x: crop.minX + normalized.x * crop.width, y: crop.minY + normalized.y * crop.height)
        let thermal = transform.unproject(visible)
        let x = thermal.x / CGFloat(transform.thermal.width) * CGFloat(size.width)
        let y = thermal.y / CGFloat(transform.thermal.height) * CGFloat(size.height)
        guard (0..<CGFloat(size.width)).contains(x), (0..<CGFloat(size.height)).contains(y) else { return nil }
        return FusionPixel(x: Int(x), y: Int(y))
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

enum FusionTemperaturePalette {
    static let stops: [SIMD3<Float>] = [
        SIMD3(0.15, 0.32, 0.96), SIMD3(0.14, 0.82, 0.88), SIMD3(1, 0.82, 0.20), SIMD3(0.98, 0.20, 0.26)
    ]

    static func color(level: Float) -> SIMD3<Float> {
        let position = min(1, max(0, level)) * Float(stops.count - 1)
        let index = min(stops.count - 2, Int(position))
        return stops[index] + (stops[index + 1] - stops[index]) * (position - Float(index))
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
    static let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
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

struct FusionTemperatureMap: Sendable {
    let frame: CameraFrame
    let data: ThermalSnapshot
    let fit: FusionCalibration
    let crop: CGRect

    func sample(at normalized: CGPoint) -> ThermalPoint? {
        let size = FusionImageSize(width: data.width, height: data.height)
        guard let pixel = FusionCrop.sensorPixel(at: normalized, crop: crop, transform: FusionTransform(fit), size: size),
              let temperature = data.sample(x: pixel.x, y: pixel.y) else { return nil }
        return ThermalPoint(x: pixel.x, y: pixel.y, celsius: temperature)
    }
}

enum FusionRenderer {
    private static let gpu = MetalFusion()
    private static let context = CIContext(options: [.cacheIntermediates: false, .workingColorSpace: FusionBitmap.colorSpace,
                                                     .outputColorSpace: FusionBitmap.colorSpace])
    private static let colorFilter = CIColorKernel(source: """
        kernel vec4 thermalColor(__sample visible, __sample heat, float strength) {
            vec3 weights = vec3(0.2126, 0.7152, 0.0722);
            float light = dot(visible.rgb, weights);
            vec3 temperature = unpremultiply(heat).rgb;
            vec3 color = mix(visible.rgb - vec3(light), temperature - vec3(dot(temperature, weights)), strength * heat.a);
            float upper = max(0.00001, max(color.r, max(color.g, color.b)));
            float lower = max(0.00001, -min(color.r, min(color.g, color.b)));
            float limit = min(1.0, min(light / lower, (1.0 - light) / upper));
            return vec4(vec3(light) + color * limit, 1.0);
        }
        """)

    static func render(rear: FusionFrame, thermal: FusionFrame, calibration: FusionCalibration,
                       crop: CGRect, strength: Float, hotspot: ThermalHotspot? = nil) -> CGImage? {
        guard calibration.matches(rear: rear.size, thermal: thermal.size) else { return nil }
        let transform = FusionTransform(calibration)
        let heat = thermal.osd?.cleanImage ?? thermal.image
        guard let image = renderColor(rear.image, heat: heat, transform: transform, crop: crop, strength: strength) else { return nil }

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

    static func temperatureMap(rear: FusionFrame, data: ThermalSnapshot, fit: FusionCalibration,
                               crop: CGRect, strength: Float) -> FusionTemperatureMap? {
        guard rear.size == fit.rear, data.width * fit.thermal.height == data.height * fit.thermal.width else { return nil }
        var pixels = [UInt8](repeating: 0, count: data.temperatures.count * 4)
        let range = Double(data.maximum) - Double(data.minimum)
        for (index, temperature) in data.temperatures.enumerated() where temperature.isFinite {
            let level = range > 0.1 ? Float((Double(temperature) - Double(data.minimum)) / range) : 0.5
            let color = FusionTemperaturePalette.color(level: level) * 255
            let offset = index * 4
            pixels[offset] = UInt8(color.x.rounded())
            pixels[offset + 1] = UInt8(color.y.rounded())
            pixels[offset + 2] = UInt8(color.z.rounded())
            pixels[offset + 3] = 255
        }
        let transform = FusionTransform(fit)
        guard let layer = FusionBitmap.image(pixels, width: data.width, height: data.height),
              let image = renderColor(rear.image, heat: layer, transform: transform, crop: crop, strength: strength)
        else { return nil }
        let frame = CameraFrame(image: image, mode: .fused, time: rear.captureTime, arrival: rear.arrival, live: false)
        return FusionTemperatureMap(frame: frame, data: data, fit: fit, crop: crop)
    }

    private static func renderColor(_ rear: CGImage, heat: CGImage, transform: FusionTransform,
                                    crop: CGRect, strength: Float) -> CGImage? {
        guard FusionCrop.contains(crop, in: transform) else { return nil }
        let mix = min(1, max(0, strength))
        return gpu?.render(rear: rear, thermal: heat, transform: transform, crop: crop, strength: mix) ??
            renderWithCoreImage(rear: rear, thermal: heat, transform: transform, crop: crop, strength: mix)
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
                                            crop: CGRect, strength: Float) -> CGImage? {
        func visiblePosition(_ x: Double, _ y: Double) -> CGPoint {
            let p = transform.project(CGPoint(x: x * Double(transform.thermal.width) / Double(thermal.width),
                                               y: Double(transform.thermal.height) * (1 - y / Double(thermal.height))))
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
        let heat = CIImage(cgImage: thermal).transformed(by: registration).transformed(by: placement)
        guard let fused = colorFilter?.apply(extent: output, arguments: [visible, heat, NSNumber(value: strength)])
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
              let function = device.makeDefaultLibrary()?.makeFunction(name: "renderThermalColor"),
              let pipeline = try? device.makeComputePipelineState(function: function) else { return nil }
        self.device = device
        self.queue = queue
        self.pipeline = pipeline
        loader = MTKTextureLoader(device: device)
    }

    func render(rear: CGImage, thermal: CGImage, transform: FusionTransform, crop: CGRect, strength: Float) -> CGImage? {
        let width = FusionCrop.width, height = FusionCrop.height
        let stepX = crop.width / Double(width), stepY = crop.height / Double(height)
        let start = transform.unproject(crop.origin)
        let right = transform.unproject(CGPoint(x: crop.minX + stepX, y: crop.minY))
        let below = transform.unproject(CGPoint(x: crop.minX, y: crop.minY + stepY))
        let geometry: [SIMD4<Float>] = [
            SIMD4(Float(crop.minX), Float(crop.minY), Float(stepX), Float(stepY)),
            SIMD4(Float(start.x), Float(start.y), Float(right.x - start.x), Float(right.y - start.y)),
            SIMD4(Float(below.x - start.x), Float(below.y - start.y), strength, 0),
            SIMD4(Float(thermal.width) / Float(transform.thermal.width), Float(thermal.height) / Float(transform.thermal.height), 0, 0)
        ]
        let destination = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: width,
                                                                   height: height, mipmapped: false)
        destination.storageMode = .shared
        destination.usage = .shaderWrite
        guard let visible = colorTexture(rear), let heat = colorTexture(thermal),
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

    private func colorTexture(_ image: CGImage) -> MTLTexture? {
        let options: [MTKTextureLoader.Option: Any] = [.SRGB: false, .origin: MTKTextureLoader.Origin.topLeft]
        if image.colorSpace?.model == .rgb, let texture = try? loader.newTexture(cgImage: image, options: options),
           texture.pixelFormat == .rgba8Unorm || texture.pixelFormat == .bgra8Unorm {
            return texture
        }
        // A grayscale texture returns samples in R only. Expand it before computing luminance.
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: image.width,
                                                                  height: image.height, mipmapped: false)
        descriptor.storageMode = .shared
        descriptor.usage = .shaderRead
        guard let texture = device.makeTexture(descriptor: descriptor), let pixels = FusionBitmap.rgba(image) else { return nil }
        pixels.withUnsafeBytes { storage in
            guard let bytes = storage.baseAddress else { return }
            texture.replace(region: MTLRegionMake2D(0, 0, image.width, image.height), mipmapLevel: 0,
                            withBytes: bytes, bytesPerRow: image.width * 4)
        }
        return texture
    }
}
#endif
