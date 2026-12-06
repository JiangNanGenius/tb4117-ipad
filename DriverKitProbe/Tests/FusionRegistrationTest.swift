import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

@main
struct FusionRegistrationTest {
    static func main() {
        let sensorSize = FusionImageSize(width: 240, height: 320)
        let turn = ThermalOrientation.counterclockwise
        let display = turn.displaySize(sensorSize)
        let pixel = turn.displayPixel(FusionPixel(x: 0, y: 0), in: sensorSize)
        precondition(ThermalPreviewFlip.horizontal.displayPixel(pixel, in: display) == FusionPixel(x: 319, y: 239))
        precondition(ThermalPreviewFlip.vertical.displayPixel(pixel, in: display) == FusionPixel(x: 0, y: 0))
        let far = FusionCalibration.thirteenInchMount, near = FusionCalibration.thirteenInchNearMount
        verifyManualAlignment(far: far, near: near)
        verifyRearFraming()
        verifyThermalPalettes()
        let range = FusionRegistrationRange(far: far, near: near, fallbackDepth: 0)!
        let crop = FusionCrop.fitted(to: range, retaining: nil)!
        precondition(FusionCrop.contains(crop, in: FusionTransform(near)) && FusionCrop.contains(crop, in: FusionTransform(far)))
        verifyContinuousRegistration(range, crop: crop)
        func sceneFit(_ depth: Double) -> FusionTransform {
            FusionTransform(FusionCalibration(rear: far.rear, thermal: far.thermal, scale: far.scale, rotation: far.rotation,
                                               x: far.x + (near.x - far.x) * depth, y: far.y + (near.y - far.y) * depth,
                                               mirror: far.mirror))
        }
        let nearTransform = sceneFit(0.89), farTransform = sceneFit(0.062)
        let divider = crop.midX
        func texture(_ p: CGPoint, near: Bool, visible: Bool) -> UInt8 {
            let x = p.x, y = p.y
            let structure = sin(0.084 * x + 0.36 * sin(y * 0.15)) * 20 + cos(0.073 * y + 0.029 * x) * 33 +
                sin(0.157 * x + 0.061 * y) * 20 + cos(0.043 * y - 0.126 * x) * 22
            let brightness = near ? 152.0 : 103.0
            let extraneous = visible ? 6 * sin(0.073 * x - y * 0.116) : 0
            return UInt8(clamping: Int(brightness + (visible ? structure : -0.75 * structure) + extraneous))
        }
        func plane(width: Int, height: Int, sensor: FusionImageSize, sample: (CGPoint) -> UInt8) -> FusionRegistrationPlane {
            let luma = (0..<(width * height)).map { i in
                sample(CGPoint(x: (Double(i % width) + 0.5) * Double(sensor.width) / Double(width),
                               y: (Double(i / width) + 0.5) * Double(sensor.height) / Double(height)))
            }
            return FusionRegistrationPlane(width: width, height: height, luma: luma)
        }
        let visible = plane(width: 120, height: 90, sensor: far.rear) { p in texture(p, near: p.x < divider, visible: true) }
        let thermal = plane(width: 120, height: 160, sensor: far.thermal) { raw in
            let close = nearTransform.project(raw)
            return close.x < divider ? texture(close, near: true, visible: false) :
                texture(farTransform.project(raw), near: false, visible: false)
        }
        let matches = FusionLocalRegistration.estimate(rear: visible, thermal: thermal, range: range)
        var tracker = FusionLocalTracker(range: range)
        tracker.observe(matches)
        precondition(tracker.map.confidentRegions == 0, "One frame must not move the alignment")
        tracker.observe(matches)
        var nearErrors = [Double](), farErrors = [Double]()
        for y in stride(from: crop.minY + 24, to: crop.maxY - 24, by: 23) {
            for x in stride(from: crop.minX + 36, to: crop.maxX - 30, by: 14) where abs(x - divider) >= 43 {
                let p = CGPoint(x: x, y: y)
                let transform = x < divider ? nearTransform : farTransform
                let found = transform.project(tracker.map.sensor(at: p))
                let error = hypot(found.x - x, found.y - y)
                if x < divider { nearErrors.append(error) } else { farErrors.append(error) }
                let tap = CGPoint(x: (x - crop.minX) / crop.width, y: (y - crop.minY) / crop.height)
                let sensor = tracker.map.sensor(at: p)
                let measured = FusionCrop.sensorPixel(at: tap, crop: crop, transform: farTransform, size: far.thermal,
                                                      warp: tracker.map)
                guard let measured else { preconditionFailure("Common crop must sample the thermal frame") }
                precondition(abs(Double(measured.x) + 0.5 - sensor.x) <= 0.501 && abs(Double(measured.y) + 0.5 - sensor.y) <= 0.501)
            }
        }
        func p90(_ values: [Double]) -> Double { values.sorted()[(values.count - 1) * 9 / 10] }
        precondition(nearErrors.count > 10 && farErrors.count > 10)
        let nearP90 = p90(nearErrors), farP90 = p90(farErrors)
        print(String(format: "Synthetic 640×480 near P90 %.2f px, far P90 %.2f px (%d regions)",
                     nearP90, farP90, tracker.map.confidentRegions))
        precondition(nearP90 <= 10 && farP90 <= 10, "Both planes must align in the same frame")

        let flat = FusionRegistrationPlane(width: 120, height: 90, luma: [UInt8](repeating: 128, count: 10_800))
        let missing = FusionLocalRegistration.estimate(rear: flat, thermal: thermal, range: range)
        precondition(missing.allSatisfy { $0 == nil })
        let center = CGPoint(x: divider - 51, y: crop.midY)
        let trusted = tracker.map.sensor(at: center)
        for _ in 0..<6 { tracker.observe(missing) }
        precondition(tracker.map.confidentRegions == 0 && tracker.map.sensor(at: center) == trusted)
        // Only independently agreeing measurements across consecutive frames may move a region.
        let alternate = matches.map { present in present.map { FusionLocalRegistration.Match(depth: 1 - $0.depth, confidence: $0.confidence) } }
        tracker.observe(alternate)
        tracker.observe(matches)
        precondition(tracker.map.sensor(at: center) == trusted)
        precondition(FusionCrop.fitted(to: range, retaining: crop) == crop)

        let stored = FusionDistanceProfile(near: .init(fit: near, errorPixels: 3), far: .init(fit: far, errorPixels: 2), rearCameraID: "wide")
        precondition(FusionDistanceProfile.parse(stored.code!) == stored)
        precondition(stored.matches(rear: far.rear, thermal: far.thermal, cameraID: "wide"))
        precondition(!stored.matches(rear: far.rear, thermal: far.thermal, cameraID: "different"))
        let existing = FusionDistanceProfile(near: stored.near, far: stored.far)
        precondition(FusionDistanceProfile.parse(existing.code!)?.matches(rear: far.rear, thermal: far.thermal, cameraID: "wide") == true)
        print("Stable crop, low texture, temporal confirmation, sensor coordinates and saved calibration passed")
    }

