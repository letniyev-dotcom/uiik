import Foundation
import Network
import Security
import CryptoKit

// MARK: - SOCKS5-адрес

enum AddrCoder {
    static func encode(host: String, port: Int) -> Data {
        var b = Data()
        if let ip = IPv4.addr(host) {
            b.append(0x01); b.append(contentsOf: IPv4.octets(ip))
        } else if host.contains(":"), let v6 = parseIPv6(host) {
            b.append(0x04); b.append(contentsOf: v6)
        } else {
            let d = Array(host.utf8).prefix(255)
            b.append(0x03); b.append(UInt8(d.count)); b.append(contentsOf: d)
        }
        b.append(UInt8(truncatingIfNeeded: port >> 8)); b.append(UInt8(truncatingIfNeeded: port))
        return b
    }

    static func parse(_ d: inout Data) -> (String, Int)? {
        guard !d.isEmpty else { return nil }
        let t = d.removeFirst()
        let host: String
        switch t {
        case 0x01:
            guard d.count >= 4 else { return nil }
            host = IPv4.string((UInt32(d[0]) << 24) | (UInt32(d[1]) << 16) | (UInt32(d[2]) << 8) | UInt32(d[3]))
            d.removeFirst(4)
        case 0x03:
            guard !d.isEmpty else { return nil }
            let n = Int(d.removeFirst())
            guard d.count >= n, let s = String(data: d.prefix(n), encoding: .utf8) else { return nil }
            host = s; d.removeFirst(n)
        case 0x04:
            guard d.count >= 16 else { return nil }
            host = d.prefix(16).map { String(format: "%02x", $0) }.joined(separator: ":")
            d.removeFirst(16)
        default: return nil
        }
        guard d.count >= 2 else { return nil }
        let port = (Int(d[0]) << 8) | Int(d[1])
        d.removeFirst(2)
        return (host, port)
    }

    static func parseIPv6(_ s: String) -> [UInt8]? {
        let halves = s.split(separator: "::", maxSplits: 1, omittingEmptySubsequences: false)
        func groups(_ part: Substring) -> [UInt16]? {
            if part.isEmpty { return [] }
            var out: [UInt16] = []
            for g in part.split(separator: ":") {
                guard g.count <= 4, let v = UInt16(g, radix: 16) else { return nil }
                out.append(v)
            }
            return out
        }
        guard let left = groups(halves[0]) else { return nil }
        var right: [UInt16] = []
        if halves.count == 2 {
            guard let r = groups(halves[1]) else { return nil }
            right = r
        }
        let fill = 8 - left.count - right.count
        guard fill >= 0, left.count + right.count + fill == 8 else { return nil }
        let all = left + Array(repeating: 0, count: fill) + right
        var out: [UInt8] = []
        for g in all {
            out.append(UInt8(truncatingIfNeeded: g >> 8)); out.append(UInt8(truncatingIfNeeded: g))
        }
        return out
    }
}

// MARK: - Shadowsocks AEAD

enum AeadAlg { case aes128, aes256, chacha }

struct Aead {
    let alg: AeadAlg
    let key: Data
    let tagLen = 16
    let nonceLen = 12
    var saltLen: Int { key.count }

    init(method: String, password: String) {
        let m = method.lowercased()
        let alg: AeadAlg = m == "aes-128-gcm" ? .aes128 : (m == "aes-256-gcm" ? .aes256 : .chacha)
        self.alg = alg
        self.key = Aead.evpKey(password, alg == .aes128 ? 16 : 32)
    }

    /// EVP_BytesToKey(MD5): D_i = MD5(D_{i-1} || password)
    static func evpKey(_ password: String, _ len: Int) -> Data {
        var out = Data()
        var prev = Data()
        while out.count < len {
            prev = Data(Insecure.MD5.hash(data: prev + Data(password.utf8)))
            out.append(prev)
        }
        return out.prefix(len)
    }

