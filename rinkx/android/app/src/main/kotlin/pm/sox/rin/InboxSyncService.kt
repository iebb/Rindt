package pm.sox.rin

import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import androidx.core.app.NotificationCompat
import androidx.core.app.ServiceCompat
import java.util.concurrent.atomic.AtomicInteger

class InboxSyncService : Service() {
    override fun onCreate() {
        super.onCreate()
        createChannels(this)
        showForeground(false)
        running = true
    }

    private fun showForeground(callActive: Boolean) {
        var type = if (Build.VERSION.SDK_INT >= 34) ServiceInfo.FOREGROUND_SERVICE_TYPE_REMOTE_MESSAGING else 0
        if (callActive && Build.VERSION.SDK_INT >= 30) {
            type = type or ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE
        }
        ServiceCompat.startForeground(
            this,
            SYNC_NOTIFICATION_ID,
            NotificationCompat.Builder(this, SYNC_CHANNEL)
                .setSmallIcon(R.mipmap.ic_launcher)
                .setContentTitle(if (callActive) "Rindt" else "Rindt inbox sync")
                .setContentText(if (callActive) getString(R.string.call_in_progress) else "Listening for JegoTrip SMS")
                .setContentIntent(openAppIntent(this))
                .setOngoing(true)
                .setSilent(true)
                .build(),
            type,
        )
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        // A system restart must restore the account, not only its notification.
        RindtEngine.get(this)
        if (intent?.hasExtra(EXTRA_CALL_ACTIVE) == true) {
            showForeground(intent.getBooleanExtra(EXTRA_CALL_ACTIVE, false))
        }
        return START_STICKY
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onDestroy() {
        running = false
        super.onDestroy()
    }

    companion object {
        private const val SYNC_CHANNEL = "rinkx_inbox_sync"
        private const val MESSAGE_CHANNEL = "rinkx_incoming_sms"
        private const val SYNC_NOTIFICATION_ID = 12001
        private const val EXTRA_CALL_ACTIVE = "callActive"
        private val nextMessageId = AtomicInteger(12100)
        private var running = false

        @Volatile var appVisible = false

        fun ensureStarted(context: Context) {
            if (running) return
            val intent = Intent(context, InboxSyncService::class.java)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                context.startForegroundService(intent)
            } else {
                context.startService(intent)
            }
        }

        fun setCallActive(context: Context, active: Boolean) {
            context.startService(Intent(context, InboxSyncService::class.java).putExtra(EXTRA_CALL_ACTIVE, active))
        }

        fun notifyMessage(context: Context, sender: String, text: String) {
            if (appVisible) return
            createChannels(context)
            val notification = NotificationCompat.Builder(context, MESSAGE_CHANNEL)
                .setSmallIcon(R.mipmap.ic_launcher)
                .setContentTitle(sender)
                .setContentText(text)
                .setStyle(NotificationCompat.BigTextStyle().bigText(text))
                .setContentIntent(openAppIntent(context))
                .setAutoCancel(true)
                .build()
            context.getSystemService(NotificationManager::class.java)
                .notify(nextMessageId.incrementAndGet(), notification)
        }

        private fun createChannels(context: Context) {
            val manager = context.getSystemService(NotificationManager::class.java)
            manager.createNotificationChannel(
                NotificationChannel(
                    SYNC_CHANNEL,
                    "Inbox sync",
                    NotificationManager.IMPORTANCE_LOW,
                ),
            )
            manager.createNotificationChannel(
                NotificationChannel(
                    MESSAGE_CHANNEL,
                    "Incoming SMS",
                    NotificationManager.IMPORTANCE_HIGH,
                ),
            )
        }

        private fun openAppIntent(context: Context): PendingIntent = PendingIntent.getActivity(
            context,
            0,
            Intent(context, MainActivity::class.java).apply {
                flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
            },
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
    }
}
