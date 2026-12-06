import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

struct FusionTransform {
    let rear: FusionImageSize
    let thermal: FusionImageSize
    let magnification: CGFloat
    let radians: CGFloat
    let mirror: CGFloat
    let center: CGPoint
    let optics: FusionOptics?
    private let cosine: CGFloat
    private let sine: CGFloat

    init(_ calibration: FusionCalibration) {
        rear = calibration.rear
        thermal = calibration.thermal
        magnification = calibration.scale * Double(rear.width) / Double(thermal.width)
        radians = calibration.rotation * .pi / 180
        mirror = calibration.mirror ? -1 : 1
        optics = calibration.optics
        center = CGPoint(x: Double(rear.width) * (0.5 + calibration.x),
                         y: Double(rear.height) * 0.5 + Double(rear.width) * calibration.y)
        cosine = cos(radians)
        sine = sin(radians)
    }

    func project(_ thermalPoint: CGPoint) -> CGPoint {
        let width = Double(thermal.width)
        let normalized = SIMD2((Double(thermalPoint.x) - width / 2) / width,
                               (Double(thermalPoint.y) - Double(thermal.height) / 2) / width)
        let affine = optics?.inverse(normalized) ?? normalized
        let x = affine.x * width * mirror
        let y = affine.y * width
        return CGPoint(x: center.x + magnification * (x * cosine - y * sine),
                       y: center.y + magnification * (x * sine + y * cosine))
    }

    func affineSensor(_ rearPoint: CGPoint) -> SIMD2<Double> {
        let x = (rearPoint.x - center.x) / magnification
        let y = (rearPoint.y - center.y) / magnification
        let width = Double(thermal.width)
        return SIMD2((x * cosine + y * sine) * mirror / width, (-x * sine + y * cosine) / width)
    }

    func unprojectAffine(_ rearPoint: CGPoint) -> CGPoint { pixel(affineSensor(rearPoint)) }

    func unproject(_ rearPoint: CGPoint) -> CGPoint {
        let affine = affineSensor(rearPoint)
        return pixel(optics?.sensor(affine) ?? affine)
    }

    private func pixel(_ normalized: SIMD2<Double>) -> CGPoint {
        let width = Double(thermal.width)
        return CGPoint(x: width * (0.5 + normalized.x), y: Double(thermal.height) / 2 + width * normalized.y)
    }
}

enum FusionCrop {
    private static let inset = 2.0

    static func outputSize(for rear: FusionImageSize) -> FusionImageSize {
        let width = rear.width >= 1200 ? 1280 : 960
        return .init(width: width, height: width * 3 / 4)
    }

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

    static func fitted(to range: FusionRegistrationRange, retaining previous: CGRect?) -> CGRect? {
        let transforms = range.fits.map(FusionTransform.init)
        if let previous, transforms.allSatisfy({ contains(previous, in: $0) }) { return previous }
        return intersection(transforms[0], constrainedBy: Array(transforms.dropFirst()))
    }

    static func intersection(_ transform: FusionTransform) -> CGRect? {
        intersection(transform, constrainedBy: [])
    }

