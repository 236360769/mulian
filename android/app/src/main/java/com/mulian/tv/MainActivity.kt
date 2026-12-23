package com.mulian.tv

import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.view.SurfaceHolder
import android.view.View
import android.view.WindowManager
import android.widget.Button
import android.widget.TextView
import androidx.appcompat.app.AlertDialog
import androidx.appcompat.app.AppCompatActivity
import kotlin.concurrent.thread
import kotlin.random.Random

class MainActivity : AppCompatActivity(), SurfaceHolder.Callback, CastServer.Listener {
    private val main = Handler(Looper.getMainLooper())
    private lateinit var video: AspectSurfaceView
    private lateinit var panel: View
    private lateinit var status: TextView
    private lateinit var address: TextView
    private lateinit var pinView: TextView
    private lateinit var capability: TextView
    private lateinit var overlay: TextView
    private lateinit var versionView: TextView
    private lateinit var updateBanner: View
    private lateinit var updateText: TextView
    private lateinit var updateDownload: Button
    private lateinit var updateLater: Button
    private lateinit var installer: UpdateInstaller
    private var pendingUpdate: AppUpdate? = null
    private var updatePromptShown = false

    private lateinit var limit: DecodeLimit
    private var pin: String = newPin()
    private var server: CastServer? = null
    private var beacon: DiscoveryBeacon? = null
    private var decoder: VideoDecoder? = null
    private val audio = AudioPlayer()
    private var surfaceReady = false
    private var pendingConfig: Triple<Int, Int, Pair<ByteArray, ByteArray>>? = null
    private var casting = false
    private val decodeLock = Any()

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        hideSystemUi()
        setContentView(R.layout.activity_main)

        video = findViewById(R.id.video)
        panel = findViewById(R.id.panel)
        status = findViewById(R.id.status)
        address = findViewById(R.id.address)
        pinView = findViewById(R.id.pin)
        capability = findViewById(R.id.capability)
        overlay = findViewById(R.id.overlay)
        versionView = findViewById(R.id.version)
        updateBanner = findViewById(R.id.updateBanner)
        updateText = findViewById(R.id.updateText)
        updateDownload = findViewById(R.id.updateDownload)
        updateLater = findViewById(R.id.updateLater)
        installer = UpdateInstaller(this)
        versionView.text = "版本 ${currentVersion()}"
        updateDownload.setOnClickListener { pendingUpdate?.let { installer.start(it.downloadUrl) } }
        updateLater.setOnClickListener { updateBanner.visibility = View.GONE }

        video.holder.addCallback(this)
        limit = DecoderCaps.probe()
        capability.text = limit.label
        pinView.text = "配对码 $pin"
        refreshAddress()

