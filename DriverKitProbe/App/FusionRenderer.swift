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

    static func zoomed(_ crop: CGRect, by factor: Double) -> CGRect {
        let divisor = factor.isFinite ? min(3, max(1, factor)) : 1
        let halfWidth = crop.width / (2 * divisor), halfHeight = crop.height / (2 * divisor)
        return CGRect(x: crop.midX - halfWidth, y: crop.midY - halfHeight, width: halfWidth * 2, height: halfHeight * 2)
    }

    static func fitted(to fit: FusionCalibration, retaining previous: CGRect?) -> CGRect? {
        let transform = FusionTransform(fit)
        if let previous, contains(previous, in: transform) { return previous }
        return intersection(transform)
    }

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

extension FusionCalibration {
    func aligning(rearPixel: FusionPixel, thermalPixel: FusionPixel) -> FusionCalibration? {
        let target = CGPoint(x: Double(rearPixel.x) + 0.5, y: Double(rearPixel.y) + 0.5)
        let point = CGPoint(x: Double(thermalPixel.x) + 0.5, y: Double(thermalPixel.y) + 0.5)
        guard (0..<Double(rear.width)).contains(target.x), (0..<Double(rear.height)).contains(target.y),
              (0..<Double(thermal.width)).contains(point.x), (0..<Double(thermal.height)).contains(point.y) else { return nil }
        let projected = FusionTransform(self).project(point)
        let x = self.x + (target.x - projected.x) / Double(rear.width)
        let y = self.y + (target.y - projected.y) / Double(rear.width)
        guard (-2...2).contains(x), (-2...2).contains(y) else { return nil }
        let fit = FusionCalibration(rear: rear, thermal: thermal, scale: scale, rotation: rotation, x: x, y: y, mirror: mirror)
        return FusionCrop.intersection(FusionTransform(fit)) == nil ? nil : fit
    }
}

enum FusionColorStyle: Int, CaseIterable, Sendable {
    case module, amber, coolWarm

    var title: String {
        switch self {
        case .module: "模组原色"
        case .amber: "暖色"
        case .coolWarm: "冷暖"
        }
    }

    var temperatureStops: [SIMD3<Float>] {
        switch self {
        case .amber:
            [SIMD3(0.28, 0.27, 0.26), SIMD3(0.58, 0.39, 0.31), SIMD3(0.92, 0.47, 0.19), SIMD3(1, 0.78, 0.33)]
        case .module, .coolWarm:
            [SIMD3(0.20, 0.43, 0.61), SIMD3(0.39, 0.61, 0.64), SIMD3(0.94, 0.63, 0.32), SIMD3(0.98, 0.37, 0.20)]
        }
    }