    private static func intersection(_ transform: FusionTransform, constrainedBy others: [FusionTransform]) -> CGRect? {
        let w = Double(transform.thermal.width), h = Double(transform.thermal.height)
        guard w > inset * 2, h > inset * 2 else { return nil }
        let sensor = CGRect(x: inset, y: inset, width: w - inset * 2, height: h - inset * 2)
        var polygon = boundary(sensor, steps: transform.optics == nil ? 1 : 16).map(transform.project)
        guard polygon.allSatisfy({ $0.x.isFinite && $0.y.isFinite }) else { return nil }
        polygon = clip(polygon) { $0.x - inset }
        polygon = clip(polygon) { Double(transform.rear.width) - inset - $0.x }
        polygon = clip(polygon) { $0.y - inset }
        polygon = clip(polygon) { Double(transform.rear.height) - inset - $0.y }
        for other in others {
            polygon = clip(polygon) { other.unproject($0).x - inset }
            polygon = clip(polygon) { w - inset - other.unproject($0).x }
            polygon = clip(polygon) { other.unproject($0).y - inset }
            polygon = clip(polygon) { h - inset - other.unproject($0).y }
        }
        guard polygon.count >= 3 else { return nil }
        let center = CGPoint(x: polygon.map(\.x).reduce(0, +) / Double(polygon.count),
                             y: polygon.map(\.y).reduce(0, +) / Double(polygon.count))
        var lower = 0.0
        var upper = Double(transform.rear.height) / 2
        for _ in 0..<20 {
            let midpoint = (lower + upper) / 2
            let candidate = rect(center: center, halfHeight: midpoint)
            if contains(candidate, in: transform) && others.allSatisfy({ contains(candidate, in: $0) }) {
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
        let edge = boundary(crop, steps: transform.optics == nil ? 1 : 12)
        return edge.lazy.map(transform.unproject).allSatisfy {
            $0.x >= inset && $0.y >= inset &&
                $0.x <= Double(transform.thermal.width) - inset && $0.y <= Double(transform.thermal.height) - inset
        }
    }

    private static func boundary(_ rect: CGRect, steps: Int) -> [CGPoint] {
        let fractions = (0..<steps).map { Double($0) / Double(steps) }
        return fractions.map { CGPoint(x: rect.minX + rect.width * $0, y: rect.minY) } +
            fractions.map { CGPoint(x: rect.maxX, y: rect.minY + rect.height * $0) } +
            fractions.map { CGPoint(x: rect.maxX - rect.width * $0, y: rect.maxY) } +
            fractions.map { CGPoint(x: rect.minX, y: rect.maxY - rect.height * $0) }
    }

    static func sensorPixel(at normalized: CGPoint, crop: CGRect, transform: FusionTransform,
                            size: FusionImageSize, warp: FusionLocalMap? = nil) -> FusionPixel? {
        guard (0..<1).contains(normalized.x), (0..<1).contains(normalized.y), size.width > 0, size.height > 0 else { return nil }
        let visible = CGPoint(x: crop.minX + normalized.x * crop.width, y: crop.minY + normalized.y * crop.height)
        let thermal = warp?.sensor(at: visible) ?? transform.unproject(visible)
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
        let fit = FusionCalibration(rear: rear, thermal: thermal, scale: scale, rotation: rotation, x: x, y: y,
                                    mirror: mirror, optics: optics)
        return FusionCrop.intersection(FusionTransform(fit)) == nil ? nil : fit
    }
}

enum FusionColorStyle: Int, CaseIterable, Sendable {
    case iron, amber, coolWarm, whiteHot, blackHot, highlight

    var title: String {
        switch self {
        case .iron: "铁红"
        case .amber: "暖金"
        case .coolWarm: "蓝橙"
        case .whiteHot: "白热"
        case .blackHot: "黑热"
        case .highlight: "局部高亮"
        }
    }

    var temperatureStops: [SIMD3<Float>] {
        switch self {
        case .iron:
            [SIMD3(0.06, 0.05, 0.13), SIMD3(0.25, 0.12, 0.36), SIMD3(0.66, 0.22, 0.35),
             SIMD3(0.92, 0.46, 0.19), SIMD3(1, 0.94, 0.69)]
        case .amber, .highlight:
            [SIMD3(0.11, 0.08, 0.07), SIMD3(0.34, 0.19, 0.12), SIMD3(0.67, 0.37, 0.16),
             SIMD3(0.91, 0.63, 0.25), SIMD3(1, 0.94, 0.69)]
        case .coolWarm:
            [SIMD3(0.07, 0.13, 0.28), SIMD3(0.19, 0.38, 0.57), SIMD3(0.57, 0.65, 0.67),
             SIMD3(0.92, 0.55, 0.31), SIMD3(1, 0.92, 0.66)]
        case .whiteHot:
            [SIMD3(repeating: 0.08), SIMD3(repeating: 0.29), SIMD3(repeating: 0.50),
             SIMD3(repeating: 0.71), SIMD3(repeating: 0.92)]
        case .blackHot:
            [SIMD3(repeating: 0.92), SIMD3(repeating: 0.71), SIMD3(repeating: 0.50),
             SIMD3(repeating: 0.29), SIMD3(repeating: 0.08)]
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

#if canImport(CoreGraphics) && !TB4117_HOST_TESTS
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
    let warp: FusionLocalMap?
    let stops: [SIMD3<Float>]

    func sample(at normalized: CGPoint) -> ThermalPoint? {
        let size = FusionImageSize(width: data.width, height: data.height)
        guard let pixel = FusionCrop.sensorPixel(at: normalized, crop: crop, transform: FusionTransform(fit), size: size, warp: warp),
              let temperature = data.sample(x: pixel.x, y: pixel.y) else { return nil }
        return ThermalPoint(x: pixel.x, y: pixel.y, celsius: temperature)
    }
}

enum FusionRenderer {
    private static let gpu = MetalFusion()
    private static let context = CIContext(options: [.cacheIntermediates: false, .workingColorSpace: FusionBitmap.colorSpace,
                                                     .outputColorSpace: FusionBitmap.colorSpace])
    private static let opticalRegistration = CIWarpKernel(source: """
        kernel vec2 registerThermal(vec2 origin, vec2 stepX, vec2 stepY, vec3 rowX, vec3 rowY,
                                    vec2 perspective, vec2 sensorSize, float radial) {
            vec2 at = destCoord();
            vec2 rough = origin + stepX * at.x + stepY * at.y;
            vec3 homogeneous = vec3(rough, 1.0);
            float w = 1.0 + dot(perspective, rough);
            if (w <= 0.12) return vec2(-2.0);
            vec2 u = vec2(dot(rowX, homogeneous), dot(rowY, homogeneous)) / w;
            vec2 sensor = u * (1.0 + radial * dot(u, u));
            return vec2(sensorSize.x * (0.5 + sensor.x), sensorSize.y * 0.5 - sensorSize.x * sensor.y);
        }
        """)
    private static let compareFilter = CIColorKernel(source: """
        kernel vec4 compareThermal(__sample camera, __sample thermal) {
            return vec4(mix(camera.rgb, unpremultiply(thermal).rgb, 0.50 * thermal.a), 1.0);
        }
        """)
    private static let colorFilter = CIColorKernel(source: """
        float heatDifference(vec4 a, vec4 b) {
            return min(a.a, b.a) > 0.85 ? b.r / b.a - a.r / a.a : 0.0;
        }
        kernel vec4 thermalColor(__sample camera, __sample left, __sample right, __sample top, __sample bottom,
                                 __sample fieldValue, __sample heatLeft, __sample heatRight, __sample heatTop,
                                 __sample heatBottom, float strength, float local, float useMap, float guided,
                                 vec3 c0, vec3 c1, vec3 c2, vec3 c3, vec3 c4) {
            vec3 weights = vec3(0.2126, 0.7152, 0.0722);
            vec3 signal = unpremultiply(fieldValue).rgb;
            float band = clamp(signal.r, 0.0, 1.0) * 4.0;
            vec3 color = band < 1.0 ? mix(c0, c1, band) : (band < 2.0 ? mix(c1, c2, band - 1.0) :
                         (band < 3.0 ? mix(c2, c3, band - 2.0) : mix(c3, c4, band - 3.0)));
            float light = dot(camera.rgb, weights);
            float paletteLuma = dot(color, weights);
            float baseLuma = dot((left.rgb + right.rgb + top.rgb + bottom.rgb) * 0.25, weights);
            vec2 details = vec2(dot(right.rgb - left.rgb, weights), dot(bottom.rgb - top.rgb, weights));
            vec2 gradient = vec2(heatDifference(heatLeft, heatRight), heatDifference(heatTop, heatBottom));
            float confidence = mix(1.0, signal.b, useMap);
            float orientation = abs(dot(gradient, details)) / max(length(gradient) * length(details), 0.0001);
            float agreement = smoothstep(0.77, 0.96, orientation) * smoothstep(0.035, 0.21, length(details));
            float edge = smoothstep(0.045, 0.20, length(gradient)) * guided;
            float brightness = smoothstep(0.025, 0.17, baseLuma);
            float signalWeight = smoothstep(0.012, 0.068, max(light, baseLuma));
            float conflict = guided * max(edge, 0.72 * smoothstep(0.55, 0.91, signal.g));
            float coherence = mix(1.0, 0.18 + 0.82 * agreement * confidence, conflict);
            float gain = mix(2.05, 1.10, brightness) * signalWeight * coherence;
            float residual = light - baseLuma;
            float detail = sign(residual) * min(0.21, max(0.0, abs(residual) - mix(0.011, 0.002, brightness)));
            float target = local > 0.5 ? light : clamp(mix(paletteLuma, baseLuma, 0.21 * brightness * coherence) + detail * gain, 0.0, 1.0);
            vec3 chroma = color - vec3(paletteLuma);
            float positive = max(chroma.r, max(chroma.g, chroma.b));
            float negative = -min(chroma.r, min(chroma.g, chroma.b));
            float gamut = min(1.0, min((1.0 - target) / max(positive, 0.0001), target / max(negative, 0.0001)));
            float amount = fieldValue.a * (local > 0.5 ? strength * smoothstep(0.32, 0.85, signal.g) :
                                          smoothstep(0.0, 0.82, strength));
            return vec4(clamp(mix(camera.rgb, vec3(target) + chroma * gamut, amount), 0.0, 1.0), 1.0);
        }
        """)

    static func liveSignal(_ thermal: FusionFrame, input: ThermalInputPalette, grayPolarity: Float) -> ThermalSignal? {
        let image = thermal.osd?.cleanImage ?? thermal.image
        guard let rgba = FusionBitmap.rgba(image) else { return nil }
        return ThermalSignal.decode(rgba, width: image.width, height: image.height, input: input, grayPolarity: grayPolarity)
    }

    static func render(rear: FusionFrame, thermal: FusionFrame, calibration: FusionCalibration,
                       crop: CGRect, strength: Float, hotspot: ThermalHotspot? = nil,
                       style: FusionColorStyle = .iron, grayPolarity: Float = 0, input: ThermalInputPalette = .automatic,
                       suppressGhosts: Bool = false) -> CGImage? {
        let signal = liveSignal(thermal, input: input, grayPolarity: grayPolarity)
        return fuse(rear: rear, thermal: thermal, signal: signal, calibration: calibration, crop: crop,
                    strength: strength, hotspot: hotspot, style: style, guided: suppressGhosts)
    }

    static func registrationPreview(rear: FusionFrame, thermal: FusionFrame, calibration: FusionCalibration,
                                    crop: CGRect) -> CGImage? {
        guard calibration.matches(rear: rear.size, thermal: thermal.size) else { return nil }
        return renderWithCoreImage(rear: rear.image, thermal: thermal.osd?.cleanImage ?? thermal.image,
                                   transform: FusionTransform(calibration), crop: crop, strength: 0.5,
                                   style: .iron, guided: false, warp: nil, comparison: true)
    }

    static func fuse(rear: FusionFrame, thermal: FusionFrame, signal: ThermalSignal?, calibration: FusionCalibration,
                     crop: CGRect, strength: Float, hotspot: ThermalHotspot?, style: FusionColorStyle,
                     guided: Bool, warp: FusionLocalMap? = nil) -> CGImage? {
        guard calibration.matches(rear: rear.size, thermal: thermal.size) else { return nil }
        let transform = FusionTransform(calibration)
        let heat = signal.flatMap { FusionBitmap.image($0.fieldBytes(), width: thermal.size.width, height: thermal.size.height) }
        guard let image = renderColor(rear.image, heat: heat, transform: transform, crop: crop,
                                      strength: strength, style: style, guided: guided, warp: warp) else { return nil }
        guard let hotspot else { return image }
        let sensor = hotspot.position(in: thermal.size)
        let p: CGPoint
        if let warp {
            guard let position = warp.visible(at: sensor, in: crop) else { return image }
            p = position
        } else { p = transform.project(sensor) }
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
                               crop: CGRect, strength: Float, style: FusionColorStyle = .coolWarm,
                               warp: FusionLocalMap? = nil) -> FusionTemperatureMap? {
        guard rear.size == fit.rear, data.width * fit.thermal.height == data.height * fit.thermal.width else { return nil }
        let signal = ThermalSignal.temperatures(data.temperatures, minimum: data.minimum, maximum: data.maximum)
        let transform = FusionTransform(fit)
        guard let layer = FusionBitmap.image(signal.fieldBytes(), width: data.width, height: data.height),
              let image = renderColor(rear.image, heat: layer, transform: transform, crop: crop,
                                      strength: strength, style: style, guided: true, warp: warp) else { return nil }
        let frame = CameraFrame(image: image, mode: .fused, time: rear.captureTime, arrival: rear.arrival, live: false,
                                thermalSource: .radiometric)
        return FusionTemperatureMap(frame: frame, data: data, fit: fit, crop: crop, warp: warp, stops: style.temperatureStops)
    }

    private static func renderColor(_ rear: CGImage, heat: CGImage?, transform: FusionTransform,
                                    crop: CGRect, strength: Float, style: FusionColorStyle, guided: Bool,
                                    warp: FusionLocalMap?) -> CGImage? {
        guard FusionCrop.contains(crop, in: transform) else { return nil }
        let amount = min(1, max(0, strength))
        if let heat, amount > 0 {
            if let rendered = gpu?.render(rear: rear, thermal: heat, transform: transform, crop: crop,
                                          strength: amount, style: style, guided: guided, warp: warp) { return rendered }
        }
        return renderWithCoreImage(rear: rear, thermal: heat, transform: transform, crop: crop,
                                   strength: amount, style: style, guided: guided, warp: warp)
    }

    static func colorized(_ signal: ThermalSignal, size: FusionImageSize, style: FusionColorStyle) -> CGImage? {
        let stops = style.temperatureStops
        let palette = (0...255).map {
            FusionColorStyle.color(level: signal.displayLevel(UInt8($0)), stops: stops) * 255
        }
        var pixels = [UInt8](repeating: 0, count: size.width * size.height * 4)
        for (index, value) in signal.levels.enumerated() {
            let color = palette[Int(value)] * (Float(signal.valid[index]) / 255)
            let offset = index * 4
            pixels[offset] = UInt8(color.x.rounded())
            pixels[offset + 1] = UInt8(color.y.rounded())
            pixels[offset + 2] = UInt8(color.z.rounded())
            pixels[offset + 3] = 255
        }
        return FusionBitmap.image(pixels, width: size.width, height: size.height)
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

    static func thermalImage(_ frame: FusionFrame, orientation: ThermalOrientation, flip: ThermalPreviewFlip,
                             uprightOSD: Bool, hotspot: ThermalHotspot?, showModuleAnnotations: Bool,
                             recolored: CGImage?, brightness: Double, contrast: Double, zoom: Double) -> CGImage? {
        let exif: CGImagePropertyOrientation = switch orientation {
        case .original: .up
        case .clockwise: .right
        case .upsideDown: .down
        case .counterclockwise: .left
        }
        let label = showModuleAnnotations && (uprightOSD || recolored != nil) ? frame.osd?.label : nil
        let clean = recolored ?? frame.osd?.cleanImage ?? frame.image
        let source = showModuleAnnotations && label == nil && recolored == nil ? frame.image : clean
        let reflection: CGImagePropertyOrientation = switch flip {
        case .none: .up
        case .horizontal: .upMirrored
        case .vertical: .downMirrored
        case .both: .down
        }
        let oriented = CIImage(cgImage: source).oriented(exif).oriented(reflection)
        guard var image = (flip == .none && orientation == .original ? source :
            context.createCGImage(oriented, from: oriented.extent)) else { return nil }
        if let hotspot {
            let point = hotspot.position(in: frame.size)
            let rotated = orientation.displayPixel(FusionPixel(x: Int(point.x), y: Int(point.y)), in: frame.size)
            let pixel = flip.displayPixel(rotated, in: orientation.displaySize(frame.size))
            image = marking(image, at: CGPoint(x: Double(pixel.x) + 0.5, y: Double(pixel.y) + 0.5))
        }
        image = adjusted(image, brightness: brightness, contrast: contrast, zoom: zoom)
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

    private static func renderWithCoreImage(rear: CGImage, thermal: CGImage?, transform: FusionTransform,
                                            crop: CGRect, strength: Float, style: FusionColorStyle, guided: Bool,
                                            warp: FusionLocalMap?, comparison: Bool = false) -> CGImage? {
        let bounds = CGRect(x: crop.minX, y: Double(rear.height) - crop.maxY, width: crop.width, height: crop.height)
        let size = FusionCrop.outputSize(for: transform.rear)
        let scale = CGAffineTransform(scaleX: Double(size.width) / crop.width, y: Double(size.height) / crop.height)
        let placement = CGAffineTransform(translationX: -bounds.minX, y: -bounds.minY).concatenating(scale)
        let output = CGRect(x: 0, y: 0, width: size.width, height: size.height)
        let visible = CIImage(cgImage: rear).clampedToExtent().transformed(by: placement)
        guard let thermal, strength > 0 else { return context.createCGImage(visible, from: output) }
        let data: CIImage
        if let warp {
            guard let field = mappedField(thermal, crop: crop, warp: warp) else { return nil }
            let upscale = CGAffineTransform(scaleX: output.width / Double(field.width), y: output.height / Double(field.height))
            data = CIImage(cgImage: field, options: [.colorSpace: NSNull()]).clampedToExtent().transformed(by: upscale)
        } else if let optics = transform.optics {
            let input = CIImage(cgImage: thermal, options: comparison ? nil : [.colorSpace: NSNull()])
            guard let warped = opticalImage(input, with: optics, transform: transform, crop: crop, output: output) else { return nil }
            data = warped.clampedToExtent()
        } else {
            func visiblePosition(_ x: Double, _ y: Double) -> CGPoint {
                let p = transform.project(CGPoint(x: x * Double(transform.thermal.width) / Double(thermal.width),
                                                   y: Double(transform.thermal.height) * (1 - y / Double(thermal.height))))
                return CGPoint(x: p.x, y: Double(rear.height) - p.y)
            }
            let start = visiblePosition(0, 0), right = visiblePosition(1, 0), up = visiblePosition(0, 1)
            let registration = CGAffineTransform(a: right.x - start.x, b: right.y - start.y,
                                                 c: up.x - start.x, d: up.y - start.y, tx: start.x, ty: start.y)
            data = CIImage(cgImage: thermal, options: comparison ? nil : [.colorSpace: NSNull()])
                .clampedToExtent().transformed(by: registration).transformed(by: placement)
        }
        if comparison {
            guard let image = compareFilter?.apply(extent: output, arguments: [visible, data]) else { return nil }
            return context.createCGImage(image, from: output)
        }
        func neighbors(_ image: CIImage, by distance: CGFloat) -> [Any] {
            [CGPoint(x: -distance, y: 0), CGPoint(x: distance, y: 0),
             CGPoint(x: 0, y: -distance), CGPoint(x: 0, y: distance)].map {
                image.transformed(by: CGAffineTransform(translationX: $0.x, y: $0.y)) as Any
            }
        }
        var arguments: [Any] = [visible] + neighbors(visible, by: 2.8 * Double(rear.width) / 640 * scale.a)
        arguments += [data] + neighbors(data, by: transform.magnification * scale.a)
        arguments += [NSNumber(value: strength), NSNumber(value: style == .highlight ? 1 : 0),
                      NSNumber(value: warp == nil ? 0 : 1), NSNumber(value: guided ? 1 : 0)]
        arguments += style.temperatureStops.map { CIVector(x: CGFloat($0.x), y: CGFloat($0.y), z: CGFloat($0.z)) }
        guard let fused = colorFilter?.apply(extent: output, arguments: arguments) else { return nil }
        return context.createCGImage(fused, from: output)
    }

    private static func opticalImage(_ source: CIImage, with optics: FusionOptics, transform: FusionTransform,
                                     crop: CGRect, output: CGRect) -> CIImage? {
        let origin = transform.affineSensor(CGPoint(x: crop.minX, y: crop.maxY))
        let stepX = transform.affineSensor(CGPoint(x: crop.minX + crop.width / output.width, y: crop.maxY)) - origin
        let stepY = transform.affineSensor(CGPoint(x: crop.minX, y: crop.maxY - crop.height / output.height)) - origin
        func vector(_ value: SIMD2<Double>) -> CIVector { CIVector(x: value.x, y: value.y) }
        let extent = source.extent
        let h = optics.horizontal, v = optics.vertical
        let args: [Any] = [vector(origin), vector(stepX), vector(stepY), CIVector(x: h.x, y: h.y, z: h.z),
                           CIVector(x: v.x, y: v.y, z: v.z), vector(optics.perspective),
                           CIVector(x: extent.width, y: extent.height), NSNumber(value: optics.radial)]
        return opticalRegistration?.apply(extent: output, roiCallback: { _, _ in extent }, image: source, arguments: args)
    }

    private static func mappedField(_ heat: CGImage, crop: CGRect, warp: FusionLocalMap) -> CGImage? {
        guard let field = FusionBitmap.rgba(heat) else { return nil }
        let width = max(1, min(460, Int(crop.width.rounded(.up))))
        let height = max(1, width * 3 / 4)
        let far = FusionRegistrationRange.Projection(warp.range.far), near = FusionRegistrationRange.Projection(warp.range.near)
        let rawSize = warp.range.far.thermal
        let scale = SIMD2(Float(heat.width) / Float(rawSize.width), Float(heat.height) / Float(rawSize.height))
        let origin = SIMD2(Float(crop.minX), Float(crop.minY))
        let step = SIMD2(Float(crop.width) / Float(width), Float(crop.height) / Float(height))
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let p = origin + SIMD2(Float(x) + 0.5, Float(y) + 0.5) * step
                let local = warp.sample(at: p)
                let q = far.toward(near, by: local.x).sensor(p) * scale - 0.5
                guard q.x >= 0, q.y >= 0, q.x < Float(heat.width - 1), q.y < Float(heat.height - 1) else { continue }
                let nx = Int(q.x), ny = Int(q.y), i = (ny * heat.width + nx) * 4
                let dx = q.x - Float(nx), dy = q.y - Float(ny), row = heat.width * 4
                let target = (y * width + x) * 4
                for channel in [0, 1, 3] {
                    let j = i + channel
                    let top = Float(field[j]) * (1 - dx) + Float(field[j + 4]) * dx
                    let bottom = Float(field[j + row]) * (1 - dx) + Float(field[j + row + 4]) * dx
                    bytes[target + channel] = UInt8(clamping: Int((top * (1 - dy) + bottom * dy).rounded()))
                }
                bytes[target + 2] = UInt8((Float(bytes[target + 3]) * local.y).rounded())
            }
        }
        return FusionBitmap.image(bytes, width: width, height: height)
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
                strength: Float, style: FusionColorStyle, guided: Bool, warp: FusionLocalMap?) -> CGImage? {
        let size = FusionCrop.outputSize(for: transform.rear)
        let width = size.width, height = size.height
        let stepX = crop.width / Double(width), stepY = crop.height / Double(height)
        let scaleX = Double(thermal.width) / Double(transform.thermal.width)
        let scaleY = Double(thermal.height) / Double(transform.thermal.height)
        func basis(_ pose: FusionTransform) -> (SIMD4<Float>, SIMD2<Float>) {
            let start = pose.unprojectAffine(crop.origin)
            let right = pose.unprojectAffine(CGPoint(x: crop.minX + stepX, y: crop.minY))
            let below = pose.unprojectAffine(CGPoint(x: crop.minX, y: crop.minY + stepY))
            return (SIMD4(Float(start.x * scaleX), Float(start.y * scaleY),
                          Float((right.x - start.x) * scaleX), Float((right.y - start.y) * scaleY)),
                    SIMD2(Float((below.x - start.x) * scaleX), Float((below.y - start.y) * scaleY)))
        }
        let base = basis(warp.map { FusionTransform($0.range.far) } ?? transform)
        let near = warp.map { basis(FusionTransform($0.range.near)) } ?? base
        let a = Double(base.0.z), b = Double(base.1.x), c = Double(base.0.w), d = Double(base.1.y)
        let determinant = a * d - b * c
        guard abs(determinant) > 1e-8 else { return nil }
        let columns = Float(FusionLocalMap.columns), rows = Float(FusionLocalMap.rows)
        let optics = transform.optics ?? .identity
        let horizontal = SIMD3<Float>(optics.horizontal)
        let vertical = SIMD3<Float>(optics.vertical)
        let geometry: [SIMD4<Float>] = [
            SIMD4(Float(crop.minX), Float(crop.minY), Float(stepX), Float(stepY)),
            base.0,
            SIMD4(Float(b), Float(d), strength, style == .highlight ? 1 : 0),
            SIMD4(Float(stepX * d / determinant), Float(-stepX * b / determinant),
                  Float(-stepY * c / determinant), Float(stepY * a / determinant)),
            SIMD4(guided ? 1 : 0, Float(rear.width) / 640 * 2.8, warp == nil ? 0 : 1, transform.optics == nil ? 0 : 1),
            near.0 - base.0,
            SIMD4(near.1.x - base.1.x, near.1.y - base.1.y, 0, 0),
            SIMD4((columns - 1) / Float(rear.width), (rows - 1) / Float(rear.height), columns, rows),
            SIMD4(horizontal.x, horizontal.y, horizontal.z, 0),
            SIMD4(vertical.x, vertical.y, vertical.z, 0),
            SIMD4(Float(optics.perspective.x), Float(optics.perspective.y), Float(optics.radial), 0)
        ] + style.temperatureStops.map { SIMD4($0.x, $0.y, $0.z, 0) }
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
        (warp?.knots ?? [.zero]).withUnsafeBytes { bytes in
            if let base = bytes.baseAddress { encoder.setBytes(base, length: bytes.count, index: 1) }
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
