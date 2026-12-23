import Darwin
import Foundation

final class Discovery: ObservableObject {
    @Published var devices: [BoxDevice] = []

    private var socketFD: Int32 = -1
    private var thread: Thread?
    private var running = false
    private var lastSeen: [String: Date] = [:]

    func start() {
        guard !running else { return }
        running = true
        thread = Thread { [weak self] in
            self?.loop()
        }
        thread?.name = "mulian-discovery"
        thread?.start()
    }

    func stop() {
        running = false
        if socketFD >= 0 {
            close(socketFD)
            socketFD = -1
        }
    }

    private func loop() {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return }
        socketFD = fd
        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        var timeout = timeval(tv_sec: 1, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = CastProtocol.udpPort.bigEndian
        addr.sin_addr = in_addr(s_addr: INADDR_ANY)
        let bindResult = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else { return }

        var buffer = [UInt8](repeating: 0, count: 512)
        while running {
            let count = recv(fd, &buffer, buffer.count, 0)
            if count > 0 {
                let text = String(decoding: buffer[0..<count], as: UTF8.self)
                handle(text)
            }
            prune()
        }
    }

    private func handle(_ text: String) {
        let parts = text.split(separator: "|").map(String.init)
        guard parts.count >= 4, parts[0] == CastProtocol.magic else { return }
        let ip = parts[1]
        let port = UInt16(parts[2]) ?? CastProtocol.tcpPort
        let name = parts[3]
        let device = BoxDevice(ip: ip, port: port, name: name)
        DispatchQueue.main.async {
            self.lastSeen[device.id] = Date()
            if !self.devices.contains(device) {
                self.devices.append(device)
            }
        }
    }

    private func prune() {
        DispatchQueue.main.async {
            let cutoff = Date().addingTimeInterval(-5)
            self.devices.removeAll { device in
                (self.lastSeen[device.id] ?? .distantPast) < cutoff
            }
        }
    }
}
