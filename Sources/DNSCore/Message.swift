import Foundation
import Localization

public enum RCode {
    public static let noError: UInt16 = 0, formErr: UInt16 = 1, servFail: UInt16 = 2
    public static let nxDomain: UInt16 = 3, notImp: UInt16 = 4, refused: UInt16 = 5
    public static func text(_ code: UInt16) -> String {
        ["NOERROR", "FORMERR", "SERVFAIL", "NXDOMAIN", "NOTIMP", "REFUSED"][safe: Int(code)] ?? "RCODE\(code)"
    }
}

public enum RRType {
    public static let a: UInt16 = 1, ns: UInt16 = 2, cname: UInt16 = 5, soa: UInt16 = 6, ptr: UInt16 = 12
    public static let mx: UInt16 = 15, txt: UInt16 = 16, aaaa: UInt16 = 28, srv: UInt16 = 33, opt: UInt16 = 41
    static let md: UInt16 = 3, mf: UInt16 = 4, mb: UInt16 = 7, mg: UInt16 = 8, mr: UInt16 = 9, minfo: UInt16 = 14
    static let dnssec: Set<UInt16> = [24, 25, 43, 46, 47, 48, 50, 51, 59, 60]
    static let names: [UInt16: String] = [
        1: "A", 2: "NS", 5: "CNAME", 6: "SOA", 12: "PTR", 15: "MX", 16: "TXT", 28: "AAAA", 33: "SRV",
        35: "NAPTR", 43: "DS", 46: "RRSIG", 47: "NSEC", 48: "DNSKEY", 50: "NSEC3", 64: "SVCB", 65: "HTTPS",
        255: "ANY", 257: "CAA",
    ]
    public static func text(_ type: UInt16) -> String { names[type] ?? "TYPE\(type)" }
}

extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}

public struct Question: Hashable, Sendable {
    public var name: DNSName
    public var type: UInt16
    public var klass: UInt16
    public init(name: DNSName, type: UInt16, klass: UInt16 = 1) {
        self.name = name; self.type = type; self.klass = klass
    }
    var lowercased: Question { Question(name: name.lowercased, type: type, klass: klass) }
}

public struct Record: Hashable, Sendable {
    public var name: DNSName
    public var type: UInt16
    public var klass: UInt16
    public var ttl: UInt32
    /// 其中的压缩域名已在解析时展开，可以独立于原报文保存。
    public var data: [UInt8]
    public init(name: DNSName, type: UInt16, klass: UInt16 = 1, ttl: UInt32, data: [UInt8]) {
        self.name = name; self.type = type; self.klass = klass; self.ttl = ttl; self.data = data
    }

    var soaMinimum: UInt32? {
        guard type == RRType.soa, data.count >= 22 else { return nil }
        return data.suffix(4).reduce(0) { $0 << 8 | UInt32($1) }
    }

    public var dataText: String {
        func name(at offset: Int) -> String {
            var reader = Reader(bytes: data, offset: offset)
            return (try? reader.name())?.description ?? "?"
        }
        switch type {
        case RRType.a where data.count == 4: return data.map(String.init).joined(separator: ".")
        case RRType.aaaa where data.count == 16: return IPAddress(bytes: data)?.description ?? "?"
        case RRType.ns, RRType.cname, RRType.ptr: return name(at: 0)
        case RRType.mx where data.count > 2: return "\(Int(data[0]) << 8 | Int(data[1])) \(name(at: 2))"
        case RRType.txt:
            var parts: [String] = [], index = 0
            while index < data.count {
                let end = min(index + 1 + Int(data[index]), data.count)
                parts.append("\"" + String(decoding: data[(index + 1)..<max(end, index + 1)], as: UTF8.self) + "\"")
                index = max(end, index + 1)
            }
            return parts.joined(separator: " ")
        default:
            let hex = data.prefix(24).map { String(format: "%02x", $0) }.joined()
            return tr("\(data.count) 字节 \(hex)\(data.count > 24 ? "…" : "")", "\(data.count) bytes \(hex)\(data.count > 24 ? "…" : "")")
        }
    }
}

