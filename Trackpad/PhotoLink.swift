import Foundation
import Network

/// 사진처럼 큰 클립보드를 와이파이로 주고받는 통로.
/// 아이폰이 문을 열어 두고(NWListener), PC 도우미가 블루투스로 받은 주소로 들어온다.
/// 묶음 형식: [종류 1바이트][길이 4바이트, 큰 쪽 먼저][내용]. 종류 1 = 사진.
final class PhotoLink {
    static let kindImage: UInt8 = 1
    static let maxBytes = 40_000_000

    private var listener: NWListener?
    private var connection: NWConnection?
    private let queue = DispatchQueue(label: "photo-link")
    private let onReceive: (UInt8, Data) -> Void
    private let onLog: (String) -> Void
    /// 문이 열리면 포트 번호를 알려 준다.
    var onReady: ((UInt16) -> Void)?

    var isConnected: Bool { connection?.state == .ready }
    var port: UInt16? { listener?.port?.rawValue }

    init(onReceive: @escaping (UInt8, Data) -> Void, onLog: @escaping (String) -> Void) {
        self.onReceive = onReceive
        self.onLog = onLog
    }

    func start() {
        if let p = port { onReady?(p); return }
        guard listener == nil else { return }
        let params = NWParameters.tcp
        params.requiredInterfaceType = .wifi
        guard let l = try? NWListener(using: params) else {
            onLog("와이파이 통로를 못 열었어요")
            return
        }
        l.newConnectionHandler = { [weak self] c in self?.accept(c) }
        l.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                if let p = l.port?.rawValue {
                    DispatchQueue.main.async { self.onReady?(p) }
                }
            case .failed:
                DispatchQueue.main.async {
                    self.onLog("와이파이 통로가 닫혔어요")
                    self.listener = nil
                }
            default: break
            }
        }
        listener = l
        l.start(queue: queue)
    }

    private func accept(_ c: NWConnection) {
        connection?.cancel()
        connection = c
        c.stateUpdateHandler = { [weak self] state in
            if case .ready = state {
                DispatchQueue.main.async { self?.onLog("PC와 와이파이로 연결됨") }
            }
        }
        c.start(queue: queue)
        readHeader(c)
    }

    private func readHeader(_ c: NWConnection) {
        c.receive(minimumIncompleteLength: 5, maximumLength: 5) { [weak self] data, _, done, error in
            guard let self, let data, data.count == 5, error == nil else {
                if done || error != nil { c.cancel() }
                return
            }
            let kind = data[data.startIndex]
            let len = data.dropFirst().reduce(0) { ($0 << 8) | Int($1) }
            guard len > 0, len <= PhotoLink.maxBytes else { c.cancel(); return }
            self.readBody(c, kind: kind, remaining: len, buffer: Data())
        }
    }

    private func readBody(_ c: NWConnection, kind: UInt8, remaining: Int, buffer: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: min(remaining, 1 << 20)) { [weak self] data, _, _, error in
            guard let self, let data, error == nil else { c.cancel(); return }
            var buf = buffer
            buf.append(data)
            let left = remaining - data.count
            if left > 0 {
                self.readBody(c, kind: kind, remaining: left, buffer: buf)
            } else {
                DispatchQueue.main.async { self.onReceive(kind, buf) }
                self.readHeader(c)
            }
        }
    }

    @discardableResult
    func send(kind: UInt8, _ payload: Data) -> Bool {
        guard let c = connection, c.state == .ready else { return false }
        var d = Data([kind])
        let n = UInt32(payload.count)
        d.append(contentsOf: [UInt8(n >> 24), UInt8((n >> 16) & 0xFF), UInt8((n >> 8) & 0xFF), UInt8(n & 0xFF)])
        d.append(payload)
        c.send(content: d, completion: .contentProcessed { _ in })
        return true
    }

    /// 아이폰의 와이파이 IPv4 주소
    static func wifiAddress() -> [UInt8]? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }
        var p: UnsafeMutablePointer<ifaddrs>? = first
        while let cur = p {
            let ifa = cur.pointee
            if let sa = ifa.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET),
               String(cString: ifa.ifa_name) == "en0" {
                var addr = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
                return withUnsafeBytes(of: &addr) { Array($0) }   // 네트워크 순서 그대로 4바이트
            }
            p = ifa.ifa_next
        }
        return nil
    }
}
