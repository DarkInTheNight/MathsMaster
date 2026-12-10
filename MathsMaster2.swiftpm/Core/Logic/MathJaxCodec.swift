import Foundation

/// Pure Foundation decompression helper for the embedded offline MathJax script.
/// Uses Apple's `NSData.CompressionAlgorithm.zlib` (raw RFC 1951 DEFLATE, no zlib header/trailer)
/// so MathJax works identically in Swift Playgrounds 4.7 (no `Package.swift` resources entry)
/// and in Xcode CI builds, with zero CDN dependency.
public enum MathJaxCodec {
    /// Decodes a base64-encoded raw DEFLATE stream (RFC 1951) back into UTF-8 JavaScript bytes.
    public static func decompress(base64RawDeflate encoded: String) -> Data? {
        guard let compressed = Data(base64Encoded: encoded, options: .ignoreUnknownCharacters),
              !compressed.isEmpty else {
            return nil
        }
        guard let out = try? (compressed as NSData).decompressed(using: .zlib) else {
            return nil
        }
        return out as Data
    }

    /// Joins chunked base64 strings and decompresses them as raw DEFLATE.
    public static func decompress(chunks: [String]) -> Data? {
        var total = 0
        for chunk in chunks { total += chunk.utf8.count }
        var combined = String()
        combined.reserveCapacity(total)
        for chunk in chunks { combined.append(chunk) }
        return decompress(base64RawDeflate: combined)
    }
}
