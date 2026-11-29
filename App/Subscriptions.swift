import Foundation
import UIKit

/// Загружает подписку по ссылке: список ссылок vless/trojan/ss, обычно в base64.
enum Subscriptions {
    static var lastError = ""

    struct Loaded {
        let name: String
        let info: String
        let links: [String]
    }

    // Панели отдают разный формат в зависимости от User-Agent — пробуем привычные клиенты
    private static let agents = ["Happ/4.9.0", "v2rayNG/1.10.0", "v2rayN/7.0.0"]

    static func fetch(_ url: String) async throws -> Loaded {
        var lastReason = ""
        guard let u = URL(string: url) else { throw err("некорректная ссылка") }
        for agent in agents {
            do {
                var req = URLRequest(url: u)
                req.timeoutInterval = 20
                req.setValue(agent, forHTTPHeaderField: "User-Agent")
                req.setValue("*/*", forHTTPHeaderField: "Accept")
                // Те же заголовки устройства, что Happ: панели с лимитом устройств без них отказывают
                req.setValue(Store.shared.hwid, forHTTPHeaderField: "x-hwid")
                req.setValue("iOS", forHTTPHeaderField: "x-device-os")
                req.setValue(UIDevice.current.systemVersion, forHTTPHeaderField: "x-ver-os")
                req.setValue(UIDevice.current.model, forHTTPHeaderField: "x-device-model")
                let (data, resp) = try await URLSession.shared.data(for: req)
                guard let http = resp as? HTTPURLResponse else { continue }
                guard (200...299).contains(http.statusCode) {
                    lastReason = "сервер ответил кодом \(http.statusCode)"; continue
                }
                let body = String(data: data, encoding: .utf8) ?? ""
                let links = extractLinks(body)
                if links.isEmpty { lastReason = "в ответе нет ссылок на серверы"; continue }
                let name = decodeTitle(http.value(forHTTPHeaderField: "profile-title"))
                    ?? u.host?.replacingOccurrences(of: "www.", with: "")
                    ?? "Подписка"
                lastError = ""
                return Loaded(name: name,
                              info: formatInfo(http.value(forHTTPHeaderField: "subscription-userinfo")),
                              links: links)
            } catch {
                lastReason = "ошибка сети: \(error.localizedDescription)"
            }
        }
        lastError = lastReason
        throw err(lastReason)
    }

    /// Тело ответа: либо ссылки построчно, либо весь ответ в base64.
    static func extractLinks(_ body: String) -> [String] {
        var text = body
        if let d = LinkParser.b64urlDecode(body),
           let s = String(data: d, encoding: .utf8), s.contains("://") {
            text = s
        }
        return text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { LinkParser.isLink($0) }
    }

    private static func decodeTitle(_ h: String?) -> String? {
        guard let h, !h.isEmpty, let d = LinkParser.b64urlDecode(h) else { return nil }
        return String(data: d, encoding: .utf8)
    }

    /// "upload=..;download=..;total=..;expire=.." → "12 ГБ из 50 ГБ · до 14 дек."
    static func formatInfo(_ h: String?) -> String {
        guard let h else { return "" }
        var up = 0, down = 0, total = 0, expire = 0
        for kv in h.split(separator: ";") {
            let p = kv.split(separator: "=")
            guard p.count == 2, let v = Int(p[1]) else { continue }
            switch p[0] {
            case "upload": up = v
            case "download": down = v
            case "total": total = v
            case "expire": expire = v
            default: break
            }
        }
        var parts: [String] = []
        if total > 0 { parts.append("\(gb(up + down)) из \(gb(total))") }
        if expire > 0 {
            let f = DateFormatter()
            f.dateFormat = "d MMM"
            f.locale = Locale(identifier: "ru_RU")
            parts.append("до \(f.string(from: Date(timeIntervalSince1970: TimeInterval(expire))))")
        }
        return parts.joined(separator: " · ")
    }

    private static func gb(_ bytes: Int) -> String {
        let v = Double(bytes) / 1e9
        return v >= 10 ? String(format: "%.0f ГБ", v) : String(format: "%.1f ГБ", v)
    }

    private static func err(_ s: String) -> NSError {
        NSError(domain: "sub", code: 1, userInfo: [NSLocalizedDescriptionKey: s])
    }
}
