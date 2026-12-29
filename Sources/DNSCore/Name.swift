import Foundation
import Localization

public struct DNSError: LocalizedError, Equatable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

/// 未压缩的 DNS 线格式域名（长度 + 标签，以 0 结尾）。
public struct DNSName: Hashable, Sendable, CustomStringConvertible {
    public let wire: [UInt8]
    public static let root = DNSName(wire: [0])

    init(wire: [UInt8]) { self.wire = wire }

    public init(_ text: String) throws {
        var text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.allSatisfy(\.isASCII) {
            // 中文等国际化域名转换为 punycode。
            guard let host = URL(string: "https://\(text)/")?.host(percentEncoded: true),
                  host.allSatisfy(\.isASCII), !host.contains("%") else { throw DNSError(tr("域名无效：\(text)", "Invalid domain name: \(text)")) }
            text = host
        }
        if text.hasSuffix(".") { text.removeLast() }
        guard !text.isEmpty else { throw DNSError(tr("域名不能为空", "The domain name can't be empty")) }
        var wire: [UInt8] = []
        for label in text.split(separator: ".", omittingEmptySubsequences: false) {
            let bytes = Array(label.utf8)
            guard (1...63).contains(bytes.count), bytes.allSatisfy({ $0 > 32 && $0 < 127 && $0 != 42 }) else {
                throw DNSError(tr("域名无效：\(text)", "Invalid domain name: \(text)"))
            }
            wire.append(UInt8(bytes.count))
            wire += bytes
        }
        wire.append(0)
        guard wire.count <= 255 else { throw DNSError(tr("域名过长", "The domain name is too long")) }
        self.wire = wire
    }

    /// 长度字节不超过 63，不会与大写字母（65–90）混淆，可以直接处理整个数组。
    public var lowercased: DNSName {
        DNSName(wire: wire.map { (65...90).contains($0) ? $0 + 32 : $0 })
    }

    public var labelCount: Int {
        var index = 0, count = 0
        while wire[index] != 0 { index += Int(wire[index]) + 1; count += 1 }
        return count
    }

    /// 按标签边界判断，自身也算；两边都应已转为小写。
    public func isWithin(_ suffix: DNSName) -> Bool {
        var index = 0
        while true {
            if wire.count - index == suffix.wire.count { return wire[index...].elementsEqual(suffix.wire) }
            if wire.count - index < suffix.wire.count || wire[index] == 0 { return false }
            index += Int(wire[index]) + 1
        }
    }

    public var description: String {
        if wire.count == 1 { return "." }
        var text = "", index = 0
        while wire[index] != 0 {
            let end = index + 1 + Int(wire[index])
            for byte in wire[(index + 1)..<end] {
                if byte > 32, byte < 127, byte != 46, byte != 92 {
                    text.unicodeScalars.append(UnicodeScalar(byte))
                } else {
                    text += String(format: "\\%03d", Int(byte))
                }
            }
            index = end
            if wire[index] != 0 { text += "." }
        }
        return text
    }
}
