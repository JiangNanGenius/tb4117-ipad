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
        let far = FusionCalibration.thirteenInchLegacyFarMount, near = FusionCalibration.thirteenInchLegacyNearMount
        verifyManualAlignment(far: far, near: near)
        verifyPhotographedPreset()
        verifyFollowingJPEG()
        verifyRearFraming()
        verifyThermalPalettes()
        verifyAutomaticModulePalette()
        verifyOpticalCalibration(base: far)
        verifyMeasurementStatistics()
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

    private static func verifyAutomaticModulePalette() {
        let preview = UUID(), reconnected = UUID(), time = ContinuousClock.now
        let fusion = FusionModulePalette.Context(preview: preview, view: .fusion)
        let thermal = FusionModulePalette.Context(preview: preview, view: .thermal)
        var switching = FusionModulePalette()
        precondition(switching.command(for: thermal, current: nil, preferred: 13) == nil)
        let writeOnly = switching.command(for: fusion, current: nil, preferred: 13)!
        precondition(writeOnly.palette == 1 && writeOnly.restore == 13)
        switching.accept(writeOnly, readBack: false, at: time)
        precondition(switching.accepted?.readBack == false)
        precondition(switching.command(for: fusion, current: nil, preferred: 13) == nil)
        precondition(switching.input(for: preview, arrival: time.advanced(by: .milliseconds(120))) == .automatic)
        precondition(switching.input(for: preview, arrival: time.advanced(by: .milliseconds(181))) == .whiteHot)
        precondition(switching.input(for: reconnected, arrival: time.advanced(by: .seconds(1))) == nil)

        let reapply = switching.command(for: .init(preview: reconnected, view: .fusion), current: 1, preferred: nil)!
        precondition(reapply.palette == 1 && reapply.restore == 13)
        let restore = switching.command(for: thermal, current: nil, preferred: 13)!
        precondition(restore.palette == 13 && restore.restore == nil)
        switching.accept(restore, readBack: false, at: time)
        precondition(switching.command(for: thermal, current: nil, preferred: 13) == nil)
        precondition(switching.input(for: preview, arrival: time.advanced(by: .seconds(1))) == .automatic)

        let previousBlack = switching.command(for: fusion, current: 2, preferred: 13)!
        precondition(previousBlack.restore == 2)
        switching.accept(previousBlack, readBack: true, at: time)
        precondition(switching.accepted?.readBack == true)
        let nextLaunch = FusionModulePalette(restore: switching.restore)
        precondition(nextLaunch.command(for: .init(preview: reconnected, view: .thermal), current: nil, preferred: nil)?.palette == 2)
        switching.acceptSelection(2, preview: preview, readBack: false, at: time)
        precondition(switching.restore == nil && switching.input(for: preview, arrival: time.advanced(by: .seconds(1))) == .blackHot)

        var unknown = FusionModulePalette()
        let first = unknown.command(for: fusion, current: nil, preferred: 9)!
        precondition(first.restore == nil)
        unknown.accept(first, readBack: false, at: time)
        precondition(unknown.command(for: thermal, current: nil, preferred: nil) == nil)
        print("Fusion selects white-hot with write-only control, ignores queued frames, and restores the known thermal palette")
    }

    private static func verifyOpticalCalibration(base: FusionCalibration) {
        let known = FusionCalibration(rear: base.rear, thermal: base.thermal, scale: base.scale, rotation: base.rotation,
                                      x: 0.03, y: base.y, mirror: base.mirror,
                                      optics: FusionOptics(horizontal: SIMD3(1.12, 0.10, 0.018), vertical: SIMD3(-0.06, 0.93, 0.008),
                                                           perspective: SIMD2(0.14, -0.08), radial: 0.22))
        let truth = FusionTransform(known)
        let marks = [20, 119, 220].flatMap { x in [20, 145, 295].map { y in FusionPixel(x: x, y: y) } }
        func rearPixel(_ pixel: FusionPixel) -> FusionPixel {
            let p = truth.project(CGPoint(x: Double(pixel.x) + 0.5, y: Double(pixel.y) + 0.5))
            return FusionPixel(x: Int(p.x), y: Int(p.y))
        }
        let visible = marks.map(rearPixel)
        guard let fitted = FusionCalibration.opticalMeasurement(rear: base.rear, thermal: base.thermal,
                                                                 rearPoints: visible, thermalPoints: marks, mirror: base.mirror),
              let optics = fitted.fit.optics else { preconditionFailure("A spread set of points should fit an optical model") }
        precondition(fitted.usable && optics.radial != 0)
        let linear = FusionCalibration.measurement(rear: base.rear, thermal: base.thermal,
                                                   rearPoints: visible, thermalPoints: marks, mirror: base.mirror)!
        let map = FusionTransform(fitted.fit)
        let points = [30, 87, 169, 209].flatMap { x in [32, 119, 191, 277].map { y in CGPoint(x: x, y: y) } }
        func errors(_ transform: FusionTransform) -> [Double] {
            points.map { point in
                let projected = transform.project(point), expected = truth.project(point)
                return hypot(projected.x - expected.x, projected.y - expected.y)
            }
        }
        let maxError = errors(map).max()!, linearError = errors(FusionTransform(linear.fit)).max()!
        precondition(maxError <= 3 && linearError >= 2 * maxError)
        for point in points {
            let inverse = map.unproject(map.project(point))
            precondition(hypot(point.x - inverse.x, point.y - inverse.y) < 0.0001)
        }
        let crop = FusionCrop.intersection(map)!
        precondition(FusionCrop.contains(crop, in: map))
        let input = map.unproject(CGPoint(x: crop.midX, y: crop.midY))
        precondition(FusionCrop.sensorPixel(at: CGPoint(x: 0.5, y: 0.5), crop: crop, transform: map, size: base.thermal) ==
                     FusionPixel(x: Int(input.x), y: Int(input.y)))
        let hd = FusionImageSize(width: 1280, height: 960)
        let hdTransform = FusionTransform(fitted.fit.matchingFraming(rear: hd, thermal: base.thermal)!)
        precondition(points.allSatisfy { point in
            let a = map.project(point), b = hdTransform.project(point)
            return hypot(b.x - 2 * a.x, b.y - 2 * a.y) < 0.001
        })
        var adjustments = FusionManualAdjustments()
        adjustments.saveFit(fitted.fit, for: base, cameraID: "wide")
        let knob = FusionAdjustment(horizontal: 0.03)
        adjustments.save(knob, for: base, cameraID: "wide")
        let stored = FusionManualAdjustments.parse(adjustments.code)
        precondition(stored.fitted(for: base, cameraID: "wide") == fitted.fit && stored.fitted(for: base, cameraID: "other") == nil)
        precondition(stored.correction(for: base, cameraID: "wide").applied(to: fitted.fit).optics == optics)
        let collapsed = Array(repeating: marks[0], count: marks.count)
        precondition(FusionCalibration.opticalMeasurement(rear: base.rear, thermal: base.thermal,
                                                          rearPoints: visible, thermalPoints: collapsed, mirror: base.mirror) == nil)
        print(String(format: "Held-out synthetic lens calibration max %.2f px, similarity-only %.2f px", maxError, linearError))
    }

    private static func verifyMeasurementStatistics() {
        let size = FusionImageSize(width: 5, height: 5)
        var payload = Data([1])
        func append(_ value: UInt32) {
            let bytes = (0...3).map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) }
            payload.append(contentsOf: bytes)
        }
        for value in [4, size.width, size.height, size.width * size.height * 4] { append(UInt32(value)) }
        payload.append(Data(repeating: 0, count: 10))
        payload.append(contentsOf: [0xff, 0xd8, 0xff, 0xd9])
        for index in 0..<25 { append((index == 0 ? Float.nan : Float(index)).bitPattern) }
        let data = ThermalSnapshot(payload: payload)!
        let origin = FusionPixel(x: 0, y: 0), last = FusionPixel(x: 4, y: 4)
        precondition(data.statistics(for: .point, selection: .init(origin)) == nil)
        precondition(data.statistics(for: .point, selection: .init(last))?.average == 24)
        precondition(data.statistics(for: .line, selection: .init(origin, last)) ==
                     ThermalStatistics(minimum: 6, average: 15, maximum: 24, hottest: last, count: 4))
        let a = FusionPixel(x: 1, y: 1), b = FusionPixel(x: 3, y: 2)
        let box = ThermalStatistics(minimum: 6, average: 9.5, maximum: 13, hottest: b, count: 6)
        precondition(data.statistics(for: .area, selection: .init(b, a)) == box)
        precondition(data.statistics(for: .full, selection: nil) ==
                     ThermalStatistics(minimum: 1, average: 12.5, maximum: 24, hottest: last, count: 24))
        precondition(data.statistics(for: .area, selection: .init(a, FusionPixel(x: 6, y: 1))) == nil)
        let rotation = ThermalOrientation.counterclockwise
        let visible = rotation.displayPixel(b, in: size)
        precondition(rotation.sourcePixel(visible, in: size) == b)
        print("Point, line, area and all-frame radiometric statistics passed, including invalid samples")
    }

    private static func verifyPhotographedPreset() {
        // Coordinate pairs from the photographed 387×290 viewports, not the physical sensor.
        let points: [(heatX: Double, heatY: Double, rearX: Double, rearY: Double)] = [
            (245, 13.5, 279.9, 60.5), (241.5, 45, 265.9, 83.4), (70.9, 264, 144, 243),
            (267, 245.1, 283.5, 225.3), (244, 248, 264, 230.8),
            (262.1, 37.5, 294.7, 76.8), (253.8, 66.7, 275.9, 97.6), (83, 281, 152, 256),
            (279, 264.9, 288.8, 241.8), (254.4, 268.7, 268.4, 247.7),
            (275.6, 5.6, 303.8, 50.9), (260.6, 34, 280, 72.1), (103.4, 249.3, 169, 228.2),
            (287.5, 228.5, 295.8, 213.6), (258, 231.6, 276, 218), (313, 233.3, 319, 220.1),
            (55.3, 203, 134.8, 191),
        ]
        func errors(_ fit: FusionCalibration) -> [Double] {
            let map = FusionTransform(fit)
            return points.map { point in
                let sensor = CGPoint(x: 120 - (point.heatY - 145) * 320 / 387,
                                     y: 160 + (point.heatX - 193.5) * 320 / 387)
                let rear = CGPoint(x: point.rearX * 640 / 387, y: 240 + (point.rearY - 145) * 640 / 387)
                let fitted = map.project(sensor)
                return hypot(fitted.x - rear.x, fitted.y - rear.y)
            }.sorted()
        }
        func p90(_ values: [Double]) -> Double {
            let i = Double(values.count - 1) * 0.9
            let j = Int(i)
            return values[j] + (values[j + 1] - values[j]) * (i - Double(j))
        }
        let current = p90(errors(FusionMountDistance.room.fit))
        let previous = p90(errors(FusionCalibration.thirteenInchLegacyNearMount))
        precondition(current < 13 && current < previous / 5)
        for distance in FusionMountDistance.allCases {
            let map = FusionTransform(distance.fit)
            let crop = FusionCrop.intersection(map)!
            precondition(FusionCrop.contains(crop, in: map))
        }
        print(String(format: "Photographed room P90 %.2f px, previous near preset %.2f px at 640 px width", current, previous))
    }

    private static func verifyFollowingJPEG() {
        let first: [UInt8] = [0xff, 0xd8, 0xff, 0xda, 0, 2, 0x11, 0xff, 0xd9]
        let second: [UInt8] = [0xff, 0xd8, 0xff, 0xda, 0, 2, 0x22, 0xff, 0xd9]
        var assembler = UVCJPEGAssembler()
        let firstRead: [UInt8] = [2, 0x80] + first + [2, 0x81] + Array(second.prefix(7))
        precondition(firstRead.withUnsafeBytes { assembler.consume($0) } == Data(first))
        precondition(assembler.followingJPEGStarts == 1 && assembler.framesWithPayloadTail == 0)
        let secondRead: [UInt8] = [2, 0x81] + Array(second.suffix(2)) + [0, 0x37]
        precondition(secondRead.withUnsafeBytes { assembler.consume($0) } == Data(second))
        precondition(assembler.followingJPEGStarts == 1 && assembler.framesWithPayloadTail == 1)
        precondition(assembler.firstPayloadTail == [0x37] && assembler.firstPayloadTailOffset == 1)
        print("Adjacent UVC JPEG start remains decodable and is distinguished from an unknown trailer")
    }

    private static func verifyManualAlignment(far: FusionCalibration, near: FusionCalibration) {
        let room = FusionCalibration.thirteenInchLegacyRoomMount
        let junction = CGPoint(x: 174.74, y: 188.63)
        let target = CGPoint(x: 416.37, y: 161.44)
        let position = FusionTransform(room).project(junction)
        precondition(hypot(position.x - target.x, position.y - target.y) < 2)
        let oldPosition = FusionTransform(FusionCalibration.thirteenInchPreviousRoomMount).project(junction)
        precondition(oldPosition.x - target.x > 90, "The indoor pose must not reuse the foreground translation")
        let toe = FusionTransform(near).project(CGPoint(x: 65.38, y: 89.53))
        precondition(hypot(toe.x - 365.5, toe.y - 357.5) < 2)
        precondition(FusionMountDistance.far.previousFits.contains(far) && FusionMountDistance.near.previousFits.contains(near))
        let adjustment = FusionAdjustment(horizontal: -0.025, vertical: 0.0375, scale: 1, rotation: 0)
        var saved = FusionManualAdjustments()
        saved.save(adjustment, for: room, cameraID: "wide")
        let loaded = FusionManualAdjustments.parse(saved.code)
        precondition(loaded.correction(for: room, cameraID: "wide") == adjustment)
        precondition(loaded.correction(for: room, cameraID: "other") == FusionAdjustment())
        precondition(FusionMountDistance.room.presetBase(using: loaded, cameraID: "wide") == room)
        precondition(FusionMountDistance.room.presetBase(using: loaded, cameraID: "other") == FusionMountDistance.room.fit)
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
