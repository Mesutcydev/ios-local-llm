import Foundation
import os

// MARK: - Metal4CancellationToken

/// Thread-safe cooperative cancellation signal shared across weight packing,
/// model loading, prefill, and token generation.
final class Metal4CancellationToken: @unchecked Sendable {
    private struct State {
        var cancelled = false
        var handlers: [@Sendable () -> Void] = []
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    var isCancelled: Bool {
        state.withLock { $0.cancelled }
    }

    func cancel() {
        let callbacks: [@Sendable () -> Void] = state.withLock { s in
            guard !s.cancelled else { return [] }
            s.cancelled = true
            let pending = s.handlers
            s.handlers.removeAll()
            return pending
        }
        for callback in callbacks {
            callback()
        }
    }

    func onCancel(_ handler: @escaping @Sendable () -> Void) {
        let invokeImmediately: Bool = state.withLock { s in
            if s.cancelled { return true }
            s.handlers.append(handler)
            return false
        }
        if invokeImmediately {
            handler()
        }
    }

    func throwIfCancelled() throws {
        if isCancelled || Task.isCancelled {
            throw CancellationError()
        }
    }
}

// MARK: - GGML / GGUF public format types

/// Subset of public GGML tensor quantization types encountered in GGUF v2/v3
/// models, with their block sizes and byte widths from the public GGUF spec.
enum GGUFTensorType: UInt32, Codable, Equatable, Hashable, Sendable {
    case f32 = 0
    case f16 = 1
    case q4_0 = 2
    case q4_1 = 3
    case q5_0 = 6
    case q5_1 = 7
    case q8_0 = 8
    case q8_1 = 9
    case q2_K = 10
    case q3_K = 11
    case q4_K = 12
    case q5_K = 13
    case q6_K = 14
    case q8_K = 15
    case bf16 = 30

    var canonicalName: String {
        switch self {
        case .f32: return "f32"
        case .f16: return "f16"
        case .q4_0: return "q4_0"
        case .q4_1: return "q4_1"
        case .q5_0: return "q5_0"
        case .q5_1: return "q5_1"
        case .q8_0: return "q8_0"
        case .q8_1: return "q8_1"
        case .q2_K: return "q2_k"
        case .q3_K: return "q3_k"
        case .q4_K: return "q4_k"
        case .q5_K: return "q5_k"
        case .q6_K: return "q6_k"
        case .q8_K: return "q8_k"
        case .bf16: return "bf16"
        }
    }

    var blockElements: Int {
        switch self {
        case .f32, .f16, .bf16: return 1
        case .q4_0, .q4_1, .q5_0, .q5_1, .q8_0, .q8_1: return 32
        case .q2_K, .q3_K, .q4_K, .q5_K, .q6_K, .q8_K: return 256
        }
    }

    var blockBytes: Int {
        switch self {
        case .f32: return 4
        case .f16, .bf16: return 2
        case .q4_0: return 18
        case .q4_1: return 20
        case .q5_0: return 22
        case .q5_1: return 24
        case .q8_0: return 34
        case .q8_1: return 36
        case .q2_K: return 84
        case .q3_K: return 110
        case .q4_K: return 144
        case .q5_K: return 176
        case .q6_K: return 210
        case .q8_K: return 292
        }
    }

    func byteLength(elementCount: UInt64) -> UInt64? {
        let block = UInt64(blockElements)
        guard elementCount > 0, block > 0, elementCount % block == 0 else { return nil }
        let blocks = elementCount / block
        let (bytes, overflow) = blocks.multipliedReportingOverflow(by: UInt64(blockBytes))
        return overflow ? nil : bytes
    }
}

struct GGUFTensorDescriptor: Equatable, Sendable {
    let name: String
    let dimensions: [UInt64]
    let rawType: UInt32
    let relativeOffset: UInt64
    let byteLength: UInt64?

    var tensorType: GGUFTensorType? {
        GGUFTensorType(rawValue: rawType)
    }

    var elementCount: UInt64 {
        guard !dimensions.isEmpty else { return 0 }
        var total: UInt64 = 1
        for dim in dimensions {
            guard dim > 0 else { return 0 }
            let (prod, overflow) = total.multipliedReportingOverflow(by: dim)
            if overflow { return 0 }
            total = prod
        }
        return total
    }
}

enum GGUFMetadataValue: Equatable, Sendable {
    case uint8(UInt8)
    case int8(Int8)
    case uint16(UInt16)
    case int16(Int16)
    case uint32(UInt32)
    case int32(Int32)
    case float32(Float)
    case bool(Bool)
    case string(String)
    case uint64(UInt64)
    case int64(Int64)
    case float64(Double)
    case intArray([Int])
    case skippedArray(count: UInt64)

    var intValue: Int? {
        switch self {
        case let .uint8(v): return Int(v)
        case let .int8(v): return Int(v)
        case let .uint16(v): return Int(v)
        case let .int16(v): return Int(v)
        case let .uint32(v): return Int(v)
        case let .int32(v): return Int(v)
        case let .uint64(v): return v <= UInt64(Int.max) ? Int(v) : nil
        case let .int64(v): return Int(exactly: v)
        default: return nil
        }
    }

    var doubleValue: Double? {
        switch self {
        case let .float32(v): return Double(v)
        case let .float64(v): return v
        default: return intValue.map(Double.init)
        }
    }

    var stringValue: String? {
        if case let .string(v) = self { return v }
        return nil
    }

    var boolValue: Bool? {
        if case let .bool(v) = self { return v }
        return nil
    }

    var intArrayValue: [Int]? {
        if case let .intArray(v) = self { return v }
        return nil
    }
}

struct GGUFModelSummary: Equatable, Sendable {
    let url: URL
    let fileSizeBytes: UInt64
    let version: UInt32
    let alignment: UInt64
    let tensorDataOffset: UInt64
    let metadata: [String: GGUFMetadataValue]
    let tensors: [GGUFTensorDescriptor]

    var architecture: String? {
        metadata["general.architecture"]?.stringValue
    }

    var generalType: String? {
        metadata["general.type"]?.stringValue
    }

    var isDFlashDrafter: Bool {
        architecture?.lowercased() == "dflash"
    }

