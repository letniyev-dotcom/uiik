import Foundation

typealias IPv4Addr = UInt32   // сетевой порядок: первый октет — старшие 8 бит

enum IPv4 {
    struct Packet {
        var src: IPv4Addr
        var dst: IPv4Addr
        var proto: UInt8
        var payload: Data
        var ident: UInt16
        var ttl: UInt8
    }

    static func parse(_ data: Data) -> Packet? {
        guard data.count >= 20 else { return nil }
        let b = [UInt8](data)
        guard b[0] >> 4 == 4 else { return nil }
        let ihl = Int(b[0] & 0x0F) * 4
        guard ihl >= 20, data.count >= ihl else { return nil }
        let total = (Int(b[2]) << 8) | Int(b[3])
        guard total >= ihl, data.count >= total else { return nil }
        let src = (UInt32(b[12]) << 24) | (UInt32(b[13]) << 16) | (UInt32(b[14]) << 8) | UInt32(b[15])
        let dst = (UInt32(b[16]) << 24) | (UInt32(b[17]) << 16) | (UInt32(b[18]) << 8) | UInt32(b[19])
        return Packet(src: src, dst: dst, proto: b[9],
                      payload: data.subdata(in: ihl..<total),
                      ident: (UInt16(b[4]) << 8) | UInt16(b[5]), ttl: b[8])
    }

    static func build(src: IPv4Addr, dst: IPv4Addr, proto: UInt8,
                      payload: Data, ident: UInt16, ttl: UInt8 = 64) -> Data {
        let total = 20 + payload.count
        var out = Data()
        out.append(0x45); out.append(0)
        out.append(UInt8(truncatingIfNeeded: total >> 8)); out.append(UInt8(truncatingIfNeeded: total))
        out.append(UInt8(truncatingIfNeeded: Int(ident) >> 8)); out.append(UInt8(truncatingIfNeeded: ident))
        out.append(0x40); out.append(0)          // DF
        out.append(ttl); out.append(proto)
        out.append(0); out.append(0)             // checksum позже
        out.append(contentsOf: octets(src)); out.append(contentsOf: octets(dst))
        out.append(payload)
        let c = checksum(out)
        out[10] = UInt8(truncatingIfNeeded: c >> 8); out[11] = UInt8(truncatingIfNeeded: c)
        return out
    }

    static func octets(_ a: IPv4Addr) -> [UInt8] {
        [UInt8(a >> 24), UInt8(truncatingIfNeeded: a >> 16),
         UInt8(truncatingIfNeeded: a >> 8), UInt8(truncatingIfNeeded: a)]
    }

    static func string(_ a: IPv4Addr) -> String {
        "\(a >> 24 & 0xFF).\(a >> 16 & 0xFF).\(a >> 8 & 0xFF).\(a & 0xFF)"
    }

    static func addr(_ s: String) -> IPv4Addr? {
        let parts = s.split(separator: ".")
        guard parts.count == 4 else { return nil }
        var r: IPv4Addr = 0
        for part in parts {
            guard part.count <= 3, let v = UInt8(part) else { return nil }
            r = (r << 8) | IPv4Addr(v)
        }
        return r
    }

    static func checksum(_ data: Data) -> UInt16 {
        let b = [UInt8](data)
        var sum: UInt32 = 0
        var i = 0
        while i + 1 < b.count { sum += (UInt32(b[i]) << 8) | UInt32(b[i + 1]); i += 2 }
        if i < b.count { sum += UInt32(b[i]) << 8 }
        while sum >> 16 != 0 { sum = (sum & 0xFFFF) + (sum >> 16) }
        return UInt16(~sum & 0xFFFF)
    }
}

struct TcpSegment {
    var srcPort: UInt16
    var dstPort: UInt16
    var seq: UInt32
    var ack: UInt32
    var flags: UInt8      // 0x01 FIN, 0x02 SYN, 0x04 RST, 0x08 PSH, 0x10 ACK
    var window: UInt16
    var payload: Data
    var mss: UInt16?
}

enum TcpFlags {
    static let fin: UInt8 = 0x01, syn: UInt8 = 0x02, rst: UInt8 = 0x04,
               psh: UInt8 = 0x08, ack: UInt8 = 0x10
}

enum TcpCodec {
    static func parse(_ d: Data) -> TcpSegment? {
        guard d.count >= 20 else { return nil }
        let b = [UInt8](d)
        let off = Int(b[12] >> 4) * 4
        guard off >= 20, d.count >= off else { return nil }
        var mss: UInt16? = nil
        var oi = 20
        while oi + 1 < off {
            let kind = b[oi]
            if kind == 0 { break }
            if kind == 1 { oi += 1; continue }
            let l = Int(b[oi + 1])
            if l < 2 || oi + l > off { break }
            if kind == 2 && l == 4 && oi + 3 < b.count {
                mss = (UInt16(b[oi + 2]) << 8) | UInt16(b[oi + 3])
            }
            oi += l
        }
        return TcpSegment(
            srcPort: (UInt16(b[0]) << 8) | UInt16(b[1]),
            dstPort: (UInt16(b[2]) << 8) | UInt16(b[3]),
            seq: (UInt32(b[4]) << 24) | (UInt32(b[5]) << 16) | (UInt32(b[6]) << 8) | UInt32(b[7]),
            ack: (UInt32(b[8]) << 24) | (UInt32(b[9]) << 16) | (UInt32(b[10]) << 8) | UInt32(b[11]),
            flags: b[13], window: (UInt16(b[14]) << 8) | UInt16(b[15]),
            payload: d.subdata(in: off..<d.count), mss: mss)
    }

    static func build(srcPort: UInt16, dstPort: UInt16, seq: UInt32, ack: UInt32,
                      flags: UInt8, window: UInt16 = 65535, payload: Data = Data(),
                      mss: UInt16? = nil) -> Data {
        var out = Data()
        func u16(_ v: UInt16) {
            out.append(UInt8(truncatingIfNeeded: v >> 8)); out.append(UInt8(truncatingIfNeeded: v))
        }
        func u32(_ v: UInt32) {
            out.append(UInt8(truncatingIfNeeded: v >> 24)); out.append(UInt8(truncatingIfNeeded: v >> 16))
            out.append(UInt8(truncatingIfNeeded: v >> 8)); out.append(UInt8(truncatingIfNeeded: v))
        }
        u16(srcPort); u16(dstPort); u32(seq); u32(ack)
        if let mss {
            out.append(6 << 4); out.append(flags); u16(window); u16(0); u16(0)
            out.append(2); out.append(4); u16(mss)
        } else {
            out.append(5 << 4); out.append(flags); u16(window); u16(0); u16(0)
        }
        out.append(payload)
        return out
    }
}
