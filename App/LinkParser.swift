import Foundation

/// Разобранная ссылка на прокси (vless / trojan / ss).
struct Proxy {
    let protocolName: String
    let host: String
    let port: Int
    let remark: String
    /// uuid для vless, пароль для trojan/ss
    let secret: String
    let method: String?
    let query: [String: String]
}

enum LinkParser {
    static let schemes = ["vless://", "vmess://", "trojan://", "ss://"]

    static func isLink(_ s: String) -> Bool {
        schemes.contains { s.lowercased().hasPrefix($0) }
    }

    static func b64urlDecode(_ s: String) -> Data? {
        var n = s.trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while n.count % 4 != 0 { n.append("=") }
        return Data(base64Encoded: n)
    }

    static func parse(_ link: String) -> Proxy? {
        let l = link.trimmingCharacters(in: .whitespaces)
        do {
            if l.lowercased().hasPrefix("vless://") { return try parseUri(l, "vless") }
            if l.lowercased().hasPrefix("trojan://") { return try parseUri(l, "trojan") }
            if l.lowercased().hasPrefix("ss://") { return try parseSs(l) }
            return nil
        } catch { return nil }
    }

    /// Сервер для списка; unsupportedReason заполняется, если ядро протокол не тянет.
    static func toServer(_ link: String) -> Server? {
        guard let p = parse(link) else {
            let scheme = link.components(separatedBy: "://").first ?? ""
            if !scheme.isEmpty {
                return Server(id: stableId(link), name: scheme, cc: "", host: "-", port: 0,
                              link: link.trimmingCharacters(in: .whitespaces),
                              unsupportedReason: scheme == "vmess"
                                  ? "VMess не поддерживается ядром"
                                  : "ссылка не разобралась")
            }
            return nil
        }
        let (cc, name) = splitFlag(p.remark.isEmpty ? p.host : p.remark)
        return Server(
            id: stableId(link),
            name: name.isEmpty ? p.host : name,
            cc: cc, host: p.host, port: p.port,
            link: link.trimmingCharacters(in: .whitespaces),
            unsupportedReason: supportReason(p))
    }

    /// Почему ядро этой сборки не сможет подключиться к серверу (nil — сможет).
    static func supportReason(_ p: Proxy) -> String? {
        switch p.protocolName {
        case "shadowsocks":
            let m = (p.method ?? "").lowercased()
            let ok = ["aes-128-gcm", "aes-256-gcm", "chacha20-ietf-poly1305"].contains(m)
            return ok ? nil : "шифр \(m) не поддерживается"
        case "trojan":
            let t = (p.query["type"] ?? "tcp").lowercased()
            return t == "tcp" ? nil : "транспорт \(t) не поддерживается"
        case "vless":
            let t = (p.query["type"] ?? "tcp").lowercased()
            let sec = (p.query["security"] ?? "").lowercased()
            if t == "grpc" { return "gRPC не поддерживается ядром" }
            if sec == "reality" { return "REALITY не поддерживается ядром" }
            if !["", "tls", "none"].contains(sec) { return "security \(sec) не поддерживается" }
            return nil
        default:
            return "протокол \(p.protocolName) не поддерживается"
        }
    }

    // MARK: - vless / trojan

    private struct Parts {
        var user: String?; var host: String; var port: Int
        var query: [String: String]; var frag: String
    }

    private static func dec(_ s: String) -> String {
        s.removingPercentEncoding ?? s
    }

    private static func splitUri(_ rest: String) throws -> Parts {
        var s = rest
        var frag = ""
        if let h = s.firstIndex(of: "#") {
            frag = dec(String(s[s.index(after: h)...]))
            s = String(s[..<h])
        }
        var query = ""
        if let qi = s.firstIndex(of: "?") {
            query = String(s[s.index(after: qi)...])
            s = String(s[..<qi])
        }
        if s.hasSuffix("/") { s = String(s.dropLast()) }
        var user: String? = nil
        var hp = s
        if let at = s.lastIndex(of: "@") {
            user = String(s[..<at])
            hp = String(s[s.index(after: at)...])
        }
        let host: String, port: Int
        if hp.hasPrefix("[") {
            guard let end = hp.firstIndex(of: "]") else { throw NSError(domain: "parse", code: 1) }
            host = String(hp[hp.index(after: hp.startIndex)..<end])
            port = Int(hp[hp.index(end, offsetBy: 2)...]) ?? 443
        } else {
            guard let c = hp.lastIndex(of: ":") else { throw NSError(domain: "parse", code: 2) }
            host = String(hp[..<c])
            port = Int(hp[hp.index(after: c)...]) ?? 443
        }
        var q: [String: String] = [:]
        for kv in query.split(separator: "&") {
            if let i = kv.firstIndex(of: "=") {
                q[String(kv[..<i])] = dec(String(kv[kv.index(after: i)...]))
            }
        }
        return Parts(user: user, host: host, port: port, query: q, frag: frag)
    }

