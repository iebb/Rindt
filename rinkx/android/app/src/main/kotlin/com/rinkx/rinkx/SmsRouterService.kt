package com.rinkx.rinkx

import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Intent
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import androidx.core.app.NotificationCompat
import com.justalk.cloud.avatar.ZpandTimer
import com.justalk.cloud.lemon.MtcCallDbJNI
import com.justalk.cloud.lemon.MtcCliCfgJNI
import com.justalk.cloud.lemon.MtcCliDbJNI
import com.justalk.cloud.lemon.MtcCliJNI
import com.justalk.cloud.lemon.MtcProfJNI
import com.justalk.cloud.lemon.MtcSmgwJNI
import com.justalk.cloud.lemon.MtcUeDbJNI
import com.justalk.cloud.lemon.MtcVerJNI
import java.io.File
import java.security.MessageDigest
import java.util.Locale
import java.util.concurrent.atomic.AtomicLong
import org.json.JSONObject

abstract class SmsRouterService : Service() {
    protected abstract val slot: Int
    private val main = Handler(Looper.getMainLooper())
    private val cookie = AtomicLong(0)
    private var initialized = false
    private var registered = false
    private var accountKey = ""
    private var e164 = ""
    private var password = ""
    private var sipPassword = ""
    private var rootDer = ""
    private var connectionState = "offline"
    private var connectionDetail = ""

    private val renew = object : Runnable {
        override fun run() {
            if (initialized) registerSms()
            main.postDelayed(this, RENEW_INTERVAL)
        }
    }

    private val reconnect = object : Runnable {
        override fun run() {
            cleanup()
            try {
                initializeAndLogin()
            } catch (error: Throwable) {
                scheduleReconnect(error.message ?: "Router login failed")
            }
        }
    }

    override fun onCreate() {
        super.onCreate()
        instance = this
        createChannel()
        startForeground(notificationId, notification("Starting SMS listener"))
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == ACTION_STOP) {
            main.post {
                cleanup()
                stopSelf()
            }
            return START_NOT_STICKY
        }
        val config = intent ?: savedConfigIntent()
        val nextKey = config.getStringExtra(EXTRA_ACCOUNT_KEY).orEmpty()
        val nextE164 = config.getStringExtra(EXTRA_E164).orEmpty()
        val nextPassword = config.getStringExtra(EXTRA_PASSWORD).orEmpty()
        val nextSipPassword = config.getStringExtra(EXTRA_SIP_PASSWORD).orEmpty()
        val nextRootDer = config.getStringExtra(EXTRA_ROOT_DER).orEmpty()
        if (nextKey.isEmpty()) {
            stopSelf()
            return START_NOT_STICKY
        }
        if (
            nextKey == accountKey &&
                nextE164 == e164 &&
                nextPassword == password &&
                nextSipPassword == sipPassword &&
                nextRootDer == rootDer &&
                initialized
        ) {
            emitStatus(connectionState, connectionDetail)
            if (connectionState != "online") {
                main.removeCallbacks(reconnect)
                main.post(reconnect)
            }
            return START_STICKY
        }

