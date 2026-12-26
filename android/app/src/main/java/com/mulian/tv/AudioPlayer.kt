package com.mulian.tv

import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioTrack
import java.util.ArrayDeque
import java.util.concurrent.locks.ReentrantLock
import kotlin.concurrent.thread
import kotlin.concurrent.withLock

/**
 * Plays PCM on a dedicated thread with a small bounded queue.
 *
 * AudioTrack.write() blocks when the audio buffer is full; doing that on the
 * network thread would stall video reads as well. When the queue is full the
 * oldest chunk is dropped so audio stays close to live.
 */
class AudioPlayer {
    private val lock = ReentrantLock()
    private val notEmpty = lock.newCondition()
    private val queue = ArrayDeque<ByteArray>()
    private var running = false
    private var generation = 0

    @Volatile
    private var activeTrack: AudioTrack? = null

    fun start(sampleRate: Int, channels: Int) {
        stop()
        val gen: Int
        lock.withLock {
            queue.clear()
            running = true
            generation++
            gen = generation
            thread(name = "mulian-audio", isDaemon = true) { loop(gen, sampleRate, channels) }
        }
    }

    fun write(pcm: ByteArray) {
        lock.withLock {
            if (!running) return
            while (queue.size >= MAX_QUEUED_CHUNKS) queue.removeFirst()
            queue.addLast(pcm)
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
        try {
            while (true) {
                val chunk: ByteArray
                lock.withLock {
                    while (generation == gen && running && queue.isEmpty()) notEmpty.await()
                    if (generation != gen || !running) return
                    chunk = queue.removeFirst()
                }
                try {
                    track.write(chunk, 0, chunk.size)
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

    private fun createTrack(sampleRate: Int, channels: Int): AudioTrack {
        val channelMask = if (channels >= 2) {
            AudioFormat.CHANNEL_OUT_STEREO
        } else {
            AudioFormat.CHANNEL_OUT_MONO
        }
        val min = AudioTrack.getMinBufferSize(
            sampleRate,
            channelMask,
            AudioFormat.ENCODING_PCM_16BIT,
        ).coerceAtLeast(sampleRate * channels)
        val audioTrack = AudioTrack.Builder()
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
            .setBufferSizeInBytes(min * 2)
            .setTransferMode(AudioTrack.MODE_STREAM)
            .build()
        audioTrack.play()
        return audioTrack
    }

    companion object {
        // ~4 chunks of PCM keeps audio latency low while absorbing network jitter.
        private const val MAX_QUEUED_CHUNKS = 4
    }
}
