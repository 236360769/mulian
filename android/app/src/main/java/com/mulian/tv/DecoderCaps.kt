package com.mulian.tv

import android.media.MediaCodecInfo
import android.media.MediaCodecList
import android.os.Build

data class DecodeLimit(
    val maxWidth: Int,
    val maxHeight: Int,
    val supports4k: Boolean,
    val hardware: Boolean,
    val label: String,
)

object DecoderCaps {
    fun probe(): DecodeLimit {
        val list = MediaCodecList(MediaCodecList.REGULAR_CODECS)
        var bestW = 1280
        var bestH = 720
        var hardware = false
        var found = false

        for (info in list.codecInfos) {
            if (info.isEncoder) continue
            val types = info.supportedTypes
            if (types.none { it.equals("video/avc", ignoreCase = true) }) continue
            val caps = try {
                info.getCapabilitiesForType("video/avc").videoCapabilities
            } catch (_: Exception) {
                null
            } ?: continue

            found = true
            val hw = isHardware(info)
            val candidate = highestSupported(caps) ?: continue
            if (candidate.first * candidate.second > bestW * bestH || (hw && !hardware)) {
                if (candidate.first * candidate.second >= bestW * bestH) {
                    bestW = candidate.first
                    bestH = candidate.second
                    hardware = hw
                }
            }
        }

        if (!found) {
            bestW = 1920
            bestH = 1080
        }

        val supports4k = bestW >= 3840 && bestH >= 2160
        val label = when {
            supports4k && hardware -> "本机支持超高清 3840×2160 硬件解码，也可接收蓝光 1920×1080"
            supports4k -> "本机支持超高清 3840×2160 解码，也可接收蓝光 1920×1080"
            bestW >= 1920 && bestH >= 1080 -> "本机最高解码 ${bestW}×${bestH}，可接收蓝光 1920×1080"
            else -> "本机最高解码 ${bestW}×${bestH}"
        }
        return DecodeLimit(bestW, bestH, supports4k, hardware, label)
    }

    private fun highestSupported(caps: MediaCodecInfo.VideoCapabilities): Pair<Int, Int>? {
        val targets = listOf(
            3840 to 2160,
            3840 to 1600,
            2560 to 1440,
            1920 to 1080,
            1280 to 720,
        )
        for ((w, h) in targets) {
            if (caps.isSizeSupported(w, h)) return w to h
        }
        val w = caps.supportedWidths.upper
        val h = caps.supportedHeights.upper
        return if (w > 0 && h > 0) w to h else null
    }

    private fun isHardware(info: MediaCodecInfo): Boolean {
        return if (Build.VERSION.SDK_INT >= 29) {
            info.isHardwareAccelerated
        } else {
            val name = info.name.lowercase()
            !name.contains("google") && !name.contains("android") && !name.startsWith("c2.android")
        }
    }
}
