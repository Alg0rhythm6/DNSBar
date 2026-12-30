import Foundation
import Testing
@testable import DNSCore

/// 域名压缩的对照写法：所有后缀都放进字典。结果必须与正式写法逐字节相同。
private struct ReferenceNames {
    var bytes: [UInt8]
    private var offsets: [[UInt8]: Int] = [:]
    init(_ header: [UInt8]) { bytes = header }

    mutating func name(_ name: DNSName) {
        var index = 0
        while name.wire[index] != 0 {
            let suffix = Array(name.wire[index...])
            if let offset = offsets[suffix] { bytes += [0xC0 | UInt8(offset >> 8), UInt8(offset & 0xFF)]; return }
            if bytes.count < 0x4000 { offsets[suffix] = bytes.count }
            let end = index + 1 + Int(name.wire[index])
            bytes += name.wire[index..<end]
            index = end
        }
        bytes.append(0)
    }
}

@Suite struct EncodingTests {
    // 第一个回答是未压缩的别名，第二个的内容指向别名目标；重编码使该目标前移。
    @Test(arguments: [2, 3, 4, 7, 8, 9, 12, 14]) func relocatedRData(_ type: Int) throws {
        let q = try question("source.example", UInt16(type))
        var input = q.errorResponse(0).encoded()
        input[7] = 2
        let source = q.questions[0].name.wire, target = try DNSName("dest.example").wire
        input += source + [0, 5, 0, 1, 0, 0, 0, 60, 0, UInt8(target.count)]
        let addr = UInt8(input.count)
        input += target
        let pointer: [UInt8] = [192, addr]
        input += pointer + [0, UInt8(type), 0, 1, 0, 0, 0, 60, 0, type == 14 ? 4 : 2] + pointer
        if type == 14 { input += pointer }
        let decoded = try Message(input)
        let expected = type == 14 ? target + target : target
        #expect(decoded.answers.last?.data == expected)
        let encoded = decoded.encoded()
        #expect(encoded.count < input.count)
        #expect(try Message(encoded).answers.last?.data == expected)
    }

    private static func reference(_ message: Message) -> [UInt8] {
        func u16(_ value: Int) -> [UInt8] { [UInt8(value >> 8 & 0xFF), UInt8(value & 0xFF)] }
        var out = ReferenceNames(u16(Int(message.id)) + u16(Int(message.flags)) + u16(message.questions.count) + u16(message.answers.count) + u16(0) + u16(0))
        for question in message.questions { out.name(question.name); out.bytes += u16(Int(question.type)) + u16(Int(question.klass)) }
        for record in message.answers {
            out.name(record.name)
            out.bytes += u16(Int(record.type)) + u16(Int(record.klass)) + u16(Int(record.ttl >> 16)) + u16(Int(record.ttl & 0xFFFF)) + u16(record.data.count) + record.data
        }
        return out.bytes
    }

    /// 随机域名里有大小写差异、任意字节、共同后缀和根域名；个别回答超过压缩指针能指到的 16 KB。
    @Test func compressionMatchesTheReference() throws {
        var random = SystemRandomNumberGenerator()
        let labels = ["a", "b", "A", "www", "WWW", "com", "example", "cdn", "aa"].map { Array($0.utf8) }
        func name() -> DNSName {
            var wire: [UInt8] = []
            for _ in 0..<Int.random(in: 0...6, using: &random) {
                let odd = Int.random(in: 0..<12, using: &random) == 0
                let label = odd ? (0..<Int.random(in: 1...30, using: &random)).map { _ in UInt8.random(in: 0...255, using: &random) } : labels.randomElement(using: &random)!
                wire.append(UInt8(label.count)); wire += label
            }
            return DNSName(wire: wire + [0])
        }
        var large = 0
        for round in 0..<2000 {
            var message = Message()
            message.id = .random(in: 0...UInt16.max, using: &random)
            message.questions = [Question(name: name(), type: RRType.a)]
            let count = round % 100 == 0 ? 1500 : Int.random(in: 0...40, using: &random)
            message.answers = (0..<count).map { _ in
                Record(name: name(), type: RRType.a, ttl: .random(in: 0...86_400, using: &random), data: (0..<Int.random(in: 0...16, using: &random)).map { _ in .random(in: 0...255, using: &random) })
            }
            let bytes = message.encoded()
            if bytes.count > 0x4000 { large += 1 }
            try #require(bytes == Self.reference(message))
            try #require(try Message(bytes) == message)
        }
        #expect(large > 0)
    }

