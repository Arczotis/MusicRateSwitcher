import Foundation

public enum NeteaseCacheDecoder {
    public static let xorKey: UInt8 = 0xa3

    public static func decodeHeader(_ encrypted: Data) -> Data {
        Data(encrypted.map { $0 ^ xorKey })
    }
}
