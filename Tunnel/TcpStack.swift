import Foundation
import Network

/// TCP-сессия поверх одного ProxyConn. Вся работа — на Engine.queue.
final class TcpStack {
    struct Key: Hashable {
        let clientPort: UInt16
        let dst: IPv4Addr
        let dstPort: UInt16
    }

    enum State { case connecting, open, halfClosed, closing, dead }

    final class Session {
        let key: Key
        let stack: TcpStack
        let proxy: ProxyConn
        var state: State = .connecting
        var clientNext: UInt32 = 0        // следующий ожидаемый seq от клиента
        var serverNext: UInt32 = UInt32.random(in: 0...UInt32.max)
        var clientMss: UInt16 = 1360
        var outbox: [(seq: UInt32, data: Data)] = []   // неподтверждено клиентом
        var inbox: [UInt32: Data] = [:]                // вне очереди от клиента
        var ident = UInt16.random(in: 0...UInt16.max)
        var rto = 0.8
        var rtoItem: DispatchWorkItem?
        var upstreamDone = false

        init(key: Key, stack: TcpStack, proxy: ProxyConn) {
            self.key = key; self.stack = stack; self.proxy = proxy
            proxy.onOpen = { [weak self] in
                guard let self else { return }
                Engine.queue.async { self.didOpen() }
            }
            proxy.onData = { [weak self] d in
                guard let self else { return }
                Engine.queue.async { self.upstreamData(d) }
            }
            proxy.onClose = { [weak self] _ in
                guard let self else { return }
                Engine.queue.async { self.upstreamClosed() }
            }
        }

        func start() { proxy.start() }

        private func didOpen() {
            guard state == .connecting else { return }
            state = .open
            send(flags: TcpFlags.syn | TcpFlags.ack, seq: serverNext, ack: clientNext, mss: 1360)
            serverNext &+= 1
        }

        // MARK: Клиент → сервер

        func clientData(seq: UInt32, payload: Data) {
            guard state == .open || state == .halfClosed else { return }
            if seq == clientNext {
                deliver(payload)
                clientNext &+= UInt32(payload.count)
                while let d = inbox.removeValue(forKey: clientNext) {
                    deliver(d)
                    clientNext &+= UInt32(d.count)
                }
            } else if (clientNext &- seq) < 0x8000_0000 && seq != clientNext {
                // Уже виденный кусок — просто дублируем ACK
            } else {
                inbox[seq] = payload
                if inbox.count > 64 { die(sendRst: true); return }
            }
            send(flags: TcpFlags.ack, seq: serverNext, ack: clientNext)
        }

        private func deliver(_ d: Data) {
            guard state == .open else { return }
            proxy.write(d)
        }

        func clientFin() {
            guard state == .open else { return }
            clientNext &+= 1
            state = .halfClosed
            send(flags: TcpFlags.ack, seq: serverNext, ack: clientNext)
            proxy.closeWrite()
        }

        func clientAck(_ ack: UInt32) {
            outbox.removeAll { s in
                ack &- s.seq >= UInt32(s.data.count)
            }
            if state == .closing && ack == serverNext {
                die(sendRst: false)
                return
            }
            if outbox.isEmpty && upstreamDone && (state == .open || state == .halfClosed) {
                sendFin()
            }
        }

        // MARK: Сервер → клиент

        private func upstreamData(_ d: Data) {
            guard state == .open || state == .halfClosed else { return }
            let mss = Int(min(1452, clientMss))
            var rest = d
            while !rest.isEmpty {
                let n = min(rest.count, mss)
                let chunk = Data(rest.prefix(n))
                outbox.append((serverNext, chunk))
                serverNext &+= UInt32(n)
                send(flags: TcpFlags.ack | TcpFlags.psh, seq: serverNext &- UInt32(n),
                     ack: clientNext, payload: chunk)
                rest.removeFirst(n)
            }
            scheduleRto()
        }