    func architectureInt(_ suffix: String) -> Int? {
        guard let arch = architecture else { return nil }
        return metadata["\(arch).\(suffix)"]?.intValue
    }

    func architectureDouble(_ suffix: String) -> Double? {
        guard let arch = architecture else { return nil }
        return metadata["\(arch).\(suffix)"]?.doubleValue
    }

    var blockCount: Int? { architectureInt("block_count") }
    var embeddingLength: Int? { architectureInt("embedding_length") }
    var feedForwardLength: Int? { architectureInt("feed_forward_length") }
    var attentionHeadCount: Int? { architectureInt("attention.head_count") }
    var attentionKVHeadCount: Int? { architectureInt("attention.head_count_kv") }
    var attentionKeyLength: Int? { architectureInt("attention.key_length") }
    var convCacheWidth: Int? { architectureInt("shortconv.l_cache") }
    var slidingWindow: Int? { architectureInt("attention.sliding_window") }
    var ropeFreqBase: Double? { architectureDouble("rope.freq_base") }
    var normEpsilon: Double? { architectureDouble("attention.layer_norm_rms_epsilon") }

    // DFlash2 drafter-specific public GGUF metadata keys
    var dflashBlockSize: Int? { metadata["dflash.block_size"]?.intValue }
    var dflashSelectorRank: Int? { metadata["dflash.selector_rank"]?.intValue }
    var dflashSelectorTopK: Int? { metadata["dflash.selector_top_k"]?.intValue }
    var dflashTargetLayers: [Int]? { metadata["dflash.target_layers"]?.intArrayValue }
    var dflashMaskTokenID: Int? { metadata["tokenizer.ggml.mask_token_id"]?.intValue }

    /// Dominant quantization across layer weight matrices (ignoring norms and
    /// embeddings), used to decide Metal 4 Q4_0 eligibility.
    var dominantMatrixQuantization: String? {
        var counts: [String: Int] = [:]
        for tensor in tensors {
            guard tensor.dimensions.count >= 2,
                  tensor.name.hasPrefix("blk."),
                  let type = tensor.tensorType else { continue }
            counts[type.canonicalName, default: 0] += 1
        }
        return counts.max { lhs, rhs in
            lhs.value != rhs.value ? lhs.value < rhs.value : lhs.key > rhs.key
        }?.key
    }

    func tensor(named name: String) -> GGUFTensorDescriptor? {
        tensors.first { $0.name == name }
    }

    func absoluteFileOffset(for tensor: GGUFTensorDescriptor) -> UInt64? {
        let (sum, overflow) = tensorDataOffset.addingReportingOverflow(tensor.relativeOffset)
        return overflow ? nil : sum
    }
}

// MARK: - GGUFStructureInspector

enum GGUFInspectorError: Error, Equatable {
    case unreadableFile(String)
    case invalidMagic
    case unsupportedVersion(UInt32)
    case truncatedHeader
    case unsupportedMetadataType(UInt32)
    case invalidTensorLayout(String)

    func diagnosticText() -> String {
        switch self {
        case let .unreadableFile(path): return "Could not open GGUF file at \(path)."
        case .invalidMagic: return "File does not begin with the GGUF magic header."
        case let .unsupportedVersion(v): return "Unsupported GGUF version \(v)."
        case .truncatedHeader: return "GGUF header or tensor table is truncated."
        case let .unsupportedMetadataType(t): return "Unsupported GGUF metadata value type \(t)."
        case let .invalidTensorLayout(name): return "Invalid GGUF tensor layout for \(name)."
        }
    }
}

/// Pure-Foundation streaming GGUF v2/v3 header and tensor-table reader.
/// Reads metadata and tensor coordinates sequentially without mapping full
/// weight payloads into process RAM.
enum GGUFStructureInspector {

    private static let magicBytes: [UInt8] = [0x47, 0x47, 0x55, 0x46] // "GGUF"
    private static let maxStoredIntArrayLength: UInt64 = 256
    private static let maxStringBytes: UInt64 = 1_048_576
    private static let maxMetadataKVCount: UInt64 = 1_000_000
    private static let maxTensorCount: UInt64 = 1_000_000
    private static let maxAlignmentBytes: UInt64 = 1_048_576
    private static let maxNestedArrayDepth = 4

    static func inspect(url: URL, cancellation: Metal4CancellationToken? = nil) throws -> GGUFModelSummary {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let fileSizeNum = attrs[.size] as? NSNumber else {
            throw GGUFInspectorError.unreadableFile(url.path)
        }
        let fileSize = fileSizeNum.uint64Value
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            throw GGUFInspectorError.unreadableFile(url.path)
        }
        defer { try? handle.close() }

        var cursor = StreamCursor(handle: handle, fileSize: fileSize)
        let magic = try cursor.readBytes(count: 4)
        guard Array(magic) == magicBytes else {
            throw GGUFInspectorError.invalidMagic
        }
        let version = try cursor.readUInt32()
        guard version == 2 || version == 3 else {
            throw GGUFInspectorError.unsupportedVersion(version)
        }
        let tensorCount = try cursor.readUInt64()
        let kvCount = try cursor.readUInt64()
        guard tensorCount <= maxTensorCount, kvCount <= maxMetadataKVCount else {
            throw GGUFInspectorError.truncatedHeader
        }

        var metadata: [String: GGUFMetadataValue] = [:]
        metadata.reserveCapacity(Int(min(kvCount, 256)))

        for idx in 0..<kvCount {
            if idx % 32 == 0 { try cancellation?.throwIfCancelled() }
            let key = try cursor.readString()
            let valueType = try cursor.readUInt32()
            let value = try readMetadataValue(
                type: valueType,
                cursor: &cursor,
                storeKey: shouldRetainKey(key),
                depth: 0,
                cancellation: cancellation
            )
            if let value {
                metadata[key] = value
            }
        }