    private static func parseUri(_ link: String, _ proto: String) throws -> Proxy {
        let rest = link.dropFirst(link.range(of: "://")!.upperBound)
        var u = try splitUri(String(rest))
        if proto == "trojan" && (u.query["security"] ?? "").isEmpty { u.query["security"] = "tls" }
        return Proxy(protocolName: proto, host: u.host, port: u.port, remark: u.frag,
                     secret: dec(u.user ?? ""), method: u.query["encryption"], query: u.query)
    }

    // MARK: - shadowsocks

    private static func parseSs(_ link: String) throws -> Proxy {
        var s = String(link.dropFirst("ss://".count))
        var frag = ""
        if let h = s.firstIndex(of: "#") {
            frag = dec(String(s[s.index(after: h)...]))
            s = String(s[..<h])
        }
        if let qi = s.firstIndex(of: "?") { s = String(s[..<qi]) }
        if s.hasSuffix("/") { s = String(s.dropLast()) }
        var userInfo: String, hostPort: String
        if let at = s.lastIndex(of: "@") {
            userInfo = String(s[..<at]); hostPort = String(s[s.index(after: at)...])
        } else {
            guard let whole = b64urlDecode(s).flatMap({ String(data: $0, encoding: .utf8) })
            else { throw NSError(domain: "parse", code: 3) }
            guard let at = whole.lastIndex(of: "@") else { throw NSError(domain: "parse", code: 4) }
            userInfo = String(whole[..<at]); hostPort = String(whole[whole.index(after: at)...])
        }
        var ui = dec(userInfo)
        if !ui.contains(":"), let dd = b64urlDecode(ui) {
            ui = String(data: dd, encoding: .utf8) ?? ui
        }
        let method = ui.components(separatedBy: ":").first ?? ""
        let password = ui.components(separatedBy: ":").dropFirst().joined(separator: ":")
        let host: String, port: Int
        if hostPort.hasPrefix("[") {
            guard let end = hostPort.firstIndex(of: "]") else { throw NSError(domain: "parse", code: 5) }
            host = String(hostPort[hostPort.index(after: hostPort.startIndex)..<end])
            port = Int(hostPort[hostPort.index(end, offsetBy: 2)...]) ?? 8388
        } else {
            guard let c = hostPort.lastIndex(of: ":") else { throw NSError(domain: "parse", code: 6) }
            host = String(hostPort[..<c])
            port = Int(hostPort[hostPort.index(after: c)...]) ?? 8388
        }
        return Proxy(protocolName: "shadowsocks", host: host, port: port, remark: frag,
                     secret: password, method: method, query: [:])
    }

    // MARK: - общее

    /// Стабильный id из содержимого ссылки.
    static func stableId(_ link: String) -> String {
        let bytes = Array(link.trimmingCharacters(in: .whitespaces).utf8)
        var h: UInt64 = 0xcbf29ce484222325
        for b in bytes { h ^= UInt64(b); h &*= 0x100000001b3 }
        return String(format: "%016llx", h)
    }

    /// Достаёт эмодзи-флаг из названия: «🇫🇮 Финляндия» → ("FI", "Финляндия").
    static func splitFlag(_ remark: String) -> (String, String) {
        let cps = Array(remark.unicodeScalars)
        var i = 0
        while i < cps.count - 1 {
            let a = Int(cps[i].value), b = Int(cps[i + 1].value)
            if (0x1F1E6...0x1F1FF).contains(a), (0x1F1E6...0x1F1FF).contains(b) {
                let cc = String(UnicodeScalar(65 + a - 0x1F1E6)!) + String(UnicodeScalar(65 + b - 0x1F1E6)!)
                var rest = ""
                for (k, cp) in cps.enumerated() where k != i && k != i + 1 {
                    rest.unicodeScalars.append(cp)
                }
                let cleaned = rest.trimmingCharacters(in: CharacterSet(charactersIn: "-|· "))
                return (cc, cleaned.trimmingCharacters(in: .whitespaces))
            }
            i += 1
        }
        return ("", remark.trimmingCharacters(in: .whitespaces))
    }
}
