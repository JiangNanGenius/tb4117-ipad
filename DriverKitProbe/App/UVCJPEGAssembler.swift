import Foundation

/// Reassembles JPEG from one TB-4117 bulk video payload at a time.
struct UVCJPEGAssembler {
    struct Completed {
        let jpeg: Data
        let receivedAt: Double
    }

    private enum State {
        case search, markerPrefix, marker, lengthHigh, lengthLow, segment, scan, scanMarker
    }

    private static let maxFrameSize = 512 * 1024

    private var state = State.search
    private var frame = Data()
    private var hasPrefix = false
    private var segmentRemaining = 0
    private var marker: UInt8 = 0
    private var hasScan = false
    private var frameID: UInt8?
    private var payloadTime = 0.0
    private var prefixTime = 0.0
    private var frameTime = 0.0

    private(set) var invalidHeaders = 0
    private(set) var discardedFrames = 0
    private(set) var deviceErrorFlags = 0
    private(set) var timestampedPayloads = 0
    private(set) var followingJPEGStarts = 0
    private(set) var framesWithPayloadTail = 0
    private(set) var largestPayloadTail = 0
    private(set) var firstPayloadTail: [UInt8] = []
    private(set) var firstPayloadTailOffset = 0

    mutating func consume(_ payload: UnsafeRawBufferPointer) -> Data? {
        consume(payload, receivedAt: 0)?.jpeg
    }

    mutating func consume(_ payload: UnsafeRawBufferPointer, receivedAt: Double) -> Completed? {
        guard payload.count >= 2, Int(payload[0]) >= 2, Int(payload[0]) <= payload.count else {
            invalidHeaders += 1
            abandonFrame(prefix: false)
            return nil
        }

        let headerSize = Int(payload[0])
        let flags = payload[1]
        payloadTime = receivedAt
        if headerSize >= 6 && flags & 0x04 != 0 { timestampedPayloads += 1 }
        if flags & 0x40 != 0 {
            // Some firmware marks useful payloads as erroneous. Validate the JPEG itself.
            deviceErrorFlags += 1
        }
        let nextFrameID = flags & 1
        if let frameID, frameID != nextFrameID, payload.count - headerSize >= 2,
           payload[headerSize] == 0xff, payload[headerSize + 1] == 0xd8 {
            abandonFrame(prefix: false)
        }
        frameID = nextFrameID

        var latest: Completed?
        for index in headerSize..<payload.count {
            if let complete = ingest(payload[index]) {
                latest = complete
                let tail = payload[(index + 1)...]
                if let nonzero = tail.firstIndex(where: { $0 != 0 }) {
                    // Some reads contain the next two-byte UVC header and JPEG start together.
                    if tail.endIndex - nonzero >= 4, tail[nonzero] == 2, tail[nonzero + 1] & 0xfc == 0x80,
                       tail[nonzero + 2] == 0xff, tail[nonzero + 3] == 0xd8 {
                        followingJPEGStarts += 1
                        continue
                    }
                    framesWithPayloadTail += 1
                    largestPayloadTail = max(largestPayloadTail, tail.count)
                    if firstPayloadTail.isEmpty {
                        firstPayloadTailOffset = nonzero - tail.startIndex
                        firstPayloadTail = Array(tail[nonzero...].prefix(16))
                    }
                }
            }
        }
        return latest
    }

    private mutating func ingest(_ byte: UInt8) -> Completed? {
        if state == .search {
            if hasPrefix && byte == 0xd8 {
                beginFrame(at: prefixTime)
            } else {
                hasPrefix = byte == 0xff
                if hasPrefix { prefixTime = payloadTime }
            }
            return nil
        }
        if frame.count >= Self.maxFrameSize {
            abandonFrame(prefix: byte == 0xff)
            return nil
        }

        frame.append(byte)
        switch state {
        case .markerPrefix:
            if byte == 0xff {
                state = .marker
            } else {
                abandonFrame(prefix: false)
            }
        case .marker:
            return handleMarker(byte)
        case .lengthHigh:
            segmentRemaining = Int(byte) << 8
            state = .lengthLow
        case .lengthLow:
            segmentRemaining += Int(byte)
            guard segmentRemaining >= 2 else {
                abandonFrame(prefix: byte == 0xff)
                return nil
            }
            segmentRemaining -= 2
            if segmentRemaining == 0 {
                finishSegment()
            } else {
                state = .segment
            }
        case .segment:
            segmentRemaining -= 1
            if segmentRemaining == 0 {
                finishSegment()
            }
        case .scan:
            if byte == 0xff {
                state = .scanMarker
            }
        case .scanMarker:
            if byte == 0x00 || (0xd0...0xd7).contains(byte) {
                state = .scan
            } else {
                return handleMarker(byte)
            }
        case .search:
            break
        }
        return nil
    }

    private mutating func handleMarker(_ byte: UInt8) -> Completed? {
        switch byte {
        case 0xff: // Fill before the next marker.
            break
        case 0xd8: // New SOI after an incomplete frame.
            abandonFrame(prefix: false)
            beginFrame(at: payloadTime)
        case 0xd9:
            guard hasScan else {
                abandonFrame(prefix: false)
                return nil
            }
            let complete = Completed(jpeg: frame, receivedAt: frameTime)
            frame = Data()
            state = .search
            hasPrefix = false
            return complete
        case 0x01:
            state = .markerPrefix
        case 0xc0...0xfe:
            marker = byte
            state = .lengthHigh
        default:
            abandonFrame(prefix: false)
        }
        return nil
    }

    private mutating func beginFrame(at time: Double) {
        frame = Data([0xff, 0xd8])
        frameTime = time
        state = .markerPrefix
        hasPrefix = false
        hasScan = false
    }

    private mutating func abandonFrame(prefix: Bool) {
        if state != .search {
            discardedFrames += 1
        }
        frame.removeAll(keepingCapacity: true)
        state = .search
        hasPrefix = prefix
        if prefix { prefixTime = payloadTime }
    }

    private mutating func finishSegment() {
        if marker == 0xda {
            hasScan = true
            state = .scan
        } else {
            state = .markerPrefix
        }
    }
}
