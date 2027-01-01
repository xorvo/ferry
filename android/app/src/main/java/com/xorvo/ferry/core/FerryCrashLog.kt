package com.xorvo.ferry.core

import android.app.ActivityManager
import android.app.ApplicationExitInfo
import android.content.Context
import android.os.Build
import com.xorvo.ferry.BuildConfig
import java.io.File
import java.io.PrintWriter
import java.io.StringWriter
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

/**
 * Lightweight on-device crash & OS exit-reason diagnostics.
 * - Captures uncaught JVM/Kotlin exceptions to filesDir/ferry-crashes.log.
 * - Reads Android 11+ ApplicationExitInfo (including OS-level crashes like
 *   ForegroundServiceStartNotAllowedException / ForegroundServiceDidNotStopInTimeException
 *   and ANRs from the past week) with zero external servers or telemetry.
 */
object FerryCrashLog {
    private const val FILE_NAME = "ferry-crashes.log"
    private const val MAX_LOG_BYTES = 64 * 1024

    fun install(context: Context) {
        val appCtx = context.applicationContext
        val previous = Thread.getDefaultUncaughtExceptionHandler()
        Thread.setDefaultUncaughtExceptionHandler { thread, throwable ->
            runCatching { recordException(appCtx, thread.name, throwable) }
            previous?.uncaughtException(thread, throwable)
        }
    }

    fun recordException(context: Context, threadName: String, throwable: Throwable) {
        val sw = StringWriter()
        throwable.printStackTrace(PrintWriter(sw))
        val ts = formatTimestamp(System.currentTimeMillis())
        val entry = buildString {
            appendLine("=== CRASH $ts · v${BuildConfig.VERSION_NAME} (${BuildConfig.VERSION_CODE}) · thread=$threadName ===")
            appendLine(sw.toString().trimEnd())
            appendLine()
        }
        val file = File(context.filesDir, FILE_NAME)
        val existing = if (file.exists()) file.readText() else ""
        val combined = (entry + existing).take(MAX_LOG_BYTES)
        file.writeText(combined)
    }

    fun crashCountLast7Days(context: Context): Int {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) return 0
        val cutoff = System.currentTimeMillis() - 7L * 24L * 3600L * 1000L
        return runCatching {
            val am = context.getSystemService(Context.ACTIVITY_SERVICE) as ActivityManager
            am.getHistoricalProcessExitReasons(context.packageName, 0, 25).count { info ->
                info.timestamp >= cutoff && isCrashLikeReason(info.reason)
            }
        }.getOrDefault(0)
    }

    fun collectReport(context: Context): String = buildString {
        appendLine("Ferry v${BuildConfig.VERSION_NAME} (code ${BuildConfig.VERSION_CODE})")
        appendLine("Device: ${Build.MANUFACTURER} ${Build.MODEL} · Android ${Build.VERSION.RELEASE} (API ${Build.VERSION.SDK_INT})")
        appendLine("Generated: ${formatTimestamp(System.currentTimeMillis())}")
        appendLine()

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            appendLine("--- Android Historical Process Exits (latest 15) ---")
            val exits = runCatching {
                val am = context.getSystemService(Context.ACTIVITY_SERVICE) as ActivityManager
                am.getHistoricalProcessExitReasons(context.packageName, 0, 15)
            }.getOrDefault(emptyList())

            if (exits.isEmpty()) {
                appendLine("(none recorded)")
            } else {
                for (info in exits) {
                    val ts = formatTimestamp(info.timestamp)
                    val reason = exitReasonName(info.reason)
                    val desc = info.description?.take(400) ?: "(no description)"
                    appendLine("[$ts] $reason (status=${info.status}): $desc")
                    if (isCrashLikeReason(info.reason)) {
                        val trace = runCatching {
                            info.traceInputStream?.bufferedReader()?.use { it.readText().take(2000) }
                        }.getOrNull()
                        if (!trace.isNullOrBlank()) {
                            appendLine(trace.trimEnd())
                        }
                    }
                }
            }
            appendLine()
        }

        appendLine("--- Captured Uncaught Exceptions ---")
        val file = File(context.filesDir, FILE_NAME)
        if (file.exists() && file.length() > 0L) {
            appendLine(file.readText().trimEnd())
        } else {
            appendLine("(none captured yet by v${BuildConfig.VERSION_NAME})")
        }
    }

    fun clear(context: Context) {
        runCatching { File(context.filesDir, FILE_NAME).delete() }
    }

    private fun isCrashLikeReason(reason: Int): Boolean = when (reason) {
        ApplicationExitInfo.REASON_CRASH,
        ApplicationExitInfo.REASON_CRASH_NATIVE,
        ApplicationExitInfo.REASON_ANR -> true
        else -> false
    }

    private fun exitReasonName(reason: Int): String = when (reason) {
        ApplicationExitInfo.REASON_CRASH -> "CRASH"
        ApplicationExitInfo.REASON_CRASH_NATIVE -> "CRASH_NATIVE"
        ApplicationExitInfo.REASON_ANR -> "ANR"
        ApplicationExitInfo.REASON_EXIT_SELF -> "EXIT_SELF"
        ApplicationExitInfo.REASON_SIGNALED -> "SIGNALED"
        ApplicationExitInfo.REASON_LOW_MEMORY -> "LOW_MEMORY"
        ApplicationExitInfo.REASON_INITIALIZATION_FAILURE -> "INIT_FAILURE"
        ApplicationExitInfo.REASON_PERMISSION_CHANGE -> "PERMISSION_CHANGE"
        ApplicationExitInfo.REASON_EXCESSIVE_RESOURCE_USAGE -> "EXCESSIVE_RESOURCE"
        ApplicationExitInfo.REASON_USER_REQUESTED -> "USER_REQUESTED"
        ApplicationExitInfo.REASON_USER_STOPPED -> "USER_STOPPED"
        ApplicationExitInfo.REASON_DEPENDENCY_DIED -> "DEPENDENCY_DIED"
        ApplicationExitInfo.REASON_OTHER -> "OTHER"
        else -> "REASON_$reason"
    }

    private fun formatTimestamp(ms: Long): String {
        val fmt = SimpleDateFormat("yyyy-MM-dd HH:mm:ss", Locale.US)
        return fmt.format(Date(ms))
    }
}
