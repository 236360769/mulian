package com.mulian.tv

import org.json.JSONObject
import java.net.HttpURLConnection
import java.net.URL

data class AppUpdate(
    val version: String,
    val notes: String,
    val downloadUrl: String,
)

object UpdateChecker {
    private const val RELEASES_URL = "https://api.github.com/repos/236360769/mulian/releases/latest"
    private const val MANIFEST_URL = "https://raw.githubusercontent.com/236360769/mulian/main/updates.json"

    fun check(currentVersion: String): AppUpdate? {
        val remote = fetchRelease() ?: fetchManifest() ?: return null
        if (!isNewer(remote.version, currentVersion)) return null
        if (remote.downloadUrl.isBlank()) return null
        return remote
    }

    fun isNewer(remote: String, local: String): Boolean {
        val left = parts(remote)
        val right = parts(local)
        val count = maxOf(left.size, right.size)
        for (index in 0 until count) {
            val a = left.getOrElse(index) { 0 }
            val b = right.getOrElse(index) { 0 }
            if (a != b) return a > b
        }
        return false
    }

    private fun fetchRelease(): AppUpdate? {
        val json = get(RELEASES_URL) ?: return null
        return try {
            val root = JSONObject(json)
            val version = root.optString("tag_name").removePrefix("v").removePrefix("V")
            val notes = root.optString("body").ifBlank { "发现新版本，建议下载更新。" }
            val assets = root.optJSONArray("assets") ?: return null
            var url = ""
            for (index in 0 until assets.length()) {
                val asset = assets.getJSONObject(index)
                val name = asset.optString("name")
                if (name.endsWith(".apk")) {
                    url = asset.optString("browser_download_url")
                    break
                }
            }
            if (version.isBlank() || url.isBlank()) null else AppUpdate(version, notes, url)
        } catch (_: Exception) {
            null
        }
    }

    private fun fetchManifest(): AppUpdate? {
        val json = get(MANIFEST_URL) ?: return null
        return try {
            val root = JSONObject(json)
            val version = root.optString("version")
            val notes = root.optString("notes").ifBlank { "发现新版本，建议下载更新。" }
            val url = root.optString("android")
            if (version.isBlank() || url.isBlank()) null else AppUpdate(version, notes, url)
        } catch (_: Exception) {
            null
        }
    }

    private fun get(url: String): String? {
        var connection: HttpURLConnection? = null
        return try {
            connection = (URL(url).openConnection() as HttpURLConnection).apply {
                connectTimeout = 8000
                readTimeout = 8000
                instanceFollowRedirects = true
                setRequestProperty("Accept", "application/json")
                setRequestProperty("User-Agent", "Mulian-TV")
            }
            if (connection.responseCode !in 200..299) return null
            connection.inputStream.bufferedReader().use { it.readText() }
        } catch (_: Exception) {
            null
        } finally {
            connection?.disconnect()
        }
    }

    private fun parts(version: String): List<Int> {
        return version.trim().removePrefix("v").removePrefix("V")
            .split('.', '-', '_')
            .mapNotNull { piece -> piece.takeWhile { it.isDigit() }.toIntOrNull() }
    }
}
