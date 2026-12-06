import Foundation

enum ThermalSamplingMode: String, CaseIterable, Sendable {
    case point = "点"
    case line = "线"
    case area = "区域"
    case full = "全画面"

    var instruction: String {
        switch self {
        case .point: "点按热像读取该处温度。"
        case .line: "在热像上拖出一条测温线。"
        case .area: "在热像上拖出测温区域。"
        case .full: "统计本次快照的全部有效测温点。"
        }
    }
}

struct ThermalSampleSelection: Equatable, Sendable {
    let start: FusionPixel
    let end: FusionPixel

    init(_ start: FusionPixel, _ end: FusionPixel? = nil) {
        self.start = start
        self.end = end ?? start
    }
}

struct ThermalStatistics: Equatable, Sendable {
    let minimum: Float
    let average: Float
    let maximum: Float
    let hottest: FusionPixel
    let count: Int
}

struct ThermalSnapshot: Sendable {
    let jpeg: Data
    let width: Int
    let height: Int
    let temperatures: [Float]
    let minimum: Float
    let maximum: Float
    let average: Float
    let maximumPixel: FusionPixel
    private let validCount: Int

    init?(payload: Data) {
        guard payload.count >= 27, payload[payload.startIndex] == 1 else { return nil }
        let jpegSize = Int(Self.word(payload, at: 1))
        let width = Int(Self.word(payload, at: 5))
        let height = Int(Self.word(payload, at: 9))
        let dataSize = Int(Self.word(payload, at: 13))
        guard (1...640).contains(width), (1...640).contains(height),
              jpegSize >= 4, jpegSize <= payload.count - 27,
              dataSize == width * height * 4, dataSize <= payload.count - 27 - jpegSize else {
            return nil
        }

        let jpegStart = payload.startIndex + 27
        let thermalStart = jpegStart + jpegSize
        guard payload[jpegStart] == 0xff, payload[jpegStart + 1] == 0xd8 else { return nil }

        var values: [Float] = []
        values.reserveCapacity(width * height)
        var low = Float.infinity
        var high = -Float.infinity
        var highIndex = 0
        var sum = 0.0
        var valid = 0
        for offset in stride(from: 27 + jpegSize, to: 27 + jpegSize + dataSize, by: 4) {
            let value = Float(bitPattern: Self.word(payload, at: offset))
            let usable = value.isFinite && (-80...1500).contains(value)
            values.append(usable ? value : .nan)
            if usable {
                low = min(low, value)
                if value > high {
                    high = value
                    highIndex = values.count - 1
                }
                sum += Double(value)
                valid += 1
            }
        }
        guard valid * 10 >= width * height * 9 else { return nil }

        self.jpeg = Data(payload[jpegStart..<thermalStart])
        self.width = width
        self.height = height
        self.temperatures = values
        self.minimum = low
        self.maximum = high
        self.maximumPixel = FusionPixel(x: highIndex % width, y: highIndex / width)
        self.average = Float(sum / Double(valid))
        self.validCount = valid
    }

    func sample(x: Int, y: Int) -> Float? {
        guard (0..<width).contains(x), (0..<height).contains(y) else { return nil }
        let value = temperatures[y * width + x]
        return value.isFinite ? value : nil
    }

    func statistics(for mode: ThermalSamplingMode, selection: ThermalSampleSelection?) -> ThermalStatistics? {
        if mode == .full {
            return ThermalStatistics(minimum: minimum, average: average, maximum: maximum, hottest: maximumPixel, count: validCount)
        }
        guard let selection, contains(selection.start), contains(selection.end) else { return nil }
        let start = selection.start, end = selection.end
        var minimum = Float.infinity, maximum = -Float.infinity, sum = 0.0, valid = 0
        var hottest = start
        func accumulate(_ x: Int, _ y: Int) {
            guard let temperature = sample(x: x, y: y) else { return }
            if temperature > maximum {
                maximum = temperature
                hottest = FusionPixel(x: x, y: y)
            }
            minimum = min(minimum, temperature)
            sum += Double(temperature)
            valid += 1
        }
        switch mode {
        case .point:
            accumulate(start.x, start.y)
        case .line:
            let dx = end.x - start.x, dy = end.y - start.y
            let steps = max(abs(dx), abs(dy))
            for step in 0...steps {
                let fraction = Double(step) / Double(max(1, steps))
                accumulate(Int((Double(start.x) + Double(dx) * fraction).rounded()),
                           Int((Double(start.y) + Double(dy) * fraction).rounded()))
            }
        case .area:
            for y in min(start.y, end.y)...max(start.y, end.y) {
                for x in min(start.x, end.x)...max(start.x, end.x) { accumulate(x, y) }
            }
        case .full:
            break
        }
        guard valid > 0 else { return nil }
        return ThermalStatistics(minimum: minimum, average: Float(sum / Double(valid)), maximum: maximum,
                                 hottest: hottest, count: valid)
    }

    private func contains(_ pixel: FusionPixel) -> Bool {
        (0..<width).contains(pixel.x) && (0..<height).contains(pixel.y)
    }

    func csv() -> Data {
        var output = "x,y,temperature_c\n"
        for (index, temperature) in temperatures.enumerated() where temperature.isFinite {
            output += "\(index % width),\(index / width),\(temperature)\n"
        }
        return Data(output.utf8)
    }

    private static func word(_ data: Data, at offset: Int) -> UInt32 {
        let start = data.startIndex + offset
        return UInt32(data[start]) |
            (UInt32(data[start + 1]) << 8) |
            (UInt32(data[start + 2]) << 16) |
            (UInt32(data[start + 3]) << 24)
    }
}
