import Foundation
import Network

/// UDP через прокси. Shadowsocks/Trojan — нативным UDP до сервера (по спецификации),
/// VLESS — через поток (udp-over-stream, как в xray для tcp/ws транспорта).
final class UdpRelay {
    struct Key: Hashable {
        let srcPort: UInt16
        let dst: IPv4Addr
        let dstPort: UInt16
    }

    final class Assoc {
        let key: Key
        /// Адрес-источник в ответе клиенту (подменённый DNS вернём под виртуальным адресом).
        let displaySrc: IPv4Addr
        let realDst: IPv4Addr
        let realPort: Int
        var lastActive = Date()
        var udpConn: NWConnection?
        var stream: ProxyConn?
        var ssCoder: SsUdpCoder?
        var trojanPrefix: Data?
        var vlessHdr: Data?
        weak var relay: UdpRelay?

        init(key: Key, displaySrc: IPv4Addr, realDst: IPv4Addr, realPort: Int) {
            self.key = key; self.displaySrc = displaySrc
            self.realDst = realDst; self.realPort = realPort
        }

        func start() {
            if let sc = stream {
                sc.onData = { [weak self] d in
                    guard let self else { return }
                    Engine.queue.async { self.deliverLocal(d) }
                }
                sc.onClose = { _ in }
                sc.start()
            } else if let c = udpConn {
                c.start(queue: Engine.queue)
                pumpUdp()
            }
        }

        private func pumpUdp() {
            udpConn?.receiveMessage { [weak self] data, _, _, error in
                guard let self, error == nil else { return }
                if let data, !data.isEmpty { self.handleUdp(data) }
                self.pumpUdp()
            }
        }

        private func handleUdp(_ d: Data) {
            var body = d
            if let coder = ssCoder {
                guard let opened = try? coder.decode(d), let b = opened else { return }
                body = b
            } else if let p = trojanPrefix, body.count > p.count, body.prefix(p.count) == p {
                body.removeFirst(p.count)
            }
            guard AddrCoder.parse(&body) != nil else { return }  // заголовок адреса отбрасываем
            deliverLocal(body)
        }

        private func deliverLocal(_ payload: Data) {
            relay?.deliver(key: key, src: displaySrc, payload: payload)
        }

        func send(_ payload: Data) {
            lastActive = Date()
            let addr = AddrCoder.encode(host: IPv4.string(realDst), port: realPort)
            if let coder = ssCoder {
                guard let out = try? coder.encode(addr + payload) else { return }
                udpConn?.send(content: out, completion: .contentProcessed { _ in })
            } else if let p = trojanPrefix {
                udpConn?.send(content: p + addr + payload, completion: .contentProcessed { _ in })
            } else if let sc = stream, let h = vlessHdr {
                sc.write(h + addr + payload)
            }
        }

        func close() { udpConn?.cancel(); stream?.cancel() }
    }

    private var assocs: [Key: Assoc] = [:]
    let write: (Data) -> Void
    let mode: ProxyConn.Mode
    let makeStream: () -> ProxyConn

    init(write: @escaping (Data) -> Void, mode: ProxyConn.Mode,
         makeStream: @escaping () -> ProxyConn) {
        self.write = write; self.mode = mode; self.makeStream = makeStream
    }

    private var server: (String, Int) {
        switch mode {
        case .ss(let h, let p, _, _): return (h, p)
        case .trojan(let h, let p, _, _): return (h, p)
        case .vless(let h, let p, _, _, _, _, _, _): return (h, p)
        }
    }

    private var serverPort: NWEndpoint.Port {
        NWEndpoint.Port(rawValue: UInt16(truncatingIfNeeded: max(1, server.1))) ?? 443
    }

    func closeAll() { for (_, a) in assocs { a.close() }; assocs.removeAll() }

    func sweep() {
        let now = Date()
        for (k, a) in assocs where now.timeIntervalSince(a.lastActive) > 60 {
            a.close(); assocs.removeValue(forKey: k)
        }
    }

    func handle(_ pkt: IPv4.Packet) {
        guard pkt.payload.count >= 8 else { return }
        let b = [UInt8](pkt.payload)
        let srcPort = (UInt16(b[0]) << 8) | UInt16(b[1])
        let dstPort = (UInt16(b[2]) << 8) | UInt16(b[3])
        let udpLen = (Int(b[4]) << 8) | Int(b[5])
        guard udpLen >= 8, pkt.payload.count >= udpLen else { return }
        let payload = pkt.payload.subdata(in: 8..<udpLen)
        var dst = pkt.dst
        let displayDst = pkt.dst
        // DNS на наш виртуальный резолвер → реальный через туннель
        if dst == Engine.tunDNS && Int(dstPort) == 53 {
            dst = IPv4.addr("1.1.1.1")!
        }
        let key = Key(srcPort: srcPort, dst: dst, dstPort: dstPort)
        if let a = assocs[key] { a.send(payload); return }
        guard assocs.count < 128 else { return }

        let a = Assoc(key: key, displaySrc: displayDst, realDst: dst, realPort: Int(dstPort))
        switch mode {
        case .ss(_, _, let m, let pass):
            a.ssCoder = SsUdpCoder(method: m, password: pass)
            a.udpConn = NWConnection(host: NWEndpoint.Host(server.0), port: serverPort, using: .udp)
        case .trojan(_, _, let pass, _):
            var pre = Data(pass.utf8).map { String(format: "%02x", $0) }.joined().data(using: .ascii)!
            pre.append(contentsOf: [13, 10])
            a.trojanPrefix = pre
            a.udpConn = NWConnection(host: NWEndpoint.Host(server.0), port: serverPort, using: .udp)
        case .vless(_, _, let uuid, _, _, _, _, _):
            var h = Data([0]); h.append(contentsOf: ProxyConn.uuidBytes(uuid)); h.append(0)
            a.vlessHdr = h
            let sc = makeStream()
            sc.udpMode = true
            a.stream = sc
        }
        a.relay = self
        a.start()
        assocs[key] = a
        a.send(payload)
    }

    func deliver(key: Key, src: IPv4Addr, payload: Data) {
        var udp = Data()
        func u16(_ v: UInt16) {
            udp.append(UInt8(truncatingIfNeeded: v >> 8)); udp.append(UInt8(truncatingIfNeeded: v))
        }
        u16(key.dstPort); u16(key.srcPort)
        u16(UInt16(truncatingIfNeeded: 8 + payload.count)); u16(0)
        udp.append(payload)
        let ip = IPv4.build(src: src, dst: Engine.tunIP, proto: 17, payload: udp, ident: 0)
        write(ip)
    }
}