    func seal(_ data: Data, nonce: Data) throws -> Data {
        switch alg {
        case .aes128:
            return try AES.GCM.seal(data, using: AES.SymmetricKey(data: key),
                                    nonce: AES.GCM.Nonce(data: nonce)).combined!
        case .aes256:
            return try AES.GCM.seal(data, using: AES.SymmetricKey(data: key),
                                    nonce: AES.GCM.Nonce(data: nonce)).combined!
        case .chacha:
            return try ChaChaPoly.seal(data, using: ChaChaPoly.SymmetricKey(data: key),
                                       nonce: ChaChaPoly.Nonce(data: nonce)).combined!
        }
    }

    func open(_ data: Data, nonce: Data) throws -> Data {
        switch alg {
        case .aes128, .aes256:
            return try AES.GCM.open(.init(combined: data), using: AES.SymmetricKey(data: key),
                                    nonce: AES.GCM.Nonce(data: nonce))
        case .chacha:
            return try ChaChaPoly.open(.init(combined: data), using: ChaChaPoly.SymmetricKey(data: key),
                                       nonce: ChaChaPoly.Nonce(data: nonce))
        }
    }
}

/// Chunked-поток Shadowsocks: [enc len(2)+tag][enc payload+tag], nonce = salt[0..8] + счётчик BE32.
final class SsChunks {
    let aead: Aead
    private(set) var encSalt: Data
    private var decSalt: Data?
    private var encCtr: UInt32 = 0
    private var decCtr: UInt32 = 0
    private var buf = Data()
    private var encStarted = false

    init(aead: Aead) {
        self.aead = aead
        self.encSalt = Data((0..<aead.saltLen).map { _ in UInt8.random(in: 0...255) })
    }

    private func nonce(_ salt: Data, _ ctr: UInt32) -> Data {
        var n = Data(salt.prefix(aead.nonceLen - 4))
        n.append(UInt8(truncatingIfNeeded: ctr >> 24)); n.append(UInt8(truncatingIfNeeded: ctr >> 16))
        n.append(UInt8(truncatingIfNeeded: ctr >> 8)); n.append(UInt8(truncatingIfNeeded: ctr))
        return n
    }

    func encode(_ plain: Data) throws -> Data {
        var out = Data()
        if !encStarted { encStarted = true; out.append(encSalt) }
        var rest = plain
        while !rest.isEmpty {
            let n = min(rest.count, 0x3FFF)
            let len = Data([UInt8(truncatingIfNeeded: n >> 8), UInt8(truncatingIfNeeded: n)])
            out.append(try aead.seal(len, nonce: nonce(encSalt, encCtr))); encCtr &+= 1
            out.append(try aead.seal(rest.prefix(n), nonce: nonce(encSalt, encCtr))); encCtr &+= 1
            rest.removeFirst(n)
        }
        return out
    }

    func decode(_ data: Data) throws -> [Data] {
        buf.append(data)
        if decSalt == nil {
            guard buf.count >= aead.saltLen else { return [] }
            decSalt = buf.prefix(aead.saltLen); buf.removeFirst(aead.saltLen)
        }
        var out: [Data] = []
        while true {
            guard let f = try take(aead.tagLen + 2) else { break }
            let n = (Int(f[0]) << 8) | Int(f[1])
            guard n <= 0xFFFF else { throw NSError(domain: "ss", code: 1) }
            guard let chunk = try take(n + aead.tagLen) else { break }
            out.append(chunk)
        }
        return out
    }

    private func take(_ size: Int) throws -> Data? {
        guard buf.count >= size else { return nil }
        let raw = buf.prefix(size); buf.removeFirst(size)
        defer { decCtr &+= 1 }
        return try aead.open(raw, nonce: nonce(decSalt!, decCtr))
    }
}

/// UDP Shadowsocks: датаграм = [случайный salt][один AEAD-пакет, nonce = salt[0..8] + 0].
final class SsUdpCoder {
    let aead: Aead
    init(method: String, password: String) { aead = Aead(method: method, password: password) }

