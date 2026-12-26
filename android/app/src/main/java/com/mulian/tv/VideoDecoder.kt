package com.mulian.tv

import android.media.MediaCodec
import android.media.MediaFormat
import android.os.Build
import android.view.Surface
import java.nio.ByteBuffer

class VideoDecoder(
    private val surface: Surface,
    private val onFrameReleased: (Long) -> Unit = {},
) {
    private var codec: MediaCodec? = null
    private val info = MediaCodec.BufferInfo()

    fun configure(width: Int, height: Int, sps: ByteArray, pps: ByteArray) {
        release()
        val format = MediaFormat.createVideoFormat(MediaFormat.MIMETYPE_VIDEO_AVC, width, height)
        format.setByteBuffer("csd-0", ByteBuffer.wrap(withStartCode(sps)))
        format.setByteBuffer("csd-1", ByteBuffer.wrap(withStartCode(pps)))
        format.setInteger(MediaFormat.KEY_MAX_INPUT_SIZE, Protocol.MAX_PAYLOAD)
        if (Build.VERSION.SDK_INT >= 30) {
            format.setInteger(MediaFormat.KEY_LOW_LATENCY, 1)
        }
        if (Build.VERSION.SDK_INT >= 23) {
            format.setInteger(MediaFormat.KEY_PRIORITY, 0)
        }
        val decoder = MediaCodec.createDecoderByType(MediaFormat.MIMETYPE_VIDEO_AVC)
        decoder.configure(format, surface, null, 0)
        decoder.start()
        codec = decoder
    }

    /** Returns true when the frame was queued for decoding. */
    fun decode(annexB: ByteArray, ptsUs: Long): Boolean {
        val decoder = codec ?: return false
        var index = decoder.dequeueInputBuffer(20_000)
        if (index < 0) {
            drain()
            index = decoder.dequeueInputBuffer(20_000)
        }
        if (index < 0) return false
        val buffer = decoder.getInputBuffer(index) ?: return false
        buffer.clear()
        if (annexB.size > buffer.remaining()) return false
        buffer.put(annexB)
        decoder.queueInputBuffer(index, 0, annexB.size, ptsUs, 0)
        drain()
        return true
    }

    private fun drain() {
        val decoder = codec ?: return
        while (true) {
            val out = decoder.dequeueOutputBuffer(info, 0)
            when {
                out >= 0 -> {
                    onFrameReleased(info.presentationTimeUs)
                    decoder.releaseOutputBuffer(out, true)
                }
                out == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> Unit
                else -> return
            }
        }
    }

    fun release() {
        try {
            codec?.stop()
        } catch (_: Exception) {
        }
        try {
            codec?.release()
        } catch (_: Exception) {
        }
        codec = null
    }

    companion object {
        fun splitConfig(payload: ByteArray): Pair<ByteArray, ByteArray>? {
            val nals = splitAnnexB(payload)
            val sps = nals.firstOrNull { nalType(it) == 7 } ?: return null
            val pps = nals.firstOrNull { nalType(it) == 8 } ?: return null
            return sps to pps
        }

        fun splitAnnexB(data: ByteArray): List<ByteArray> {
            val starts = mutableListOf<Int>()
            var i = 0
            while (i + 3 < data.size) {
                if (data[i] == 0.toByte() && data[i + 1] == 0.toByte() && data[i + 2] == 1.toByte()) {
                    starts.add(i)
                    i += 3
                } else if (
                    i + 4 < data.size &&
                    data[i] == 0.toByte() &&
                    data[i + 1] == 0.toByte() &&
                    data[i + 2] == 0.toByte() &&
                    data[i + 3] == 1.toByte()
                ) {
                    starts.add(i)
                    i += 4
                } else {
                    i++
                }
            }
            if (starts.isEmpty()) return listOf(data)
            val nals = mutableListOf<ByteArray>()
            for (index in starts.indices) {
                val start = starts[index]
                val nalStart = if (start + 3 < data.size && data[start + 2] == 1.toByte()) start + 3 else start + 4
                val end = if (index + 1 < starts.size) starts[index + 1] else data.size
                if (nalStart < end) nals.add(data.copyOfRange(nalStart, end))
            }
            return nals
        }

        private fun nalType(nal: ByteArray): Int = if (nal.isEmpty()) -1 else nal[0].toInt() and 0x1F

        private fun withStartCode(nal: ByteArray): ByteArray {
            if (nal.size >= 4 && nal[0] == 0.toByte() && nal[1] == 0.toByte()) return nal
            return byteArrayOf(0, 0, 0, 1) + nal
        }
    }
}