        saveConfig(config)
        accountKey = nextKey
        e164 = nextE164
        password = nextPassword
        sipPassword = nextSipPassword
        rootDer = nextRootDer
        startForeground(notificationId, notification("Connecting $e164"))
        emitStatus("connecting")
        main.post {
            cleanup()
            try {
                initializeAndLogin()
            } catch (error: Throwable) {
                val detail = error.message ?: "login failed"
                emitStatus("failed", detail)
                updateNotification("SMS offline: $detail")
            }
        }
        return START_STICKY
    }

    override fun onDestroy() {
        main.removeCallbacks(renew)
        main.removeCallbacks(reconnect)
        cleanup()
        emitStatus("offline")
        if (instance === this) instance = null
        super.onDestroy()
    }

    override fun onBind(intent: Intent?): IBinder? = null

    private fun initializeAndLogin() {
        require(e164.isNotEmpty() && password.isNotEmpty() && sipPassword.isNotEmpty()) {
            "Missing Router credentials"
        }
        System.loadLibrary("zmf")
        System.loadLibrary("mtc")
        val base = File(filesDir, "sms-router-$slot").apply { mkdirs() }
        val profiles = File(base, "profiles").apply { mkdirs() }
        val logs = File(base, "log").apply { mkdirs() }
        MtcCliCfgJNI.Mtc_CliCfgSetLogLevel(3)
        MtcCliCfgJNI.Mtc_CliCfgSetLogDir(logs.absolutePath)
        MtcCliCfgJNI.Mtc_CliCfgSetLogPrint(true)
        MtcCliCfgJNI.Mtc_CliCfgSetProvisionUnreadable(true)
        MtcCliCfgJNI.Mtc_CliCfgSetAppVer(packageManager
            .getPackageInfo(packageName, 0).longVersionCode.toString())
        MtcCliCfgJNI.Mtc_CliCfgSetContext(applicationContext)
        ZpandTimer.init(applicationContext, "$packageName.sms$slot")
        check(MtcCliJNI.Mtc_CliInit(profiles.absolutePath, 0) == 0) { "Mtc_CliInit failed" }
        check(MtcCliJNI.Mtc_CliSetJavaNotify(
            "com/rinkx/rinkx/SmsRouterService",
            "notified",
        ) == 0) { "Mtc_CliSetJavaNotify failed" }
        initialized = true

        val profile = MessageDigest.getInstance("MD5")
            .digest(e164.toByteArray())
            .joinToString("") { "%02x".format(it) }
            .take(11)
        File(profiles, profile).mkdirs()
        check(MtcCliJNI.Mtc_CliOpen(profile) == 0) { "Mtc_CliOpen failed" }
        MtcUeDbJNI.Mtc_UeDbSetUserName(e164)
        MtcUeDbJNI.Mtc_UeDbSetNetwork(SERVER)
        MtcUeDbJNI.Mtc_UeDbSetAppKey(APP_KEY)
        MtcUeDbJNI.Mtc_UeDbSetPassword(password)
        MtcUeDbJNI.Mtc_UeDbSetIdType(3)
        MtcCallDbJNI.Mtc_CallDbSetCMCCVersionEnable(false)
        MtcCliDbJNI.Mtc_CliDbApplyAll()
        MtcProfJNI.Mtc_ProfSaveProvision()
        MtcCliDbJNI.Mtc_CliDbSetHttpProxy("")
        MtcCliDbJNI.Mtc_CliDbSetForceLogin(true)
        MtcCliDbJNI.Mtc_CliDbSetTrustCert("test", rootDer)
        MtcCliDbJNI.Mtc_CliDbSetTlsOnly(true)
        MtcCliDbJNI.Mtc_CliDbSetStsEnable(false)
        MtcCliDbJNI.Mtc_CliDbSetStsLoginEnable(true)
        MtcCliDbJNI.Mtc_CliDbSetStsUploadType(1)
        MtcCallDbJNI.Mtc_CallDbSetTtoRecv(false)
        MtcCallDbJNI.Mtc_CallDbSetTtoSend(false)
        MtcCallDbJNI.Mtc_CallDbSetStsEnable(true)
        MtcCallDbJNI.Mtc_CallDbSetDirectConnectEnable(false)
        MtcCallDbJNI.Mtc_CallDbSetAudioCodecEnable("PCMA", true)
        check(MtcCliJNI.Mtc_CliStart() == 0) { "Mtc_CliStart failed" }
        MtcCliJNI.Mtc_CliSetDevInfo("DeviceInfo.TERMINAL_SW_VERSION", Build.VERSION.RELEASE)
        MtcCliJNI.Mtc_CliSetDevInfo("DeviceInfo.TERMINAL_MODEL", Build.MODEL)
        MtcCliJNI.Mtc_CliSetDevInfo("DeviceInfo.TERMINAL_VENDOR", Build.MANUFACTURER)
        MtcCliJNI.Mtc_CliSetDevInfo("DeviceInfo.CLIENT_VERSION", MtcVerJNI.Mtc_GetLemonVersion())
        MtcCliJNI.Mtc_CliSetDevInfo("DeviceInfo.LANG", Locale.getDefault().toString())
        check(MtcCliJNI.Mtc_CliLogin(1, null) == 0) { "Mtc_CliLogin failed" }
    }

    private fun handleNotify(name: String, info: String?) {
        when (name) {
            "MtcCliServerLoginOkNotification" -> main.post {
                main.removeCallbacks(reconnect)
                emitStatus("registering")
                registerSms()
            }
            "MtcCliServerLoginDidFailNotification" -> main.post {
                scheduleReconnect(info ?: "Router login failed")
            }
            "MtcCliInactiveNotification",
            "MtcCliProvisionDidFailNotification" -> main.post {
                scheduleReconnect(info ?: "Router disconnected")
            }
            "MtcSmgwUpdateStatusOkNotification" -> main.post {
                registered = true
                emitStatus("online")
                updateNotification("Listening for SMS on $e164")
                main.removeCallbacks(renew)
                main.postDelayed(renew, RENEW_INTERVAL)
            }
            "MtcSmgwUpdateStatusFailNotification" -> main.post {
                scheduleReconnect(info ?: "SMS registration failed")
            }
            "MtcSmgwMessageRecvNotification" -> emitSms(info)
        }
    }

    private fun registerSms() {
        val params = JSONObject(mapOf(
            "SipNumber" to e164,
            "SipPwd" to sipPassword,
            "SipFlag" to "4",
            "ChannelId" to "kcc",
            "DeleteIntCode" to "1",
            "AuthnamePrefix" to "CMIJEGOM",
        )).toString()
        MtcSmgwJNI.Mtc_SmgwUpdateStatus(cookie.incrementAndGet(), 4, params)
    }

    private fun scheduleReconnect(detail: String) {
        registered = false
        emitStatus("reconnecting", detail)
        updateNotification("SMS reconnecting on $e164")
        main.removeCallbacks(renew)
        main.removeCallbacks(reconnect)
        main.postDelayed(reconnect, RETRY_INTERVAL)
    }

    private fun emitSms(info: String?) {
        val payload = try {
            JSONObject(info ?: return)
        } catch (_: Throwable) {
            return
        }
        val text = payload.optString("MtcSmgwMessageKey")
        val sender = payload.optString("MtcSmgwMessageFromKey")
        if (text.isEmpty() || sender.isEmpty()) return
        val now = System.currentTimeMillis()
        val serverTime = payload.optLong("MtcSmgwMessageTimeKey", now)
        val sentTime = if (serverTime < 1_626_364_800_000L) now else serverTime
        SmsMessageReceiver.send(applicationContext, accountKey, e164, sender, text, sentTime)
    }

    private fun emitStatus(state: String, detail: String = "") {
        connectionState = state
        connectionDetail = detail
        SmsRouterStatusReceiver.send(applicationContext, accountKey, state, detail)
    }

    private fun cleanup() {
        main.removeCallbacks(renew)
        main.removeCallbacks(reconnect)
        if (!initialized) return
        try {
            if (registered) MtcSmgwJNI.Mtc_SmgwUpdateStatus(cookie.incrementAndGet(), 3, "{}")
            MtcCliJNI.Mtc_CliLogout()
            MtcCliJNI.Mtc_CliStop()
            MtcCliJNI.Mtc_CliClose()
            MtcCliJNI.Mtc_CliDestroy()
        } catch (_: Throwable) {
        }
        initialized = false
        registered = false
    }

    private fun notification(text: String) = NotificationCompat.Builder(this, CHANNEL)
        .setSmallIcon(R.mipmap.ic_launcher)
        .setContentTitle("Rinkx multi-number SMS")
        .setContentText(text)
        .setContentIntent(PendingIntent.getActivity(
            this,
            slot,
            Intent(this, MainActivity::class.java),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        ))
        .setOngoing(true)
        .setSilent(true)
        .build()

    private fun updateNotification(text: String) {
        getSystemService(NotificationManager::class.java).notify(notificationId, notification(text))
    }

    private fun createChannel() {
        getSystemService(NotificationManager::class.java).createNotificationChannel(
            NotificationChannel(CHANNEL, "Multi-number SMS", NotificationManager.IMPORTANCE_LOW),
        )
    }

    private fun saveConfig(intent: Intent) {
        getSharedPreferences("sms-router-$slot", MODE_PRIVATE).edit()
            .putString(EXTRA_ACCOUNT_KEY, intent.getStringExtra(EXTRA_ACCOUNT_KEY))
            .putString(EXTRA_E164, intent.getStringExtra(EXTRA_E164))
            .putString(EXTRA_PASSWORD, intent.getStringExtra(EXTRA_PASSWORD))
            .putString(EXTRA_SIP_PASSWORD, intent.getStringExtra(EXTRA_SIP_PASSWORD))
            .putString(EXTRA_ROOT_DER, intent.getStringExtra(EXTRA_ROOT_DER))
            .apply()
    }

    private fun savedConfigIntent(): Intent {
        val prefs = getSharedPreferences("sms-router-$slot", MODE_PRIVATE)
        return Intent().apply {
            putExtra(EXTRA_ACCOUNT_KEY, prefs.getString(EXTRA_ACCOUNT_KEY, ""))
            putExtra(EXTRA_E164, prefs.getString(EXTRA_E164, ""))
            putExtra(EXTRA_PASSWORD, prefs.getString(EXTRA_PASSWORD, ""))
            putExtra(EXTRA_SIP_PASSWORD, prefs.getString(EXTRA_SIP_PASSWORD, ""))
            putExtra(EXTRA_ROOT_DER, prefs.getString(EXTRA_ROOT_DER, ""))
        }
    }

    private val notificationId get() = 12300 + slot

    companion object {
        const val ACTION_CONFIGURE = "com.rinkx.rinkx.CONFIGURE_SMS_ROUTER"
        const val ACTION_STOP = "com.rinkx.rinkx.STOP_SMS_ROUTER"
        const val EXTRA_ACCOUNT_KEY = "accountKey"
        const val EXTRA_E164 = "e164"
        const val EXTRA_PASSWORD = "password"
        const val EXTRA_SIP_PASSWORD = "sipPassword"
        const val EXTRA_ROOT_DER = "rootDer"
        private const val CHANNEL = "rinkx_multi_sms"
        private const val RENEW_INTERVAL = 20 * 60 * 1000L
        private const val RETRY_INTERVAL = 30 * 1000L
        private const val APP_KEY = "50f3e61050214e8e05a44095"
        private const val SERVER =
            "Router:tls -h awstlsa.jegotrip.com.cn -p 10900 -ri 30682;" +
                "tls -h awstlsb.jegotrip.com.cn -p 10900 -ri 30692"
        @Volatile private var instance: SmsRouterService? = null

        @JvmStatic
        fun notified(name: String, cookie: Int, info: String?): Int {
            instance?.handleNotify(name, info)
            return 0
        }
    }
}

class SmsRouter0Service : SmsRouterService() {
    override val slot = 0
}
class SmsRouter1Service : SmsRouterService() {
    override val slot = 1
}
class SmsRouter2Service : SmsRouterService() { override val slot = 2 }
class SmsRouter3Service : SmsRouterService() { override val slot = 3 }
