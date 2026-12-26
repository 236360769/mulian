package com.mulian.tv

import android.os.SystemClock
import android.util.Log
import org.json.JSONObject
import java.io.BufferedInputStream
import java.io.BufferedOutputStream
import java.io.DataInputStream
import java.net.InetSocketAddress
import java.net.ServerSocket
import java.net.Socket
import java.util.UUID
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.concurrent.thread

class CastServer(
    private val pinProvider: () -> String,
    private val limit: DecodeLimit,
    private val listener: Listener,
) {
    interface Listener {
        fun onWaiting()
        fun onCasting(width: Int, height: Int, fps: Int, lowLatency: Boolean, avSync: Boolean)
        fun onVideoConfig(width: Int, height: Int, sps: ByteArray, pps: ByteArray)
        fun onVideoFrame(data: ByteArray, ptsUs: Long, keyframe: Boolean)
        fun onAudioStart(sampleRate: Int, channels: Int)
        fun onAudio(pcm: ByteArray, ptsUs: Long)
        fun onStopped(reason: String)
        fun onError(message: String)
    }

    private val running = AtomicBoolean(false)
    private var serverSocket: ServerSocket? = null
    private var client: Socket? = null

    private val writeLock = Any()
    @Volatile
    private var output: BufferedOutputStream? = null
    @Volatile
    private var protocolVersion = 1
    @Volatile
    private var sessionToken: String? = null
    @Volatile
    private var tokenExpiresAt = 0L

    fun start() {
        if (!running.compareAndSet(false, true)) return
        thread(name = "mulian-accept", isDaemon = true) {
            try {
                val server = ServerSocket()
                server.reuseAddress = true
                server.bind(InetSocketAddress(Protocol.TCP_PORT))
                serverSocket = server
                listener.onWaiting()
                while (running.get()) {
                    val socket = server.accept()
                    socket.tcpNoDelay = true
                    socket.receiveBufferSize = 512 * 1024
                    replaceClient(socket)
                    thread(name = "mulian-client", isDaemon = true) {
                        handle(socket)
                    }
                }
            } catch (e: Exception) {
                if (running.get()) {
                    Log.e(TAG, "server failed", e)
                    listener.onError(e.message ?: "接收服务启动失败")
                }
            }
        }
    }

    fun stop() {
        running.set(false)
        try {
            client?.close()
        } catch (_: Exception) {
        }
        try {
            serverSocket?.close()
        } catch (_: Exception) {
        }
        client = null
        serverSocket = null
    }

    /** Ask the Mac sender for an immediate keyframe. Ignored for old clients. */
    fun requestKeyframe() {
        if (protocolVersion < Protocol.VERSION_LOW_LATENCY) return
        val out = output ?: return
        synchronized(writeLock) {
            try {
                out.write(Protocol.keyRequestPacket())
                out.flush()
            } catch (_: Exception) {
            }
        }
    }

    @Synchronized
    private fun replaceClient(socket: Socket) {
        try {
            client?.close()
        } catch (_: Exception) {
        }
        client = socket
    }

    private fun handle(socket: Socket) {
        try {
            val input = DataInputStream(BufferedInputStream(socket.getInputStream(), 256 * 1024))
            val out = BufferedOutputStream(socket.getOutputStream())
            synchronized(writeLock) {
                output = out
                protocolVersion = 1
            }
            val hello = readLine(input)
            if (hello != Protocol.MAGIC) {
                writeJson(out, JSONObject().put("ok", false).put("error", "协议不匹配"))
                return
            }
            writeJson(
                out,
                JSONObject()
                    .put("ok", true)
                    .put("pinRequired", true)
                    .put("maxWidth", limit.maxWidth.coerceAtMost(Protocol.MAX_WIDTH))
                    .put("maxHeight", limit.maxHeight.coerceAtMost(Protocol.MAX_HEIGHT))
                    .put("supports4k", limit.supports4k)
                    .put("live", true),
            )
            val request = JSONObject(readLine(input))
            val version = request.optInt("v", 1)
            protocolVersion = version
            val lowLatency = version >= Protocol.VERSION_LOW_LATENCY
            val pin = request.optString("pin")
            val token = request.optString("token")
            val now = SystemClock.elapsedRealtime()
            val pinOk = pin == pinProvider()
            val tokenOk = token.isNotEmpty() && token == sessionToken && now < tokenExpiresAt
            if (!pinOk && !tokenOk) {
                writeJson(out, JSONObject().put("ok", false).put("error", "配对码不正确"))
                listener.onStopped("配对码不正确")
                return
            }
            if (pinOk || sessionToken.isNullOrEmpty() || now >= tokenExpiresAt) {
                sessionToken = UUID.randomUUID().toString()
            }
            tokenExpiresAt = now + TOKEN_GRACE_MS
            var width = request.optInt("width")
            var height = request.optInt("height")
            val fps = request.optInt("fps", 30)
            if (width < 16 || height < 16 || width > Protocol.MAX_WIDTH || height > Protocol.MAX_HEIGHT) {
                writeJson(out, JSONObject().put("ok", false).put("error", "分辨率超出范围"))
                return
            }
            if (width > limit.maxWidth || height > limit.maxHeight) {
                writeJson(
                    out,
                    JSONObject()
                        .put("ok", false)
                        .put("error", "这台盒子最高支持 ${limit.maxWidth}×${limit.maxHeight}"),
                )
                return
            }
            val audio = request.optBoolean("audio", false)
            val sampleRate = request.optInt("sampleRate", 48000)
            val channels = request.optInt("channels", 2)
            val reply = JSONObject().put("ok", true)
            if (lowLatency) reply.put("token", sessionToken)
            writeJson(out, reply)
            listener.onCasting(width, height, fps, lowLatency, version >= Protocol.VERSION_AV_SYNC)
            if (audio) listener.onAudioStart(sampleRate, channels)

            var configured = false
            while (running.get() && !socket.isClosed) {
                val type = input.readUnsignedByte()
                input.readUnsignedByte()
                input.readUnsignedShort()
                val ptsMs = input.readInt()
                val length = input.readInt()
                if (length < 0 || length > Protocol.MAX_PAYLOAD) {
                    throw IllegalStateException("数据包过大")
                }
                val payload = ByteArray(length)
                input.readFully(payload)
                when (type) {
                    Protocol.TYPE_CONFIG -> {
                        val pair = VideoDecoder.splitConfig(payload)
                        if (pair != null) {
                            listener.onVideoConfig(width, height, pair.first, pair.second)
                            configured = true
                        }
                    }
                    Protocol.TYPE_KEY, Protocol.TYPE_DELTA -> {
                        if (configured) {
                            listener.onVideoFrame(payload, ptsMs.toLong() * 1000L, type == Protocol.TYPE_KEY)
                        }
                    }
                    Protocol.TYPE_AUDIO -> listener.onAudio(payload, ptsMs.toLong() * 1000L)
                    Protocol.TYPE_HEARTBEAT -> Unit
                    Protocol.TYPE_STREAM_INFO -> {
                        // Live quality switch: next CONFIG packet will carry the
                        // SPS/PPS for these dimensions.
                        if (payload.size >= 8) {
                            val buffer = java.nio.ByteBuffer.wrap(payload)
                            val newWidth = buffer.int
                            val newHeight = buffer.int
                            if (newWidth in 16..Protocol.MAX_WIDTH &&
                                newHeight in 16..Protocol.MAX_HEIGHT &&
                                newWidth <= limit.maxWidth &&
                                newHeight <= limit.maxHeight
                            ) {
                                width = newWidth
                                height = newHeight
                            }
                        }
                    }
                }
            }
            listener.onStopped("投屏已结束")
        } catch (e: Exception) {
            if (running.get() && client === socket) {
                Log.i(TAG, "client ended: ${e.message}")
                listener.onStopped("连接已断开")
            }
        } finally {
            if (client === socket) {
                synchronized(writeLock) {
                    output = null
                    protocolVersion = 1
                }
                // Keep the session token valid for a short grace period so the
                // Mac app can reconnect automatically after a Wi-Fi change.
                tokenExpiresAt = SystemClock.elapsedRealtime() + TOKEN_GRACE_MS
            }
            try {
                socket.close()
            } catch (_: Exception) {
            }
        }
    }

    private fun readLine(input: DataInputStream): String {
        val bytes = ArrayList<Byte>(128)
        while (true) {
            val b = input.read()
            if (b < 0) throw IllegalStateException("连接中断")
            if (b == '\n'.code) break
            if (b != '\r'.code) bytes.add(b.toByte())
            if (bytes.size > 4096) throw IllegalStateException("握手过长")
        }
        return bytes.toByteArray().toString(Charsets.UTF_8)
    }

    private fun writeJson(output: BufferedOutputStream, json: JSONObject) {
        synchronized(writeLock) {
            output.write((json.toString() + "\n").toByteArray(Charsets.UTF_8))
            output.flush()
        }
    }

    companion object {
        private const val TAG = "MulianServer"
        private const val TOKEN_GRACE_MS = 120_000L
    }
}
