package com.rinkx.rinkx

import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.os.IBinder
import androidx.core.app.NotificationCompat
import java.util.concurrent.atomic.AtomicInteger

class InboxSyncService : Service() {
    override fun onCreate() {
        super.onCreate()
        createChannels(this)
        startForeground(
            SYNC_NOTIFICATION_ID,
            NotificationCompat.Builder(this, SYNC_CHANNEL)
                .setSmallIcon(R.mipmap.ic_launcher)
                .setContentTitle("Rinkx inbox sync")
                .setContentText("Listening for JegoTrip SMS")
                .setContentIntent(openAppIntent(this))
                .setOngoing(true)
                .setSilent(true)
                .build(),
        )
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int = START_NOT_STICKY

    override fun onBind(intent: Intent?): IBinder? = null

    companion object {
        private const val SYNC_CHANNEL = "rinkx_inbox_sync"
        private const val MESSAGE_CHANNEL = "rinkx_incoming_sms"
        private const val SYNC_NOTIFICATION_ID = 12001
        private val nextMessageId = AtomicInteger(12100)

        @Volatile var appVisible = false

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
