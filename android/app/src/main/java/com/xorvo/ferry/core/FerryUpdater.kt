package com.xorvo.ferry.core

import android.content.Context
import android.content.Intent
import android.os.Build
import android.provider.Settings
import androidx.core.content.FileProvider
import com.xorvo.ferry.BuildConfig
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import okhttp3.OkHttpClient
import okhttp3.Request
import java.io.File
import java.io.FileOutputStream
import java.util.concurrent.TimeUnit

@Serializable
private data class GitHubRelease(
    @SerialName("tag_name") val tagName: String,
    val name: String? = null,
    val body: String? = null,
    val assets: List<GitHubAsset> = emptyList()
)

@Serializable
private data class GitHubAsset(
    val name: String,
    @SerialName("browser_download_url") val downloadUrl: String,
    val size: Long = 0L
)

data class AppUpdateInfo(
    val tagName: String,
    val versionName: String,
    val apkUrl: String,
    val apkSize: Long,
    val expectedSha256: String?,
    val releaseNotes: String?
)

/**
 * Built-in GitHub Releases APK updater for xorvo/ferry (also fully compatible with Obtainium).
 * Verifies SHA-256 against SHA256SUMS.txt when present in the release, then triggers Android's
 * native PackageInstaller for 1-tap in-place upgrades.
 */
object FerryUpdater {
    private val http = OkHttpClient.Builder()
        .connectTimeout(10, TimeUnit.SECONDS)
        .readTimeout(60, TimeUnit.SECONDS)
        .build()

    suspend fun checkForUpdate(): AppUpdateInfo? = withContext(Dispatchers.IO) {
        val req = Request.Builder()
            .url(FerryConstants.GITHUB_RELEASES_API)
            .header("Accept", "application/vnd.github+json")
            .header("User-Agent", "Ferry-Android/${BuildConfig.VERSION_NAME}")
            .build()
        val release: GitHubRelease = http.newCall(req).execute().use { resp ->
            if (!resp.isSuccessful) return@withContext null
            val text = resp.body?.string() ?: return@withContext null
            FerryJson.decodeFromString(text)
        }
        val apkAsset = release.assets.firstOrNull {
            it.name.endsWith(".apk", ignoreCase = true)
        } ?: return@withContext null

        val remoteVersion = parseVersionName(release.tagName)
        if (!isNewerVersion(remoteVersion, BuildConfig.VERSION_NAME)) {
            return@withContext null
        }

        // Optional SHA256SUMS.txt verification
        val shaAsset = release.assets.firstOrNull {
            it.name.equals("SHA256SUMS.txt", ignoreCase = true)
        }
        val expectedSha = shaAsset?.let { fetchExpectedSha(it.downloadUrl, apkAsset.name) }

        AppUpdateInfo(
            tagName = release.tagName,
            versionName = remoteVersion,
            apkUrl = apkAsset.downloadUrl,
            apkSize = apkAsset.size,
            expectedSha256 = expectedSha,
            releaseNotes = release.body
        )
    }

    suspend fun downloadAndInstall(
        context: Context,
        update: AppUpdateInfo,
        onProgress: (Float) -> Unit
    ): Result<Unit> = withContext(Dispatchers.IO) {
        runCatching {
            val updatesDir = File(context.cacheDir, "updates").apply { mkdirs() }
            updatesDir.listFiles()?.forEach { it.delete() }
            val apkFile = File(updatesDir, "ferry-${update.versionName}.apk")

            val req = Request.Builder()
                .url(update.apkUrl)
                .header("User-Agent", "Ferry-Android/${BuildConfig.VERSION_NAME}")
                .build()

            http.newCall(req).execute().use { resp ->
                if (!resp.isSuccessful) error("Download failed (HTTP ${resp.code})")
                val body = resp.body ?: error("Empty APK response")
                val total = body.contentLength().takeIf { it > 0 } ?: update.apkSize
                val buf = ByteArray(64 * 1024)
                var done = 0L
                FileOutputStream(apkFile).use { out ->
                    body.byteStream().use { inp ->
                        while (true) {
                            val n = inp.read(buf)
                            if (n <= 0) break
                            out.write(buf, 0, n)
                            done += n
                            if (total > 0) {
                                onProgress((done.toFloat() / total.toFloat()).coerceIn(0f, 1f))
                            }
                        }
                    }
                }
            }

            if (update.expectedSha256 != null) {
                val (actualSha, _) = apkFile.inputStream().use { FerryCrypto.sha256Stream(it) }
                if (!FerryCrypto.constantTimeEqualHex(actualSha, update.expectedSha256)) {
                    apkFile.delete()
                    error("APK SHA-256 verification failed")
                }
            }

            launchInstaller(context, apkFile)
        }
    }

    private fun launchInstaller(context: Context, apkFile: File) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
            !context.packageManager.canRequestPackageInstalls()
        ) {
            val permIntent = Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES).apply {
                data = android.net.Uri.parse("package:${context.packageName}")
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            context.startActivity(permIntent)
            return
        }
        val uri = FileProvider.getUriForFile(context, "${context.packageName}.fileprovider", apkFile)
        val intent = Intent(Intent.ACTION_VIEW).apply {
            setDataAndType(uri, "application/vnd.android.package-archive")
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        context.startActivity(intent)
    }

    private fun fetchExpectedSha(url: String, apkName: String): String? = runCatching {
        val req = Request.Builder().url(url).build()
        http.newCall(req).execute().use { resp ->
            if (!resp.isSuccessful) return null
            val text = resp.body?.string() ?: return null
            text.lineSequence()
                .map { it.trim() }
                .firstOrNull { it.endsWith(apkName) }
                ?.split(Regex("\\s+"))
                ?.firstOrNull()
                ?.takeIf { it.length == 64 }
        }
    }.getOrNull()

    fun parseVersionName(tag: String): String =
        tag.trim().removePrefix("android-v").removePrefix("v")

    fun isNewerVersion(remote: String, current: String): Boolean {
        val rParts = remote.split('.', '-', '+').mapNotNull { it.toIntOrNull() }
        val cParts = current.split('.', '-', '+').mapNotNull { it.toIntOrNull() }
        val maxLen = maxOf(rParts.size, cParts.size)
        for (i in 0 until maxLen) {
            val r = rParts.getOrElse(i) { 0 }
            val c = cParts.getOrElse(i) { 0 }
            if (r != c) return r > c
        }
        return false
    }
}