    func encode(_ payload: Data) throws -> Data {
        let salt = Data((0..<aead.saltLen).map { _ in UInt8.random(in: 0...255) })
        var nonce = Data(salt.prefix(aead.nonceLen - 4)); nonce.append(contentsOf: [0, 0, 0, 0])
        return salt + (try aead.seal(payload, nonce: nonce))
    }

    func decode(_ data: Data) throws -> Data? {
        guard data.count > aead.saltLen + aead.tagLen else { return nil }
        let salt = data.prefix(aead.saltLen)
        var nonce = Data(salt.prefix(aead.nonceLen - 4)); nonce.append(contentsOf: [0, 0, 0, 0])
        return try aead.open(data.dropFirst(aead.saltLen), nonce: nonce)
    }
}

// MARK: - Соединение с сервером

/// Одно соединение с прокси-сервером = один канал до цели (target задаётся в openChannel).
/// Весь ввод-вывод — единый цикл чтения pumpRead; внешний код только подписывается на onData.
final class ProxyConn {
    enum Mode {
        case ss(host: String, port: Int, method: String, password: String)
        case trojan(host: String, port: Int, password: String, sni: String)
        case vless(host: String, port: Int, uuid: String, tls: Bool, sni: String,
                   network: String, path: String, wsHost: String)
    }

    let mode: Mode
    /// UDP-режим (vless/trojan over stream): каждый входящий кусок = [заголовок][payload].
    var udpMode = false
    private var conn: NWConnection?
    private var ready = false
    private var ws = false
    private var hsBuf = Data()
    private var ss: SsChunks?
    private var pendingOpen: (target: (String, Int), initial: Data?)?
    private var vlessBuf = Data()
    private(set) var closed = false

    var onOpen: (() -> Void)?
    var onData: ((Data) -> Void)?
    var onClose: ((Error?) -> Void)?

    init(mode: Mode) { self.mode = mode }

    private var server: (String, Int) {
        switch mode {
        case .ss(let h, let p, _, _): return (h, p)
        case .trojan(let h, let p, _, _): return (h, p)
        case .vless(let h, let p, _, _, _, _, _, _): return (h, p)
        }
    }

    private var tlsOn: Bool {
        switch mode {
        case .ss: return false
        case .trojan: return true
        case .vless(_, _, _, let tls, _, _, _, _): return tls
        }
    }

    private var sni: String {
        switch mode {
        case .ss: return ""
        case .trojan(_, _, _, let s): return s
        case .vless(_, _, _, _, let s, _, _, _): return s
        }
    }

    func start() {
        let params: NWParameters
        if tlsOn {
            let t = NWProtocolTLS.Options()
            if !sni.isEmpty {
                sni.withCString { sec_protocol_options_set_tls_server_name(t.securityProtocolOptions, $0) }
            }
            params = NWParameters(tls: t, tcp: NWProtocolTCP.Options())
        } else {
            params = NWParameters(tcp: NWProtocolTCP.Options())
        }
        if case .vless(_, _, _, _, _, let net, _, _) = mode, net == "ws" { ws = true }
        let port = NWEndpoint.Port(rawValue: UInt16(truncatingIfNeeded: max(1, server.1))) ?? 443
        conn = NWConnection(host: NWEndpoint.Host(server.0), port: port, using: params)
        conn?.stateUpdateHandler = { [weak self] st in
            guard let self else { return }
            switch st {
            case .ready:
                if self.ws { self.sendWsHandshake() } else { self.markReady() }
            case .failed(let e): self.fail(e)
            case .cancelled: if !self.closed { self.fail(nil) }
            default: break
            }
        }
        if case .ss(_, _, let m, let pass) = mode {
            ss = SsChunks(aead: Aead(method: m, password: pass))
        }
        conn?.start(queue: Engine.queue)
    }

    func cancel() { fail(nil) }

    // MARK: Открытие канала

    func openChannel(target: (String, Int), initial: Data? = nil) {
        if ready { sendOpen(target: target, initial: initial) }
        else { pendingOpen = (target, initial) }
    }

