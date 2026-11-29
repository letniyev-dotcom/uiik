import Foundation

/// Персистентность настроек и подписок (аналог Store.kt на Android).
final class Store {
    static let shared = Store()
    private let d = UserDefaults.standard

    private init() {}

    var subs: [Subscription] {
        get {
            guard let s = d.string(forKey: "subs"),
                  let data = s.data(using: .utf8) else { return [] }
            return (try? JSONDecoder().decode([Subscription].self, from: data)) ?? []
        }
        set {
            d.set(try? JSONEncoder().encode(newValue), forKey: "subs")
        }
    }

    /// Умное подключение: само выбирает сервер и поднимается после перезагрузки (On Demand).
    var smart: Bool {
        get { d.object(forKey: "smart") as? Bool ?? true }
        set { d.set(newValue, forKey: "smart") }
    }

    var theme: ThemeMode {
        get { ThemeMode(rawValue: d.object(forKey: "theme") as? Int ?? -1) ?? .system }
        set { d.set(newValue.rawValue, forKey: "theme") }
    }

    /// Развёрнутые подписки в списке.
    var opened: Set<String> {
        get { Set(d.stringArray(forKey: "opened") ?? []) }
        set { d.set(Array(newValue), forKey: "opened") }
    }

    var selected: String? {
        get { d.string(forKey: "selected") }
        set { d.set(newValue, forKey: "selected") }
    }

    /// Постоянный идентификатор устройства: панели подписок с лимитом устройств ждут его в заголовках.
    var hwid: String {
        if let k = d.string(forKey: "hwid") { return k }
        let n = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16).description
        d.set(n, forKey: "hwid")
        return n
    }
}
