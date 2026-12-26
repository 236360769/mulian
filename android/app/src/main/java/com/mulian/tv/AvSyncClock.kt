package com.mulian.tv

import android.os.SystemClock

/**
 * Maps the Mac's media timestamps (ms since cast start) onto this box's clock
 * using the moment a video frame is handed to the display.
 *
 * Audio playback uses the same mapping so a sound captured at the same instant
 * as a video frame is heard when that frame is shown.
 */
class AvSyncClock {
    @Volatile
    var enabled: Boolean = false

    @Volatile
    private var offsetUs: Long = Long.MIN_VALUE

    fun reset() {
        offsetUs = Long.MIN_VALUE
    }

    fun onVideoRendered(ptsUs: Long) {
        if (!enabled || ptsUs < 0) return
        val boxTimeUs = SystemClock.elapsedRealtimeNanos() / 1000L
        val sample = boxTimeUs - ptsUs
        if (sample < 0 || sample > 2_000_000L) return
        val current = offsetUs
        // Smooth decode jitter but adapt quickly to pipeline changes.
        offsetUs = if (current == Long.MIN_VALUE) sample else current + (sample - current) * 30 / 100
    }

    /** Box time (us) at which the given media timestamp should be presented. */
    fun presentTimeUs(ptsUs: Long): Long {
        if (!enabled) return Long.MIN_VALUE
        val current = offsetUs
        if (current == Long.MIN_VALUE) return Long.MIN_VALUE
        return ptsUs + current
    }
}