    private static func verifyManualAlignment(far: FusionCalibration, near: FusionCalibration) {
        let room = FusionMountDistance.room.fit
        let junction = CGPoint(x: 174.74, y: 188.63)
        let target = CGPoint(x: 416.37, y: 161.44)
        let position = FusionTransform(room).project(junction)
        precondition(hypot(position.x - target.x, position.y - target.y) < 2)
        let oldPosition = FusionTransform(FusionCalibration.thirteenInchPreviousRoomMount).project(junction)
        precondition(oldPosition.x - target.x > 90, "The indoor pose must not reuse the foreground translation")
        let toe = FusionTransform(near).project(CGPoint(x: 65.38, y: 89.53))
        precondition(hypot(toe.x - 365.5, toe.y - 357.5) < 2)
        precondition(FusionMountDistance.far.fit == far && FusionMountDistance.near.fit == near)
        let adjustment = FusionAdjustment(horizontal: -0.025, vertical: 0.0375, scale: 1, rotation: 0)
        var saved = FusionManualAdjustments()
        saved.save(adjustment, for: room, cameraID: "wide")
        let loaded = FusionManualAdjustments.parse(saved.code)
        precondition(loaded.correction(for: room, cameraID: "wide") == adjustment)
        precondition(loaded.correction(for: room, cameraID: "other") == FusionAdjustment())
        precondition(loaded.correction(for: near, cameraID: "wide") == FusionAdjustment())
        let corrected = FusionTransform(loaded.correction(for: room, cameraID: "wide").applied(to: room))
        let overlap = FusionCrop.intersection(corrected)!
        let focus = corrected.project(CGPoint(x: 118.5, y: 163.5))
        precondition(abs((corrected.project(junction).x - position.x) + 16) < 0.0001)
        precondition(abs((corrected.project(junction).y - position.y) - 18) < 0.0001)
        for zoom in [1.0, 2.0] {
            let crop = FusionCrop.zoomed(overlap, by: zoom)
            let tap = CGPoint(x: (focus.x - crop.minX) / crop.width, y: (focus.y - crop.minY) / crop.height)
            precondition(FusionCrop.sensorPixel(at: tap, crop: crop, transform: corrected, size: room.thermal) ==
                         FusionPixel(x: 118, y: 163))
        }
        saved.save(.init(), for: room, cameraID: "wide")
        precondition(FusionManualAdjustments.parse(saved.code).correction(for: room, cameraID: "wide") == FusionAdjustment())
        print("Screenshot preset, saved distance/lens offsets and measurement through the crop passed")
    }

