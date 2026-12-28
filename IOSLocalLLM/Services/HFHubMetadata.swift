import CommonCrypto
import CryptoKit
import Darwin
import Foundation

/// Serializable incremental SHA-256 hasher backed by `CommonCrypto`'s
/// `CC_SHA256_CTX` (104-byte plain value layout). Used by resumable chunked
/// downloads so multi-GB shards (10–42 GB Qwen 4 weights) are hashed in-flight
/// while chunks append to disk, avoiding a 30+ second re-read at 100% that
/// exceeds iOS's background wake window.
struct IncrementalSHA256: Sendable {
    private var context: CC_SHA256_CTX

    init() {
        var ctx = CC_SHA256_CTX()
        CC_SHA256_Init(&ctx)
        self.context = ctx
    }

    init?(serialized data: Data) {
        guard data.count == MemoryLayout<CC_SHA256_CTX>.size else { return nil }
        var ctx = CC_SHA256_CTX()
        _ = withUnsafeMutableBytes(of: &ctx) { dst in
            data.copyBytes(to: dst)
        }
        self.context = ctx
    }

    var serialized: Data {
        var copy = context
        return withUnsafeBytes(of: &copy) { Data($0) }
    }

    mutating func update(_ data: Data) {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var remaining = raw.count
            var offset = 0
            // CC_LONG is UInt32; step in 1 GiB slices to stay overflow-safe.
            let maxSlice = 1 << 30
            while remaining > 0 {
                let count = min(remaining, maxSlice)
                _ = CC_SHA256_Update(&context, base.advanced(by: offset), CC_LONG(count))
                offset += count
                remaining -= count
            }
        }
    }

    func finalizedHex() -> String {
        var copy = context
        var digest = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
        _ = CC_SHA256_Final(&digest, &copy)
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}

// Adapted from OnDevice Core (MIT; see LICENSE and Docs/COREAI_COMPARISON.md).
enum HFHubMetadata {
    /// LFS OIDs may include an algorithm prefix; CryptoKit produces bare hex.
    static func normalizedSHA256(_ oid: String) -> String? {
        let value = oid.hasPrefix("sha256:") ? String(oid.dropFirst(7)) : oid
        let bytes = Array(value.utf8)
        guard bytes.count == 64, bytes.allSatisfy({
            (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0)
        }) else { return nil }
        return value.lowercased()
    }

    /// Streamed SHA-256 of a file in 4 MB chunks. Each chunk is read inside
    /// its own autorelease pool: without it FileHandle's buffers pile up until
    /// the loop ends, so verifying an 8.6 GB weights file held ~8.6 GB of RAM
    /// and iOS killed the app right as the download finished. `F_NOCACHE` keeps
    /// multi-GB scans from thrashing the unified buffer cache.
    static func sha256Hex(ofFileAt url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        _ = fcntl(handle.fileDescriptor, F_NOCACHE, 1)
        var hasher = SHA256()
        while try autoreleasepool(invoking: { () throws -> Bool in
            try Task.checkCancellation()
            guard let chunk = try handle.read(upToCount: 4 << 20), !chunk.isEmpty else { return false }
            hasher.update(data: chunk)
            return true
        }) {}
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Read only the cursor from a next-page link. Requests stay on the
    /// original Hugging Face endpoint, so a Link cannot redirect credentials.
    static func nextCursor(fromLinkHeader header: String?) -> String? {
        guard let header else { return nil }
        for segment in header.components(separatedBy: ",") {
            let parts = segment.components(separatedBy: ";")
            let isNext = parts.dropFirst().contains { parameter in
                let pair = parameter.split(separator: "=", maxSplits: 1)
                guard pair.count == 2,
                      pair[0].trimmingCharacters(in: .whitespaces).lowercased() == "rel" else { return false }
                let relations = pair[1].trimmingCharacters(in: CharacterSet(charactersIn: " \t\""))
                return relations.split(whereSeparator: \.isWhitespace).contains("next")
            }
            guard isNext, let target = parts.first,
                  let url = URLComponents(string: target.trimmingCharacters(in: CharacterSet(charactersIn: " <>\t"))),
                  let cursor = url.queryItems?.first(where: { $0.name == "cursor" })?.value,
                  !cursor.isEmpty else { continue }
            return cursor
        }
        return nil
    }
}
