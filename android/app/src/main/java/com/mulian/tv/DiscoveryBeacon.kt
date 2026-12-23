package com.mulian.tv

import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.InetAddress
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.concurrent.thread

class DiscoveryBeacon(
    private val ipProvider: () -> String?,
    private val name: String,
) {
    private val running = AtomicBoolean(false)
    private var socket: DatagramSocket? = null

    fun start() {
        if (!running.compareAndSet(false, true)) return
        thread(name = "mulian-beacon", isDaemon = true) {
            try {
                val datagram = DatagramSocket()
                datagram.broadcast = true
                socket = datagram
                val target = InetAddress.getByName("255.255.255.255")
                while (running.get()) {
                    val ip = ipProvider()
                    if (ip != null) {
                        val message = "${Protocol.MAGIC}|$ip|${Protocol.TCP_PORT}|$name|1"
                        val bytes = message.toByteArray(Charsets.UTF_8)
                        datagram.send(DatagramPacket(bytes, bytes.size, target, Protocol.UDP_PORT))
                    }
                    Thread.sleep(1000)
                }
            } catch (_: Exception) {
            }
        }
    }

    fun stop() {
        running.set(false)
        try {
            socket?.close()
        } catch (_: Exception) {
        }
        socket = null
    }
}