    private static func verifyRearFraming() {
        let base = FusionMountDistance.room.fit
        let hd = FusionImageSize(width: 1440, height: 1080)
        let reference = base.rear
        let framing = RearCameraFraming.matching(reference, fieldOfView: 65, source: hd, sourceFieldOfView: 65)
        precondition(framing == .unchanged)
        let wide = FusionImageSize(width: 1920, height: 1080)
        precondition(RearCameraFraming.matching(reference, fieldOfView: 65, source: wide, sourceFieldOfView: 65) == nil)
        let widerFOV = 2 * atan(tan(65 * Double.pi / 360) * 4 / 3) * 180 / Double.pi
        let cropped = RearCameraFraming.matching(reference, fieldOfView: 65, source: wide, sourceFieldOfView: widerFOV)!
        let bounds = cropped.rect(in: CGRect(x: 0, y: 0, width: 1920, height: 1080))
        precondition(abs(bounds.width - 1440) < 0.001 && abs(bounds.height - 1080) < 0.001)
        precondition(abs(cropped.sourcePoint(CGPoint(x: 0, y: 0)).x - 0.125) < 0.001)
        let big = base.matchingFraming(rear: hd, thermal: base.thermal)!
        precondition(base.matchingFraming(rear: wide, thermal: base.thermal) == nil)
        let sensor = CGPoint(x: 177.5, y: 188.5)
        let first = FusionTransform(base).project(sensor)
        let next = FusionTransform(big).project(sensor)
        precondition(abs(first.x / 640 - next.x / 1440) < 0.00001 && abs(first.y / 480 - next.y / 1080) < 0.00001)
        let corrected = FusionAdjustment(horizontal: 0.02, vertical: 0.01, scale: 1.024, rotation: 0.5)
        let normalized = FusionAdjustment.between(base: base, target: corrected.applied(to: big))!
        precondition(abs(normalized.horizontal - corrected.horizontal) < 0.00001)
        precondition(abs(normalized.vertical - corrected.vertical) < 0.00001)
        precondition(FusionCrop.outputSize(for: hd) == FusionImageSize(width: 1280, height: 960))
        precondition(FusionCrop.outputSize(for: reference) == FusionImageSize(width: 960, height: 720))
        print("Matching rear-camera FOV, HD crop, focus coordinates and resolution migration passed")
    }

    private static func verifyThermalPalettes() {
        let grayscale = (0..<64).flatMap { index -> [UInt8] in
            let gray = UInt8(index * 4)
            return [gray, gray, gray, 255]
        }
        precondition(ThermalSignal.decode(grayscale, width: 8, height: 8) == nil)
        let white = ThermalSignal.decode(grayscale, width: 8, height: 8, input: .whiteHot)!
        let reversed = stride(from: 0, to: grayscale.count, by: 4).flatMap { index -> [UInt8] in
            let gray = 255 - grayscale[index]
            return [gray, gray, gray, 255]
        }
        let black = ThermalSignal.decode(reversed, width: 8, height: 8, input: .blackHot)!
        precondition(white.levels == black.levels)
        precondition(white.fieldBytes() == black.fieldBytes())
        let paletteSample: [UInt8] = [124, 16, 149, 255]
        let redBlue = Array(repeating: paletteSample, count: 64).flatMap { $0 }
        precondition(ThermalSignal.decode(redBlue, width: 8, height: 8, input: .whiteHot)?.source == .iron)
        print("White/black input yields the same scalar field and confirmed iron colors survive an unverified switch")
    }

    private static func verifyContinuousRegistration(_ range: FusionRegistrationRange, crop: CGRect) {
        let columns = FusionLocalMap.columns
        var single = [FusionLocalRegistration.Match?](repeating: nil, count: FusionLocalMap.count)
        single[8 * columns + 13] = .init(depth: 1, confidence: 1)
        var tracker = FusionLocalTracker(range: range)
        tracker.observe(single)
        tracker.observe(single)
        precondition(tracker.map == FusionLocalMap(range: range), "An isolated match must not move a block")

        let estimates = (0..<FusionLocalMap.count).map { index in
            SIMD2<Float>(index % columns < 13 ? 0 : 1, 1)
        }
        let map = FusionLocalMap(range: range, estimates: estimates,
                                 measured: [Bool](repeating: true, count: FusionLocalMap.count))
        let far = FusionTransform(range.far)
        for y in stride(from: crop.minY + 4, to: crop.maxY - 4, by: 17) {
            for x in stride(from: crop.minX + 4, to: crop.maxX - 4, by: 1) {
                let point = CGPoint(x: x, y: y)
                let sensor = map.sensor(at: point)
                let left = far.project(sensor)
                let right = far.project(map.sensor(at: CGPoint(x: x + 1, y: y)))
                precondition(right.x > left.x && right.x - left.x < 4, "Local registration must not jump or fold")
                if Int(x) % 11 == 0, Int(y) % 3 == 0 {
                    guard let back = map.visible(at: sensor, in: crop) else {
                        preconditionFailure("The thermal cursor must project back into the same crop")
                    }
                    precondition(hypot(back.x - x, back.y - y) < 0.1)
                }
            }
        }
        print("Isolated match, continuous registration, and inverse measurement coordinates passed")
    }
}
