import NetworkExtension

class PacketTunnelProvider: NEPacketTunnelProvider {
    private var engine: Engine?

    override func startTunnel(options: [String: NSObject]?,
                              completionHandler: @escaping (Error?) -> Void) {
        let cfg = (protocolConfiguration as? NETunnelProviderProtocol)?.providerConfiguration ?? [:]
        let links = cfg["links"] as? [String] ?? []
        let smart = cfg["smart"] as? Bool ?? true
        let e = Engine(provider: self, links: links, smart: smart)
        engine = e
        Task {
            do {
                try await e.start()
                completionHandler(nil)
            } catch {
                e.log("ошибка запуска: \(error.localizedDescription)")
                completionHandler(error)
            }
        }
    }

    override func stopTunnel(with reason: NEProviderStopReason,
                             completionHandler: @escaping () -> Void) {
        engine?.stop()
        engine = nil
        completionHandler()
    }

    override func handleAppMessage(_ messageData: Data,
                                   completionHandler: ((Data?) -> Void)?) {
        Engine.queue.async { [weak self] in
            let dict = self?.engine?.statusDict() ?? [:]
            let data = try? JSONSerialization.data(withJSONObject: dict)
            completionHandler?(data)
        }
    }
}
