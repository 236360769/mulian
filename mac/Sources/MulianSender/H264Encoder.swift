import CoreMedia
import Foundation
import VideoToolbox

final class H264Encoder {
    struct Output {
        let config: Data?
        let annexB: Data
        let keyframe: Bool
        let ptsMs: UInt32
    }

    private var session: VTCompressionSession?
    private let width: Int32
    private let height: Int32
    private let fps: Int32
    private let bitrate: Int
    private var onOutput: ((Output) -> Void)?
    private var lastConfig: Data?

    init(width: Int, height: Int, fps: Int, bitrate: Int) {
        self.width = Int32(width)
        self.height = Int32(height)
        self.fps = Int32(fps)
        self.bitrate = bitrate
    }

    func start(handler: @escaping (Output) -> Void) throws {
        onOutput = handler
        var session: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: nil,
            width: width,
            height: height,
            codecType: kCMVideoCodecType_H264,
            encoderSpecification: nil,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &session
        )
        guard status == noErr, let session else {
            throw CastError.message("无法创建硬件编码器")
        }
        self.session = session

        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_High_AutoLevel)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: bitrate))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: fps))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: NSNumber(value: fps * 2))
        let bytesPerSecond = Double(bitrate) / 8.0 * 1.4
        let limits = [bytesPerSecond, 1.0] as CFArray
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_DataRateLimits, value: limits)
        VTCompressionSessionPrepareToEncodeFrames(session)
    }

    func encode(_ sample: CMSampleBuffer) {
        guard let session, let image = CMSampleBufferGetImageBuffer(sample) else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sample)
        let duration = CMTime(value: 1, timescale: fps)
        VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: image,
            presentationTimeStamp: pts,
            duration: duration,
            frameProperties: nil,
            infoFlagsOut: nil
        ) { [weak self] status, _, sampleBuffer in
            guard status == noErr, let sampleBuffer, let self else { return }
            self.handleEncoded(sampleBuffer)
        }
    }

    func stop() {
        if let session {
            VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
            VTCompressionSessionInvalidate(session)
        }
        session = nil
    }

    private func handleEncoded(_ sample: CMSampleBuffer) {
        guard let format = CMSampleBufferGetFormatDescription(sample),
              let block = CMSampleBufferGetDataBuffer(sample) else { return }
        var length = 0
        var pointer: UnsafeMutablePointer<Int8>?
        let status = CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length, dataPointerOut: &pointer)
        guard status == noErr, let pointer else { return }
        let avcc = Data(bytes: pointer, count: length)
        let annexB = AnnexB.fromAVCC(avcc)
        let keyframe = AnnexB.isKeyframe(sample)
        var config: Data?
        if let sets = AnnexB.parameterSets(from: format), sets != lastConfig {
            lastConfig = sets
            config = sets
        }
        let pts = CMSampleBufferGetPresentationTimeStamp(sample)
        let ptsMs = UInt32(max(0, CMTimeGetSeconds(pts) * 1000.0))
        onOutput?(Output(config: config, annexB: annexB, keyframe: keyframe, ptsMs: ptsMs))
    }
}
