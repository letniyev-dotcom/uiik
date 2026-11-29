import Foundation
import Network
import NetworkExtension
import Darwin

enum TunnelError: Error {
    case noServers
    case cancelled
}

final class Engine {
    static let queue = DispatchQueue(label: "app.letnievpn.engine")
    static let tunIP: IPv4Addr = IPv4.addr("198.18.0.1")!
    static let tunDNS: IPv4Addr = IPv4.addr("198.18.0.2")!

    weak var provider: NEPacketTunnelProvider?
    let links: [String]
    let smart: Bool

    private var proxies: [Proxy] = []
    private var idx = 0
    private var stack: TcpStack?
    private var udp: UdpRelay?
    private var monitor: DispatchWorkItem?
    private var running = false
    private var bad = 0
    private(set) var lastProbeMs = -1
    private(set) var activeLink = ""
    private(set) var activeDesc = ""
    private(set) var lastError = ""
    private var logBuf: [String] = []

    init(provider: NEPacketTunnelProvider, links: [String], smart: Bool) {
        self.provider = provider
        self.links = links
        self.smart = smart
    }

    func log(_ s: String) {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        logBuf.append("\(f.string(from: Date())) \(s)")
        if logBuf.count > 100 { logBuf.removeFirst(logBuf.count - 100) }
        NSLog("letnievpn: %@", s)
    }

