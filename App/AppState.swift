import SwiftUI
import Combine
import NetworkExtension

final class AppState: ObservableObject {
    @Published var vpn: VpnStatus = .off
    @Published var smart: Bool { didSet { Store.shared.smart = smart } }
    @Published var themeMode: ThemeMode { didSet { Store.shared.theme = themeMode } }

    @Published var subs: [Subscription]
    @Published var opened: Set<String> { didSet { Store.shared.opened = opened } }
    @Published var selectedServerId: String? { didSet { Store.shared.selected = selectedServerId } }

    /// Задержка через туннель, мс (-1 — нет данных); сервер, который реально в туннеле.
    @Published var tunnelDelay = -1
    @Published var activeServerLink: String?
    @Published var connError = ""

    private var cancellables = Set<AnyCancellable>()
    private var pollTimer: Timer?
    private var pingsRefreshing = false

    init() {
        let st = Store.shared
        smart = st.smart
        themeMode = st.theme
        subs = st.subs
        opened = st.opened
        selectedServerId = st.selected
    }

    private func save() { Store.shared.subs = subs }

    var allServers: [Server] { subs.flatMap(\.servers) }

    /// Кого показываем на главном экране. Умный — самый быстрый из поддерживаемых.
    var currentServer: Server? {
        let ok = allServers.filter { $0.unsupportedReason == nil }
        if smart { return ok.min { ($0.ping ?? 9999) < ($1.ping ?? 9999) } ?? ok.first }
        return ok.first { $0.id == selectedServerId }
    }

    var activeServer: Server? {
        guard let l = activeServerLink else { return nil }
        return allServers.first { $0.link == l }
    }

    // MARK: VPN

    /// Вызывать один раз из корневого view (onAppear).
    func bind() {
        VPNManager.shared.$neStatus
            .receive(on: DispatchQueue.main)
            .sink { [weak self] s in self?.mapStatus(s) }
            .store(in: &cancellables)
        pollTimer?.invalidate()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 1.2, repeats: true) { [weak self] _ in
            Task { await self?.pollStatus() }
        }
    }

    private func mapStatus(_ s: NEVPNStatus) {
        switch s {
        case .connected: vpn = .on
        case .connecting, .reasserting: vpn = .connecting
        default:
            vpn = .off
            tunnelDelay = -1
            activeServerLink = nil
        }
    }

    private func pollStatus() async {
        guard vpn == .on, let m = await VPNManager.shared.statusMessage() else { return }
        await MainActor.run {
            self.tunnelDelay = m["delay"] as? Int ?? -1
            if let l = m["link"] as? String { self.activeServerLink = l }
            if let e = m["error"] as? String, !e.isEmpty { self.connError = e }
        }
    }

    func togglePower() {
        switch vpn {
        case .off: Task { await connect() }
        case .on, .connecting: vpn = .off; VPNManager.shared.stop()
        }
    }

    private func connect() async {
        let candidates: [Server]
        if smart {
            candidates = allServers
                .filter { $0.unsupportedReason == nil }
                .sorted { ($0.ping ?? 9999) < ($1.ping ?? 9999) }
        } else if let s = currentServer {
            candidates = [s]
        } else {
            candidates = []
        }
        guard !candidates.isEmpty else {
            connError = smart ? "нет серверов — добавьте подписку" : "выберите сервер"
            return
        }
        connError = ""
        vpn = .connecting
        do {
            try await VPNManager.shared.start(links: candidates.map(\.link), smart: smart)
        } catch {
            vpn = .off
            connError = error.localizedDescription
        }
    }

    // MARK: Список

    func select(_ id: String) {
        selectedServerId = id
        smart = false
    }

    func toggleOpen(_ id: String) {
        if opened.contains(id) { opened.remove(id) } else { opened.insert(id) }
    }

    func move(from: IndexSet, to: Int) {
        subs.move(fromOffsets: from, toOffset: to)
        save()
    }

    func removeSubscription(id: String) {
        subs.removeAll { $0.id == id }
        save()
    }

    /// Добавление/обновление подписки (по URL).
    @discardableResult
    func upsertSubscription(url: String, name: String, info: String, servers: [Server]) -> Int {
        let id = LinkParser.stableId(url)
        if let i = subs.firstIndex(where: { $0.id == id }) {
            subs[i] = Subscription(id: id, name: name, url: url, info: info, servers: servers)
        } else {
            subs.append(Subscription(id: id, name: name, url: url, info: info, servers: servers))
        }
        save()
        Task { await refreshPings() }
        return servers.count
    }

    // MARK: Пинги

    func refreshPings() async {
        guard !pingsRefreshing else { return }
        pingsRefreshing = true
        defer { pingsRefreshing = false }
        struct Ref { let si: Int; let vi: Int; let s: Server }
        var refs: [Ref] = []
        for (i, sub) in subs.enumerated() {
            for (j, s) in sub.servers.enumerated() where s.unsupportedReason == nil {
                refs.append(Ref(si: i, vi: j, s: s))
            }
        }
        var results: [Int: Int?] = [:]
        await withTaskGroup(of: (Int, Int?).self) { g in
            for (k, r) in refs.enumerated() {
                g.addTask { (k, await Pinger.measure(host: r.s.host, port: r.s.port)) }
            }
            for await (k, ms) in g { results[k] = ms }
        }
        await MainActor.run {
            var copy = self.subs
            for (k, r) in refs.enumerated() {
                guard r.si < copy.count, r.vi < copy[r.si].servers.count else { continue }
                copy[r.si].servers[r.vi].ping = results[k] ?? -1
            }
            self.subs = copy
            self.save()
        }
    }
}
