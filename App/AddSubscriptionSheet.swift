import SwiftUI
import UIKit

struct AddSubscriptionSheet: View {
    @Environment(\.palette) var p
    @Environment(\.dismiss) var dismiss
    @EnvironmentObject var state: AppState
    @State private var url: String = ""
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            ZStack { p.bg.ignoresSafeArea()
                VStack(spacing: 16) {
                    TextField("https://… или vless://…", text: $url)
                        .keyboardType(.URL)
                        .autocapitalization(.none)
                        .disableAutocorrection(true)
                        .padding(14)
                        .background(p.island, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .disabled(busy)
                    if let error {
                        Text(error)
                            .font(.footnote)
                            .foregroundStyle(.red)
                            .multilineTextAlignment(.center)
                    }
                    Button { add() } label: {
                        HStack {
                            if busy { ProgressView().tint(.white) }
                            Text(busy ? "Загружаю…" : "Добавить")
                                .font(.headline)
                                .foregroundStyle(p.onPrimary)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 14)
                        }
                        .background(p.primary, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .disabled(busy || url.trimmingCharacters(in: .whitespaces).isEmpty)
                    Button {
                        if let s = UIPasteboard.general.string {
                            url = s.trimmingCharacters(in: .whitespaces)
                        }
                    } label: {
                        Text("Вставить из буфера обмена")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(p.primary)
                    }
                    .buttonStyle(.plain)
                    .disabled(busy)
                    Spacer()
                }
                .padding(16)
            }
            .navigationTitle("Добавить подписку")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Отмена") { dismiss() }.foregroundStyle(p.primary).disabled(busy)
                }
            }
        }
    }

    private func add() {
        let u = url.trimmingCharacters(in: .whitespaces)
        error = nil
        // Отдельная ссылка на сервер — превращаем в подписку из одного сервера
        if LinkParser.isLink(u), !u.contains("\n") {
            guard let srv = LinkParser.toServer(u) else { error = "ссылка не разобралась"; return }
            state.upsertSubscription(url: u, name: srv.name, info: "", servers: [srv])
            dismiss()
            return
        }
        busy = true
        Task {
            do {
                let l = try await Subscriptions.fetch(u)
                let servers = l.links.compactMap { LinkParser.toServer($0) }
                guard !servers.isEmpty else {
                    throw NSError(domain: "sub", code: 2,
                                  userInfo: [NSLocalizedDescriptionKey: "ссылки есть, но ни одна не разобралась"])
                }
                await MainActor.run {
                    state.upsertSubscription(url: u, name: l.name, info: l.info, servers: servers)
                    dismiss()
                }
            } catch {
                await MainActor.run { self.error = error.localizedDescription; self.busy = false }
            }
        }
    }
}
