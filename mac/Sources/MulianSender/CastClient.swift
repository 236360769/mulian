import Darwin
import Foundation

final class CastClient {
    /// Called when a fresh keyframe should be encoded (box request or congestion drop).
    var onKeyframeRequest: (() -> Void)?
    /// Called when frames had to be dropped because the link is backed up.
    var onCongestion: (() -> Void)?
    /// Called on the main queue when an established connection is lost unexpectedly.
    var onDisconnect: ((String) -> Void)?

    private enum PacketKind {
        case config
        case key
        case delta
        case audio
        case other
    }

    private struct Packet {
        let data: Data
        let kind: PacketKind
    }

    private enum RecvResult {
        case ok
        case timeout
        case error
    }

    private let cond = NSCondition()
    private let ioQueue = DispatchQueue(label: "mulian.sender.network.io")
    private var fd: Int32 = -1
    private var userClosed = false
    private var writerRunning = false
    private var controlRunning = false
    private var disconnectNotified = false
    private var writerThread: Thread?
    private var controlThread: Thread?

    private var pending: [Packet] = []
    private var pendingVideoFrames = 0
    private var pendingAudioBytes = 0
    private var awaitingKeyframe = false
    private var lastKeyRequestAt: TimeInterval = 0

    // Frames waiting behind the one currently being written. A large keyframe
    // can take a couple of frame intervals to drain, so allow a small burst;
    // sustained backlog beyond this (~250 ms at 30 fps) triggers a keyframe
    // jump and a temporary bitrate reduction.
    private let maxQueuedVideoFrames = 8
    // Audio is tiny; keep roughly 80 ms at most so sound stays close to live.
    private let maxQueuedAudioBytes = 16_000

    // MARK: - Connection lifecycle