    static func color(level: Float, stops: [SIMD3<Float>]) -> SIMD3<Float> {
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
import CoreText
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
    let stops: [SIMD3<Float>]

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
    private static let ghostFilter = CIColorKernel(source: """
        kernel vec4 edgeGate(__sample a, __sample ax, __sample ay, __sample b, __sample bx, __sample by) {
            vec3 weights = vec3(0.2126, 0.7152, 0.0722);
            vec2 u = vec2(dot(ax.rgb - a.rgb, weights), dot(ay.rgb - a.rgb, weights));
            vec2 v = vec2(dot(bx.rgb - b.rgb, weights), dot(by.rgb - b.rgb, weights));
            float support = smoothstep(0.045, 0.14, min(length(u), length(v)));
            float parallel = abs(dot(u, v)) / max(0.00001, length(u) * length(v));
            return b * (1.0 - 0.48 * support * (1.0 - smoothstep(0.35, 0.8, parallel)));
        }
        """)
    private static let colorFilter = CIColorKernel(source: """
        kernel vec4 thermalColor(__sample visible, __sample heat, float strength, float style, float polarity) {
            vec3 weights = vec3(0.2126, 0.7152, 0.0722);
            float light = dot(visible.rgb, weights);
            vec3 temperature = unpremultiply(heat).rgb;
            float opacity = strength * heat.a;
            if (style > 0.5) {
                float luma = dot(temperature, weights);
                float level = polarity > 0.5 ? luma : (polarity < -0.5 ? 1.0 - luma : clamp(luma + 0.30 * (temperature.r - temperature.b), 0.0, 1.0));
                if (style < 1.5) {
                    opacity *= smoothstep(0.32, 0.78, level);
                    temperature = mix(vec3(0.91, 0.40, 0.13), vec3(1.0, 0.71, 0.25), smoothstep(0.52, 1.0, level));
                } else {
                    opacity *= 0.68;
                    temperature = mix(vec3(0.25, 0.52, 0.68), vec3(0.99, 0.48, 0.17), smoothstep(0.15, 0.89, level));
                }
            }
            vec3 color = mix(visible.rgb - vec3(light), temperature - vec3(dot(temperature, weights)), opacity);
            float upper = max(0.00001, max(color.r, max(color.g, color.b)));
            float lower = max(0.00001, -min(color.r, min(color.g, color.b)));
            float limit = min(1.0, min(light / lower, (1.0 - light) / upper));
            return vec4(vec3(light) + color * limit, 1.0);
        }
        """)

    static func render(rear: FusionFrame, thermal: FusionFrame, calibration: FusionCalibration,
                       crop: CGRect, strength: Float, hotspot: ThermalHotspot? = nil,
                       style: FusionColorStyle = .module, grayPolarity: Float = 0, suppressGhosts: Bool = false) -> CGImage? {
        guard calibration.matches(rear: rear.size, thermal: thermal.size) else { return nil }
        let transform = FusionTransform(calibration)
        let heat = thermal.osd?.cleanImage ?? thermal.image
        guard let image = renderColor(rear.image, heat: heat, transform: transform, crop: crop,
                                      strength: strength, style: style, grayPolarity: grayPolarity,
                                      suppressGhosts: suppressGhosts) else { return nil }

        guard let hotspot else { return image }
        let p = transform.project(hotspot.position(in: thermal.size))
        guard crop.contains(p) else { return image }
        return marking(image, at: CGPoint(x: (p.x - crop.minX) * Double(image.width) / crop.width,
                                           y: (p.y - crop.minY) * Double(image.height) / crop.height))
    }

    private static func marking(_ image: CGImage, at pixel: CGPoint) -> CGImage {
        guard let marked = FusionBitmap.context(width: image.width, height: image.height) else { return image }
        marked.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let marker = CGRect(x: pixel.x - 4, y: Double(image.height) - pixel.y - 4, width: 8, height: 8)
        marked.setStrokeColor(red: 0.13, green: 0.08, blue: 0.04, alpha: 1)
        marked.setLineWidth(3)
        marked.strokeEllipse(in: marker)
        marked.setStrokeColor(red: 1, green: 0.83, blue: 0.56, alpha: 1)
        marked.setLineWidth(1.2)
        marked.strokeEllipse(in: marker)
        return marked.makeImage() ?? image
    }

    static func temperatureMap(rear: FusionFrame, data: ThermalSnapshot, fit: FusionCalibration,
                               crop: CGRect, strength: Float, style: FusionColorStyle = .coolWarm) -> FusionTemperatureMap? {
        guard rear.size == fit.rear, data.width * fit.thermal.height == data.height * fit.thermal.width else { return nil }
        var pixels = [UInt8](repeating: 0, count: data.temperatures.count * 4)
        let range = Double(data.maximum) - Double(data.minimum)
        let stops = style.temperatureStops
        for (index, temperature) in data.temperatures.enumerated() where temperature.isFinite {
            let level = range > 0.1 ? Float((Double(temperature) - Double(data.minimum)) / range) : 0.5
            let color = FusionColorStyle.color(level: level, stops: stops) * 255
            let offset = index * 4
            pixels[offset] = UInt8(color.x.rounded())
            pixels[offset + 1] = UInt8(color.y.rounded())
            pixels[offset + 2] = UInt8(color.z.rounded())
            pixels[offset + 3] = 255
        }
        let transform = FusionTransform(fit)
        guard let layer = FusionBitmap.image(pixels, width: data.width, height: data.height),
              let image = renderColor(rear.image, heat: layer, transform: transform, crop: crop,
                                      strength: strength, style: .module, grayPolarity: 0)
        else { return nil }
        let frame = CameraFrame(image: image, mode: .fused, time: rear.captureTime, arrival: rear.arrival, live: false)
        return FusionTemperatureMap(frame: frame, data: data, fit: fit, crop: crop, stops: stops)
    }

    private static func renderColor(_ rear: CGImage, heat: CGImage, transform: FusionTransform,
                                    crop: CGRect, strength: Float, style: FusionColorStyle, grayPolarity: Float,
                                    suppressGhosts: Bool = false) -> CGImage? {
        guard FusionCrop.contains(crop, in: transform) else { return nil }
        let mix = min(1, max(0, strength))
        return gpu?.render(rear: rear, thermal: heat, transform: transform, crop: crop,
                           strength: mix, style: style, grayPolarity: grayPolarity, suppressGhosts: suppressGhosts) ??
            renderWithCoreImage(rear: rear, thermal: heat, transform: transform, crop: crop,
                                strength: mix, style: style, grayPolarity: grayPolarity, suppressGhosts: suppressGhosts)
    }

    static func adjusted(_ image: CGImage, brightness: Double, contrast: Double, zoom: Double) -> CGImage {
        guard brightness != 0 || contrast != 1 || zoom > 1 else { return image }
        let original = CIImage(cgImage: image)
        let crop = FusionCrop.zoomed(original.extent, by: zoom)
        let move = CGAffineTransform(translationX: -crop.minX, y: -crop.minY)
        let scale = CGAffineTransform(scaleX: original.extent.width / crop.width, y: original.extent.height / crop.height)
        let result = original.clampedToExtent().transformed(by: move.concatenating(scale))
            .applyingFilter("CIColorControls", parameters: [kCIInputBrightnessKey: brightness, kCIInputContrastKey: contrast])
        return context.createCGImage(result, from: original.extent) ?? image
    }

    static func annotated(_ image: CGImage, with labels: [String]) -> CGImage {
        guard !labels.isEmpty, let canvas = FusionBitmap.context(width: image.width, height: image.height) else { return image }
        let width = CGFloat(image.width), height = CGFloat(image.height)
        let fontSize = max(10, min(20, width / 44))
        let padding = max(4, fontSize * 0.56)
        let font = CTFontCreateWithName("Menlo" as CFString, fontSize, nil)
        let foreground = CGColor(gray: 1, alpha: 1)
        canvas.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        canvas.textMatrix = .identity
        for (index, label) in labels.enumerated() {
            let text = NSAttributedString(string: label, attributes: [
                .init(kCTFontAttributeName as String): font,
                .init(kCTForegroundColorAttributeName as String): foreground
            ])
            let line = CTLineCreateWithAttributedString(text as CFAttributedString)
            let textWidth = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
            let y = height - padding - (fontSize + 2 * padding) * CGFloat(index + 1)
            let rect = CGRect(x: max(0, width - 3 * padding - textWidth), y: y, width: textWidth + 2 * padding,
                              height: fontSize + padding * 1.55)
            canvas.setFillColor(CGColor(gray: 0, alpha: 0.72))
            canvas.addPath(CGPath(roundedRect: rect, cornerWidth: padding, cornerHeight: padding, transform: nil))
            canvas.fillPath()
            canvas.textPosition = CGPoint(x: rect.minX + padding, y: rect.minY + padding * 0.64)
            CTLineDraw(line, canvas)
        }
        return canvas.makeImage() ?? image
    }

    static func thermalImage(_ frame: FusionFrame, orientation: ThermalOrientation, uprightOSD: Bool,
                             hotspot: ThermalHotspot? = nil, showModuleAnnotations: Bool = true) -> CGImage? {
        guard let image = orientedThermal(frame, orientation: orientation, uprightOSD: uprightOSD,
                                          showModuleAnnotations: showModuleAnnotations) else { return nil }
        guard let hotspot else { return image }
        let point = hotspot.position(in: frame.size)
        let pixel = orientation.displayPixel(FusionPixel(x: Int(point.x), y: Int(point.y)), in: frame.size)
        return marking(image, at: CGPoint(x: Double(pixel.x) + 0.5, y: Double(pixel.y) + 0.5))
    }

    private static func orientedThermal(_ frame: FusionFrame, orientation: ThermalOrientation, uprightOSD: Bool,
                                        showModuleAnnotations: Bool) -> CGImage? {
        let clean = frame.osd?.cleanImage ?? frame.image
        guard orientation != .original else { return showModuleAnnotations ? frame.image : clean }
        let exif: CGImagePropertyOrientation = switch orientation {
        case .original: .up
        case .clockwise: .right
        case .upsideDown: .down
        case .counterclockwise: .left
        }
        let label = showModuleAnnotations && uprightOSD ? frame.osd?.label : nil
        let source = showModuleAnnotations && label == nil ? frame.image : clean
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
                                            crop: CGRect, strength: Float, style: FusionColorStyle, grayPolarity: Float,
                                            suppressGhosts: Bool) -> CGImage? {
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
        let originalHeat = CIImage(cgImage: thermal).transformed(by: registration).transformed(by: placement)
        var heat = originalHeat
        if suppressGhosts {
            let x = CGAffineTransform(translationX: -3, y: 0), y = CGAffineTransform(translationX: 0, y: 3)
            heat = ghostFilter?.apply(extent: output, arguments: [visible, visible.transformed(by: x), visible.transformed(by: y),
                originalHeat, originalHeat.transformed(by: x), originalHeat.transformed(by: y)]) ?? originalHeat
        }
        guard let fused = colorFilter?.apply(extent: output, arguments: [visible, heat, NSNumber(value: strength),
                                                                        NSNumber(value: style.rawValue), NSNumber(value: grayPolarity)])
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

    func render(rear: CGImage, thermal: CGImage, transform: FusionTransform, crop: CGRect,
                strength: Float, style: FusionColorStyle, grayPolarity: Float, suppressGhosts: Bool) -> CGImage? {
        let width = FusionCrop.width, height = FusionCrop.height
        let stepX = crop.width / Double(width), stepY = crop.height / Double(height)
        let start = transform.unproject(crop.origin)
        let right = transform.unproject(CGPoint(x: crop.minX + stepX, y: crop.minY))
        let below = transform.unproject(CGPoint(x: crop.minX, y: crop.minY + stepY))
        let geometry: [SIMD4<Float>] = [
            SIMD4(Float(crop.minX), Float(crop.minY), Float(stepX), Float(stepY)),
            SIMD4(Float(start.x), Float(start.y), Float(right.x - start.x), Float(right.y - start.y)),
            SIMD4(Float(below.x - start.x), Float(below.y - start.y), strength, suppressGhosts ? 1 : 0),
            SIMD4(Float(thermal.width) / Float(transform.thermal.width), Float(thermal.height) / Float(transform.thermal.height),
                  Float(style.rawValue), grayPolarity)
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