        var tensors: [GGUFTensorDescriptor] = []
        tensors.reserveCapacity(Int(min(tensorCount, 2048)))
        for idx in 0..<tensorCount {
            if idx % 64 == 0 { try cancellation?.throwIfCancelled() }
            let name = try cursor.readString()
            let nDims = try cursor.readUInt32()
            guard nDims >= 1, nDims <= 8 else {
                throw GGUFInspectorError.invalidTensorLayout(name)
            }
            var dims: [UInt64] = []
            dims.reserveCapacity(Int(nDims))
            for _ in 0..<nDims {
                dims.append(try cursor.readUInt64())
            }
            let rawType = try cursor.readUInt32()
            let relativeOffset = try cursor.readUInt64()
            var elemCount: UInt64 = 1
            var dimsValid = true
            for dim in dims {
                guard dim > 0 else { dimsValid = false; break }
                let (p, overflow) = elemCount.multipliedReportingOverflow(by: dim)
                if overflow { dimsValid = false; break }
                elemCount = p
            }
            let byteLen = dimsValid
                ? GGUFTensorType(rawValue: rawType)?.byteLength(elementCount: elemCount)
                : nil
            tensors.append(GGUFTensorDescriptor(
                name: name,
                dimensions: dims,
                rawType: rawType,
                relativeOffset: relativeOffset,
                byteLength: byteLen
            ))
        }

        let rawAlignment = metadata["general.alignment"]?.intValue ?? 32
        guard rawAlignment >= 1,
              UInt64(rawAlignment) <= maxAlignmentBytes,
              (rawAlignment & (rawAlignment - 1)) == 0 else {
            throw GGUFInspectorError.truncatedHeader
        }
        let alignment = UInt64(rawAlignment)
        guard let tensorDataOffset = alignUpChecked(cursor.offset, to: alignment),
              tensorDataOffset <= fileSize else {
            throw GGUFInspectorError.truncatedHeader
        }

        // Verify every tensor payload coordinate fits inside the file on disk
        // so truncated downloads are rejected before packing begins.
        for tensor in tensors {
            let (start, startOverflow) = tensorDataOffset.addingReportingOverflow(tensor.relativeOffset)
            guard !startOverflow, start <= fileSize else {
                throw GGUFInspectorError.truncatedHeader
            }
            if let len = tensor.byteLength {
                let (end, endOverflow) = start.addingReportingOverflow(len)
                guard !endOverflow, end <= fileSize else {
                    throw GGUFInspectorError.truncatedHeader
                }
            }
        }

        return GGUFModelSummary(
            url: url,
            fileSizeBytes: fileSize,
            version: version,
            alignment: alignment,
            tensorDataOffset: tensorDataOffset,
            metadata: metadata,
            tensors: tensors
        )
    }

    /// Reads raw bytes for a tensor (or a slice of a tensor) without loading
    /// the rest of the GGUF file.
    static func readTensorBytes(
        from summary: GGUFModelSummary,
        tensor: GGUFTensorDescriptor,
        byteOffset: UInt64 = 0,
        byteCount: Int? = nil
    ) throws -> Data {
        guard let totalBytes = tensor.byteLength,
              let baseOffset = summary.absoluteFileOffset(for: tensor),
              byteOffset <= totalBytes else {
            throw GGUFInspectorError.invalidTensorLayout(tensor.name)
        }
        let availableInTensor = totalBytes - byteOffset
        let requested: UInt64
        if let byteCount {
            guard byteCount >= 0, UInt64(byteCount) <= availableInTensor else {
                throw GGUFInspectorError.invalidTensorLayout(tensor.name)
            }
            requested = UInt64(byteCount)
        } else {
            requested = availableInTensor
        }
        guard requested <= UInt64(Int.max) else {
            throw GGUFInspectorError.invalidTensorLayout(tensor.name)
        }
        let (start, startOverflow) = baseOffset.addingReportingOverflow(byteOffset)
        let (end, endOverflow) = start.addingReportingOverflow(requested)
        guard !startOverflow, !endOverflow, end <= summary.fileSizeBytes else {
            throw GGUFInspectorError.truncatedHeader
        }
        if requested == 0 { return Data() }
        guard let handle = try? FileHandle(forReadingFrom: summary.url) else {
            throw GGUFInspectorError.unreadableFile(summary.url.path)
        }
        defer { try? handle.close() }
        try handle.seek(toOffset: start)
        guard let data = try handle.read(upToCount: Int(requested)), UInt64(data.count) == requested else {
            throw GGUFInspectorError.truncatedHeader
        }
        return data
    }

    static func alignUp(_ value: UInt64, to alignment: UInt64) -> UInt64 {
        alignUpChecked(value, to: alignment) ?? value
    }

    static func alignUpChecked(_ value: UInt64, to alignment: UInt64) -> UInt64? {
        guard alignment > 1 else { return value }
        let rem = value % alignment
        if rem == 0 { return value }
        let (aligned, overflow) = value.addingReportingOverflow(alignment - rem)
        return overflow ? nil : aligned
    }

    /// Avoids retaining huge tokenizer token/merge arrays in memory while
    /// keeping every structural, architecture, and DFlash2 key.
    private static func shouldRetainKey(_ key: String) -> Bool {
        if key == "tokenizer.ggml.tokens"
            || key == "tokenizer.ggml.scores"
            || key == "tokenizer.ggml.token_type"
            || key == "tokenizer.ggml.merges" {
            return false
        }
        return true
    }

    private static func scalarWidth(_ valueType: UInt32) -> UInt64? {
        switch valueType {
        case 0, 1, 7: return 1
        case 2, 3: return 2
        case 4, 5, 6: return 4
        case 10, 11, 12: return 8
        default: return nil
        }
    }