public struct EDNS: Hashable, Sendable {
    public struct Option: Hashable, Sendable { public var code: UInt16; public var data: [UInt8] }
    public var udpSize: UInt16 = 1232
    public var extendedRCode: UInt8 = 0
    public var version: UInt8 = 0
    public var flags: UInt16 = 0
    public var options: [Option] = []
    public init(dnssecOK: Bool = false) { flags = dnssecOK ? 0x8000 : 0 }
    public var dnssecOK: Bool { flags & 0x8000 != 0 }
}

struct Reader {
    static let maxJumps = 32
    let bytes: [UInt8]
    var offset = 0

    mutating func u8() throws -> UInt8 {
        guard offset < bytes.count else { throw DNSError(tr("DNS 报文不完整", "Incomplete DNS message")) }
        defer { offset += 1 }
        return bytes[offset]
    }
    mutating func u16() throws -> UInt16 { UInt16(try u8()) << 8 | UInt16(try u8()) }
    mutating func u32() throws -> UInt32 { UInt32(try u16()) << 16 | UInt32(try u16()) }
    mutating func take(_ count: Int) throws -> [UInt8] {
        guard count >= 0, bytes.count - offset >= count else { throw DNSError(tr("DNS 报文不完整", "Incomplete DNS message")) }
        defer { offset += count }
        return Array(bytes[offset..<(offset + count)])
    }

    mutating func name() throws -> DNSName {
        var wire: [UInt8] = [], position = offset, lowest = offset, end: Int?, jumps = 0
        while true {
            guard position < bytes.count else { throw DNSError(tr("域名不完整", "Incomplete domain name")) }
            let length = Int(bytes[position])
            if length & 0xC0 == 0xC0 {
                guard position + 1 < bytes.count else { throw DNSError(tr("域名不完整", "Incomplete domain name")) }
                let target = (length & 0x3F) << 8 | Int(bytes[position + 1])
                // 指针只能严格向前，避免循环。
                // 正常报文只跳几次；限制次数，防止恶意报文用很长的指针链拖住解析。
                jumps += 1
                guard target < lowest, jumps <= Self.maxJumps else { throw DNSError(tr("域名压缩指针无效", "Invalid domain name compression pointer")) }
                if end == nil { end = position + 2 }
                position = target; lowest = target
            } else if length > 63 {
                throw DNSError(tr("域名标签无效", "Invalid domain name label"))
            } else {
                guard position + 1 + length <= bytes.count, wire.count + 1 + length <= 255 else {
                    throw DNSError(tr("域名过长或不完整", "The domain name is too long or incomplete"))
                }
                wire += bytes[position..<(position + 1 + length)]
                position += 1 + length
                if length == 0 { break }
            }
        }
        offset = end ?? position
        return DNSName(wire: wire)
    }
}

struct Writer {
    var bytes: [UInt8] = []
    /// 写过的域名后缀：在报文中的位置和长度。通常只有几个，逐个比较比建字典快。
    private var recent: [(offset: Int, length: Int)] = []
    /// 后缀很多时，其余的放进字典，避免逐个比较变慢。
    private var offsets: [ArraySlice<UInt8>: Int] = [:]
    private static let recentLimit = 16

    init() { bytes.reserveCapacity(512); recent.reserveCapacity(Self.recentLimit) }

    mutating func u16(_ value: UInt16) { bytes.append(UInt8(value >> 8)); bytes.append(UInt8(value & 0xFF)) }
    mutating func u32(_ value: UInt32) { u16(UInt16(value >> 16)); u16(UInt16(value & 0xFFFF)) }

