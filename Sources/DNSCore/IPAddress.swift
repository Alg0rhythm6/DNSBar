import Foundation
import Localization

public struct IPAddress: Hashable, Sendable, Codable, CustomStringConvertible {
    public let bytes: [UInt8]

    public init?(bytes: [UInt8]) {
        guard bytes.count == 4 || bytes.count == 16 else { return nil }
        self.bytes = bytes
    }
    public init?(_ text: String) {
        var v4 = in_addr(), v6 = in6_addr()
        if inet_pton(AF_INET, text, &v4) == 1 {
            bytes = withUnsafeBytes(of: &v4) { Array($0) }
        } else if inet_pton(AF_INET6, text, &v6) == 1 {
            bytes = withUnsafeBytes(of: &v6) { Array($0) }
        } else {
            return nil
        }
    }
    public init(from decoder: Decoder) throws {
        let text = try decoder.singleValueContainer().decode(String.self)
        guard let value = IPAddress(text) else { throw DNSError(tr("IP 地址无效：\(text)", "Invalid IP address: \(text)")) }
        self = value
    }
    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(description)
    }

    public var isV4: Bool { bytes.count == 4 }
    /// 查询这些地址会回到本机或没有意义，不能作为网络 DNS。
    public var isLocal: Bool {
        if isV4 { return bytes[0] == 127 || bytes == [0, 0, 0, 0] }
        if bytes.prefix(12).elementsEqual([0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xFF, 0xFF]) {
            return bytes[12] == 127 || bytes.suffix(4).allSatisfy { $0 == 0 }
        }
        return bytes.dropLast().allSatisfy { $0 == 0 } && bytes[15] <= 1
    }
    public var description: String {
        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        inet_ntop(isV4 ? AF_INET : AF_INET6, bytes, &buffer, socklen_t(buffer.count))
        return String(cString: buffer)
    }
}
