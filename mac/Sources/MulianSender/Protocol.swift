import Foundation

enum CastProtocol {
    static let magic = "MULIAN1"
    static let tcpPort: UInt16 = 18765
    static let udpPort: UInt16 = 18766
    static let maxWidth = 3840
    static let maxHeight = 2160
    /// v2: box -> Mac keyframe requests and reconnect tokens.
    /// v3: live quality switches (TYPE_STREAM_INFO before a new config).
    /// v4: audio and video share one capture clock so the box can sync A/V.
    static let version = 4

    static let typeConfig: UInt8 = 1
    static let typeKey: UInt8 = 2
    static let typeDelta: UInt8 = 3
    static let typeAudio: UInt8 = 4
    static let typeHeartbeat: UInt8 = 5
    static let typeRequestKey: UInt8 = 6
    static let typeStreamInfo: UInt8 = 7

    static func packet(type: UInt8, ptsMs: UInt32, payload: Data) -> Data {
        var data = Data(capacity: 12 + payload.count)
        data.append(type)
        data.append(0)
        data.append(0)
        data.append(0)
        var pts = ptsMs.bigEndian
        var length = UInt32(payload.count).bigEndian
        withUnsafeBytes(of: &pts) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: &length) { data.append(contentsOf: $0) }
        data.append(payload)
        return data
    }
}

enum CastQuality: String, CaseIterable, Identifiable {
    case auto = "自动"
    case uhd = "超高清 4K"
    case bluray = "蓝光 1080p"
    case smooth = "流畅 720p"

    var id: String { rawValue }

    var detail: String {
        switch self {
        case .auto:
            return "按 Mac 屏幕原始像素发送，最高 3840×2160"
        case .uhd:
            return "目标 3840×2160；屏幕不足 4K 时按原始像素发送"
        case .bluray:
            return "1920×1080，高码率，接近蓝光观感"
        case .smooth:
            return "1280×720，约 8 Mbps，适合较慢的网络"
        }
    }
}

enum AudioOutputMode: String, CaseIterable, Identifiable {
    case both = "电脑和电视"
    case tvOnly = "仅电视"
    case macOnly = "仅电脑"

    var id: String { rawValue }

    var detail: String {
        switch self {
        case .both:
            return "Mac 和电视同时出声"
        case .tvOnly:
            return "投屏时把 Mac 静音，声音只从电视出"
        case .macOnly:
            return "电视不出声，声音只从 Mac 出"
        }
    }
}

struct BoxDevice: Identifiable, Hashable {
    var id: String { "\(ip):\(port)" }
    let ip: String
    let port: UInt16
    let name: String
}