    private static func readMetadataValue(
        type valueType: UInt32,
        cursor: inout StreamCursor,
        storeKey: Bool,
        depth: Int,
        cancellation: Metal4CancellationToken?
    ) throws -> GGUFMetadataValue? {
        switch valueType {
        case 0:
            let v = try cursor.readUInt8()
            return storeKey ? .uint8(v) : nil
        case 1:
            let v = Int8(bitPattern: try cursor.readUInt8())
            return storeKey ? .int8(v) : nil
        case 2:
            let v = try cursor.readUInt16()
            return storeKey ? .uint16(v) : nil
        case 3:
            let v = Int16(bitPattern: try cursor.readUInt16())
            return storeKey ? .int16(v) : nil
        case 4:
            let v = try cursor.readUInt32()
            return storeKey ? .uint32(v) : nil
        case 5:
            let v = Int32(bitPattern: try cursor.readUInt32())
            return storeKey ? .int32(v) : nil
        case 6:
            let v = Float(bitPattern: try cursor.readUInt32())
            return storeKey ? .float32(v) : nil
        case 7:
            let v = try cursor.readUInt8() != 0
            return storeKey ? .bool(v) : nil
        case 8:
            if storeKey {
                return .string(try cursor.readString())
            } else {
                try cursor.skipString()
                return nil
            }
        case 9:
            guard depth < maxNestedArrayDepth else {
                throw GGUFInspectorError.truncatedHeader
            }
            let elemType = try cursor.readUInt32()
            let count = try cursor.readUInt64()
            if storeKey, count <= maxStoredIntArrayLength,
               elemType == 0 || elemType == 1 || elemType == 2 || elemType == 3
                || elemType == 4 || elemType == 5 || elemType == 10 || elemType == 11 {
                var ints: [Int] = []
                ints.reserveCapacity(Int(count))
                for _ in 0..<count {
                    if let elem = try readMetadataValue(
                        type: elemType,
                        cursor: &cursor,
                        storeKey: true,
                        depth: depth + 1,
                        cancellation: cancellation
                    )?.intValue {
                        ints.append(elem)
                    }
                }
                return .intArray(ints)
            }
            if let width = scalarWidth(elemType) {
                let (bytes, overflow) = count.multipliedReportingOverflow(by: width)
                guard !overflow else { throw GGUFInspectorError.truncatedHeader }
                try cursor.skip(bytes: bytes)
            } else if elemType == 8 {
                for idx in 0..<count {
                    if idx % 1024 == 0 { try cancellation?.throwIfCancelled() }
                    try cursor.skipString()
                }
            } else {
                for idx in 0..<count {
                    if idx % 256 == 0 { try cancellation?.throwIfCancelled() }
                    _ = try readMetadataValue(
                        type: elemType,
                        cursor: &cursor,
                        storeKey: false,
                        depth: depth + 1,
                        cancellation: cancellation
                    )
                }
            }
            return storeKey ? .skippedArray(count: count) : nil
        case 10:
            let v = try cursor.readUInt64()
            return storeKey ? .uint64(v) : nil
        case 11:
            let v = Int64(bitPattern: try cursor.readUInt64())
            return storeKey ? .int64(v) : nil
        case 12:
            let v = Double(bitPattern: try cursor.readUInt64())
            return storeKey ? .float64(v) : nil
        default:
            throw GGUFInspectorError.unsupportedMetadataType(valueType)
        }
    }

    /// Buffered sequential reader over `FileHandle` so header/KV/tensor scans
    /// perform minimal syscalls and never retain full GGUF payloads.
    private struct StreamCursor {
        private let handle: FileHandle
        private let fileSize: UInt64
        private var buffer = Data()
        private var bufferStart: UInt64 = 0
        private var bufferPos: Int = 0
        private static let chunkBytes = 65_536

        var offset: UInt64 { bufferStart + UInt64(bufferPos) }

        init(handle: FileHandle, fileSize: UInt64) {
            self.handle = handle
            self.fileSize = fileSize
        }

        mutating func readBytes(count: Int) throws -> Data {
            guard count >= 0 else {
                throw GGUFInspectorError.truncatedHeader
            }
            let (endOffset, overflow) = offset.addingReportingOverflow(UInt64(count))
            guard !overflow, endOffset <= fileSize else {
                throw GGUFInspectorError.truncatedHeader
            }
            if count == 0 { return Data() }
            if bufferPos + count <= buffer.count {
                let slice = buffer.subdata(in: bufferPos..<(bufferPos + count))
                bufferPos += count
                return slice
            }
            var out = Data()
            out.reserveCapacity(count)
            var remaining = count
            while remaining > 0 {
                if bufferPos >= buffer.count {
                    try refill(minBytes: min(remaining, Self.chunkBytes))
                }
                let take = min(remaining, buffer.count - bufferPos)
                out.append(buffer.subdata(in: bufferPos..<(bufferPos + take)))
                bufferPos += take
                remaining -= take
            }
            return out
        }

        mutating func skip(bytes: UInt64) throws {
            let (target, overflow) = offset.addingReportingOverflow(bytes)
            guard !overflow, target <= fileSize else {
                throw GGUFInspectorError.truncatedHeader
            }
            let remainingInBuffer = UInt64(buffer.count - bufferPos)
            if bytes <= remainingInBuffer {
                bufferPos += Int(bytes)
                return
            }
            try handle.seek(toOffset: target)
            bufferStart = target
            bufferPos = 0
            buffer.removeAll(keepingCapacity: true)
        }

        mutating func readUInt8() throws -> UInt8 {
            let b = try readBytes(count: 1)
            return b[b.startIndex]
        }

        mutating func readUInt16() throws -> UInt16 {
            let b = try readBytes(count: 2)
            return UInt16(b[b.startIndex]) | (UInt16(b[b.startIndex + 1]) << 8)
        }

        mutating func readUInt32() throws -> UInt32 {
            let b = try readBytes(count: 4)
            let s = b.startIndex
            return UInt32(b[s])
                | (UInt32(b[s + 1]) << 8)
                | (UInt32(b[s + 2]) << 16)
                | (UInt32(b[s + 3]) << 24)
        }

        mutating func readUInt64() throws -> UInt64 {
            let lo = try readUInt32()
            let hi = try readUInt32()
            return UInt64(lo) | (UInt64(hi) << 32)
        }

        mutating func readString() throws -> String {
            let len = try readUInt64()
            guard len <= GGUFStructureInspector.maxStringBytes else {
                throw GGUFInspectorError.truncatedHeader
            }
            let data = try readBytes(count: Int(len))
            return String(decoding: data, as: UTF8.self)
        }

        mutating func skipString() throws {
            let len = try readUInt64()
            try skip(bytes: len)
        }

        private mutating func refill(minBytes: Int) throws {
            let current = offset
            let readSize = max(Self.chunkBytes, minBytes)
            try handle.seek(toOffset: current)
            guard let chunk = try handle.read(upToCount: readSize), !chunk.isEmpty else {
                throw GGUFInspectorError.truncatedHeader
            }
            buffer = chunk
            bufferStart = current
            bufferPos = 0
        }
    }
}

