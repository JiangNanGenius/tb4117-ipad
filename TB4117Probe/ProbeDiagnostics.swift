import AVFoundation
import Foundation

struct CameraChoice: Identifiable {
    let id: String
    let name: String
}

struct FrameRateChoice: Identifiable {
    let duration: CMTime

    var id: String { "\(duration.value)/\(duration.timescale)" }
    var title: String { fpsLabel(1 / duration.seconds) }
}

struct InputMode: Identifiable {
    let id: Int
    let width: Int32
    let height: Int32
    let subtype: FourCharCode
    let ranges: [String]
    let rates: [FrameRateChoice]

    init(index: Int, format: AVCaptureDevice.Format) {
        id = index
        let description = format.formatDescription
        let dimensions = CMVideoFormatDescriptionGetDimensions(description)
        width = dimensions.width
        height = dimensions.height
        subtype = CMFormatDescriptionGetMediaSubType(description)
        let supported = format.videoSupportedFrameRateRanges
        ranges = supported.map { range in
            if range.minFrameRate == range.maxFrameRate {
                return fpsLabel(range.maxFrameRate)
            }
            return "\(fpsLabel(range.minFrameRate))–\(fpsLabel(range.maxFrameRate))"
        }

        let candidates = supported.flatMap { [$0.minFrameDuration, $0.maxFrameDuration] }
            + [CMTime(value: 1, timescale: 25), CMTime(value: 1, timescale: 30)].filter {
                Self.supports($0, in: supported)
            }
        var durations: [CMTime] = []
        for candidate in candidates where candidate.isNumeric && candidate.seconds > 0 {
            if !durations.contains(where: { CMTimeCompare($0, candidate) == 0 }) {
                durations.append(candidate)
            }
        }
        rates = durations.sorted { CMTimeCompare($0, $1) > 0 }.map(FrameRateChoice.init(duration:))
    }

    static func supports(_ duration: CMTime, in ranges: [AVFrameRateRange]) -> Bool {
        ranges.contains {
            CMTimeCompare($0.minFrameDuration, duration) <= 0
                && CMTimeCompare(duration, $0.maxFrameDuration) <= 0
        }
    }

    var title: String { "#\(id + 1)  \(width)×\(height)  \(fourCC(subtype))" }
    var rangeLabel: String { ranges.isEmpty ? "未公布帧率范围" : ranges.joined(separator: ", ") + " fps" }
}

struct OutputReading {
    let width: Int
    let height: Int
    let subtype: FourCharCode
    let fps: Double?
    let dropped: Int

    var formatLabel: String { "\(width)×\(height)  \(fourCC(subtype))" }
    var rateLabel: String { fps.map { "\(fpsLabel($0)) fps" } ?? "测量中" }
}

struct CaptureState {
    var status = "正在检查相机权限"
    var needsSettings = false
    var cameras: [CameraChoice] = []
    var selectedCamera: CameraChoice?
    var modes: [InputMode] = []
    var selectedMode: InputMode?
    var selectedRate: FrameRateChoice?
    var activeMode: InputMode?
    var activeRate = "—"
    var availableOutputs: [FourCharCode] = []
    var acceptsModeChanges = false
}

struct ModeObservation: Identifiable {
    let id = UUID()
    let time = Date()
    let camera: String
    let input: String
    let output: String
    let verdict: String

    var summary: String { "\(camera) | \(input) | \(output) | \(verdict)" }
}

func fourCC(_ code: FourCharCode) -> String {
    let bytes = [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: code >> $0) }
    let hex = String(format: "0x%08X", code)
    guard bytes.allSatisfy({ (32...126).contains($0) }) else { return hex }
    return "'\(String(decoding: bytes, as: UTF8.self))' (\(hex))"
}

func fpsLabel(_ value: Double) -> String {
    value.formatted(.number.precision(.fractionLength(0...3)).locale(Locale(identifier: "en_US_POSIX")))
}
