import CoreMedia
import CoreVideo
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
    private let targetBitrate: Int
    private let minBitrate: Int
    private let stateLock = NSLock()
    private let controlQueue = DispatchQueue(label: "mulian.sender.encoder.control")
    private var currentBitrate: Int
    private var forceKeyframeNext = false
    private var lastCongestionAt: TimeInterval = 0
    private var recoveryWork: DispatchWorkItem?
    private var stopped = false
    private var onOutput: ((Output) -> Void)?
    private var lastConfig: Data?

    init(width: Int, height: Int, fps: Int, bitrate: Int) {
        self.width = Int32(width)
        self.height = Int32(height)
        self.fps = Int32(fps)
        self.targetBitrate = bitrate
        self.minBitrate = max(2_000_000, bitrate / 10)
        self.currentBitrate = bitrate
    }

    func start(handler: @escaping (Output) -> Void) throws {
        onOutput = handler
        stateLock.lock()
        stopped = false
        stateLock.unlock()

        // Prefer Apple's low-latency rate control mode (no frame reordering,
        // immediate output). Fall back gracefully on encoders that lack it.
        let specifications: [[CFString: Any]] = [
            [
                kVTVideoEncoderSpecification_EnableLowLatencyRateControl: kCFBooleanTrue as Any,
                kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: kCFBooleanTrue as Any,
            ],
            [
                kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: kCFBooleanTrue as Any,
            ],
            [:],
        ]

        var created: VTCompressionSession?
        for specification in specifications {
            var candidate: VTCompressionSession?
            let status = VTCompressionSessionCreate(
                allocator: nil,
                width: width,
                height: height,
                codecType: kCMVideoCodecType_H264,
                encoderSpecification: specification as CFDictionary,
                imageBufferAttributes: nil,
                compressedDataAllocator: nil,
                outputCallback: nil,
                refcon: nil,
                compressionSessionOut: &candidate
            )
            if status == noErr, let candidate {
                created = candidate
                break
            }
            if let candidate {
                VTCompressionSessionInvalidate(candidate)
            }
        }
        guard let session = created else {
            throw CastError.message("无法创建硬件编码器")
        }
        self.session = session

        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_High_AutoLevel)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxFrameDelayCount, value: NSNumber(value: 0))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: fps))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: NSNumber(value: fps * 2))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: NSNumber(value: 2))
        applyBitrate(session: session, bitrate: currentBitrate)
        VTCompressionSessionPrepareToEncodeFrames(session)
    }

    func forceKeyframe() {
        stateLock.lock()
        forceKeyframeNext = true
        stateLock.unlock()
    }

    /// Called when the network link dropped frames. Lower the bitrate for a
    /// while so keyframes and deltas fit through, then climb back slowly.
    ///
    /// This can be invoked from VideoToolbox's output callback, so it must not
    /// touch the compression session synchronously: VTSessionSetProperty from
    /// inside the callback can block the encoder forever.
    func noteCongestion() {
        stateLock.lock()
        guard !stopped, session != nil else {
            stateLock.unlock()
            return
        }
        let now = Date().timeIntervalSince1970
        if now - lastCongestionAt < 0.5 {
            stateLock.unlock()
            return
        }
        lastCongestionAt = now
        let next = max(minBitrate, currentBitrate * 3 / 4)
        if next < currentBitrate {
            currentBitrate = next
        }
        scheduleRecoveryLocked()
        stateLock.unlock()
        controlQueue.async { [weak self] in
            self?.pushBitrate()
        }
    }

    func encode(_ sample: CMSampleBuffer) {
        guard let session, let image = CMSampleBufferGetImageBuffer(sample) else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sample)
        let duration = CMTime(value: 1, timescale: fps)
        stateLock.lock()
        let force = forceKeyframeNext
        forceKeyframeNext = false
        stateLock.unlock()
        var properties: CFDictionary?
        if force {
            properties = [
                kVTEncodeFrameOptionKey_ForceKeyFrame as String: kCFBooleanTrue as Any,
            ] as CFDictionary
        }
        VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: image,
            presentationTimeStamp: pts,
            duration: duration,
            frameProperties: properties,
            infoFlagsOut: nil
        ) { [weak self] status, _, sampleBuffer in
            guard status == noErr, let sampleBuffer, let self else { return }
            self.handleEncoded(sampleBuffer)
        }
    }

    func stop() {
        stateLock.lock()
        stopped = true
        recoveryWork?.cancel()
        recoveryWork = nil
        let active = session
        session = nil
        stateLock.unlock()
        // Wait for any pending bitrate update before invalidating the session.
        controlQueue.sync {}
        if let active {
            VTCompressionSessionCompleteFrames(active, untilPresentationTimeStamp: .invalid)
            VTCompressionSessionInvalidate(active)
        }
    }

    private func applyBitrate(session: VTCompressionSession, bitrate: Int) {
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: bitrate))
        let bytesPerSecond = Double(bitrate) / 8.0 * 1.4
        let limits = [bytesPerSecond, 1.0] as CFArray
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_DataRateLimits, value: limits)
    }

    private func pushBitrate() {
        stateLock.lock()
        guard !stopped, let session else {
            stateLock.unlock()
            return
        }
        let bitrate = currentBitrate
        stateLock.unlock()
        applyBitrate(session: session, bitrate: bitrate)
    }

    private func scheduleRecoveryLocked() {
        recoveryWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.recoverBitrate()
        }
        recoveryWork = work
        controlQueue.asyncAfter(deadline: .now() + 8.0, execute: work)
    }

    private func recoverBitrate() {
        stateLock.lock()
        guard !stopped, session != nil else {
            stateLock.unlock()
            return
        }
        if Date().timeIntervalSince1970 - lastCongestionAt < 7.0 {
            stateLock.unlock()
            return
        }
        let next = min(targetBitrate, currentBitrate * 5 / 4)
        if next != currentBitrate {
            currentBitrate = next
        }
        if currentBitrate < targetBitrate {
            scheduleRecoveryLocked()
        }
        stateLock.unlock()
        pushBitrate()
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