    func start() async throws {
        proxies = links
            .compactMap { LinkParser.parse($0) }
            .filter { LinkParser.supportReason($0) == nil }
        guard !proxies.isEmpty else {
            lastError = "нет поддерживаемых серверов (нужны ss / trojan / vless без reality и grpc)"
            log(lastError)
            throw TunnelError.noServers
        }
        running = true
        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: "127.0.0.1")
        let v4 = NEIPv4Settings(addresses: ["198.18.0.1"], subnetMasks: ["255.255.0.0"])
        v4.includedRoutes = [NEIPv4Route.default()]
        settings.ipv4Settings = v4
        settings.dnsSettings = NEDNSSettings(servers: ["198.18.0.2"])
        settings.mtu = 1500
        try await provider?.setTunnelNetworkSettings(settings)
        log("туннель поднят, кандидатов: \(proxies.count)")
        try await selectServer()
        armRead()
        startMonitor()
    }

    func stop() {
        running = false
        monitor?.cancel()
        Engine.queue.async { [weak self] in
            self?.stack?.closeAll()
            self?.udp?.closeAll()
        }
        log("остановлено")
    }

    func statusDict() -> [String: Any] {
        ["link": activeLink, "delay": lastProbeMs, "server": activeDesc,
         "error": lastError, "log": logBuf.suffix(15).joined(separator: "\n")]
    }

    // MARK: - Выбор сервера (аналог connect() на Android)

    private func selectServer() async throws {
        let order: [Int]
        if smart { order = Array(proxies.indices) }
        else { order = [min(idx, proxies.count - 1)] }
        for i in order where running {
            let p = proxies[i]
            log("пробую \(describe(p))")
            if await probe(p) {
                idx = i
                activeLink = link(for: p)
                activeDesc = describe(p)
                beginServe(p)
                log("подключено: \(describe(p))")
                return
            }
        }
        guard running else { throw TunnelError.cancelled }
        // Проверочные адреса могли быть недоступны — остаёмся на первом,
        // монитор продолжит проверять и переключит (как на Android).
        idx = order.first ?? 0
        activeLink = ""
        activeDesc = describe(proxies[idx])
        beginServe(proxies[idx])
        log("нет подтверждённого сервера — остаюсь на \(activeDesc)")
    }

    private func beginServe(_ p: Proxy) {
        let m = mode(p)
        Engine.queue.async { [weak self] in
            guard let self else { return }
            self.stack = TcpStack(
                write: { [weak self] d in self?.writePacket(d) },
                makeProxy: { ProxyConn(mode: m) }
            )
            self.udp = UdpRelay(
                write: { [weak self] d in self?.writePacket(d) },
                mode: m,
                makeStream: { ProxyConn(mode: m) }
            )
        }
    }

    func mode(_ p: Proxy) -> ProxyConn.Mode {
        switch p.protocolName {
        case "shadowsocks":
            return .ss(host: p.host, port: p.port,
                       method: p.method ?? "aes-256-gcm", password: p.secret)
        case "trojan":
            return .trojan(host: p.host, port: p.port, password: p.secret,
                           sni: p.query["sni"] ?? p.host)
        case "vless":
            let sec = (p.query["security"] ?? "").lowercased()
            return .vless(host: p.host, port: p.port, uuid: p.secret,
                          tls: sec == "tls", sni: p.query["sni"] ?? p.host,
                          network: (p.query["type"] ?? "tcp").lowercased(),
                          path: p.query["path"] ?? "",
                          wsHost: p.query["host"] ?? p.host)
        default:
            return .ss(host: p.host, port: p.port, method: "aes-256-gcm", password: p.secret)
        }
    }

    private func describe(_ p: Proxy) -> String {
        let (cc, name) = LinkParser.splitFlag(p.remark.isEmpty ? p.host : p.remark)
        let f = flagStr(cc)
        return "\(f.isEmpty ? "" : f + " ")\(name)"
    }

    private func flagStr(_ cc: String) -> String {
        guard cc.count == 2 else { return "" }
        return cc.uppercased().unicodeScalars.reduce(into: "") {
            let v = $1.value
            guard (65...90).contains(v), let s = UnicodeScalar(0x1F1E6 + v - 65) else { return }
            $0.unicodeScalars.append(s)
        }
    }

    private func link(for p: Proxy) -> String {
        links.first { l in
            guard let q = LinkParser.parse(l) else { return false }
            return q.host == p.host && q.port == p.port && q.protocolName == p.protocolName
        } ?? ""
    }

    // MARK: - Проба настоящим трафиком: GET /generate_204 через прокси

    private func probe(_ p: Proxy) async -> Bool {
        await withCheckedContinuation { cont in
            var resumed = false
            func once(_ v: Bool) {
                if !resumed { resumed = true; cont.resume(returning: v) }
            }
            let c = ProxyConn(mode: mode(p))
            let t0 = DispatchTime.now().uptimeNanoseconds
            c.onOpen = {
                let req = "GET /generate_204 HTTP/1.1\r\nHost: www.gstatic.com\r\nConnection: close\r\n\r\n"
                c.openChannel(target: ("www.gstatic.com", 80), initial: Data(req.utf8))
            }
            c.onData = { d in
                if String(data: d, encoding: .utf8)?.contains("204") ?? false {
                    self.lastProbeMs = Int((DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000)
                    c.cancel()
                    once(true)
                }
            }
            c.onClose = { _ in once(false) }
            c.start()
            Engine.queue.asyncAfter(deadline: .now() + 8) { once(false) }
        }
    }

    // MARK: - Мониторинг (аналог startMonitor на Android)

    private func startMonitor() {
        guard running else { return }
        let w = DispatchWorkItem { [weak self] in
            guard let self, self.running else { return }
            Task { await self.monitorTick() }
        }
        monitor = w
        Engine.queue.asyncAfter(deadline: .now() + 6, execute: w)
    }

    private func monitorTick() async {
        guard running else { return }
        let p = proxies[min(idx, proxies.count - 1)]
        if await probe(p) {
            bad = 0
        } else {
            bad += 1
            lastProbeMs = -1
            log("проверка трафика: нет ответа (\(bad))")
            if bad >= 2 {
                bad = 0
                if smart && proxies.count > 1 {
                    log("переключаю сервер")
                    idx = (idx + 1) % proxies.count
                    activeDesc = describe(proxies[idx])
                    activeLink = ""
                    lastError = ""
                    beginServe(proxies[idx])
                } else {
                    lastError = "сервер не отвечает"
                }
            }
        }
        Engine.queue.async { [weak self] in self?.udp?.sweep() }
        startMonitor()
    }

    // MARK: - Пакеты

    private func armRead() {
        provider?.packetFlow.readPackets { [weak self] packets, _ in
            Engine.queue.async {
                for d in packets { self?.handlePacket(d) }
            }
            self?.armRead()
        }
    }

    private func handlePacket(_ d: Data) {
        guard let pkt = IPv4.parse(d) else { return }
        switch pkt.proto {
        case 6:
            guard let seg = TcpCodec.parse(pkt.payload) else { return }
            stack?.handle(pkt, seg)
        case 17:
            udp?.handle(pkt)
        case 1:
            replyIcmp(pkt)
        default:
            break
        }
    }

    private func replyIcmp(_ pkt: IPv4.Packet) {
        guard pkt.payload.count >= 8, pkt.payload[0] == 8 else { return }  // echo request
        var p = pkt.payload
        p[0] = 0
        p[2] = 0; p[3] = 0
        let c = IPv4.checksum(p)
        p[2] = UInt8(truncatingIfNeeded: c >> 8); p[3] = UInt8(truncatingIfNeeded: c)
        let out = IPv4.build(src: pkt.dst, dst: pkt.src, proto: 1, payload: p, ident: pkt.ident)
        writePacket(out)
    }

    private func writePacket(_ d: Data) {
        provider?.packetFlow.writePackets([d], withProtocols: [NSNumber(value: AF_INET)])
    }
}
