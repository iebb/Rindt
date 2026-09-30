package pm.sox.rin

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.media.AudioAttributes
import android.media.AudioManager
import android.media.Ringtone
import android.media.RingtoneManager
import android.os.Build
import androidx.core.app.NotificationCompat

class IncomingCallNotifier(private val context: Context) {
    private val manager = context.getSystemService(NotificationManager::class.java)
    private val audioManager = context.getSystemService(AudioManager::class.java)
    private var ringtone: Ringtone? = null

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
            .setSilent(true)
            .setContentIntent(openIntent)
            .addAction(0, context.getString(R.string.decline_call), declineIntent)
            .addAction(0, context.getString(R.string.answer_call), answerIntent)
        manager.notify(NOTIFICATION_ID, builder.build())
        startRinging()
    }

    fun startRinging() {
        stopRinging()
        if (audioManager.ringerMode != AudioManager.RINGER_MODE_NORMAL ||
            manager.currentInterruptionFilter != NotificationManager.INTERRUPTION_FILTER_ALL
        ) return
        ringtone = RingtoneManager.getRingtone(
            context, RingtoneManager.getDefaultUri(RingtoneManager.TYPE_RINGTONE),
        )?.apply {
            audioAttributes = AudioAttributes.Builder()
                .setUsage(AudioAttributes.USAGE_NOTIFICATION_RINGTONE)
                .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
                .build()
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) isLooping = true
            play()
        }
    }

    fun stopRinging() {
        ringtone?.stop()
        ringtone = null
    }

    fun dismiss() {
        stopRinging()
        manager.cancel(NOTIFICATION_ID)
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
