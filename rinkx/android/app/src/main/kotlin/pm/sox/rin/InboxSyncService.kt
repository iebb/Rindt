package pm.sox.rin

import android.app.Notification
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
    private var callActive = false
    private var connectionState = "connecting"

    override fun onCreate() {
        super.onCreate()
        createChannels(this)
        showForeground()
        instance = this
        // Task removal can recreate the service before another start command.
        // Restore the session here, together with the foreground notification.
        RindtEngine.get(this)
    }

    private fun notification(): Notification {
        val text = if (callActive) R.string.call_in_progress else when (connectionState) {
            "online" -> R.string.sync_connected
            "connecting", "registering" -> R.string.sync_connecting
            "loginExpired" -> R.string.sync_login_expired
            else -> R.string.sync_disconnected
        }
        return NotificationCompat.Builder(this, SYNC_CHANNEL)
            .setSmallIcon(R.mipmap.ic_launcher)
            .setContentTitle("Rindt")
            .setContentText(getString(text))
            .setContentIntent(openAppIntent(this))
            .setOngoing(true)
            .setSilent(true)
            .build()
    }

    private fun showForeground() {
        var type = if (Build.VERSION.SDK_INT >= 34) ServiceInfo.FOREGROUND_SERVICE_TYPE_REMOTE_MESSAGING else 0
        if (callActive && Build.VERSION.SDK_INT >= 30) {
            type = type or ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE
        }
        ServiceCompat.startForeground(
            this,
            SYNC_NOTIFICATION_ID,
            notification(),
            type,
        )
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.hasExtra(EXTRA_CALL_ACTIVE) == true) {
            callActive = intent.getBooleanExtra(EXTRA_CALL_ACTIVE, false)
            showForeground()
        }
        return START_STICKY
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onDestroy() {
        instance = null
        super.onDestroy()
    }

    companion object {
        private const val SYNC_CHANNEL = "rinkx_inbox_sync"
        private const val MESSAGE_CHANNEL = "rinkx_incoming_sms"
        private const val SYNC_NOTIFICATION_ID = 12001
        private const val EXTRA_CALL_ACTIVE = "callActive"
        private val nextMessageId = AtomicInteger(12100)
        private var instance: InboxSyncService? = null

        @Volatile var appVisible = false

        fun ensureStarted(context: Context) {
            if (instance != null) return
            val intent = Intent(context, InboxSyncService::class.java)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                context.startForegroundService(intent)
            } else {
                context.startService(intent)
            }
        }

        fun updateConnectionState(state: String) {
            val service = instance ?: return
            service.connectionState = state
            service.getSystemService(NotificationManager::class.java)
                .notify(SYNC_NOTIFICATION_ID, service.notification())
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