// MARK: - Clean-room GGML Q4_0 block codec

/// Pure MIT utilities for the public GGML Q4_0 block layout (32 symmetric
/// 4-bit weights per 18-byte block: 2-byte fp16 scale `d` + 16 packed nibble
/// bytes where low nibbles store indices 0..15 and high nibbles store 16..31).
enum GGUFQ40BlockCodec {
    static let blockElements = 32
    static let blockBytes = 18

    struct SplitQ40Matrix: Equatable, Sendable {
        /// Packed 4-bit nibbles, 8 elements per `UInt32` (low nibble first),
        /// shape `[rows, cols / 8]`.
        let packedCodes: [UInt32]
        /// Per-group IEEE 754 `Float16` scale bits (`UInt16`),
        /// shape `[rows, cols / 32]`.
        let scaleBits: [UInt16]
    }

    /// Splits raw GGML Q4_0 blocks into contiguous 32-bit nibble words and
    /// separate fp16 scale words for aligned GPU tensor buffers.
    static func splitBlocks(_ rawBlocks: Data) throws -> SplitQ40Matrix {
        guard rawBlocks.count % blockBytes == 0 else {
            throw GGUFInspectorError.invalidTensorLayout("Q4_0 byte length \(rawBlocks.count) is not a multiple of 18")
        }
        let blockCount = rawBlocks.count / blockBytes
        var codes = [UInt32](repeating: 0, count: blockCount * 4)
        var scales = [UInt16](repeating: 0, count: blockCount)

        rawBlocks.withUnsafeBytes { raw in
            guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            for b in 0..<blockCount {
                let base = b * blockBytes
                scales[b] = UInt16(ptr[base]) | (UInt16(ptr[base + 1]) << 8)

                // Low nibbles of bytes 2..17 are elements 0..15 -> words 0 & 1.
                var w0: UInt32 = 0
                var w1: UInt32 = 0
                // High nibbles of bytes 2..17 are elements 16..31 -> words 2 & 3.
                var w2: UInt32 = 0
                var w3: UInt32 = 0
                for j in 0..<8 {
                    let bLo = ptr[base + 2 + j]
                    let bHi = ptr[base + 10 + j]
                    let shift = UInt32(j * 4)
                    w0 |= UInt32(bLo & 0x0F) << shift
                    w1 |= UInt32(bHi & 0x0F) << shift
                    w2 |= UInt32(bLo >> 4) << shift
                    w3 |= UInt32(bHi >> 4) << shift
                }
                let wordBase = b * 4
                codes[wordBase] = w0
                codes[wordBase + 1] = w1
                codes[wordBase + 2] = w2
                codes[wordBase + 3] = w3
            }
        }
        return SplitQ40Matrix(packedCodes: codes, scaleBits: scales)
    }

    /// Dequantizes a split Q4_0 matrix back to `Float` (`w = d * (q - 8)`).
    static func dequantize(_ split: SplitQ40Matrix) -> [Float] {
        let blockCount = min(split.scaleBits.count, split.packedCodes.count / 4)
        var output = [Float](repeating: 0, count: blockCount * blockElements)
        for b in 0..<blockCount {
            let scale = Float(Float16(bitPattern: split.scaleBits[b]))
            let wordBase = b * 4
            let outBase = b * blockElements
            for wordIdx in 0..<4 {
                let word = split.packedCodes[wordBase + wordIdx]
                for nibbleIdx in 0..<8 {
                    let q = Int((word >> (nibbleIdx * 4)) & 0x0F)
                    output[outBase + wordIdx * 8 + nibbleIdx] = scale * Float(q - 8)
                }
            }
        }
        return output
    }

    /// Quantizes `Float` weights into symmetric Q4_0 split format (`d = maxAbsSigned / -8`).
    static func quantizeSymmetric(_ values: [Float]) throws -> SplitQ40Matrix {
        guard values.count % blockElements == 0 else {
            throw GGUFInspectorError.invalidTensorLayout("Weight count \(values.count) is not a multiple of 32")
        }
        let blockCount = values.count / blockElements
        var codes = [UInt32](repeating: 0, count: blockCount * 4)
        var scales = [UInt16](repeating: 0, count: blockCount)

        for b in 0..<blockCount {
            let base = b * blockElements
            var maxAbs: Float = 0
            var signedPeak: Float = 0
            for i in 0..<blockElements {
                let v = values[base + i]
                guard v.isFinite else { continue }
                let a = abs(v)
                if a > maxAbs {
                    maxAbs = a
                    signedPeak = v
                }
            }
            let d16 = Float16(signedPeak / -8.0)
            let d = Float(d16)
            let safeScale = d.isFinite ? d : 0
            scales[b] = safeScale == 0 ? 0 : d16.bitPattern
            let invD = safeScale != 0 ? (1.0 / safeScale) : 0

            let wordBase = b * 4
            for wordIdx in 0..<4 {
                var word: UInt32 = 0
                for nibbleIdx in 0..<8 {
                    let raw = values[base + wordIdx * 8 + nibbleIdx]
                    let v = raw.isFinite ? raw : 0
                    let qFloat = (safeScale != 0 ? (v * invD + 8.0) : 8.0).rounded(.toNearestOrEven)
                    let clamped = qFloat.isFinite ? max(0, min(15, Int(qFloat))) : 8
                    word |= UInt32(clamped) << UInt32(nibbleIdx * 4)
                }
                codes[wordBase + wordIdx] = word
            }
        }
        return SplitQ40Matrix(packedCodes: codes, scaleBits: scales)
    }
}

// MARK: - Packed weight cache & on-device conversion pipeline

/// Source file identity used to invalidate cached `.bin` files when the
/// underlying GGUF is replaced or updated on disk.
struct Metal4SourceFingerprint: Codable, Equatable, Sendable {
    let filename: String
    let byteSize: UInt64
    let modifiedTimestamp: TimeInterval

    static func measure(url: URL) throws -> Metal4SourceFingerprint {
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return Metal4SourceFingerprint(
            filename: url.lastPathComponent,
            byteSize: size,
            modifiedTimestamp: mtime.rounded()
        )
    }
}

