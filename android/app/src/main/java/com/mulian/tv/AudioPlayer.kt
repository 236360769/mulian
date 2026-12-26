package com.mulian.tv

import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioTrack
import android.os.Build
import android.os.SystemClock
import java.util.ArrayDeque
import java.util.concurrent.locks.ReentrantLock
import kotlin.concurrent.thread
import kotlin.concurrent.withLock

/**
 * Plays PCM on a dedicated thread with a small bounded queue and schedules
 * each chunk against the video presentation clock so sound and picture stay
 * in sync. When the queue is full the oldest chunk is dropped.
 */
class AudioPlayer(private val syncClock: AvSyncClock) {
    private class Chunk(val ptsUs: Long, val pcm: ByteArray)

    private val lock = ReentrantLock()
    private val notEmpty = lock.newCondition()
    private val queue = ArrayDeque<Chunk>()
    private var running = false
    private var generation = 0

    @Volatile
    private var activeTrack: AudioTrack? = null

    fun start(sampleRate: Int, channels: Int) {
        stop()
        lock.withLock {
            queue.clear()
            running = true
            generation++
            val gen = generation
            thread(name = "mulian-audio", isDaemon = true) { loop(gen, sampleRate, channels) }
        }
    }

    fun write(pcm: ByteArray, ptsUs: Long) {
        lock.withLock {
            if (!running) return
            while (queue.size >= MAX_QUEUED_CHUNKS) queue.removeFirst()
            queue.addLast(Chunk(ptsUs, pcm))
            notEmpty.signalAll()
        }
    }

    fun stop() {
        val track: AudioTrack?
        lock.withLock {
            running = false
            generation++
            queue.clear()
            notEmpty.signalAll()
            track = activeTrack
            activeTrack = null
        }
        try {
            track?.pause()
            track?.flush()
        } catch (_: Exception) {
        }
    }

    private fun loop(gen: Int, sampleRate: Int, channels: Int) {
        val track = try {
            createTrack(sampleRate, channels)
        } catch (_: Exception) {
            null
        }
        if (track == null) {
            lock.withLock {
                if (generation == gen) running = false
            }
            return
        }
        activeTrack = track
        var framesWritten = 0L
        val bytesPerFrame = 2 * channels
        try {
            while (true) {
                val chunk: Chunk
                lock.withLock {
                    while (true) {
                        if (generation != gen || !running) return
                        val head = queue.peekFirst()
                        if (head == null) {
                            notEmpty.await()
                            continue
                        }
                        val targetUs = syncClock.presentTimeUs(head.ptsUs)
                        if (targetUs != Long.MIN_VALUE) {
                            val nowUs = SystemClock.elapsedRealtimeNanos() / 1000L
                            if (nowUs > targetUs + MAX_LATE_US) {
                                // Too late to stay in sync: drop and catch up.
                                queue.removeFirst()
                                continue
                            }
                            val bufferedUs = bufferedUs(track, framesWritten, sampleRate)
                            val waitUs = targetUs - LEAD_US - bufferedUs - nowUs
                            if (waitUs > 0) {
                                notEmpty.awaitNanos(minOf(waitUs, 10_000L) * 1000L)
                                continue
                            }
                        }
                        chunk = queue.removeFirst()
                        break
                    }
                }
                try {
                    val written = track.write(chunk.pcm, 0, chunk.pcm.size)
                    if (written > 0) framesWritten += written / bytesPerFrame
                } catch (_: Exception) {
                    return
                }
            }
        } catch (_: InterruptedException) {
        } finally {
            if (activeTrack === track) activeTrack = null
            try {
                track.pause()
                track.flush()
                track.release()
            } catch (_: Exception) {
            }
        }
    }

    private fun bufferedUs(track: AudioTrack, framesWritten: Long, sampleRate: Int): Long {
        val head = track.playbackHeadPosition.toLong() and 0xFFFFFFFFL
        val pending = framesWritten - head
        if (pending <= 0) return 0
        return pending * 1_000_000L / sampleRate
    }

    private fun createTrack(sampleRate: Int, channels: Int): AudioTrack {
        val channelMask = if (channels >= 2) {
            AudioFormat.CHANNEL_OUT_STEREO
        } else {
            AudioFormat.CHANNEL_OUT_MONO
        }
        val minBuffer = AudioTrack.getMinBufferSize(
            sampleRate,
            channelMask,
            AudioFormat.ENCODING_PCM_16BIT,
        )
        // 20 ms floor; keep the buffer as small as the device allows so sound
        // does not sit in a large hardware queue.
        val twentyMs = sampleRate * channels * 2 / 50
        val bufferBytes = maxOf(minBuffer, twentyMs)
        val builder = AudioTrack.Builder()
            .setAudioAttributes(
                AudioAttributes.Builder()
                    .setUsage(AudioAttributes.USAGE_MEDIA)
                    .setContentType(AudioAttributes.CONTENT_TYPE_MOVIE)
                    .build(),
            )
            .setAudioFormat(
                AudioFormat.Builder()
                    .setSampleRate(sampleRate)
                    .setChannelMask(channelMask)
                    .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                    .build(),
            )
            .setBufferSizeInBytes(bufferBytes)
            .setTransferMode(AudioTrack.MODE_STREAM)
        if (Build.VERSION.SDK_INT >= 26) {
            builder.setPerformanceMode(AudioTrack.PERFORMANCE_MODE_LOW_LATENCY)
        }
        val audioTrack = builder.build()
        audioTrack.play()
        return audioTrack
    }

    companion object {
        // Holds chunks waiting for their presentation time; ~340 ms of audio.
        private const val MAX_QUEUED_CHUNKS = 16
        // Small guard so write/scheduling jitter does not make audio start late.
        // Chunks already buffered in AudioTrack keep playout continuous.
        private const val LEAD_US = 8_000L
        // If a chunk is later than this, drop it instead of playing out of sync.
        private const val MAX_LATE_US = 100_000L
    }
}
