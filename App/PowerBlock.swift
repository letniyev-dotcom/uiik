import SwiftUI

struct PowerBlock: View {
    @Environment(\.palette) var p
    @EnvironmentObject var state: AppState

    private var statusText: String {
        switch state.vpn {
        case .off: return "Отключено"
        case .connecting: return "Подключение…"
        case .on: return "Подключено"
        }
    }

    private var serverLine: String {
        if state.vpn == .on, let s = state.activeServer ?? state.currentServer {
            let ms = state.tunnelDelay > 0 ? " · \(state.tunnelDelay) мс" : ""
            return "\(flag(s.cc)) \(s.name)\(ms)"
        }
        if state.smart {
            let best = state.currentServer
            let ms = (best?.ping ?? -1) > 0 ? " · \(best!.ping!) мс" : ""
            return "Умный выбор\(best.map { ": \(flag($0.cc)) \($0.name)" } ?? "")\(ms)"
        }
        guard let s = state.currentServer else { return "Сервер не выбран" }
        let ms = (s.ping ?? -1) > 0 ? " · \(s.ping!) мс" : ""
        return "\(flag(s.cc)) \(s.name)\(ms)"
    }

    var body: some View {
        VStack(spacing: 14) {
            ZStack {
                Circle().stroke(p.surface, lineWidth: 10)
                Circle()
                    .trim(from: 0, to: state.vpn == .off ? 0 : 1)
                    .stroke(p.primary, style: StrokeStyle(lineWidth: 10, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .animation(.easeInOut(duration: 0.6), value: state.vpn)
                Circle()
                    .fill(LinearGradient(colors: [p.island, p.surface],
                                         startPoint: .topLeading, endPoint: .bottomTrailing))
                    .shadow(color: p.dark ? .black.opacity(0.5) : Color(hex: 0x783C50).opacity(0.12),
                            radius: 16, x: 0, y: 8)
                    .padding(14)
                Button {
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.7)) { state.togglePower() }
                } label: {
                    Image(systemName: "power")
                        .font(.system(size: 54, weight: .semibold))
                        .foregroundStyle(state.vpn == .off ? p.text2 : p.primary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .buttonStyle(.plain)
                .disabled(state.vpn == .connecting)
            }
            .frame(width: 216, height: 216)

            Text(statusText).font(.title2.weight(.semibold)).foregroundStyle(p.text)
            Text(serverLine).font(.subheadline).foregroundStyle(p.text2)
            if !state.connError.isEmpty {
                Text(state.connError).font(.footnote).foregroundStyle(.red)
                    .multilineTextAlignment(.center)
            }
            Text(state.vpn == .off ? "Нажмите, чтобы подключиться" : "")
                .font(.footnote).foregroundStyle(p.text2)
        }
        .padding(.vertical, 8)
    }
}

func flag(_ cc: String) -> String {
    guard cc.count == 2 else { return "" }
    return cc.uppercased().unicodeScalars.reduce(into: "") {
        let v = $1.value
        guard (65...90).contains(v), let scalar = UnicodeScalar(0x1F1E6 + v - 65) else { return }
        $0.unicodeScalars.append(scalar)
    }
}