/// Companion manifest stored beside pre-packed or on-device-converted `.bin`
/// artifacts so cache lookups are O(1) and corruption-resistant.
struct Metal4PackedArtifactManifest: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1

    let schemaVersion: Int
    let layoutIdentifier: String
    let layoutVersion: Int
    let architecture: String
    let sourceTarget: Metal4SourceFingerprint
    let sourceDraft: Metal4SourceFingerprint?
    let sourceVision: Metal4SourceFingerprint?
    let packedTargetFilename: String
    let packedDraftFilename: String?
    let packedVisionFilename: String?
    let totalPackedBytes: UInt64
    let origin: ArtifactOrigin

    enum ArtifactOrigin: String, Codable, Equatable, Sendable {
        case prePacked
        case convertedOnDevice
    }
}

/// Resolved on-disk paths ready to hand to a `Metal4LFM3BackendProvider`.
struct Metal4PackedArtifacts: Equatable, Sendable {
    let cacheDirectory: URL
    let targetBinaryURL: URL
    let draftBinaryURL: URL?
    let visionBinaryURL: URL?
    let manifest: Metal4PackedArtifactManifest
}

/// Backend-supplied layout encoder. A licensed Metal 4 backend conforms to this
/// protocol to translate inspected GGUF tensors into its exact `.bin` format
/// while reusing all GGUF parsing, pre-packed detection, caching, cancellation,
/// atomic writes, and disk-headroom checks from `Metal4PackedWeightCache`.
protocol Metal4WeightPackingLayout: Sendable {
    var layoutIdentifier: String { get }
    var layoutVersion: Int { get }

    /// Estimates output disk bytes needed so the pipeline can reject conversion
    /// cleanly before filling device storage.
    func estimatedPackedBytes(
        target: GGUFModelSummary,
        draft: GGUFModelSummary?,
        vision: GGUFModelSummary?
    ) -> UInt64

    /// Packs the inspected target GGUF into `destinationURL` (already a
    /// temporary file that the cache promotes atomically on return).
    func packTarget(
        summary: GGUFModelSummary,
        destinationURL: URL,
        cancellation: Metal4CancellationToken,
        onProgress: @Sendable (Double) -> Void
    ) throws

    /// Optionally packs a companion DFlash2 drafter GGUF into `destinationURL`.
    func packDraft(
        summary: GGUFModelSummary,
        targetSummary: GGUFModelSummary,
        destinationURL: URL,
        cancellation: Metal4CancellationToken,
        onProgress: @Sendable (Double) -> Void
    ) throws

    /// Optionally packs a companion vision projector GGUF into `destinationURL`.
    func packVision(
        summary: GGUFModelSummary,
        destinationURL: URL,
        cancellation: Metal4CancellationToken,
        onProgress: @Sendable (Double) -> Void
    ) throws
}

enum Metal4WeightPackerError: Error, Equatable {
    case insufficientDiskSpace(requiredBytes: UInt64, availableBytes: UInt64)
    case unsupportedArchitecture(String?)
    case missingPackedFile(String)
    case packingFailed(String)

    func diagnosticText() -> String {
        switch self {
        case let .insufficientDiskSpace(req, avail):
            return String(
                format: "Not enough free storage to prepare packed weights (needs %.1f GB, %.1f GB available).",
                Double(req) / 1_000_000_000,
                Double(avail) / 1_000_000_000
            )
        case let .unsupportedArchitecture(arch):
            return "GGUF architecture '\(arch ?? "unknown")' is not supported by this Metal 4 packer."
        case let .missingPackedFile(name):
            return "Expected packed weight file '\(name)' was not produced."
        case let .packingFailed(detail):
            return "Packed weight preparation failed: \(detail)"
        }
    }
}

/// Manages both pre-packed `.bin` discovery and atomic, cancellation-safe
/// on-device GGUF-to-`.bin` conversion inside a model-scoped cache folder.
struct Metal4PackedWeightCache: Sendable {
    static let manifestFilename = "metal4-pack-manifest.json"
    static let cacheSubdirectoryName = ".metal4-packed"
    /// Leave at least 512 MB of free device storage after writing packed weights.
    static let minimumFreeDiskReserveBytes: UInt64 = 512 * 1024 * 1024

    let fileManager: FileManager
    let availableDiskSpaceProvider: @Sendable (URL) -> UInt64?

    init(
        fileManager: FileManager = .default,
        availableDiskSpaceProvider: @escaping @Sendable (URL) -> UInt64? = Metal4PackedWeightCache.defaultAvailableDiskSpace
    ) {
        self.fileManager = fileManager
        self.availableDiskSpaceProvider = availableDiskSpaceProvider
    }

    static func defaultAvailableDiskSpace(for url: URL) -> UInt64? {
        let probeURL = FileManager.default.fileExists(atPath: url.path)
            ? url
            : url.deletingLastPathComponent()
        guard let values = try? probeURL.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
              let bytes = values.volumeAvailableCapacityForImportantUsage,
              bytes >= 0 else {
            return nil
        }
        return UInt64(bytes)
    }

    /// Resolves pre-packed `.bin` weights if present and valid (either placed
    /// beside the GGUF as pre-packed artifacts or previously converted into the
    /// `.metal4-packed` cache subdirectory).
    func findValidPackedArtifacts(
        modelDirectory: URL,
        targetGGUF: URL,
        draftGGUF: URL?,
        visionGGUF: URL?,
        layoutIdentifier: String,
        layoutVersion: Int
    ) -> Metal4PackedArtifacts? {
        guard let targetFP = try? Metal4SourceFingerprint.measure(url: targetGGUF) else {
            return nil
        }
        let draftFP: Metal4SourceFingerprint?
        if let draftGGUF {
            guard let fp = try? Metal4SourceFingerprint.measure(url: draftGGUF) else { return nil }
            draftFP = fp
        } else {
            draftFP = nil
        }
        let visionFP: Metal4SourceFingerprint?
        if let visionGGUF {
            guard let fp = try? Metal4SourceFingerprint.measure(url: visionGGUF) else { return nil }
            visionFP = fp
        } else {
            visionFP = nil
        }

        // Check pre-packed root first (e.g. bundled or downloaded pre-packed
        // artifacts), then the on-device conversion cache subdirectory.
        let candidates = [
            modelDirectory,
            modelDirectory.appendingPathComponent(Self.cacheSubdirectoryName, isDirectory: true),
        ]
        for dir in candidates {
            if let resolved = loadValidArtifacts(
                in: dir,
                expectedTarget: targetFP,
                expectedDraft: draftFP,
                expectedVision: visionFP,
                layoutIdentifier: layoutIdentifier,
                layoutVersion: layoutVersion
            ) {
                return resolved
            }
        }
        return nil
    }

