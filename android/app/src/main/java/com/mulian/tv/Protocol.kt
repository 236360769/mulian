package com.mulian.tv

object Protocol {
    const val MAGIC = "MULIAN1"
    const val TCP_PORT = 18765
    const val UDP_PORT = 18766

    const val TYPE_CONFIG: Int = 1
    const val TYPE_KEY: Int = 2
    const val TYPE_DELTA: Int = 3
    const val TYPE_AUDIO: Int = 4
    const val TYPE_HEARTBEAT: Int = 5

    const val HEADER_SIZE = 12
    const val MAX_PAYLOAD = 8 * 1024 * 1024

    const val MAX_WIDTH = 3840
    const val MAX_HEIGHT = 2160
}
