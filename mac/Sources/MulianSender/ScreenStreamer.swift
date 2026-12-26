import AVFoundation
import CoreAudio
import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit

final class ScreenStreamer: NSObject, SCStreamOutput, SCStreamDelegate {
    struct Plan {
        let width: Int
        let height: Int
        let fps: Int
        let bitrate: Int
        let sourceWidth: Int
        let sourceHeight: Int
    }

    private var stream: SCStream?
    private var encoder: H264Encoder?
    private let videoQueue = DispatchQueue(label: "mulian.capture.video")
    private let audioQueue = DispatchQueue(label: "mulian.capture.audio")
    private var client: CastClient?
    private var startedAt = Date()
    private let systemAudio = SystemAudioController()
    private let audioModeLock = NSLock()
    private var audioMode: AudioOutputMode = .both
    private let ptsLock = NSLock()
    private var originSeconds: Double?

    static func plan(quality: CastQuality, maxWidth: Int, maxHeight: Int) async throws -> Plan {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first else {
            throw CastError.message("没有找到可投屏的显示器")
        }
        let sourceW = even(Int(display.width))
        let sourceH = even(Int(display.height))
        var width = sourceW
        var height = sourceH

        switch quality {
        case .bluray:
            let fitted = fit(width: sourceW, height: sourceH, maxW: 1920, maxH: 1080)
            width = fitted.0
            height = fitted.1
        case .smooth:
            let fitted = fit(width: sourceW, height: sourceH, maxW: 1280, maxH: 720)
            width = fitted.0
            height = fitted.1
        case .uhd, .auto:
            let capW = min(CastProtocol.maxWidth, maxWidth)
            let capH = min(CastProtocol.maxHeight, maxHeight)
            if width > capW || height > capH {
                let fitted = fit(width: width, height: height, maxW: capW, maxH: capH)
                width = fitted.0
                height = fitted.1
            }
        }

        width = min(width, even(maxWidth))
        height = min(height, even(maxHeight))
        if width > maxWidth || height > maxHeight {
            let fitted = fit(width: width, height: height, maxW: maxWidth, maxH: maxHeight)
            width = fitted.0
            height = fitted.1
        }

        let pixels = width * height
        let bitrate: Int
        if pixels >= 3840 * 2160 * 8 / 10 {
            bitrate = 45_000_000
        } else if pixels >= 2560 * 1440 * 8 / 10 {
            bitrate = 32_000_000
        } else if pixels >= 1920 * 1080 * 8 / 10 {
            bitrate = 22_000_000
        } else if pixels >= 1280 * 720 * 8 / 10 {
            bitrate = 8_000_000
        } else {
            bitrate = 6_000_000
        }
        return Plan(
            width: width,
            height: height,
            fps: 30,
            bitrate: bitrate,
            sourceWidth: sourceW,
            sourceHeight: sourceH
        )
    }

    func start(plan: Plan, client: CastClient) async throws {
        self.client = client
        startedAt = Date()
        resetOrigin()
        try await beginStream(plan: plan)
    }

    /// Switch resolution/bitrate without dropping the connection. The box gets
    /// a STREAM_INFO packet followed by a fresh SPS/PPS config, so it rebuilds
    /// its decoder with the new dimensions.
    func switchPlan(_ plan: Plan) async throws {
        guard client != nil else { return }
        if let stream {
            try? await stream.stopCapture()
        }
        stream = nil
        encoder?.stop()
        encoder = nil
        var info = Data(capacity: 12)
        for value in [UInt32(plan.width), UInt32(plan.height), UInt32(plan.fps)] {
            var big = value.bigEndian
            withUnsafeBytes(of: &big) { info.append(contentsOf: $0) }
        }
        client?.sendPacket(type: CastProtocol.typeStreamInfo, ptsMs: 0, payload: info)
        try await beginStream(plan: plan)
    }