    private func sendOpen(target: (String, Int), initial: Data?) {
        switch mode {
        case .ss:
            var head = AddrCoder.encode(host: target.0, port: target.1)
            if let initial { head.append(initial) }
            sendRaw((try? ss?.encode(head)) ?? Data())
        case .trojan(_, _, let pass, _):
            var head = Data(pass.utf8).map { String(format: "%02x", $0) }.joined().data(using: .ascii)!
            head.append(contentsOf: [13, 10])
            head.append(AddrCoder.encode(host: target.0, port: target.1))
            if let initial { head.append(initial) }
            sendRaw(head)
        case .vless(_, _, let uuid, _, _, _, _, _):
            var head = Data([0])
            head.append(contentsOf: ProxyConn.uuidBytes(uuid))
            head.append(0)
            head.append(AddrCoder.encode(host: target.0, port: target.1))
            if let initial { head.append(initial) }
            sendMessage(head)
        }
    }

    /// Данные внутрь канала.
    func write(_ data: Data) {
        guard !data.isEmpty else { return }
        if ws { sendMessage(data) }
        else if case .ss = mode { sendRaw((try? ss?.encode(data)) ?? Data()) }
        else { sendRaw(data) }
    }

    func closeWrite() {
        Engine.queue.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            self?.conn?.send(content: Data(), contentContext: .defaultStream, isComplete: true,
                             completion: .contentProcessed { _ in })
        }
    }

    // MARK: Исходящие фреймы

    private func sendRaw(_ data: Data) {
        guard !data.isEmpty else { return }
        conn?.send(content: data, completion: .contentProcessed { _ in })
    }

    private func sendMessage(_ payload: Data) {
        if ws { sendRaw(wsFrame(payload, opcode: 0x2)) } else { sendRaw(payload) }
    }

    private func wsFrame(_ payload: Data, opcode: UInt8) -> Data {
        var out = Data([0x80 | opcode])
        let n = payload.count
        let mask = Data((0..<4).map { _ in UInt8.random(in: 0...255) })
        if n < 126 {
            out.append(UInt8(0x80 | n))
        } else if n <= 0xFFFF {
            out.append(0x80 | 126)
            out.append(UInt8(truncatingIfNeeded: n >> 8)); out.append(UInt8(truncatingIfNeeded: n))
        } else {
            out.append(0x80 | 127)
            for s in stride(from: 56, through: 0, by: -8) { out.append(UInt8(truncatingIfNeeded: n >> s)) }
        }
        out.append(mask)
        for (i, b) in payload.enumerated() { out.append(b ^ mask[i % 4]) }
        return out
    }

    // MARK: Входящий поток

    private func markReady() {
        guard !ready else { return }
        ready = true
        pumpRead()
        fireOpen()
    }

    private func fireOpen() {
        guard let o = pendingOpen else { return }
        pendingOpen = nil
        sendOpen(target: o.target, initial: o.initial)
        onOpen?()
    }

    private func sendWsHandshake() {
        var path = "/"
        var whost = server.0
        if case .vless(_, _, _, _, _, _, let p, let h) = mode {
            if !p.isEmpty { path = p.hasPrefix("/") ? p : "/" + p }
            if !h.isEmpty { whost = h }
        }
        let key = Data((0..<16).map { _ in UInt8.random(in: 0...255) }).base64EncodedString()
        let req = "GET \(path) HTTP/1.1\r\nHost: \(whost)\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" +
                  "Sec-WebSocket-Key: \(key)\r\nSec-WebSocket-Version: 13\r\n\r\n"
        conn?.send(content: Data(req.utf8), completion: .contentProcessed { _ in })
    }

    private func tryFinishWsHandshake() {
        let sep = Data([13, 10, 13, 10])
        guard let range = hsBuf.range(of: sep) else { return }
        let head = String(data: hsBuf.prefix(upTo: range.lowerBound), encoding: .utf8) ?? ""
        let rest = hsBuf.suffix(from: range.upperBound)
        hsBuf = Data()
        guard head.contains(" 101 ") else { fail(nil); return }
        ready = true
        if !rest.isEmpty { feedWs(rest) }
        pumpRead()
        fireOpen()
    }

    private func pumpRead() {
        conn?.receive(minimumIncompleteLength: 1, maximumLength: 65535) { [weak self] data, _, done, error in
            guard let self else { return }
            if let error { self.fail(error); return }
            if done { self.upstreamFinished(); return }
            if let data, !data.isEmpty {
                if self.ws {
                    if self.ready { self.feedWs(data) }
                    else { self.hsBuf.append(data); self.tryFinishWsHandshake() }
                } else {
                    self.feed(data)
                }
            }
            if !self.closed { self.pumpRead() }
        }
    }

    private func upstreamFinished() {
        if udpMode {
            onClose?(nil)
        } else {
            // Конец потока от сервера: сообщим, а соединение закроется само
            onClose?(nil)
        }
    }

    private func feed(_ data: Data) {
        if case .ss = mode {
            guard let chunks = try? ss?.decode(data) else { fail(nil); return }
            for c in chunks { onData?(c) }
        } else if case .vless = mode {
            handleVless(data)
        } else {
            onData?(data)
        }
    }

    private func handleVless(_ chunk: Data) {
        if udpMode {
            var d = chunk
            guard d.count >= 18, d.removeFirst() == 0 else { return }
            d.removeFirst(16)
            guard d.removeFirst() == 0, AddrCoder.parse(&d) != nil else { return }
            if !d.isEmpty { onData?(d) }
        } else {
            vlessBuf.append(chunk)
            stripVlessHeaderIfPresent()
        }
    }

    /// У VLESS первый кусок потока = [ver][uuid][addons][addr] — отбрасываем.
    private func stripVlessHeaderIfPresent() {
        var d = vlessBuf
        guard d.count >= 18, d.removeFirst() == 0 else { return }
        d.removeFirst(16)
        guard d.removeFirst() == 0, AddrCoder.parse(&d) != nil else { return }
        vlessBuf = Data()
        if !d.isEmpty { onData?(d) }
    }

    private var wsBuf = Data()
    private func feedWs(_ data: Data) {
        wsBuf.append(data)
        while wsBuf.count >= 2 {
            let b0 = wsBuf[0], b1 = wsBuf[1]
            let op = b0 & 0x0F
            let masked = b1 & 0x80 != 0
            var len = Int(b1 & 0x7F)
            var off = 2
            if len == 126 {
                guard wsBuf.count >= 4 else { return }
                len = (Int(wsBuf[2]) << 8) | Int(wsBuf[3]); off = 4
            } else if len == 127 {
                guard wsBuf.count >= 10 else { return }
                len = 0
                for i in 2..<10 { len = (len << 8) | Int(wsBuf[i]) }
                off = 10
            }
            let maskLen = masked ? 4 : 0
            guard wsBuf.count >= off + maskLen + len else { return }
            var payload = wsBuf.subdata(in: (off + maskLen)..<(off + maskLen + len))
            if masked {
                let mask = wsBuf.subdata(in: off..<(off + 4))
                for i in payload.indices { payload[i] ^= mask[i % 4] }
            }
            wsBuf.removeFirst(off + maskLen + len)
            if op == 0x8 { fail(nil); return }
            if op == 0x9 {   // ping → pong (маскированный, от клиента)
                sendRaw(wsFrame(payload, opcode: 0xA))
                continue
            }
            if op == 0x1 || op == 0x2 || op == 0 {
                feed(payload)
            }
        }
    }

    private func fail(_ e: Error?) {
        guard !closed else { return }
        closed = true
        conn?.cancel()
        onClose?(e)
    }

    static func uuidBytes(_ s: String) -> [UInt8] {
        let h = s.replacingOccurrences(of: "-", with: "")
        guard h.count == 32 else { return Array(repeating: 0, count: 16) }
        var out: [UInt8] = []
        var i = h.startIndex
        while i < h.endIndex {
            let j = h.index(i, offsetBy: 2)
            out.append(UInt8(h[i..<j], radix: 16) ?? 0)
            i = j
        }
        return out
    }
}