        server = CastServer({ pin }, limit, this).also { it.start() }
        beacon = DiscoveryBeacon({ NetInfo.ipv4(this) }, "极光盒子").also { it.start() }
        main.postDelayed(addressTicker, 2000)
        checkForUpdate()
    }

    private fun currentVersion(): String {
        return try {
            packageManager.getPackageInfo(packageName, 0).versionName ?: "0"
        } catch (_: Exception) {
            "0"
        }
    }

    private fun checkForUpdate() {
        val current = currentVersion()
        thread(name = "mulian-update", isDaemon = true) {
            val update = UpdateChecker.check(current) ?: return@thread
            main.post { showUpdate(update) }
        }
    }

    private fun showUpdate(update: AppUpdate) {
        pendingUpdate = update
        updateText.text = "发现新版本 ${update.version}，可以下载更新"
        if (!casting) updateBanner.visibility = View.VISIBLE
        if (updatePromptShown || casting) return
        updatePromptShown = true
        AlertDialog.Builder(this)
            .setTitle("发现新版本 ${update.version}")
            .setMessage(update.notes)
            .setPositiveButton("下载更新") { _, _ -> installer.start(update.downloadUrl) }
            .setNegativeButton("稍后", null)
            .show()
    }

    private val addressTicker = object : Runnable {
        override fun run() {
            if (!casting) refreshAddress()
            main.postDelayed(this, 3000)
        }
    }

    private fun refreshAddress() {
        val ip = NetInfo.ipv4(this)
        if (ip == null) {
            address.text = "未连上局域网"
            status.text = "请确认盒子已连接 Wi‑Fi 或网线"
        } else {
            address.text = "$ip:${Protocol.TCP_PORT}"
            status.text = "等待 Mac 连接"
        }
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (hasFocus) hideSystemUi()
    }

    private fun hideSystemUi() {
        window.decorView.systemUiVisibility = (
            View.SYSTEM_UI_FLAG_IMMERSIVE_STICKY
                or View.SYSTEM_UI_FLAG_FULLSCREEN
                or View.SYSTEM_UI_FLAG_HIDE_NAVIGATION
                or View.SYSTEM_UI_FLAG_LAYOUT_FULLSCREEN
                or View.SYSTEM_UI_FLAG_LAYOUT_HIDE_NAVIGATION
                or View.SYSTEM_UI_FLAG_LAYOUT_STABLE
            )
    }

    override fun surfaceCreated(holder: SurfaceHolder) {
        synchronized(decodeLock) {
            surfaceReady = true
            pendingConfig?.let { (w, h, pair) ->
                startDecoder(w, h, pair.first, pair.second)
            }
        }
    }

    override fun surfaceChanged(holder: SurfaceHolder, format: Int, width: Int, height: Int) = Unit

    override fun surfaceDestroyed(holder: SurfaceHolder) {
        synchronized(decodeLock) {
            surfaceReady = false
            decoder?.release()
            decoder = null
        }
    }

    override fun onWaiting() {
        main.post {
            if (!casting) {
                panel.visibility = View.VISIBLE
                overlay.visibility = View.GONE
            }
        }
    }

    override fun onCasting(width: Int, height: Int, fps: Int) {
        main.post {
            casting = true
            video.setVideoSize(width, height)
            panel.visibility = View.GONE
            overlay.visibility = View.VISIBLE
            overlay.text = "${width}×${height}  ${fps}fps"
            main.postDelayed({ if (casting) overlay.visibility = View.GONE }, 4000)
        }
    }

    override fun onVideoConfig(width: Int, height: Int, sps: ByteArray, pps: ByteArray) {
        main.post { video.setVideoSize(width, height) }
        synchronized(decodeLock) {
            if (surfaceReady) {
                startDecoder(width, height, sps, pps)
            } else {
                pendingConfig = Triple(width, height, sps to pps)
            }
        }
    }

    override fun onVideoFrame(data: ByteArray, ptsUs: Long) {
        synchronized(decodeLock) {
            decoder?.decode(data, ptsUs)
        }
    }

    override fun onAudioStart(sampleRate: Int, channels: Int) {
        audio.start(sampleRate, channels)
    }

    override fun onAudio(pcm: ByteArray) {
        audio.write(pcm)
    }

    override fun onStopped(reason: String) {
        main.post {
            casting = false
            synchronized(decodeLock) {
                decoder?.release()
                decoder = null
            }
            audio.stop()
            pendingConfig = null
            pin = newPin()
            pinView.text = "配对码 $pin"
            panel.visibility = View.VISIBLE
            overlay.visibility = View.GONE
            status.text = reason
            refreshAddress()
            if (pendingUpdate != null) updateBanner.visibility = View.VISIBLE
        }
    }

    override fun onError(message: String) {
        main.post {
            status.text = message
            panel.visibility = View.VISIBLE
        }
    }

    private fun startDecoder(width: Int, height: Int, sps: ByteArray, pps: ByteArray) {
        val surface = video.holder.surface ?: return
        decoder?.release()
        decoder = VideoDecoder(surface).also {
            it.configure(width, height, sps, pps)
        }
        pendingConfig = null
    }

    override fun onDestroy() {
        main.removeCallbacks(addressTicker)
        beacon?.stop()
        server?.stop()
        decoder?.release()
        audio.stop()
        installer.stop()
        super.onDestroy()
    }

    companion object {
        private fun newPin(): String = Random.nextInt(0, 10000).toString().padStart(4, '0')
    }
}
