import Foundation

public struct SSEEvent: Equatable, Sendable {
    public let id: String?
    public let event: String
    public let data: String
    public let retry: Int?

    public init(id: String? = nil, event: String = "message", data: String, retry: Int? = nil) {
        self.id = id
        self.event = event
        self.data = data
        self.retry = retry
    }
}

public enum SSEParserError: Error, LocalizedError, Equatable, Sendable {
    case eventTooLarge(limitBytes: Int)

    public var errorDescription: String? {
        switch self {
        case .eventTooLarge(let limit):
            return "SSE event exceeded the \(limit)-byte safety limit."
        }
    }
}

/// Incremental Server-Sent Events parser handling arbitrary UTF-8 chunk
/// boundaries, `\r\n` / `\n` / `\r` line endings, multi-line `data:` fields,
/// comments, `id:`, `event:`, `retry:`, and bounded event buffering.
public struct SSEParser: Sendable {
    public let maxEventBytes: Int
    public let maxIDBytes: Int
    public let maxEventNameBytes: Int

    /// Most recent `id:` value observed on the stream (including priming events without `data:`).
    public private(set) var lastID: String?
    /// Most recent `retry:` delay (milliseconds) observed on the stream (including priming events without `data:`).
    public private(set) var lastRetry: Int?

    private var lineBuffer: [UInt8] = []
    private var previousByteWasCR = false
    private var hasCheckedBOM = false
    private var bomBuffer: [UInt8] = []
    private var currentID: String?
    private var currentEvent: String?
    private var currentDataLines: [String] = []
    private var currentRetry: Int?
    private var currentEventBytes = 0

    public init(maxEventBytes: Int = 2 * 1024 * 1024, maxIDBytes: Int = 8 * 1024, maxEventNameBytes: Int = 256) {
        self.maxEventBytes = maxEventBytes
        self.maxIDBytes = maxIDBytes
        self.maxEventNameBytes = maxEventNameBytes
    }

    public mutating func feed(_ chunk: Data) throws -> [SSEEvent] {
        var events: [SSEEvent] = []
        var bytes: [UInt8]
        if !hasCheckedBOM {
            bomBuffer.append(contentsOf: chunk)
            if bomBuffer.count < 3 {
                // Only hold back bytes while they still match the UTF-8 BOM prefix.
                let prefixMatches = zip(bomBuffer, [0xEF, 0xBB, 0xBF]).allSatisfy(==)
                if prefixMatches {
                    return []
                }
                hasCheckedBOM = true
                bytes = bomBuffer
                bomBuffer.removeAll(keepingCapacity: false)
            } else {
                hasCheckedBOM = true
                if bomBuffer.prefix(3).elementsEqual([0xEF, 0xBB, 0xBF]) {
                    bytes = Array(bomBuffer.dropFirst(3))
                } else {
                    bytes = bomBuffer
                }
                bomBuffer.removeAll(keepingCapacity: false)
            }
        } else {
            bytes = Array(chunk)
        }

        for byte in bytes {
            if previousByteWasCR {
                previousByteWasCR = false
                if byte == 0x0A { // CRLF already terminated the line
                    continue
                }
            }
            if byte == 0x0D { // CR
                previousByteWasCR = true
                if let event = try consumeLine() {
                    events.append(event)
                }
            } else if byte == 0x0A { // LF
                if let event = try consumeLine() {
                    events.append(event)
                }
            } else {
                lineBuffer.append(byte)
                if currentEventBytes + lineBuffer.count > maxEventBytes {
                    reset()
                    throw SSEParserError.eventTooLarge(limitBytes: maxEventBytes)
                }
            }
        }
        return events
    }

    public mutating func feed(byte: UInt8) throws -> SSEEvent? {
        let events = try feed(Data([byte]))
        return events.first
    }

    /// Discards any incomplete event lacking a terminating blank line per WHATWG SSE §9.2.6.
    public mutating func finish() throws -> [SSEEvent] {
        bomBuffer.removeAll(keepingCapacity: false)
        lineBuffer.removeAll(keepingCapacity: false)
        previousByteWasCR = false
        currentEvent = nil
        currentDataLines.removeAll(keepingCapacity: false)
        currentRetry = nil
        currentEventBytes = 0
        return []
    }

    public mutating func reset() {
        lineBuffer.removeAll(keepingCapacity: false)
        previousByteWasCR = false
        hasCheckedBOM = false
        bomBuffer.removeAll(keepingCapacity: false)
        currentID = nil
        currentEvent = nil
        currentDataLines.removeAll(keepingCapacity: false)
        currentRetry = nil
        currentEventBytes = 0
        lastID = nil
        lastRetry = nil
    }

    private mutating func consumeLine() throws -> SSEEvent? {
        let bytes = lineBuffer
        lineBuffer.removeAll(keepingCapacity: true)
        if bytes.isEmpty {
            return dispatchEvent()
        }
        let line = String(decoding: bytes, as: UTF8.self)
        if line.hasPrefix(":") {
            return nil // SSE comment / keep-alive
        }
        let field: String
        let value: String
        if let colon = line.firstIndex(of: ":") {
            field = String(line[..<colon])
            let after = line.index(after: colon)
            var rawValue = String(line[after...])
            if rawValue.hasPrefix(" ") {
                rawValue.removeFirst()
            }
            value = rawValue
        } else {
            field = line
            value = ""
        }

        switch field {
        case "data":
            currentEventBytes += value.utf8.count + 1
            if currentEventBytes > maxEventBytes {
                reset()
                throw SSEParserError.eventTooLarge(limitBytes: maxEventBytes)
            }
            currentDataLines.append(value)
        case "event":
            let clamped = value.utf8.count > maxEventNameBytes
                ? String(decoding: value.utf8.prefix(maxEventNameBytes), as: UTF8.self)
                : value
            currentEventBytes += clamped.utf8.count
            if currentEventBytes > maxEventBytes {
                reset()
                throw SSEParserError.eventTooLarge(limitBytes: maxEventBytes)
            }
            currentEvent = clamped
        case "id":
            if !value.contains("\0") {
                if value.utf8.count > maxIDBytes {
                    reset()
                    throw SSEParserError.eventTooLarge(limitBytes: maxEventBytes)
                }
                currentID = value
                lastID = value
            }
        case "retry":
            if !value.isEmpty, value.utf8.allSatisfy({ (48...57).contains($0) }), let millis = Int(value), millis >= 0 {
                currentRetry = millis
                lastRetry = millis
            }
        default:
            break
        }
        return nil
    }

    private mutating func dispatchEvent() -> SSEEvent? {
        defer {
            currentEvent = nil
            currentDataLines.removeAll(keepingCapacity: true)
            currentRetry = nil
            currentEventBytes = 0
        }
        guard !currentDataLines.isEmpty else {
            return nil
        }
        let eventName = (currentEvent?.isEmpty == false) ? currentEvent! : "message"
        return SSEEvent(
            id: currentID,
            event: eventName,
            data: currentDataLines.joined(separator: "\n"),
            retry: currentRetry
        )
    }
}
