package pm.sox.rin

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.media.AudioAttributes
import android.media.RingtoneManager
import android.util.Log
import androidx.core.app.NotificationCompat

class IncomingCallNotifier(private val context: Context) {
    private val manager = context.getSystemService(NotificationManager::class.java)
    private var ringingNotification: Notification? = null

    fun show(callId: Int, number: String) {
        if (!manager.areNotificationsEnabled()) return
        val channel = NotificationChannel(
            CHANNEL, context.getString(R.string.incoming_calls), NotificationManager.IMPORTANCE_HIGH,
        ).apply {
            setSound(
                RingtoneManager.getDefaultUri(RingtoneManager.TYPE_RINGTONE),
                AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_NOTIFICATION_RINGTONE).build(),
            )
            enableVibration(true)
            lockscreenVisibility = Notification.VISIBILITY_PRIVATE
        }
        manager.createNotificationChannel(channel)
        val openIntent = activityIntent(callId, false)
        val answerIntent = activityIntent(callId, true)
        val declineIntent = PendingIntent.getBroadcast(
            context, callId,
            Intent(context, IncomingCallActionReceiver::class.java).putExtra(EXTRA_CALL_ID, callId),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        val builder = NotificationCompat.Builder(context, CHANNEL)
            .setSmallIcon(R.mipmap.ic_launcher)
            .setContentTitle(number.ifEmpty { context.getString(R.string.incoming_call) })
            .setContentText(context.getString(R.string.incoming_call))
            .setCategory(NotificationCompat.CATEGORY_CALL)
            .setPriority(NotificationCompat.PRIORITY_MAX)
            .setVisibility(NotificationCompat.VISIBILITY_PRIVATE)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setContentIntent(openIntent)
            .addAction(0, context.getString(R.string.decline_call), declineIntent)
            .addAction(0, context.getString(R.string.answer_call), answerIntent)
        ringingNotification = builder.build().apply { flags = flags or Notification.FLAG_INSISTENT }
        startRinging()
    }

    fun startRinging() {
        ringingNotification?.let {
            try {
                manager.notify(NOTIFICATION_ID, it)
            } catch (error: RuntimeException) {
                // A rejected notification must not terminate the call connection.
                Log.w("RindtNotification", "Could not post incoming call notification", error)
            }
        }
    }

    fun stopRinging() {
        manager.cancel(NOTIFICATION_ID)
    }

    fun dismiss() {
        stopRinging()
        ringingNotification = null
    }

    private fun activityIntent(callId: Int, answer: Boolean): PendingIntent = PendingIntent.getActivity(
        context, if (answer) 1 else 0,
        Intent(context, MainActivity::class.java).apply {
            action = if (answer) ACTION_ANSWER else ACTION_SHOW
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
            putExtra(EXTRA_CALL_ID, callId)
        },
        PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
    )

    companion object {
        const val ACTION_SHOW = "pm.sox.rin.SHOW_INCOMING_CALL"
        const val ACTION_ANSWER = "pm.sox.rin.ANSWER_INCOMING_CALL"
        const val EXTRA_CALL_ID = "incomingCallId"
        private const val CHANNEL = "rinkx_incoming_calls"
        private const val NOTIFICATION_ID = 12002
    }
}

class IncomingCallActionReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        JustalkBridge.declineIncoming(intent.getIntExtra(IncomingCallNotifier.EXTRA_CALL_ID, -1))
    }
}