    /// Returns existing valid packed artifacts or converts GGUF -> `.bin`
    /// atomically on device with progress, disk-space preflight, and
    /// cooperative cancellation.
    func prepareArtifacts(
        modelDirectory: URL,
        targetGGUF: URL,
        draftGGUF: URL?,
        visionGGUF: URL?,
        layout: Metal4WeightPackingLayout,
        cancellation: Metal4CancellationToken,
        onProgress: @Sendable (Double) -> Void = { _ in }
    ) throws -> Metal4PackedArtifacts {
        try cancellation.throwIfCancelled()

        if let existing = findValidPackedArtifacts(
            modelDirectory: modelDirectory,
            targetGGUF: targetGGUF,
            draftGGUF: draftGGUF,
            visionGGUF: visionGGUF,
            layoutIdentifier: layout.layoutIdentifier,
            layoutVersion: layout.layoutVersion
        ) {
            onProgress(1.0)
            return existing
        }

        let targetSummary = try GGUFStructureInspector.inspect(url: targetGGUF, cancellation: cancellation)
        let draftSummary = try draftGGUF.map { try GGUFStructureInspector.inspect(url: $0, cancellation: cancellation) }
        let visionSummary = try visionGGUF.map { try GGUFStructureInspector.inspect(url: $0, cancellation: cancellation) }

        let estimatedBytes = layout.estimatedPackedBytes(
            target: targetSummary,
            draft: draftSummary,
            vision: visionSummary
        )
        let (requiredSum, overflow) = estimatedBytes.addingReportingOverflow(Self.minimumFreeDiskReserveBytes)
        let requiredWithReserve = overflow ? UInt64.max : requiredSum
        if let available = availableDiskSpaceProvider(modelDirectory), available < requiredWithReserve {
            throw Metal4WeightPackerError.insufficientDiskSpace(
                requiredBytes: requiredWithReserve,
                availableBytes: available
            )
        }

        let cacheDir = modelDirectory.appendingPathComponent(Self.cacheSubdirectoryName, isDirectory: true)
        try fileManager.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        // A conversion the system ended midway leaves its temporary files behind.
        for leftover in (try? fileManager.contentsOfDirectory(at: cacheDir, includingPropertiesForKeys: nil)) ?? []
        where leftover.pathExtension == "tmp" {
            try? fileManager.removeItem(at: leftover)
        }

        let runID = UUID().uuidString
        let targetFinalName = packedFilename(for: targetGGUF)
        let draftFinalName = draftGGUF.map(packedFilename(for:))
        let visionFinalName = visionGGUF.map(packedFilename(for:))

        let targetTemp = cacheDir.appendingPathComponent("\(targetFinalName).\(runID).tmp")
        let draftTemp = draftFinalName.map { cacheDir.appendingPathComponent("\($0).\(runID).tmp") }
        let visionTemp = visionFinalName.map { cacheDir.appendingPathComponent("\($0).\(runID).tmp") }
        let manifestTemp = cacheDir.appendingPathComponent("\(Self.manifestFilename).\(runID).tmp")

        func cleanupTempFiles() {
            for url in [targetTemp, draftTemp, visionTemp, manifestTemp].compactMap({ $0 }) {
                try? fileManager.removeItem(at: url)
            }
        }

        do {
            // Allocate progress weights across target (70%), draft (15%), vision (15%).
            let hasDraft = draftSummary != nil
            let hasVision = visionSummary != nil
            let targetWeight: Double = (hasDraft || hasVision) ? 0.70 : 1.0
            let draftWeight: Double = hasDraft ? (hasVision ? 0.15 : 0.30) : 0.0
            let visionWeight: Double = hasVision ? (hasDraft ? 0.15 : 0.30) : 0.0

            try layout.packTarget(
                summary: targetSummary,
                destinationURL: targetTemp,
                cancellation: cancellation
            ) { fraction in
                onProgress(min(1.0, max(0.0, fraction)) * targetWeight)
            }
            try cancellation.throwIfCancelled()

            if let draftSummary, let draftTemp {
                try layout.packDraft(
                    summary: draftSummary,
                    targetSummary: targetSummary,
                    destinationURL: draftTemp,
                    cancellation: cancellation
                ) { fraction in
                    onProgress(targetWeight + min(1.0, max(0.0, fraction)) * draftWeight)
                }
                try cancellation.throwIfCancelled()
            }

            if let visionSummary, let visionTemp {
                try layout.packVision(
                    summary: visionSummary,
                    destinationURL: visionTemp,
                    cancellation: cancellation
                ) { fraction in
                    onProgress(targetWeight + draftWeight + min(1.0, max(0.0, fraction)) * visionWeight)
                }
                try cancellation.throwIfCancelled()
            }

            let targetSize = fileSize(of: targetTemp)
            guard targetSize > 0 else {
                throw Metal4WeightPackerError.missingPackedFile(targetFinalName)
            }
            let draftSize: UInt64
            if let draftTemp, let draftFinalName {
                draftSize = fileSize(of: draftTemp)
                guard draftSize > 0 else {
                    throw Metal4WeightPackerError.missingPackedFile(draftFinalName)
                }
            } else {
                draftSize = 0
            }
            let visionSize: UInt64
            if let visionTemp, let visionFinalName {
                visionSize = fileSize(of: visionTemp)
                guard visionSize > 0 else {
                    throw Metal4WeightPackerError.missingPackedFile(visionFinalName)
                }
            } else {
                visionSize = 0
            }

            let targetFinal = cacheDir.appendingPathComponent(targetFinalName)
            let draftFinal = draftFinalName.map { cacheDir.appendingPathComponent($0) }
            let visionFinal = visionFinalName.map { cacheDir.appendingPathComponent($0) }

            try replaceAtomically(tempURL: targetTemp, finalURL: targetFinal)
            if let draftTemp, let draftFinal {
                try replaceAtomically(tempURL: draftTemp, finalURL: draftFinal)
            }
            if let visionTemp, let visionFinal {
                try replaceAtomically(tempURL: visionTemp, finalURL: visionFinal)
            }

            let manifest = Metal4PackedArtifactManifest(
                schemaVersion: Metal4PackedArtifactManifest.currentSchemaVersion,
                layoutIdentifier: layout.layoutIdentifier,
                layoutVersion: layout.layoutVersion,
                architecture: targetSummary.architecture ?? "unknown",
                sourceTarget: try Metal4SourceFingerprint.measure(url: targetGGUF),
                sourceDraft: try draftGGUF.map(Metal4SourceFingerprint.measure(url:)),
                sourceVision: try visionGGUF.map(Metal4SourceFingerprint.measure(url:)),
                packedTargetFilename: targetFinalName,
                packedDraftFilename: draftFinalName,
                packedVisionFilename: visionFinalName,
                totalPackedBytes: targetSize + draftSize + visionSize,
                origin: .convertedOnDevice
            )
            let manifestData = try JSONEncoder().encode(manifest)
            try manifestData.write(to: manifestTemp, options: .atomic)
            let manifestFinal = cacheDir.appendingPathComponent(Self.manifestFilename)
            try replaceAtomically(tempURL: manifestTemp, finalURL: manifestFinal)

            onProgress(1.0)
            return Metal4PackedArtifacts(
                cacheDirectory: cacheDir,
                targetBinaryURL: targetFinal,
                draftBinaryURL: draftFinal,
                visionBinaryURL: visionFinal,
                manifest: manifest
            )
        } catch {
            cleanupTempFiles()
            throw error
        }
    }

