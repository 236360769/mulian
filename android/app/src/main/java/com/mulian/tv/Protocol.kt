package com.mulian.tv

object Protocol {
    const val MAGIC = "MULIAN1"
    const val TCP_PORT = 18765
    const val UDP_PORT = 18766

    /** Clients that send this version support keyframe requests (TYPE_REQUEST_KEY). */
    const val VERSION_LOW_LATENCY = 2
    /** Clients that send this version use one capture clock for audio and video PTS. */
    const val VERSION_AV_SYNC = 4

    const val TYPE_CONFIG: Int = 1
    const val TYPE_KEY: Int = 2
    const val TYPE_DELTA: Int = 3
    const val TYPE_AUDIO: Int = 4
    const val TYPE_HEARTBEAT: Int = 5
    const val TYPE_REQUEST_KEY: Int = 6
    const val TYPE_STREAM_INFO: Int = 7

    const val HEADER_SIZE = 12
    const val MAX_PAYLOAD = 8 * 1024 * 1024

    const val MAX_WIDTH = 3840
    const val MAX_HEIGHT = 2160

    fun keyRequestPacket(): ByteArray = ByteArray(HEADER_SIZE).also {
        it[0] = TYPE_REQUEST_KEY.toByte()
    }
}
