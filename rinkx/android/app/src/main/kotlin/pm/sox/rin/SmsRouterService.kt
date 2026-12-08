package pm.sox.rin

import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.Bundle
import android.os.IBinder
import android.os.ResultReceiver
import android.util.Base64
import android.util.Log
import androidx.core.app.NotificationCompat
import androidx.core.app.ServiceCompat
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

abstract class SmsRouterService : Service() {
    protected abstract val slot: Int
    private lateinit var bridge: JustalkBridge
    private var config: Map<String, Any?> = emptyMap()
    private var generation = 0L
    private var state = "offline"
    private var detail = ""
    private var microphoneActive = false
    private var stopping = false

    override fun onCreate() {
        super.onCreate()
        getSystemService(NotificationManager::class.java).createNotificationChannel(
            NotificationChannel(CHANNEL, "Account connections", NotificationManager.IMPORTANCE_LOW),
        )
        showNotification()
        bridge = JustalkBridge(this, null, "account-$slot", ::onEvent)
    }

    private fun onEvent(method: String, value: Any?) {
        if (stopping) return
        @Suppress("UNCHECKED_CAST")
        val event = value as? Map<String, Any?> ?: return
        if (method == "accountStatus") {
            state = event["state"].toString()
            detail = event["detail"]?.toString().orEmpty()
            Log.i("RindtAccount", "slot=$slot state=$state")
            showNotification()
        } else if (method == "callState") {
            microphoneActive = event["state"] in setOf("dialing", "ringing", "connecting", "connected")
            showNotification()
        }
        sendBroadcast(Intent(this, AccountSessionReceiver::class.java).apply {
            putExtra(AccountWire.ACCOUNT, config["accountKey"].toString())
            putExtra(AccountWire.GENERATION, generation)
            putExtra(AccountWire.METHOD, method)
            putExtra(AccountWire.PAYLOAD, AccountWire.encode(event))
        })
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == AccountWire.COMMAND) {
            execute(intent)
            return START_STICKY
        }
        val prefs = getSharedPreferences("account-service-$slot", MODE_PRIVATE)
        val bytes = intent?.getByteArrayExtra(AccountWire.PAYLOAD)
            ?: prefs.getString("config", null)?.let { Base64.decode(it, Base64.NO_WRAP) }
        if (bytes == null) {
            stopSelf()
            return START_NOT_STICKY
        }
        val next = AccountWire.decode(bytes)
        generation = intent?.getLongExtra(AccountWire.GENERATION, 0)
            ?: prefs.getLong("generation", 0)
        prefs.edit().putString("config", Base64.encodeToString(bytes, Base64.NO_WRAP))
            .putLong("generation", generation).apply()
        if (next == config && state in setOf("connecting", "registering", "online") &&
            intent?.getBooleanExtra("force", false) != true) {
            onEvent("accountStatus", mapOf("state" to state, "detail" to detail))
            return START_STICKY
        }
        stopping = true
        if (config.isNotEmpty()) bridge.disposeSession()
        stopping = false
        config = next
        onEvent("accountStatus", mapOf("state" to "connecting"))
        bridge.onMethodCall(MethodCall("login", next), object : MethodChannel.Result {
            override fun success(result: Any?) = Unit
            override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) {
                onEvent("accountStatus", mapOf("state" to "failed", "detail" to (errorMessage ?: errorCode)))
            }
            override fun notImplemented() = Unit
        })
        return START_STICKY
    }

    @Suppress("DEPRECATION")
    private fun execute(intent: Intent) {
        val reply: ResultReceiver? = if (Build.VERSION.SDK_INT >= 33) intent.getParcelableExtra(AccountWire.REPLY, ResultReceiver::class.java)
            else intent.getParcelableExtra(AccountWire.REPLY)
        val result = object : MethodChannel.Result {
            override fun success(result: Any?) {
                reply?.send(0, Bundle().apply { putByteArray(AccountWire.PAYLOAD, AccountWire.encode(mapOf("value" to result))) })
            }
            override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) {
                reply?.send(1, Bundle().apply { putByteArray(AccountWire.PAYLOAD, AccountWire.encode(mapOf("code" to errorCode, "message" to errorMessage))) })
            }
            override fun notImplemented() = error("unsupported", "Unsupported account operation", null)
        }
        if (intent.getStringExtra(AccountWire.ACCOUNT) != config["accountKey"] ||
            intent.getLongExtra(AccountWire.GENERATION, 0) != generation) {
            result.error("account_changed", "The account connection changed", null)
            return
        }
        bridge.onMethodCall(MethodCall(
            intent.getStringExtra(AccountWire.METHOD).orEmpty(),
            AccountWire.decode(intent.getByteArrayExtra(AccountWire.PAYLOAD)),
        ), result)
    }

    override fun onDestroy() {
        stopping = true
        bridge.disposeSession()
        super.onDestroy()
    }

    override fun onBind(intent: Intent?): IBinder? = null

    private fun showNotification() {
        val text = when (state) {
            "online" -> getString(R.string.sync_connected)
            "connecting", "registering" -> getString(R.string.sync_connecting)
            else -> getString(R.string.sync_disconnected)
        }
        val notification = NotificationCompat.Builder(this, CHANNEL)
            .setSmallIcon(R.mipmap.ic_launcher)
            .setContentTitle("Rindt ${config["e164"] ?: ""}".trim())
            .setContentText(text)
            .setContentIntent(PendingIntent.getActivity(this, slot, Intent(this, MainActivity::class.java),
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE))
            .setOngoing(true).setSilent(true).build()
        var types = if (Build.VERSION.SDK_INT >= 34) ServiceInfo.FOREGROUND_SERVICE_TYPE_REMOTE_MESSAGING else 0
        if (microphoneActive && Build.VERSION.SDK_INT >= 30) types = types or ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE
        ServiceCompat.startForeground(this, 12300 + slot, notification, types)
    }

    companion object {
        private const val CHANNEL = "rinkx_multi_sms"
    }
}

class SmsRouter0Service : SmsRouterService() { override val slot = 0 }
class SmsRouter1Service : SmsRouterService() { override val slot = 1 }
class SmsRouter2Service : SmsRouterService() { override val slot = 2 }
class SmsRouter3Service : SmsRouterService() { override val slot = 3 }
class SmsRouter4Service : SmsRouterService() { override val slot = 4 }
