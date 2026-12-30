import Foundation

/// Parses a file's audio header while reading as little as possible. Nearly every header sits in the
/// first 64 KB; more is read only when the parser asks for it (large embedded artwork, late `moov`).
public enum AudioHeaderReader {
    private static let steps = [64 * 1_024, 512 * 1_024, 4 * 1_024 * 1_024]

    public static func readFormat(at url: URL, xorKey: UInt8? = nil) throws -> SourceAudioFormat {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var data = Data()
        var lastError: Error = AudioFormatParseError.insufficientData
        for limit in steps {
            let wanted = limit - data.count
            guard var chunk = try handle.read(upToCount: wanted), !chunk.isEmpty else { break }
            let reachedEnd = chunk.count < wanted
            if let xorKey {
                chunk.withUnsafeMutableBytes { buffer in
                    for index in buffer.indices { buffer[index] ^= xorKey }
                }
            }
            data.append(chunk)
            do { return try EncodedAudioParser.parse(data) } catch { lastError = error }
            if reachedEnd { break }
        }
        throw lastError
    }
}
