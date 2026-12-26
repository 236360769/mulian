package com.mulian.tv

import android.view.Surface
import java.util.ArrayDeque
import java.util.concurrent.locks.ReentrantLock
import kotlin.concurrent.thread
import kotlin.concurrent.withLock

/**
 * Runs MediaCodec on its own thread, decoupled from the socket reader.
 *
 * The network thread only enqueues frames. When the decoder falls behind, the
 * queued frames are dropped and a fresh keyframe is requested from the sender,
 * instead of letting the TCP stream back up and add hundreds of milliseconds
 * (or seconds) of lag.
 */
class VideoPipeline(
    private val requestKeyframe: () -> Unit,
    private val onVideoSize: (Int, Int) -> Unit,
    private val syncClock: AvSyncClock,
) {
    private class Config(val width: Int, val height: Int, val sps: ByteArray, val pps: ByteArray)
    private class Frame(val data: ByteArray, val ptsUs: Long, val keyframe: Boolean)

    private val lock = ReentrantLock()
    private val notEmpty = lock.newCondition()
    private val queue = ArrayDeque<Any>()

    private var running = false
    private var worker: Thread? = null
    private var surface: Surface? = null
    private var decoder: VideoDecoder? = null
    private var currentConfig: Config? = null

    @Volatile
    private var lowLatency = true
    private var awaitingKeyframe = false
    private var releaseRequested = false
    private var lastKeyRequestAt = 0L

    fun start() {
        lock.withLock {
            if (running) return
            running = true
            worker = thread(name = "mulian-decode", isDaemon = true) { loop() }
        }
    }

    fun setLowLatency(enabled: Boolean) {
        lowLatency = enabled
    }

    fun setSurface(value: Surface?) {
        lock.withLock {
            if (surface === value) return
            surface = value
            if (value == null) {
                queue.removeAll { it is Frame }
                releaseRequested = true
            }
            notEmpty.signalAll()
        }
    }

    fun submitConfig(width: Int, height: Int, sps: ByteArray, pps: ByteArray) {
        lock.withLock {
            if (!running) return
            queue.removeAll { it is Frame }
            queue.addLast(Config(width, height, sps, pps))
            awaitingKeyframe = false
            notEmpty.signalAll()
        }
    }

    fun submitFrame(data: ByteArray, ptsUs: Long, keyframe: Boolean) {
        lock.withLock {
            if (!running) return
            if (keyframe) {
                // A keyframe makes every queued delta obsolete.
                queue.removeAll { it is Frame }
                queue.addLast(Frame(data, ptsUs, true))
                awaitingKeyframe = false
                notEmpty.signalAll()
                return
            }
            if (awaitingKeyframe) return
            if (queuedFramesLocked() >= MAX_QUEUED_FRAMES) {
                if (lowLatency) {
                    // Decoder is behind. Deltas after a dropped frame cannot be
                    // decoded anyway, so clear the queue and jump to a keyframe.
                    queue.removeAll { it is Frame }
                    awaitingKeyframe = true
                    requestKeyframeLocked()
                    return
                }
                // Older sender without keyframe support: only trim the oldest
                // frames when the queue is clearly over budget.
                while (queuedFramesLocked() >= MAX_QUEUED_FRAMES + 2) {
                    val oldest = queue.firstOrNull { it is Frame } ?: break
                    queue.remove(oldest)
                }
            }
            queue.addLast(Frame(data, ptsUs, false))
            notEmpty.signalAll()
        }
    }

    /** Clear pending frames and release the decoder (e.g. when casting stops). */
    fun reset() {
        lock.withLock {
            queue.clear()
            awaitingKeyframe = false
            releaseRequested = true
            syncClock.reset()
            notEmpty.signalAll()
        }
    }

    fun stop() {
        val t: Thread?
        lock.withLock {
            running = false
            queue.clear()
            awaitingKeyframe = false
            notEmpty.signalAll()
            t = worker
            worker = null
        }
        try {
            t?.join(500)
        } catch (_: InterruptedException) {
        }
    }

    private fun queuedFramesLocked(): Int = queue.count { it is Frame }

    private fun requestKeyframeLocked() {
        val now = System.nanoTime()
        if (now - lastKeyRequestAt < KEY_REQUEST_INTERVAL_NS) return
        lastKeyRequestAt = now
        requestKeyframe()
    }

    private fun loop() {
        while (true) {
            var config: Config? = null
            var frame: Frame? = null
            var shouldRelease = false
            var shouldExit = false
            lock.withLock {
                while (running && !releaseRequested && queue.isEmpty()) notEmpty.await()
                if (!running) {
                    shouldExit = true
                } else if (releaseRequested) {
                    releaseRequested = false
                    shouldRelease = true
                } else {
                    // Do not configure or decode until a Surface is available.
                    while (running && surface == null && !releaseRequested) notEmpty.await()
                    if (!running) {
                        shouldExit = true
                    } else if (releaseRequested) {
                        releaseRequested = false
                        shouldRelease = true
                    } else {
                        when (val item = queue.removeFirst()) {
                            is Config -> config = item
                            is Frame -> frame = item
                        }
                    }
                }
            }
            if (shouldExit) {
                decoder?.release()
                decoder = null
                currentConfig = null
                return
            }
            if (shouldRelease) {
                decoder?.release()
                decoder = null
                continue
            }
            val cfg = config
            if (cfg != null) {
                currentConfig = cfg
                onVideoSize(cfg.width, cfg.height)
                val target = surface ?: continue
                decoder?.release()
                decoder = VideoDecoder(target).also {
                    it.configure(cfg.width, cfg.height, cfg.sps, cfg.pps)
                }
                continue
            }
            val f = frame ?: continue
            if (decoder == null) {
                val active = currentConfig ?: continue
                val target = surface ?: continue
                decoder = VideoDecoder(target).also {
                    it.configure(active.width, active.height, active.sps, active.pps)
                }
            }
            if (decoder?.decode(f.data, f.ptsUs) == true) {
                syncClock.onVideoRendered(f.ptsUs)
            }
        }
    }

    companion object {
        private const val MAX_QUEUED_FRAMES = 2
        private const val KEY_REQUEST_INTERVAL_NS = 200_000_000L
    }
}
