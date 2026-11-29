import Foundation
import Network

enum Pinger {
    /// TCP-подключение к host:port, миллисекунды; nil — не удалось.
    static func measure(host: String, port: Int, timeoutMs: Int = 2500) async -> Int? {
        guard let port = NWEndpoint.Port(rawValue: UInt16(truncatingIfNeeded: max(1, port)))
        else { return nil }
        return await withCheckedContinuation { cont in
            let conn = NWConnection(host: NWEndpoint.Host(host), port: port, using: .tcp)
            let t0 = DispatchTime.now().uptimeNanoseconds
            var resumed = false
            func once(_ v: Int?) {
                if !resumed { resumed = true; conn.cancel(); cont.resume(returning: v) }
            }
            let timeout = DispatchWorkItem { once(nil) }
            conn.stateUpdateHandler = { st in
                switch st {
                case .ready:
                    timeout.cancel()
                    once(Int((DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000))
                case .failed, .cancelled:
                    timeout.cancel()
                    once(nil)
                default: break
                }
            }
            conn.start(queue: DispatchQueue(label: "ping.\(host)"))
            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(timeoutMs), execute: timeout)
        }
    }
}