    /// 只压缩大小写完全相同的后缀，保留客户端的原始拼写。
    mutating func name(_ name: DNSName) {
        let wire = name.wire
        var index = 0, whole = false, recorded = false
        while wire[index] != 0 {
            let length = wire.count - index
            let known = recent.firstIndex { $0.length == length && matches(wire, index, at: $0.offset) }
            if !whole, let offset = known.map({ recent[$0].offset }) ?? (offsets.isEmpty ? nil : offsets[wire[index...]]) {
                if canReference(offset, length: length, within: recorded ? Reader.maxJumps - 1 : Reader.maxJumps) { u16(0xC000 | UInt16(offset)); return }
                // 引用链太长：把余下部分完整写一遍，之后都引用这一份，不会反复展开。
                whole = true
            }
            if bytes.count < 0x4000 {
                recorded = true
                if let known { recent[known].offset = bytes.count }
                else if recent.count < Self.recentLimit { recent.append((bytes.count, length)) }
                else { offsets[wire[index...]] = bytes.count }
            }
            let end = index + 1 + Int(wire[index])
            bytes += wire[index..<end]
            index = end
        }
        bytes.append(0)
    }

    /// 写入长度和内容。只有 RFC 1035 的这些类型允许压缩内容里的域名（RFC 3597 第 4 节），其余原样写出。
    mutating func data(of record: Record) {
        let start = bytes.count
        u16(UInt16(clamping: record.data.count))
        let layout: (prefix: Int, names: Int, suffix: Int)
        switch record.type {
        case RRType.ns, RRType.cname, RRType.ptr, RRType.md, RRType.mf, RRType.mb, RRType.mg, RRType.mr: layout = (0, 1, 0)
        case RRType.minfo: layout = (0, 2, 0)
        case RRType.mx: layout = (2, 1, 0)
        case RRType.soa: layout = (0, 2, 20)
        default: bytes += record.data; return
        }
        var reader = Reader(bytes: record.data, offset: layout.prefix)
        let names = (0..<layout.names).compactMap { _ in try? reader.name() }
        // 内容不符合格式时不改动。
        guard names.count == layout.names, layout.prefix + names.reduce(0, { $0 + $1.wire.count }) + layout.suffix == record.data.count else {
            bytes += record.data
            return
        }
        bytes += record.data.prefix(layout.prefix)
        names.forEach { name($0) }
        bytes += record.data.suffix(layout.suffix)
        let length = bytes.count - start - 2
        bytes[start] = UInt8(length >> 8); bytes[start + 1] = UInt8(length & 0xFF)
    }

    /// 引用 offset 处的域名时，跳转次数是否在 limit 以内。每个指针目标至少包含一个标签，短后缀不可能超过。
    /// 记下了位置的域名要留出一次跳转，这样之后总能直接引用它，超过 16 KB、不能再记录新位置时也一样。
    private func canReference(_ offset: Int, length: Int, within limit: Int) -> Bool {
        if length <= limit * 2 + 1 { return true }
        var position = offset, jumps = 1
        while bytes[position] != 0 {
            let size = Int(bytes[position])
            if size & 0xC0 == 0xC0 {
                jumps += 1
                guard jumps <= limit else { return false }
                position = (size & 0x3F) << 8 | Int(bytes[position + 1])
            } else {
                position += size + 1
            }
        }
        return true
    }

    /// 报文中 offset 处的域名是否与 wire 从 start 开始的部分相同；遇到压缩指针就跳过去继续比。
    private func matches(_ wire: [UInt8], _ start: Int, at offset: Int) -> Bool {
        var index = start, position = offset
        while true {
            let length = Int(bytes[position])
            if length & 0xC0 == 0xC0 { position = (length & 0x3F) << 8 | Int(bytes[position + 1]); continue }
            guard wire[index] == bytes[position] else { return false }
            if length == 0 { return true }
            for step in 1...length where wire[index + step] != bytes[position + step] { return false }
            index += 1 + length; position += 1 + length
        }
    }
}

