import Foundation

struct ThermalSnapshot: Sendable {
    let jpeg: Data
    let width: Int
    let height: Int
    let temperatures: [Float]
    let minimum: Float
    let maximum: Float
    let average: Float
    let maximumPixel: FusionPixel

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
    }

    func sample(x: Int, y: Int) -> Float? {
        guard (0..<width).contains(x), (0..<height).contains(y) else { return nil }
        let value = temperatures[y * width + x]
        return value.isFinite ? value : nil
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
