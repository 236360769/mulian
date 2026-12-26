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
 * Plays PCM on a dedicated thread. Incoming audio is split into ~10 ms chunks
 * so each blocking AudioTrack.write is short and each chunk can be scheduled
 * against the video presentation clock without drifting or growing choppy.
 * When the queue is full the oldest chunk is dropped.
 */
class AudioPlayer(private val syncClock: AvSyncClock) {
    private class Chunk(val ptsUs: Long, val pcm: ByteArray)

    private val lock = ReentrantLock()
    private val notEmpty = lock.newCondition()
    private val queue = ArrayDeque<Chunk>()
    private var running = false
    private var generation = 0
    private var chunkBytes = 960 // 10 ms at 48 kHz stereo

    @Volatile
    private var activeTrack: AudioTrack? = null

    fun start(sampleRate: Int, channels: Int) {
        stop()
        chunkBytes = maxOf(2, sampleRate * channels * 2 / 100)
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
            var offset = 0
            var index = 0
            while (offset < pcm.size) {
                val size = minOf(chunkBytes, pcm.size - offset)
                val piece = pcm.copyOfRange(offset, offset + size)
                while (queue.size >= MAX_QUEUED_CHUNKS) queue.removeFirst()
                queue.addLast(Chunk(ptsUs + index * CHUNK_US, piece))
                offset += size
                index++
            }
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
                                queue.removeFirst()
                                continue
                            }
                            val bufferedUs = bufferedUs(track, framesWritten, sampleRate)
                            val waitUs = targetUs - LEAD_US - bufferedUs - nowUs
                            if (waitUs > 0) {
                                notEmpty.awaitNanos(minOf(waitUs, 8_000L) * 1000L)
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
        // Some TV HALs report a lagging head position; cap the estimate so we
        // never stall the writer waiting for audio that is already playing.
        return minOf(pending * 1_000_000L / sampleRate, 80_000L)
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
        private const val CHUNK_US = 10_000L
        // ~240 ms of 10 ms chunks, enough for network jitter without old audio.
        private const val MAX_QUEUED_CHUNKS = 24
        private const val LEAD_US = 12_000L
        private const val MAX_LATE_US = 80_000L
    }
}