public struct Message: Hashable, Sendable {
    public var id: UInt16 = 0
    public var flags: UInt16 = 0
    public var questions: [Question] = []
    public var answers: [Record] = []
    public var authorities: [Record] = []
    public var additionals: [Record] = []
    public var edns: EDNS?

    /// 在接受上游回答和恢复快照时校验 IN 地址记录，避免把无效地址当作成功回答。
    var hasValidAddresses: Bool {
        func valid(_ record: Record) -> Bool {
            guard record.klass == 1 else { return true }
            switch record.type {
            case RRType.a: return record.data.count == 4
            case RRType.aaaa: return record.data.count == 16
            default: return true
            }
        }
        return answers.allSatisfy(valid) && authorities.allSatisfy(valid) && additionals.allSatisfy(valid)
    }

    public init() {}
    public static func query(_ name: DNSName, type: UInt16) -> Message {
        var message = Message()
        message.recursionDesired = true
        message.questions = [Question(name: name, type: type)]
        return message
    }

    private func flag(_ bit: UInt16) -> Bool { flags & bit != 0 }
    private mutating func set(_ bit: UInt16, _ on: Bool) { if on { flags |= bit } else { flags &= ~bit } }
    public var isResponse: Bool { get { flag(0x8000) } set { set(0x8000, newValue) } }
    public var authoritative: Bool { get { flag(0x0400) } set { set(0x0400, newValue) } }
    public var truncated: Bool { get { flag(0x0200) } set { set(0x0200, newValue) } }
    public var recursionDesired: Bool { get { flag(0x0100) } set { set(0x0100, newValue) } }
    public var recursionAvailable: Bool { get { flag(0x0080) } set { set(0x0080, newValue) } }
    public var authenticData: Bool { get { flag(0x0020) } set { set(0x0020, newValue) } }
    public var checkingDisabled: Bool { get { flag(0x0010) } set { set(0x0010, newValue) } }
    public var opcode: UInt16 { flags >> 11 & 0xF }
    public var dnssecOK: Bool { edns?.dnssecOK ?? false }
    /// 合并 EDNS 高位的完整响应码。
    public var rcode: UInt16 { flags & 0xF | UInt16(edns?.extendedRCode ?? 0) << 4 }

    /// 只有委派信息，没有最终答案或否定证明。
    var isReferral: Bool {
        rcode == RCode.noError && authorities.contains { $0.type == RRType.ns }
            && !authorities.contains { $0.type == RRType.soa } && !CacheEntry.isPositive(self)
    }

    public init(_ bytes: [UInt8]) throws {
        var reader = Reader(bytes: bytes)
        id = try reader.u16()
        flags = try reader.u16()
        let counts = try (0..<4).map { _ in Int(try reader.u16()) }
        for _ in 0..<counts[0] {
            questions.append(Question(name: try reader.name(), type: try reader.u16(), klass: try reader.u16()))
        }
        for section in 1...3 {
            for _ in 0..<counts[section] {
                let name = try reader.name(), type = try reader.u16(), klass = try reader.u16()
                let ttl = try reader.u32(), length = Int(try reader.u16())
                if type == RRType.opt {
                    guard section == 3, edns == nil, name == .root else { throw DNSError(tr("EDNS 记录无效", "Invalid EDNS record")) }
                    var value = EDNS(), option = Reader(bytes: try reader.take(length))
                    value.udpSize = klass
                    value.extendedRCode = UInt8(ttl >> 24)
                    value.version = UInt8(ttl >> 16 & 0xFF)
                    value.flags = UInt16(ttl & 0xFFFF)
                    while option.offset < option.bytes.count {
                        let code = try option.u16(), size = Int(try option.u16())
                        value.options.append(.init(code: code, data: try option.take(size)))
                    }
                    edns = value
                    continue
                }
                let record = Record(
                    name: name, type: type, klass: klass, ttl: ttl > UInt32(Int32.max) ? 0 : ttl,
                    data: try Self.recordData(&reader, type: type, length: length))
                switch section {
                case 1: answers.append(record)
                case 2: authorities.append(record)
                default: additionals.append(record)
                }
            }
        }
    }

