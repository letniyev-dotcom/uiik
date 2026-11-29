import Foundation

enum VpnStatus: Equatable {
    case off
    case connecting
    case on
}

/// Один сервер из подписки. link — исходная ссылка vless/trojan/ss.
struct Server: Identifiable, Equatable, Codable {
    let id: String
    var name: String
    var cc: String
    var host: String
    var port: Int
    var link: String
    /// Задержка TCP в мс; -1 — недоступен; nil — ещё не меряли.
    var ping: Int? = nil
    /// Не пусто, если ядро этой сборки протокол сервера не тянет (reality/grpc/vmess…).
    var unsupportedReason: String? = nil

    init(id: String, name: String, cc: String, host: String, port: Int, link: String,
         ping: Int? = nil, unsupportedReason: String? = nil) {
        self.id = id; self.name = name; self.cc = cc; self.host = host
        self.port = port; self.link = link; self.ping = ping
        self.unsupportedReason = unsupportedReason
    }

    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        cc = try c.decodeIfPresent(String.self, forKey: .cc) ?? ""
        host = try c.decode(String.self, forKey: .host)
        port = try c.decode(Int.self, forKey: .port)
        link = try c.decode(String.self, forKey: .link)
        ping = try c.decodeIfPresent(Int.self, forKey: .ping)
        unsupportedReason = try c.decodeIfPresent(String.self, forKey: .unsupportedReason)
    }
}

struct Subscription: Identifiable, Equatable, Codable {
    let id: String
    var name: String
    var url: String
    var info: String
    var servers: [Server]
}

enum ThemeMode: Int { case system = -1, light = 0, dark = 1 }
