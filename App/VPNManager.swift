import Foundation
import NetworkExtension
import Combine

/// Управляет системным VPN-конфигом (NETunnelProviderManager) и передаёт
/// в расширение кандидатов: [самый быстрый …] в умном режиме, [выбранный] в ручном.
final class VPNManager: ObservableObject {
    static let shared = VPNManager()

    @Published private(set) var neStatus: NEVPNStatus = .invalid
    private var mgr: NETunnelProviderManager?

    private init() {
        NotificationCenter.default.addObserver(
            forName: .NEVPNStatusDidChange, object: nil, queue: .main
        ) { [weak self] note in
            guard let c = note.object as? NEVPNConnection else { return }
            Task { @MainActor in self?.neStatus = c.status }
        }
        Task { await load() }
    }

    func load() async {
        do {
            let all = try await NETunnelProviderManager.loadAllFromPreferences()
            if let m = all.first {
                mgr = m
            } else {
                let m = NETunnelProviderManager()
                let proto = NETunnelProviderProtocol()
                proto.providerBundleIdentifier = "app.letnievpn.ios.tunnel"
                proto.serverAddress = "letnievpn"
                m.protocolConfiguration = proto
                m.localizedDescription = "letnievpn"
                m.isEnabled = true
                try await m.saveToPreferences()
                mgr = m
            }
        } catch { }
    }

    func start(links: [String], smart: Bool) async throws {
        if mgr == nil { await load() }
        guard let m = mgr else { throw NSError(domain: "vpn", code: 1) }
        let proto = NETunnelProviderProtocol()
        proto.providerBundleIdentifier = "app.letnievpn.ios.tunnel"
        proto.serverAddress = "letnievpn"
        proto.providerConfiguration = [
            "links": links,
            "smart": smart,
            "hwid": Store.shared.hwid,
        ]
        m.protocolConfiguration = proto
        m.isEnabled = true
        // Умный режим = подниматься самому после перезагрузки (аналог BootReceiver на Android)
        m.isOnDemandEnabled = smart
        m.onDemandRules = [NEOnDemandRuleConnect()]
        try await m.saveToPreferences()
        try m.connection.startVPNTunnel()
    }

    func stop() {
        mgr?.connection.stopVPNTunnel()
        mgr?.isOnDemandEnabled = false
    }

    /// Живой статус из расширения: активный сервер, задержка, хвост лога.
    func statusMessage() async -> [String: Any]? {
        guard let s = mgr?.connection as? NETunnelProviderSession, s.status == .connected else { return nil }
        guard let req = try? JSONSerialization.data(withJSONObject: ["cmd": "status"]) else { return nil }
        return await withCheckedContinuation { cont in
            do {
                try s.sendProviderMessage(req) { data in
                    guard let data,
                          let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                    else { cont.resume(returning: nil); return }
                    cont.resume(returning: o)
                }
            } catch { cont.resume(returning: nil) }
        }
    }
}