    /// RFC 3597：只有这些旧类型的数据里允许出现压缩域名。
    private static func recordData(_ reader: inout Reader, type: UInt16, length: Int) throws -> [UInt8] {
        let end = reader.offset + length
        guard end <= reader.bytes.count else { throw DNSError(tr("DNS 记录不完整", "Incomplete DNS record")) }
        var data: [UInt8] = []
        switch type {
        case RRType.ns, RRType.cname, RRType.ptr, RRType.md, RRType.mf, RRType.mb, RRType.mg, RRType.mr, 39:
            data = try reader.name().wire
        case RRType.minfo: data = try reader.name().wire + reader.name().wire
        case RRType.mx: data = try reader.take(2) + reader.name().wire
        case RRType.srv: data = try reader.take(6) + reader.name().wire
        case RRType.soa: data = try reader.name().wire + reader.name().wire + reader.take(20)
        default: data = try reader.take(length)
        }
        guard reader.offset == end else { throw DNSError(tr("DNS 记录长度不符", "DNS record length mismatch")) }
        return data
    }

    public func encoded() -> [UInt8] {
        var writer = Writer()
        writer.u16(id)
        writer.u16(flags)
        for count in [questions.count, answers.count, authorities.count, additionals.count + (edns == nil ? 0 : 1)] {
            writer.u16(UInt16(clamping: count))
        }
        for question in questions {
            writer.name(question.name)
            writer.u16(question.type)
            writer.u16(question.klass)
        }
        for record in answers + authorities + additionals {
            writer.name(record.name)
            writer.u16(record.type)
            writer.u16(record.klass)
            writer.u32(record.ttl)
            writer.data(of: record)
        }
        if let edns {
            writer.bytes.append(0)
            writer.u16(RRType.opt)
            writer.u16(edns.udpSize)
            writer.u32(UInt32(edns.extendedRCode) << 24 | UInt32(edns.version) << 16 | UInt32(edns.flags))
            writer.u16(UInt16(clamping: edns.options.reduce(0) { $0 + 4 + $1.data.count }))
            for option in edns.options {
                writer.u16(option.code)
                writer.u16(UInt16(clamping: option.data.count))
                writer.bytes += option.data
            }
        }
        return writer.bytes
    }

    public func errorResponse(_ code: UInt16) -> Message {
        var response = Message()
        response.id = id
        response.flags = flags & 0x7910 | 0x8080 | code & 0xF
        response.questions = questions
        if let edns {
            response.edns = EDNS(dnssecOK: edns.dnssecOK)
            response.edns?.extendedRCode = UInt8(code >> 4)
        }
        return response
    }

    /// 超过客户端 UDP 上限时只返回问题和 TC，让客户端改用 TCP。仍放不下时依次去掉 Padding、其他扩展和问题。
    func truncated(to limit: Int) -> [UInt8] {
        var copy = self
        copy.answers = []; copy.authorities = []; copy.additionals = []
        copy.truncated = true
        copy.edns?.options.removeAll { $0.code == 12 }
        var bytes = copy.encoded()
        if bytes.count > limit { copy.edns?.options = []; bytes = copy.encoded() }
        if bytes.count > limit { copy.questions = []; bytes = copy.encoded() }
        return bytes
    }

    mutating func mapTTL(_ change: (UInt32) -> UInt32) {
        for index in answers.indices { answers[index].ttl = change(answers[index].ttl) }
        for index in authorities.indices { authorities[index].ttl = change(authorities[index].ttl) }
        for index in additionals.indices { additionals[index].ttl = change(additionals[index].ttl) }
    }
}