    private func beginStream(plan: Plan) async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first else {
            throw CastError.message("没有找到可投屏的显示器")
        }
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let config = SCStreamConfiguration()
        config.width = plan.width
        config.height = plan.height
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(plan.fps))
        // 420v matches the encoder's native input and avoids a BGRA -> YUV
        // conversion inside VideoToolbox.
        config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        config.showsCursor = true
        config.queueDepth = 3
        config.capturesAudio = true
        config.sampleRate = 48_000
        config.channelCount = 2

        guard let client else { throw CastError.message("尚未连接") }
        let encoder = H264Encoder(width: plan.width, height: plan.height, fps: plan.fps, bitrate: plan.bitrate)
        client.onKeyframeRequest = { [weak encoder] in encoder?.forceKeyframe() }
        client.onCongestion = { [weak encoder] in encoder?.noteCongestion() }
        try encoder.start { [weak self] output in
            guard let self, let client = self.client else { return }
            let ptsMs = self.relativeMs(for: output.pts)
            if let config = output.config {
                client.sendPacket(type: CastProtocol.typeConfig, ptsMs: ptsMs, payload: config)
            }
            let type = output.keyframe ? CastProtocol.typeKey : CastProtocol.typeDelta
            client.sendPacket(type: type, ptsMs: ptsMs, payload: output.annexB)
        }
        self.encoder = encoder

        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: videoQueue)
        try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQueue)
        try await stream.startCapture()
        self.stream = stream
        applySystemAudio()
    }

    func setAudioMode(_ mode: AudioOutputMode) {
        audioModeLock.lock()
        audioMode = mode
        audioModeLock.unlock()
        applySystemAudio()
    }

    func restoreSystemAudio() {
        systemAudio.restore()
    }

    func stop() async {
        if let stream {
            try? await stream.stopCapture()
        }
        stream = nil
        systemAudio.restore()
        encoder?.stop()
        encoder = nil
        client?.onKeyframeRequest = nil
        client?.onCongestion = nil
        client = nil
    }

    private func resetOrigin() {
        ptsLock.lock()
        originSeconds = nil
        ptsLock.unlock()
    }

    /// Milliseconds on a clock shared by screen and audio samples. Both come
    /// from ScreenCaptureKit with host-time timestamps, so subtracting the same
    /// origin gives the box a common timeline for A/V sync.
    private func relativeMs(for pts: CMTime) -> UInt32 {
        let seconds = CMTimeGetSeconds(pts)
        guard seconds.isFinite else { return 0 }
        ptsLock.lock()
        if originSeconds == nil { originSeconds = seconds }
        let origin = originSeconds ?? seconds
        ptsLock.unlock()
        return UInt32(max(0, (seconds - origin) * 1000.0))
    }

    private func currentAudioMode() -> AudioOutputMode {
        audioModeLock.lock()
        let mode = audioMode
        audioModeLock.unlock()
        return mode
    }

    private func applySystemAudio() {
        if stream != nil && currentAudioMode() == .tvOnly {
            systemAudio.mute()
        } else {
            systemAudio.restore()
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard sampleBuffer.isValid else { return }
        switch type {
        case .screen:
            encoder?.encode(sampleBuffer)
        case .audio:
            guard currentAudioMode() != .macOnly else { return }
            if let pcm = Self.pcm16(from: sampleBuffer) {
                let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
                let seconds = CMTimeGetSeconds(pts)
                let ptsMs: UInt32
                if seconds.isFinite {
                    ptsMs = relativeMs(for: pts)
                } else {
                    ptsMs = UInt32(max(0, Date().timeIntervalSince(startedAt) * 1000.0))
                }
                client?.sendPacket(type: CastProtocol.typeAudio, ptsMs: ptsMs, payload: pcm)
            }
        default:
            break
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        // The UI observes disconnects through the send path.
    }

    private static func pcm16(from sampleBuffer: CMSampleBuffer) -> Data? {
        guard let format = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
              let block = CMSampleBufferGetDataBuffer(sampleBuffer) else {
            return nil
        }
        let channels = Int(asbd.mChannelsPerFrame)
        let frames = CMSampleBufferGetNumSamples(sampleBuffer)
        guard frames > 0, channels > 0 else { return nil }

        var length = 0
        var pointer: UnsafeMutablePointer<Int8>?
        let status = CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length, dataPointerOut: &pointer)
        guard status == noErr, let pointer, length > 0 else { return nil }

        let nonInterleaved = asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
        let isFloat = asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0
        var output = Data(count: frames * channels * 2)

        output.withUnsafeMutableBytes { raw in
            let dst = raw.bindMemory(to: Int16.self)
            if isFloat {
                let src = UnsafeRawPointer(pointer).bindMemory(to: Float.self, capacity: max(1, length / 4))
                for frame in 0..<frames {
                    for channel in 0..<channels {
                        let index = nonInterleaved ? channel * frames + frame : frame * channels + channel
                        let sample = index < length / 4 ? src[index] : 0
                        let clipped = max(-1.0, min(1.0, sample))
                        dst[frame * channels + channel] = Int16(clipped * 32767.0)
                    }
                }
            } else if asbd.mBitsPerChannel == 16 {
                let src = UnsafeRawPointer(pointer).bindMemory(to: Int16.self, capacity: max(1, length / 2))
                for frame in 0..<frames {
                    for channel in 0..<channels {
                        let index = nonInterleaved ? channel * frames + frame : frame * channels + channel
                        dst[frame * channels + channel] = index < length / 2 ? src[index] : 0
                    }
                }
            }
        }
        return output
    }

    private static func even(_ value: Int) -> Int {
        value - (value % 2)
    }

    private static func fit(width: Int, height: Int, maxW: Int, maxH: Int) -> (Int, Int) {
        let scale = min(Double(maxW) / Double(width), Double(maxH) / Double(height), 1.0)
        return (even(max(2, Int(Double(width) * scale))), even(max(2, Int(Double(height) * scale))))
    }
}