    /// 后缀多到要改用字典以后，列表和字典里的都要能找到。
    @Test func compressesNamesOnBothSidesOfTheLimit() throws {
        var message = try question("www.example.com")
        let names = try (0..<40).map { try DNSName("h\($0).example.com") }
        message.answers = (names + names).map { Record(name: $0, type: RRType.a, ttl: 60, data: [192, 0, 2, 1]) }
        var once = message
        once.answers = Array(message.answers.prefix(40))
        // 重复的 40 条记录，域名都只占两个字节。
        #expect(message.encoded().count - once.encoded().count == 40 * 16)
        #expect(try Message(message.encoded()) == message)
    }

    /// 很深的域名反复出现时只展开一次，回答不会膨胀，也就不会拖慢其他查询。
    @Test func deepNamesAreExpandedOnlyOnce() throws {
        var message = try question("example")
        let names = try (1...120).map { try DNSName(String(repeating: "x.", count: $0) + "example") }
        func records(_ names: some Sequence<DNSName>) -> [Record] { names.map { Record(name: $0, type: RRType.a, ttl: 60, data: [192, 0, 2, 1]) } }
        message.answers = records(names)
        let once = message.encoded()
        message.answers += records((0..<3000).map { names[119 - $0 % 60] })
        let bytes = message.encoded()
        // 重复的记录，域名都只占两个字节。
        #expect(bytes.count - once.count == 3000 * 16)
        #expect(try Message(bytes) == message)
    }

    /// 一次加很多标签的深层域名，在能记录位置的范围之外反复出现，每次也只占两个字节。
    @Test(arguments: [1, 31, 32, 33, 64], [1, 5, 60]) func deepNamesStaySmallPastTheOffsetLimit(_ depth: Int, _ step: Int) throws {
        var message = try question("example")
        func name(_ count: Int) throws -> DNSName { try DNSName(String(repeating: "x.", count: count) + "example") }
        func record(_ name: DNSName) -> Record { Record(name: name, type: RRType.a, ttl: 60, data: [192, 0, 2, 1]) }
        let deepest = try name(min(depth + step, 120))
        message.answers = try (1...depth).map { record(try name($0)) } + [record(deepest)]
        message.answers += Array(repeating: record(try DNSName("example")), count: 1200)
        let once = message.encoded()
        try #require(once.count > 0x4000)
        message.answers += Array(repeating: record(deepest), count: 800)
        let bytes = message.encoded()
        #expect(bytes.count - once.count == 800 * 16)
        #expect(try Message(bytes) == message)
    }

    /// 内容里的域名也压缩；不允许压缩的类型和不合格式的内容原样写出。
    @Test func compressesNamesInsideRecordData() throws {
        func wire(_ name: String) throws -> [UInt8] { try DNSName(name).wire }
        let host = try wire("Mail.example.com"), tail = [UInt8](repeating: 7, count: 20)
        // 域名只剩一个指针，或一个标签加指针。
        let cases: [(type: UInt16, data: [UInt8], length: Int)] = [
            (RRType.ns, try wire("example.com"), 2), (RRType.cname, host, 7), (RRType.ptr, host, 7),
            (RRType.mx, [0, 10] + host, 9), (RRType.soa, try wire("example.com") + host + tail, 29),
            (RRType.srv, [0, 1, 0, 2, 0, 80] + host, 6 + host.count), (39, host, host.count), (RRType.txt, host, host.count),
        ]
        for item in cases {
            var message = try question("example.com", item.type)
            let empty = message.encoded().count
            message.answers = [Record(name: try DNSName("example.com"), type: item.type, ttl: 60, data: item.data)]
            let bytes = message.encoded()
            #expect(bytes.count - empty == 12 + item.length, "类型 \(item.type)")
            #expect(try Message(bytes) == message, "类型 \(item.type)")
        }
        for data in [[], [3, 97], [0, 10], [0xC0, 12], host + [1]] as [[UInt8]] {
            for type in [RRType.ns, RRType.mx, RRType.soa] {
                var message = try question("example.com", type)
                message.answers = [Record(name: .root, type: type, ttl: 60, data: data)]
                #expect(Array(message.encoded().suffix(data.count + 2)) == [0, UInt8(data.count)] + data)
            }
        }
    }
}
