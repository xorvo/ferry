package com.xorvo.ferry.core

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.net.Uri
import android.os.Build
import android.os.IBinder
import androidx.core.app.NotificationCompat
import androidx.core.content.FileProvider
import com.xorvo.ferry.FerryApp
import com.xorvo.ferry.MainActivity
import com.xorvo.ferry.R
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.launch
import java.io.File

/**
 * Foreground Service that keeps the Ferry HTTPS receiver + mDNS advertisement alive
 * reliably in the background and shows live receiving progress in the Android status bar.
 */
class FerryReceiverService : Service() {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private var progressJob: Job? = null

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        ensureChannels(this)
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val app = application as FerryApp
        if (intent == null || intent.action == ACTION_STOP) {
            stopReceiverGracefully(app)
            return START_NOT_STICKY
        }

        val initialNote = buildStatusNotification(app.store.deviceName, app.server.port.value, null)
        val startedFg = runCatching {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                startForeground(
                    STATUS_NOTIFICATION_ID,
                    initialNote,
                    ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC
                )
            } else {
                startForeground(STATUS_NOTIFICATION_ID, initialNote)
            }
            true
        }.getOrDefault(false)

        // Always keep the local receiver running while the app process is alive,
        // even if Android denied foreground promotion (e.g. background start restriction).
        app.server.start()
        app.discovery.registerAdvertisement(app.server.port.value, app.server.isInvitingNow())

        if (!startedFg) {
            stopSelf()
            return START_NOT_STICKY
        }

        if (progressJob?.isActive != true) {
            progressJob = scope.launch {
                app.server.incomingTransfer.collectLatest { progress ->
                    runCatching {
                        val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
                        nm.notify(
                            STATUS_NOTIFICATION_ID,
                            buildStatusNotification(app.store.deviceName, app.server.port.value, progress)
                        )
                    }
                }
            }
        }
        return START_NOT_STICKY
    }

    // Android 15 (targetSdk 35) enforces a 6-hour limit on dataSync foreground services.
    // Stopping cleanly inside onTimeout prevents ForegroundServiceDidNotStopInTimeException crashes.
    override fun onTimeout(startId: Int, fgsType: Int) {
        val app = application as? FerryApp
        if (app != null) {
            stopReceiverGracefully(app)
        } else {
            runCatching { stopForeground(STOP_FOREGROUND_REMOVE) }
            stopSelf()
        }
    }

    private fun stopReceiverGracefully(app: FerryApp) {
        progressJob?.cancel()
        progressJob = null
        app.server.stop()
        app.discovery.unregisterAdvertisement()
        runCatching { stopForeground(STOP_FOREGROUND_REMOVE) }
        stopSelf()
    }

    override fun onDestroy() {
        scope.cancel()
        super.onDestroy()
    }

    private fun buildStatusNotification(
        deviceName: String,
        port: Int,
        progress: IncomingProgress?
    ): Notification {
        val openIntent = PendingIntent.getActivity(
            this,
            0,
            Intent(this, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
        )
        val stopIntent = PendingIntent.getService(
            this,
            1,
            Intent(this, FerryReceiverService::class.java).setAction(ACTION_STOP),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
        )

        val builder = NotificationCompat.Builder(this, CHANNEL_STATUS)
            .setSmallIcon(R.drawable.ic_stat_ferry)
            .setColor(FERRY_ACCENT_COLOR)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setContentIntent(openIntent)
            .addAction(0, "Pause", stopIntent)

        if (progress != null) {
            val pct = (progress.fraction * 100f).toInt()
            val speedSuffix = progress.speedText?.let { " · $it" }.orEmpty()
            builder
                .setSmallIcon(R.drawable.ic_stat_ferry)
                .setContentTitle("Receiving from ${progress.senderName} ($pct%$speedSuffix)")
                .setContentText(progress.currentFile)
                .setProgress(100, pct, false)
        } else {
            builder
                .setContentTitle("Ferry Ready · $deviceName")
                .setContentText("Listening on LAN & Tailscale (port $port)")
                .setProgress(0, 0, false)
        }
        return builder.build()
    }

    companion object {
        const val ACTION_START = "com.xorvo.ferry.START_RECEIVER"
        const val ACTION_STOP = "com.xorvo.ferry.STOP_RECEIVER"
        const val CHANNEL_STATUS = "ferry_status"
        const val CHANNEL_ARRIVALS = "ferry_arrivals"
        private const val STATUS_NOTIFICATION_ID = 7337
        private const val FERRY_ACCENT_COLOR = 0xFFC1FC4C.toInt()

        fun start(context: Context) {
            val i = Intent(context, FerryReceiverService::class.java).setAction(ACTION_START)
            val started = runCatching {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    context.startForegroundService(i)
                } else {
                    context.startService(i)
                }
                true
            }.getOrDefault(false)
            if (!started) {
                // Fallback: start the server in-process without crashing if Android denied FGS start.
                val app = context.applicationContext as? FerryApp
                app?.server?.start()
                app?.refreshAdvertisement()
            }
        }

        fun stop(context: Context) {
            runCatching {
                val i = Intent(context, FerryReceiverService::class.java).setAction(ACTION_STOP)
                context.startService(i)
            }
        }

        fun ensureChannels(context: Context) {
            if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
            val nm = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            nm.createNotificationChannel(
                NotificationChannel(CHANNEL_STATUS, "Ferry Receiver Status", NotificationManager.IMPORTANCE_LOW).apply {
                    description = "Shows when Ferry is ready to receive and displays live transfer progress"
                    setShowBadge(false)
                }
            )
            nm.createNotificationChannel(
                NotificationChannel(CHANNEL_ARRIVALS, "Received Transfers", NotificationManager.IMPORTANCE_HIGH).apply {
                    description = "Alerts when files, text, or transfer requests arrive"
                }
            )
        }

        fun postArrivalNotification(context: Context, rec: ReceivedRecord) {
            ensureChannels(context)
            val tapIntent = buildOpenIntent(context, rec) ?: Intent(context, MainActivity::class.java)
                .putExtra("open_tab", 1)
                .addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_NEW_TASK)

            val pi = PendingIntent.getActivity(
                context,
                rec.id.hashCode(),
                tapIntent,
                PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
            )

            val title = when (rec.kind) {
                "text" -> "Ferry · Text copied"
                "folder" -> "Ferry · Folder received"
                else -> "Ferry · Received"
            }
            val body = "${rec.title} from ${rec.senderName}"

            val note = NotificationCompat.Builder(context, CHANNEL_ARRIVALS)
                .setSmallIcon(R.drawable.ic_stat_ferry)
                .setColor(FERRY_ACCENT_COLOR)
                .setContentTitle(title)
                .setContentText(body)
                .setAutoCancel(true)
                .setContentIntent(pi)
                .build()

            runCatching {
                val nm = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
                nm.notify(rec.id.hashCode(), note)
            }
        }

        fun postPendingOfferNotification(context: Context, offer: PendingIncomingOffer) {
            ensureChannels(context)
            val intent = Intent(context, MainActivity::class.java)
                .addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_NEW_TASK)
            val pi = PendingIntent.getActivity(
                context,
                offer.id.hashCode(),
                intent,
                PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
            )
            val note = NotificationCompat.Builder(context, CHANNEL_ARRIVALS)
                .setSmallIcon(R.drawable.ic_stat_ferry)
                .setColor(FERRY_ACCENT_COLOR)
                .setContentTitle("Ferry · From ${offer.senderName}")
                .setContentText("${offer.summary} — tap to accept")
                .setAutoCancel(true)
                .setContentIntent(pi)
                .build()
            runCatching {
                val nm = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
                nm.notify(offer.id.hashCode(), note)
            }
        }

        fun postPendingJoinNotification(context: Context, req: PendingJoinRequestUi, fleetName: String) {
            ensureChannels(context)
            val intent = Intent(context, MainActivity::class.java)
                .addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_NEW_TASK)
            val pi = PendingIntent.getActivity(
                context,
                req.requestId.hashCode(),
                intent,
                PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
            )
            val note = NotificationCompat.Builder(context, CHANNEL_ARRIVALS)
                .setSmallIcon(R.drawable.ic_stat_ferry)
                .setColor(FERRY_ACCENT_COLOR)
                .setContentTitle("Ferry Fleet · ${req.name}")
                .setContentText("Wants to join \"$fleetName\" (code ${req.safetyCode}) — tap to approve")
                .setAutoCancel(true)
                .setContentIntent(pi)
                .build()
            runCatching {
                val nm = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
                nm.notify(req.requestId.hashCode(), note)
            }
        }

        fun buildOpenIntent(context: Context, rec: ReceivedRecord): Intent? {
            if (rec.kind == "text") return null
            val uri: Uri = when {
                rec.contentUri != null -> Uri.parse(rec.contentUri)
                rec.localPath != null -> {
                    val f = File(rec.localPath)
                    if (!f.exists() || f.isDirectory) return null
                    FileProvider.getUriForFile(context, "${context.packageName}.fileprovider", f)
                }
                else -> return null
            }
            return Intent(Intent.ACTION_VIEW).apply {
                setDataAndType(uri, rec.mimeType ?: "*/*")
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_ACTIVITY_NEW_TASK)
            }
        }
    }
}
