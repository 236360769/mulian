import Foundation
import Network

final class CastClient {
    private var connection: NWConnection?
    private let queue = DispatchQueue(label: "mulian.sender.network")
    private let lock = NSLock()

    func connect(host: String, port: UInt16) async throws {
        let connection = NWConnection(
            host: NWEndpoint.Host(host),
            port: NWEndpoint.Port(rawValue: port) ?? 18765,
            using: .tcp
        )
        self.connection = connection
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    connection.stateUpdateHandler = nil
                    continuation.resume()
                case .failed(let error):
                    connection.stateUpdateHandler = nil
                    continuation.resume(throwing: error)
                case .cancelled:
                    connection.stateUpdateHandler = nil
                    continuation.resume(throwing: CastError.message("连接已取消"))
                default:
                    break
                }
            }
            connection.start(queue: queue)
        }
    }

    func sendLine(_ line: String) async throws {
        try await send(Data((line + "\n").utf8))
    }

    func readLine() async throws -> String {
        var collected = Data()
        while true {
            let byte = try await receive(count: 1)
            if byte.first == 0x0A { break }
            if byte.first != 0x0D { collected.append(byte) }
            if collected.count > 4096 { throw CastError.message("对方响应过长") }
        }
        return String(decoding: collected, as: UTF8.self)
    }

    func sendPacket(type: UInt8, ptsMs: UInt32, payload: Data) {
        let packet = CastProtocol.packet(type: type, ptsMs: ptsMs, payload: payload)
        lock.lock()
        let connection = self.connection
        lock.unlock()
        connection?.send(content: packet, completion: .contentProcessed { _ in })
    }

    func close() {
        connection?.cancel()
        connection = nil
    }

    private func send(_ data: Data) async throws {
        guard let connection else { throw CastError.message("尚未连接") }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            })
        }
    }

    private func receive(count: Int) async throws -> Data {
        guard let connection else { throw CastError.message("尚未连接") }
        return try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, _, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if let data, data.count == count {
                    continuation.resume(returning: data)
                } else {
                    continuation.resume(throwing: CastError.message("连接已断开"))
                }
            }
        }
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