    /// Removes any on-device converted `.metal4-packed` cache for `modelDirectory`
    /// (leaves pre-packed user/bundled files untouched).
    @discardableResult
    func purgeConvertedCache(in modelDirectory: URL) -> UInt64 {
        let cacheDir = modelDirectory.appendingPathComponent(Self.cacheSubdirectoryName, isDirectory: true)
        guard fileManager.fileExists(atPath: cacheDir.path) else { return 0 }
        let bytes = directoryByteSize(cacheDir)
        try? fileManager.removeItem(at: cacheDir)
        return bytes
    }

    private func loadValidArtifacts(
        in directory: URL,
        expectedTarget: Metal4SourceFingerprint,
        expectedDraft: Metal4SourceFingerprint?,
        expectedVision: Metal4SourceFingerprint?,
        layoutIdentifier: String,
        layoutVersion: Int
    ) -> Metal4PackedArtifacts? {
        let manifestURL = directory.appendingPathComponent(Self.manifestFilename)
        guard let data = try? Data(contentsOf: manifestURL),
              let manifest = try? JSONDecoder().decode(Metal4PackedArtifactManifest.self, from: data) else {
            return nil
        }
        guard manifest.schemaVersion == Metal4PackedArtifactManifest.currentSchemaVersion,
              manifest.layoutIdentifier == layoutIdentifier,
              manifest.layoutVersion == layoutVersion,
              manifest.sourceTarget == expectedTarget,
              manifest.sourceDraft == expectedDraft,
              manifest.sourceVision == expectedVision,
              (manifest.packedDraftFilename != nil) == (expectedDraft != nil),
              (manifest.packedVisionFilename != nil) == (expectedVision != nil) else {
            return nil
        }

        guard let targetURL = safeChildURL(in: directory, filename: manifest.packedTargetFilename) else {
            return nil
        }
        let targetSize = fileSize(of: targetURL)
        guard targetSize > 0 else { return nil }

        let draftURL: URL?
        let draftSize: UInt64
        if let draftName = manifest.packedDraftFilename {
            guard let candidate = safeChildURL(in: directory, filename: draftName) else { return nil }
            draftSize = fileSize(of: candidate)
            guard draftSize > 0 else { return nil }
            draftURL = candidate
        } else {
            draftURL = nil
            draftSize = 0
        }

        let visionURL: URL?
        let visionSize: UInt64
        if let visionName = manifest.packedVisionFilename {
            guard let candidate = safeChildURL(in: directory, filename: visionName) else { return nil }
            visionSize = fileSize(of: candidate)
            guard visionSize > 0 else { return nil }
            visionURL = candidate
        } else {
            visionURL = nil
            visionSize = 0
        }

        guard targetSize + draftSize + visionSize == manifest.totalPackedBytes else {
            return nil
        }

        return Metal4PackedArtifacts(
            cacheDirectory: directory,
            targetBinaryURL: targetURL,
            draftBinaryURL: draftURL,
            visionBinaryURL: visionURL,
            manifest: manifest
        )
    }

    /// Rejects path-traversal or absolute paths inside untrusted manifests.
    private func safeChildURL(in directory: URL, filename: String) -> URL? {
        guard !filename.isEmpty,
              filename != ".",
              filename != "..",
              !filename.contains("/"),
              !filename.contains("\\") else {
            return nil
        }
        let base = directory.standardizedFileURL.path
        let candidate = directory.appendingPathComponent(filename).standardizedFileURL
        guard candidate.path.hasPrefix(base + "/") else { return nil }
        return candidate
    }

    private func packedFilename(for ggufURL: URL) -> String {
        let stem = ggufURL.deletingPathExtension().lastPathComponent
        return "\(stem).metal4.bin"
    }

    private func fileSize(of url: URL) -> UInt64 {
        guard let attrs = try? fileManager.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? NSNumber else {
            return 0
        }
        return size.uint64Value
    }

    private func directoryByteSize(_ dir: URL) -> UInt64 {
        guard let enumerator = fileManager.enumerator(
            at: dir,
            includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }
        var total: UInt64 = 0
        for case let url as URL in enumerator {
            total += fileSize(of: url)
        }
        return total
    }

    private func replaceAtomically(tempURL: URL, finalURL: URL) throws {
        if fileManager.fileExists(atPath: finalURL.path) {
            _ = try fileManager.replaceItemAt(finalURL, withItemAt: tempURL)
        } else {
            try fileManager.moveItem(at: tempURL, to: finalURL)
        }
    }
}