        private func upstreamClosed() {
            upstreamDone = true
            if outbox.isEmpty && (state == .open || state == .halfClosed) { sendFin() }
        }

        private func sendFin() {
            guard state == .open || state == .halfClosed else { return }
            state = .closing
            send(flags: TcpFlags.fin | TcpFlags.ack, seq: serverNext, ack: clientNext)
            serverNext &+= 1
            scheduleRto()
            Engine.queue.asyncAfter(deadline: .now() + 8) { [weak self] in self?.die(sendRst: false) }
        }

        // MARK: Таймер

        private func scheduleRto() {
            rtoItem?.cancel()
            guard !outbox.isEmpty, state != .dead else { return }
            let item = DispatchWorkItem { [weak self] in
                guard let self, !self.outbox.isEmpty, self.state != .dead else { return }
                self.rto = min(self.rto * 2, 8)
                if self.rto >= 8 { self.die(sendRst: true); return }
                for s in self.outbox {
                    self.send(flags: TcpFlags.ack | (s.data.isEmpty ? 0 : TcpFlags.psh),
                              seq: s.seq, ack: self.clientNext, payload: s.data)
                }
                self.scheduleRto()
            }
            rtoItem = item
            Engine.queue.asyncAfter(deadline: .now() + rto, execute: item)
        }

        // MARK: Пакеты

        private func send(flags: UInt8, seq: UInt32, ack: UInt32,
                          payload: Data = Data(), mss: UInt16? = nil) {
            let seg = TcpCodec.build(srcPort: key.dstPort, dstPort: key.clientPort,
                                     seq: seq, ack: ack, flags: flags, payload: payload, mss: mss)
            let ip = IPv4.build(src: key.dst, dst: Engine.tunIP, proto: 6,
                                payload: seg, ident: ident)
            stack.write(ip)
        }

        func die(sendRst: Bool) {
            guard state != .dead else { return }
            state = .dead
            rtoItem?.cancel()
            if sendRst {
                send(flags: TcpFlags.rst | TcpFlags.ack, seq: serverNext, ack: clientNext)
            }
            proxy.cancel()
            stack.remove(key)
        }
    }

    private var sessions: [Key: Session] = [:]
    let write: (Data) -> Void
    let makeProxy: () -> ProxyConn

    init(write: @escaping (Data) -> Void, makeProxy: @escaping () -> ProxyConn) {
        self.write = write; self.makeProxy = makeProxy
    }

    func remove(_ k: Key) { sessions.removeValue(forKey: k) }

    func closeAll() { for (_, s) in sessions { s.die(sendRst: false) } }

    func handle(_ pkt: IPv4.Packet, _ seg: TcpSegment) {
        let key = Key(clientPort: seg.srcPort, dst: pkt.dst, dstPort: seg.dstPort)
        if seg.flags & TcpFlags.rst != 0 {
            sessions[key]?.die(sendRst: false)
            return
        }
        if seg.flags & TcpFlags.syn != 0 && seg.flags & TcpFlags.ack == 0 {
            if sessions[key] != nil { return }
            let s = Session(key: key, stack: self, proxy: makeProxy())
            s.clientNext = seg.seq &+ 1
            s.clientMss = seg.mss ?? 1360
            sessions[key] = s
            s.start()
            return
        }
        guard let s = sessions[key] else {
            let seg2 = TcpCodec.build(srcPort: seg.dstPort, dstPort: seg.srcPort,
                                      seq: seg.ack, ack: 0, flags: TcpFlags.rst)
            write(IPv4.build(src: pkt.dst, dst: pkt.src, proto: 6, payload: seg2))
            return
        }
        if !seg.payload.isEmpty { s.clientData(seq: seg.seq, payload: seg.payload) }
        if seg.flags & TcpFlags.fin != 0 { s.clientFin() }
        if seg.flags & TcpFlags.ack != 0 { s.clientAck(seg.ack) }
    }
}