    func connect(host: String, port: UInt16) async throws {
        close()
        let newFD = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Int32, Error>) in
            ioQueue.async {
                do {
                    let opened = try Self.openSocket(host: host, port: port, timeoutMs: 5000)
                    continuation.resume(returning: opened)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
        activate(fd: newFD)
    }

    private func activate(fd newFD: Int32) {
        cond.lock()
        fd = newFD
        userClosed = false
        disconnectNotified = false
        writerRunning = true
        controlRunning = false
        pending.removeAll()
        pendingVideoFrames = 0
        pendingAudioBytes = 0
        awaitingKeyframe = false
        lastKeyRequestAt = 0
        let writer = Thread { [weak self] in self?.writerLoop(fd: newFD) }
        writer.name = "mulian.sender.writer"
        writerThread = writer
        writer.start()
        cond.unlock()
    }

    /// Start listening for control packets from the box (keyframe requests).
    /// Call this after the JSON handshake has finished.
    func startControl() {
        cond.lock()
        guard fd >= 0, !controlRunning else {
            cond.unlock()
            return
        }
        controlRunning = true
        let currentFD = fd
        let reader = Thread { [weak self] in self?.controlLoop(fd: currentFD) }
        reader.name = "mulian.sender.control"
        controlThread = reader
        reader.start()
        cond.unlock()
    }

    func sendLine(_ line: String) async throws {
        let data = Data((line + "\n").utf8)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            ioQueue.async {
                do {
                    let current = self.currentFD()
                    guard current >= 0 else { throw CastError.message("尚未连接") }
                    try Self.writeAllThrowing(fd: current, data: data)
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    func readLine() async throws -> String {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String, Error>) in
            ioQueue.async {
                do {
                    let current = self.currentFD()
                    guard current >= 0 else { throw CastError.message("尚未连接") }
                    var collected = Data()
                    var byte: UInt8 = 0
                    while true {
                        let result = Self.recvExact(fd: current, into: &byte, count: 1, timeoutMs: 5000)
                        switch result {
                        case .ok:
                            break
                        case .timeout:
                            throw CastError.message("电视响应超时")
                        case .error:
                            throw CastError.message("连接已断开")
                        }
                        if byte == 0x0A { break }
                        if byte != 0x0D { collected.append(byte) }
                        if collected.count > 4096 { throw CastError.message("对方响应过长") }
                    }
                    continuation.resume(returning: String(decoding: collected, as: UTF8.self))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Enqueue a media packet. Never blocks the caller: frames are dropped when
    /// the link falls behind, and the encoder is asked for a new keyframe.
    func sendPacket(type: UInt8, ptsMs: UInt32, payload: Data) {
        let data = CastProtocol.packet(type: type, ptsMs: ptsMs, payload: payload)
        var needKeyframe = false
        var congested = false

        cond.lock()
        guard writerRunning else {
            cond.unlock()
            return
        }
        switch type {
        case CastProtocol.typeConfig:
            pending.append(Packet(data: data, kind: .config))
        case CastProtocol.typeKey:
            // A keyframe makes every queued delta obsolete.
            removeQueuedVideoLocked()
            awaitingKeyframe = false
            pending.append(Packet(data: data, kind: .key))
            pendingVideoFrames += 1
        case CastProtocol.typeDelta:
            if awaitingKeyframe {
                cond.unlock()
                return
            }
            if pendingVideoFrames >= maxQueuedVideoFrames {
                // Link is backed up: jump to the next keyframe instead of
                // queueing frames that would only add latency.
                removeQueuedVideoLocked()
                awaitingKeyframe = true
                let now = Date().timeIntervalSince1970
                if now - lastKeyRequestAt > 0.2 {
                    lastKeyRequestAt = now
                    needKeyframe = true
                    congested = true
                }
                cond.unlock()
                if needKeyframe { onKeyframeRequest?() }
                if congested { onCongestion?() }
                return
            }
            pending.append(Packet(data: data, kind: .delta))
            pendingVideoFrames += 1
        case CastProtocol.typeAudio:
            while pendingAudioBytes + data.count > maxQueuedAudioBytes,
                  let index = pending.firstIndex(where: { $0.kind == .audio }) {
                pendingAudioBytes -= pending[index].data.count
                pending.remove(at: index)
            }
            pending.append(Packet(data: data, kind: .audio))
            pendingAudioBytes += data.count
        default:
            pending.append(Packet(data: data, kind: .other))
        }
        cond.signal()
        cond.unlock()
    }

    func close() {
        cond.lock()
        userClosed = true
        writerRunning = false
        controlRunning = false
        pending.removeAll()
        pendingVideoFrames = 0
        pendingAudioBytes = 0
        let current = fd
        fd = -1
        let writer = writerThread
        let reader = controlThread
        writerThread = nil
        controlThread = nil
        cond.broadcast()
        cond.unlock()

        // Wake up threads blocked in send()/recv() and let them exit before the
        // descriptor number can be reused by a new connection.
        if current >= 0 {
            shutdown(current, SHUT_RDWR)
        }
        if let writer, writer !== Thread.current {
            let deadline = Date().addingTimeInterval(0.3)
            while !writer.isFinished && Date() < deadline {
                Thread.sleep(forTimeInterval: 0.005)
            }
        }
        if let reader, reader !== Thread.current {
            let deadline = Date().addingTimeInterval(0.3)
            while !reader.isFinished && Date() < deadline {
                Thread.sleep(forTimeInterval: 0.005)
            }
        }
        if current >= 0 {
            Darwin.close(current)
        }
    }

    // MARK: - Threads

    private func writerLoop(fd: Int32) {
        while true {
            cond.lock()
            while writerRunning && pending.isEmpty {
                cond.wait()
            }
            if !writerRunning {
                cond.unlock()
                return
            }
            // Send audio ahead of queued video frames so sound never waits
            // behind a large keyframe.
            let index = pending.firstIndex(where: { $0.kind == .audio }) ?? 0
            let packet = pending.remove(at: index)
            switch packet.kind {
            case .key, .delta:
                pendingVideoFrames = max(0, pendingVideoFrames - 1)
            case .audio:
                pendingAudioBytes = max(0, pendingAudioBytes - packet.data.count)
            default:
                break
            }
            cond.unlock()

            if !Self.writeAll(fd: fd, data: packet.data) {
                handleLost(fd: fd, reason: "连接已断开")
                return
            }
        }
    }

    private func controlLoop(fd: Int32) {
        var header = [UInt8](repeating: 0, count: 12)
        while true {
            cond.lock()
            let active = controlRunning && self.fd == fd
            cond.unlock()
            if !active { return }

            let result = header.withUnsafeMutableBytes { raw -> RecvResult in
                guard let base = raw.baseAddress else { return .error }
                return Self.recvExact(fd: fd, into: base, count: 12, timeoutMs: 1000)
            }
            switch result {
            case .timeout:
                continue
            case .error:
                handleLost(fd: fd, reason: "连接已断开")
                return
            case .ok:
                if header[0] == CastProtocol.typeRequestKey {
                    onKeyframeRequest?()
                }
            }
        }
    }

    private func handleLost(fd: Int32, reason: String) {
        var notify = false
        var shouldClose = false
        cond.lock()
        if self.fd == fd {
            self.fd = -1
            shouldClose = true
            writerRunning = false
            controlRunning = false
            pending.removeAll()
            pendingVideoFrames = 0
            pendingAudioBytes = 0
            cond.broadcast()
            if !userClosed && !disconnectNotified {
                disconnectNotified = true
                notify = true
            }
        }
        cond.unlock()
        if shouldClose && fd >= 0 {
            shutdown(fd, SHUT_RDWR)
            Darwin.close(fd)
        }
        if notify {
            DispatchQueue.main.async { [weak self] in
                self?.onDisconnect?(reason)
            }
        }
    }

    private func removeQueuedVideoLocked() {
        pending.removeAll { packet in
            packet.kind == .key || packet.kind == .delta
        }
        pendingVideoFrames = 0
    }

    private func currentFD() -> Int32 {
        cond.lock()
        let current = fd
        cond.unlock()
        return current
    }

    // MARK: - POSIX helpers

    private static func openSocket(host: String, port: UInt16, timeoutMs: Int32) throws -> Int32 {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        hints.ai_protocol = IPPROTO_TCP
        var result: UnsafeMutablePointer<addrinfo>?
        let status = getaddrinfo(host, String(port), &hints, &result)
        guard status == 0, let first = result else {
            throw CastError.message("找不到地址 \(host)")
        }
        defer { freeaddrinfo(result) }

        var lastError: Int32 = ECONNREFUSED
        var current: UnsafeMutablePointer<addrinfo>? = first
        while let info = current {
            current = info.pointee.ai_next
            let sock = socket(info.pointee.ai_family, info.pointee.ai_socktype, info.pointee.ai_protocol)
            if sock < 0 {
                lastError = errno
                continue
            }
            var one: Int32 = 1
            setsockopt(sock, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(sock, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            // Keep the kernel send buffer small so stale frames cannot pile up
            // in the OS; our own queue decides what to drop.
            var sendBuffer: Int32 = 32 * 1024
            setsockopt(sock, SOL_SOCKET, SO_SNDBUF, &sendBuffer, socklen_t(MemoryLayout<Int32>.size))

            let flags = fcntl(sock, F_GETFL, 0)
            _ = fcntl(sock, F_SETFL, flags | O_NONBLOCK)
            let rc = Darwin.connect(sock, info.pointee.ai_addr, info.pointee.ai_addrlen)
            if rc == 0 {
                _ = fcntl(sock, F_SETFL, flags & ~O_NONBLOCK)
                return sock
            }
            if errno == EINPROGRESS {
                var pfd = pollfd(fd: sock, events: Int16(POLLOUT), revents: 0)
                let pr = poll(&pfd, 1, timeoutMs)
                if pr > 0 {
                    var soError: Int32 = 0
                    var length = socklen_t(MemoryLayout<Int32>.size)
                    getsockopt(sock, SOL_SOCKET, SO_ERROR, &soError, &length)
                    if soError == 0 {
                        _ = fcntl(sock, F_SETFL, flags & ~O_NONBLOCK)
                        return sock
                    }
                    lastError = soError
                } else {
                    lastError = pr == 0 ? ETIMEDOUT : errno
                }
            } else {
                lastError = errno
            }
            Darwin.close(sock)
        }
        throw CastError.message("无法连接电视（\(String(cString: strerror(lastError)))）")
    }

    private static func writeAll(fd: Int32, data: Data) -> Bool {
        data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return true }
            var sent = 0
            while sent < raw.count {
                let written = send(fd, base + sent, raw.count - sent, 0)
                if written > 0 {
                    sent += written
                    continue
                }
                if written < 0 && errno == EINTR { continue }
                return false
            }
            return true
        }
    }

    private static func writeAllThrowing(fd: Int32, data: Data) throws {
        if !writeAll(fd: fd, data: data) {
            throw CastError.message("发送失败")
        }
    }

    private static func recvExact(fd: Int32, into buffer: UnsafeMutableRawPointer, count: Int, timeoutMs: Int32) -> RecvResult {
        var received = 0
        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000.0)
        while received < count {
            var wait = Int32(-1)
            if timeoutMs > 0 {
                let remaining = deadline.timeIntervalSinceNow
                if remaining <= 0 { return .timeout }
                wait = Int32(max(1, remaining * 1000.0))
            }
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let pr = poll(&pfd, 1, wait)
            if pr == 0 { return .timeout }
            if pr < 0 {
                if errno == EINTR { continue }
                return .error
            }
            let n = recv(fd, buffer + received, count - received, 0)
            if n > 0 {
                received += n
                continue
            }
            if n < 0 && errno == EINTR { continue }
            return .error
        }
        return .ok
    }
}

enum CastError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self {
        case .message(let text): return text
        }
    }
}
