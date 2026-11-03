package pm.sox.rin

import android.Manifest
import android.app.Activity
import android.app.AlarmManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.media.AudioDeviceInfo
import android.media.AudioManager
import android.media.ToneGenerator
import android.os.Build
import android.os.Handler
import android.os.HandlerThread
import android.os.Looper
import android.os.SystemClock
import android.provider.Settings
import android.telephony.TelephonyManager
import android.util.Log
import com.justalk.cloud.avatar.ZpandTimer
import com.justalk.cloud.lemon.MtcCall
import com.justalk.cloud.lemon.MtcCallConstants
import com.justalk.cloud.lemon.MtcCallDbJNI
import com.justalk.cloud.lemon.MtcCallExt
import com.justalk.cloud.lemon.MtcCliCfgJNI
import com.justalk.cloud.lemon.MtcCliDbJNI
import com.justalk.cloud.lemon.MtcCliJNI
import com.justalk.cloud.lemon.MtcConstants
import com.justalk.cloud.lemon.MtcMediaConstants
import com.justalk.cloud.lemon.MtcProfJNI
import com.justalk.cloud.lemon.MtcSmgwJNI
import com.justalk.cloud.lemon.MtcUeDbJNI
import com.justalk.cloud.lemon.MtcUser
import com.justalk.cloud.lemon.MtcVerJNI
import com.justalk.cloud.zmf.ZmfAudio
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.security.MessageDigest
import java.util.Locale
import java.util.UUID
import java.util.concurrent.atomic.AtomicLong
import org.json.JSONObject

class JustalkBridge(
    context: Context,
    messenger: BinaryMessenger?,
    private val profileDirectory: String = "voice",
    private val eventSink: ((String, Any?) -> Unit)? = null,
) : MethodChannel.MethodCallHandler {
    private var activity: Activity? = null
    private val appContext = context.applicationContext
    private val channel = messenger?.let { MethodChannel(it, "rinkx/voice") }
    private val sessions = if (messenger != null) AccountSessions(appContext, ::sendEvent) else null
    private val main = Handler(Looper.getMainLooper())
    private val lock = Any()
    private val cookie = AtomicLong(0)
    private var initialized = false
    private var registered = false
    private var routerReady = false
    private var callbacksEnabled = false
    private var sessionGeneration = 0
    private var registrationCookie = 0L
    private var pending: MethodChannel.Result? = null
    private var pendingDial: Pair<MethodCall, MethodChannel.Result>? = null
    private var pendingAnswer: Pair<Int, MethodChannel.Result>? = null
    private var registration: Map<String, String> = emptyMap()
    private var registerGateway = true
    private var activeAccountKey = ""
    private var activeCallId: Int? = null
    private var serverCallId = ""
    private var peerNumber = ""
    private val incomingCalls = if (eventSink == null) IncomingCallNotifier(appContext) else null
    private var callState = "idle"
    private var recordingPath: String? = null
    private var audioStarted = false
    private var previousAudioMode = AudioManager.MODE_NORMAL
    private var muted = false
    private var speaker = false
    private val keypadAudio by lazy {
        Handler(HandlerThread("RindtDialTone").apply { start() }.looper)
    }
    private var keypadTone: ToneGenerator? = null
    private val releaseKeypadTone = Runnable {
        keypadTone?.release()
        keypadTone = null
    }
    private val loginTimeout = Runnable {
        finishError("timeout", "Router registration timed out")
    }
    private val registrationTimeout = Runnable {
        registrationFailed("sip_timeout", "Incoming call and SMS registration timed out")
    }
    private var renewalOperation: PendingIntent? = null
    private val renewalReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            if (routerReady && registerGateway) registerIncoming()
        }
    }

    init {
        instance = this
        channel?.setMethodCallHandler(this)
    }

    fun attachActivity(activity: Activity) {
        this.activity = activity
    }

    fun detachActivity(activity: Activity) {
        if (this.activity !== activity) return
        this.activity = null
        pendingDial?.second?.error("activity_closed", "Microphone permission request cancelled", null)
        pendingDial = null
        pendingAnswer?.second?.error("activity_closed", "Microphone permission request cancelled", null)
        pendingAnswer = null
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        if (sessions != null && call.method in setOf(
                "hangup", "startRecording", "stopRecording", "setMuted", "setSpeaker", "sendDtmf",
            )) {
            sessions.command(call, result)
            return
        }
        when (call.method) {
            "appVersion" -> result.success(appVersion())
            "startBackgroundSession" -> {
                try {
                    InboxSyncService.ensureStarted(appContext)
                    InboxSyncService.updateConnectionState("connecting")
                    result.success(null)
                } catch (error: RuntimeException) {
                    result.error("background_start", error.message, null)
                }
            }
            "backgroundStatus" -> {
                InboxSyncService.updateConnectionState(call.argument<String>("state").orEmpty())
                result.success(null)
            }
            "login" -> if (sessions != null) sessions.login(call, result) else startLogin(call, result)
            "logout" -> main.post { if (sessions != null) sessions.logout(result) else logout(result) }
            "syncSmsAccounts" -> sessions?.sync(call, result)
            "dial" -> startDial(call, result)
            "answer" -> startAnswer(result)
            "hangup" -> main.post { hangup(result) }
            "startRecording" -> main.post { startRecording(result) }
            "stopRecording" -> main.post { stopRecording(result) }
            "setMuted" -> main.post { setMuted(call, result) }
            "setSpeaker" -> main.post { setSpeaker(call, result) }
            "sendDtmf" -> main.post { sendDtmf(call, result) }
            "playDialTone" -> keypadAudio.post { playDialTone(call, result) }
            "deviceInfo" -> result.success(deviceInfo())
            "queryMissedCalls" -> { queryMissedCalls(); result.success(null) }
            else -> result.notImplemented()
        }
    }

    private fun sendEvent(method: String, value: Any?) {
        if (channel != null) channel.invokeMethod(method, value) else eventSink?.invoke(method, value)
    }

    fun receiveAccountEvent(account: String, generation: Long, method: String, value: Map<String, Any?>) {
        sessions?.receive(account, generation, method, value)
    }

    fun disposeSession() = logout(NoopResult)

    @Suppress("DEPRECATION")
    private fun appVersion(): Map<String, String> {
        val info = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            appContext.packageManager.getPackageInfo(
                appContext.packageName,
                PackageManager.PackageInfoFlags.of(0L),
            )
        } else {
            appContext.packageManager.getPackageInfo(appContext.packageName, 0)
        }
        val build = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            info.longVersionCode
        } else {
            info.versionCode.toLong()
        }
        return mapOf("version" to info.versionName.orEmpty(), "build" to build.toString())
    }

    private fun startLogin(call: MethodCall, result: MethodChannel.Result) {
        val e164: String
        val sipPassword: String
        val password: String
        val rootDer: String
        val accountKey: String
        val gateway: Boolean
        try {
            e164 = requireArgument(call, "e164")
            gateway = call.argument<Boolean>("registerGateway") != false
            sipPassword = if (gateway) requireArgument(call, "sipPwd") else ""
            password = requireArgument(call, "password")
            rootDer = requireArgument(call, "rootDer")
            accountKey = requireArgument(call, "accountKey")
        } catch (error: IllegalArgumentException) {
            result.error("invalid_argument", error.message, null)
            return
        }
        if (activeCallId != null) {
            result.error("call_in_progress", "Cannot reconnect during a call", null)
            return
        }
        synchronized(lock) {
            if (pending != null) {
                result.error("login_in_progress", "Router login is already running", null)
                return
            }
            pending = result
        }
        if (initialized) cleanupNative()
        registerGateway = gateway
        activeAccountKey = accountKey
        registration = mapOf(
            "SipNumber" to e164,
            "SipPwd" to sipPassword,
            "SipFlag" to "4",
            "ChannelId" to "kcc",
            "DeleteIntCode" to "1",
            "AuthnamePrefix" to "CMIJEGOM",
        )
        main.post {
            try {
                if (registerGateway) {
                    InboxSyncService.ensureStarted(appContext)
                }
                initialize()
                val installation = call.argument<String>("deviceId").orEmpty().ifEmpty {
                    Settings.Secure.getString(appContext.contentResolver, Settings.Secure.ANDROID_ID)
                }
                val deviceId = UUID.nameUUIDFromBytes("$installation:$e164".toByteArray(Charsets.UTF_8)).toString()
                configureAndLogin(e164, password, rootDer, deviceId)
                main.postDelayed(loginTimeout, 30_000)
            } catch (error: Throwable) {
                finishError("native_init", error.message ?: error.javaClass.simpleName)
            }
        }
    }

    private fun deviceInfo(): Map<String, String> {
        val telephony = appContext.getSystemService(TelephonyManager::class.java)
        val permitted = appContext.checkSelfPermission(Manifest.permission.READ_PHONE_STATE) ==
            PackageManager.PERMISSION_GRANTED
        return mapOf(
            "model" to Build.MODEL,
            "brand" to Build.MANUFACTURER,
            "osVersion" to "android${Build.VERSION.RELEASE}",
            "deviceName" to Build.MODEL,
            "msisdn" to if (permitted) runCatching { telephony.line1Number }.getOrNull().orEmpty() else "",
            "version" to if (permitted) runCatching { telephony.deviceSoftwareVersion }.getOrNull().orEmpty() else "",
            "imsi" to if (permitted) runCatching { telephony.subscriberId }.getOrNull().orEmpty() else "",
        )
    }

    private fun initialize() {
        if (initialized) return
        System.loadLibrary("zmf")
        System.loadLibrary("mtc")
        val base = File(appContext.filesDir, profileDirectory).apply { mkdirs() }
        val profiles = File(base, "profiles").apply { mkdirs() }
        val logs = File(base, "log").apply { mkdirs() }
        MtcCliCfgJNI.Mtc_CliCfgSetLogLevel(3)
        MtcCliCfgJNI.Mtc_CliCfgSetLogDir(logs.absolutePath)
        MtcCliCfgJNI.Mtc_CliCfgSetLogPrint(true)
        MtcCliCfgJNI.Mtc_CliCfgSetProvisionUnreadable(true)
        MtcCliCfgJNI.Mtc_CliCfgSetAppVer(appContext.packageManager
            .getPackageInfo(appContext.packageName, 0).longVersionCode.toString())
        MtcCliCfgJNI.Mtc_CliCfgSetContext(appContext)
        ZpandTimer.init(appContext, "${appContext.packageName}.$profileDirectory")
        check(MtcCliJNI.Mtc_CliInit(profiles.absolutePath, 0) == 0) {
            "Mtc_CliInit failed"
        }
        check(MtcCliJNI.Mtc_CliSetJavaNotify(
            "pm/sox/rin/JustalkBridge",
            "notified",
        ) == 0) { "Mtc_CliSetJavaNotify failed" }
        check(ZmfAudio.initialize(appContext) == 0) { "ZmfAudio initialize failed" }
        initialized = true
        callbacksEnabled = true
    }

    private fun configureAndLogin(e164: String, password: String, rootDer: String, deviceId: String) {
        val profile = MessageDigest.getInstance("MD5")
            .digest(e164.toByteArray())
            .joinToString("") { "%02x".format(it) }
            .take(11)
        File(File(appContext.filesDir, "$profileDirectory/profiles"), profile).mkdirs()
        check(MtcCliJNI.Mtc_CliOpen(profile) == 0) { "Mtc_CliOpen failed" }
        check(MtcCliJNI.Mtc_CliApplyDevId(deviceId) == 0) { "Mtc_CliApplyDevId failed" }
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
        MtcCallDbJNI.Mtc_CallDbSetMaxPtime(0)
        MtcCallDbJNI.Mtc_CallDbSetPtime(0)
        val codecCount = MtcCallDbJNI.Mtc_CallDbGetSuptAudioCodecCount()
        for (index in 0 until codecCount) {
            val codec = MtcCallDbJNI.Mtc_CallDbGetSuptAudioCodec(index)
            MtcCallDbJNI.Mtc_CallDbSetAudioCodecEnable(codec, codec == "PCMA")
        }
        MtcCallDbJNI.Mtc_CallDbSetAudioRtxEnable(false)
        MtcCallDbJNI.Mtc_CallDbSetTmmbrEnable(false)
        MtcCallDbJNI.Mtc_CallDbSetRpsiEnable(false)
        MtcCallDbJNI.Mtc_CallDbSetAudioRed(false)
        MtcCallDbJNI.Mtc_CallDbSetSrtpCryptoType(0)
        MtcCallDbJNI.Mtc_CallDbSetSrtpAuthRtp(false)
        MtcProfJNI.Mtc_ProfSaveProvision()
        check(MtcCliJNI.Mtc_CliStart() == 0) { "Mtc_CliStart failed" }
        MtcCliJNI.Mtc_CliSetDevInfo("DeviceInfo.TERMINAL_SW_VERSION", Build.VERSION.RELEASE)
        MtcCliJNI.Mtc_CliSetDevInfo("DeviceInfo.TERMINAL_MODEL", Build.MODEL)
        MtcCliJNI.Mtc_CliSetDevInfo("DeviceInfo.TERMINAL_VENDOR", Build.MANUFACTURER)
        MtcCliJNI.Mtc_CliSetDevInfo("DeviceInfo.CLIENT_VERSION", MtcVerJNI.Mtc_GetLemonVersion())
        MtcCliJNI.Mtc_CliSetDevInfo("DeviceInfo.LANG", Locale.getDefault().toString())
        check(MtcCliJNI.Mtc_CliLogin(1, null) == 0) { "Mtc_CliLogin failed" }
    }

    private fun handleNotify(name: String, notificationCookie: Int, info: String?) {
        if (!initialized) return
        if (name in setOf("MtcSmgwUpdateStatusOkNotification", "MtcSmgwUpdateStatusFailNotification") &&
            notificationCookie.toLong() != registrationCookie) return
        when (name) {
            "MtcCliServerLoginOkNotification" -> {
                routerReady = true
                // These foreground services receive calls even when the UI is closed.
                MtcCliJNI.Mtc_CliWakeup(true)
                MtcCliJNI.Mtc_CliRefresh()
                if (registerGateway) {
                    emitAccountStatus("registering")
                    registerIncoming()
                } else {
                    emitAccountStatus("online")
                    finishSuccess(false)
                }
            }
            "MtcCliServerLoginDidFailNotification" -> {
                finishError("router_login", info ?: "Router login failed")
            }
            "MtcCliInactiveNotification",
            "MtcCliProvisionDidFailNotification" -> {
                finishError("router_inactive", "Router session inactive")
            }
            "MtcCliServerLogoutedNotification" -> {
                finishError("router_logged_out", "The server closed this account connection")
            }
            "MtcSmgwUpdateStatusOkNotification" -> {
                main.removeCallbacks(registrationTimeout)
                registered = true
                scheduleRenewal()
                Log.i(TAG, "Incoming call and SMS registration renewed")
                emitAccountStatus("online")
                finishSuccess(true)
                queryMissedCalls()
            }
            "MtcSmgwUpdateStatusFailNotification" -> {
                registrationFailed("sip_register", info ?: "SipGateway registration failed")
            }
            "MtcSmgwMessageRecvNotification" -> emitSms(info)
            MtcCallConstants.MtcCallMissedNotification -> emitMissedCall(info)
            MtcCallConstants.MtcCallIncomingNotification -> {
                emitCall("incoming", info)
            }
            MtcCallConstants.MtcCallTryingNotification -> emitCall("dialing", info)
            MtcCallConstants.MtcCallAlertedNotification -> emitCall("ringing", info)
            MtcCallConstants.MtcCallConnectingNotification -> emitCall("connecting", info)
            MtcCallConstants.MtcCallTalkingNotification -> emitCall("connected", info)
            MtcCallConstants.MtcCallDidTermNotification,
            MtcCallConstants.MtcCallTermedNotification -> finishCall(info)
        }
    }

    fun queryMissedCalls() {
        if (sessions != null) {
            sessions.queryMissedCalls()
            return
        }
        if (!initialized || !routerReady || !registerGateway) return
        val code = MtcCallExt.Mtc_CallQueryMissed()
        if (code != 0) Log.w(TAG, "Missed call query failed to start: $code")
    }

    private fun emitMissedCall(info: String?) {
        val payload = try {
            JSONObject(info ?: return)
        } catch (_: org.json.JSONException) {
            Log.w(TAG, "Malformed missed call notification")
            return
        }
        val id = payload.optString(MtcCallConstants.MtcCallServerIdKey)
        if (id.isNotEmpty() && id == serverCallId && activeCallId != null) return
        val uri = payload.optString(MtcCallConstants.MtcCallPeerUriKey)
        val number = payload.optString(MtcCallConstants.MtcCallPeerNameKey)
            .ifEmpty { MtcUser.Mtc_UserGetId(uri).orEmpty().ifEmpty { uri } }
        // The SDK returns Unix seconds, including for calls received offline.
        val time = payload.optLong(MtcCallConstants.MtcCallStartTimeKey) * 1000L
        if (number.isEmpty() || time <= 0L) {
            Log.w(TAG, "Missed call notification has no number or timestamp")
            return
        }
        val record = mapOf(
            "id" to if (id.isEmpty()) "missed:$number:$time" else "server:$id",
            "serverCallId" to id,
            "accountKey" to activeAccountKey,
            "number" to number,
            "direction" to "incoming",
            "time" to time,
            "duration" to 0,
            "status" to "missed",
        )
        sendEvent("missedCall", record)
        Log.i(TAG, "Missed call received from server")
    }

    private fun registerIncoming() {
        main.removeCallbacks(registrationTimeout)
        registrationCookie = cookie.incrementAndGet()
        val code = MtcSmgwJNI.Mtc_SmgwUpdateStatus(
            registrationCookie, 4, JSONObject(registration).toString(),
        )
        if (code != 0) {
            registrationFailed("sip_register", "SipGateway updateStatus failed to start ($code)")
            return
        }
        main.postDelayed(registrationTimeout, 30_000)
    }

    private fun scheduleRenewal() {
        if (renewalOperation == null) {
            val action = "${appContext.packageName}.RENEW.$profileDirectory"
            if (Build.VERSION.SDK_INT >= 33) {
                appContext.registerReceiver(renewalReceiver, IntentFilter(action), Context.RECEIVER_NOT_EXPORTED)
            } else {
                appContext.registerReceiver(renewalReceiver, IntentFilter(action))
            }
            renewalOperation = PendingIntent.getBroadcast(appContext, 0,
                Intent(action).setPackage(appContext.packageName).addFlags(Intent.FLAG_RECEIVER_FOREGROUND),
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)
        }
        appContext.getSystemService(AlarmManager::class.java).setAndAllowWhileIdle(
            AlarmManager.ELAPSED_REALTIME_WAKEUP,
            SystemClock.elapsedRealtime() + REGISTRATION_RENEW_INTERVAL,
            renewalOperation!!,
        )
    }

    private fun cancelRenewal() {
        renewalOperation?.let {
            appContext.getSystemService(AlarmManager::class.java).cancel(it)
            appContext.unregisterReceiver(renewalReceiver)
            it.cancel()
        }
        renewalOperation = null
    }

    private fun registrationFailed(code: String, message: String) {
        if (activeCallId == null) {
            finishError(code, message)
            return
        }
        // Registration renewal must not tear down an established call. The
        // recovery loop waits for the call to finish before logging in again.
        main.removeCallbacks(loginTimeout)
        main.removeCallbacks(registrationTimeout)
        cancelRenewal()
        registered = false
        Log.w(TAG, "Registration failed during call: $code")
        emitAccountStatus("failed", message)
        takePending()?.error(code, message, null)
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
        val receivedTime = System.currentTimeMillis()
        val serverTime = payload.optLong("MtcSmgwMessageTimeKey", receivedTime)
        val sentTime = if (serverTime < 1_626_364_800_000L) receivedTime else serverTime
        SmsMessageReceiver.send(
            appContext,
            activeAccountKey,
            registration["SipNumber"].orEmpty(),
            sender,
            text,
            sentTime,
        )
    }

    private fun finishSuccess(gatewayRegistered: Boolean) {
        main.removeCallbacks(loginTimeout)
        takePending()?.let { result ->
            registered = gatewayRegistered
            result.success(mapOf(
                "loggedIn" to true,
                "status" to if (gatewayRegistered) "registered" else "connected",
            ))
        }
    }

    private fun emitAccountStatus(
        state: String,
        detail: String = "",
        accountKey: String = activeAccountKey,
    ) {
        if (accountKey.isEmpty()) return
        InboxSyncService.updateConnectionState(state)
        main.post {
            sendEvent("accountStatus", mapOf(
                "accountKey" to accountKey,
                "state" to state,
                "detail" to detail,
            ))
        }
    }

    private fun finishError(code: String, message: String) {
        val accountKey = activeAccountKey
        val result = takePending()
        if (activeCallId != null) finishCall(null)
        cleanupNative()
        Log.w(TAG, "Account connection failed: $code")
        emitAccountStatus("failed", message, accountKey)
        result?.error(code, message, null)
    }

    private fun takePending(): MethodChannel.Result? = synchronized(lock) {
        val result = pending
        pending = null
        result
    }

    private fun logout(result: MethodChannel.Result) {
        takePending()?.error("login_cancelled", "Router login was cancelled", null)
        pendingDial?.second?.error("dial_cancelled", "The call was cancelled", null)
        pendingDial = null
        activeCallId?.let {
            MtcCall.Mtc_CallTerm(it, MtcCallConstants.EN_MTC_CALL_TERM_STATUS_NORMAL, "")
        }
        cleanupNative()
        if (eventSink == null) appContext.stopService(Intent(appContext, InboxSyncService::class.java))
        result.success(null)
    }

    private fun cleanupNative() {
        callbacksEnabled = false
        sessionGeneration++
        registrationCookie = 0
        main.removeCallbacks(loginTimeout)
        main.removeCallbacks(registrationTimeout)
        cancelRenewal()
        incomingCalls?.dismiss()
        pendingAnswer?.second?.error("call_ended", "The call has ended", null)
        pendingAnswer = null
        emitAccountStatus("offline")
        stopRecordingInternal()
        stopAudio()
        if (initialized) {
            try {
                if (registered) {
                    MtcSmgwJNI.Mtc_SmgwUpdateStatus(
                        cookie.incrementAndGet(),
                        3,
                        JSONObject(registration).toString(),
                    )
                }
                MtcCliJNI.Mtc_CliLogout()
                MtcCliJNI.Mtc_CliStop()
                MtcCliJNI.Mtc_CliClose()
                MtcCliJNI.Mtc_CliDestroy()
                ZpandTimer.destroy()
            } catch (_: Throwable) {
            }
            try {
                ZmfAudio.terminate()
            } catch (_: Throwable) {
            }
        }
        initialized = false
        registered = false
        routerReady = false
        activeCallId = null
        serverCallId = ""
        peerNumber = ""
        activeAccountKey = ""
        callState = "idle"
        muted = false
        speaker = false
    }

    private fun startDial(call: MethodCall, result: MethodChannel.Result) {
        if (appContext.checkSelfPermission(Manifest.permission.RECORD_AUDIO) !=
            PackageManager.PERMISSION_GRANTED
        ) {
            if (pendingDial != null || pendingAnswer != null) {
                result.error("permission_in_progress", "Microphone permission is pending", null)
                return
            }
            val host = activity
            if (host == null) {
                result.error("activity_required", "Open the app to allow microphone access", null)
                return
            }
            pendingDial = call to result
            host.requestPermissions(arrayOf(Manifest.permission.RECORD_AUDIO), AUDIO_PERMISSION_REQUEST)
            return
        }
        main.post { performDial(call, result) }
    }

    fun onRequestPermissionsResult(requestCode: Int, grantResults: IntArray) {
        if (requestCode != AUDIO_PERMISSION_REQUEST) return
        pendingAnswer?.let { request ->
            pendingAnswer = null
            if (grantResults.firstOrNull() == PackageManager.PERMISSION_GRANTED) {
                main.post { performAnswer(request.first, request.second) }
            } else {
                request.second.error("microphone_denied", "Microphone permission is required", null)
            }
            return
        }
        val request = pendingDial ?: return
        pendingDial = null
        if (grantResults.firstOrNull() == PackageManager.PERMISSION_GRANTED) {
            main.post { performDial(request.first, request.second) }
        } else {
            request.second.error("microphone_denied", "Microphone permission is required", null)
        }
    }

    private fun startAnswer(result: MethodChannel.Result) {
        val callId = sessions?.callId ?: activeCallId
        if (callId == null || (sessions?.callState ?: callState) != "incoming") {
            result.error("no_incoming_call", "The incoming call has ended", null)
            return
        }
        if (appContext.checkSelfPermission(Manifest.permission.RECORD_AUDIO) !=
            PackageManager.PERMISSION_GRANTED
        ) {
            if (pendingDial != null || pendingAnswer != null) {
                result.error("permission_in_progress", "Microphone permission is pending", null)
                return
            }
            val host = activity
            if (host == null) {
                result.error("activity_required", "Open the app to allow microphone access", null)
                return
            }
            pendingAnswer = callId to result
            host.requestPermissions(arrayOf(Manifest.permission.RECORD_AUDIO), AUDIO_PERMISSION_REQUEST)
            return
        }
        main.post { performAnswer(callId, result) }
    }

    private fun performAnswer(callId: Int, result: MethodChannel.Result) {
        if (sessions != null) {
            sessions.command(MethodCall("answer", null), result)
            return
        }
        if (activeCallId != callId || callState != "incoming") {
            result.error("no_incoming_call", "The incoming call has ended", null)
            return
        }
        try {
            incomingCalls?.stopRinging()
            startAudio()
            val code = MtcCall.Mtc_CallAnswer(callId, 0L, true, false)
            check(code == MtcConstants.ZOK) { "Mtc_CallAnswer failed ($code)" }
            incomingCalls?.dismiss()
            callState = "connecting"
            emitCallState()
            result.success(null)
        } catch (error: Throwable) {
            stopAudio()
            if (activeCallId == callId && callState == "incoming") {
                incomingCalls?.startRinging()
            }
            result.error("answer_failed", error.message, null)
        }
    }

    fun answerFromNotification(callId: Int) {
        if (sessions != null) {
            if (sessions.callId == callId && sessions.callState == "incoming") startAnswer(NoopResult)
            return
        }
        if (activeCallId != callId || callState != "incoming") return
        startAnswer(object : MethodChannel.Result {
            override fun success(result: Any?) = Unit
            override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) {
                emitCallState(error = errorMessage ?: errorCode)
            }
            override fun notImplemented() = Unit
        })
    }

    private fun performDial(call: MethodCall, result: MethodChannel.Result) {
        if (sessions != null) {
            sessions.command(call, result)
            return
        }
        if (!routerReady) {
            result.error("not_connected", "Voice is not connected", null)
            return
        }
        if (activeCallId != null) {
            result.error("call_in_progress", "Another call is active", null)
            return
        }
        val number = call.argument<String>("number")
            ?.filter { it.isDigit() || it == '+' || it == '*' || it == '#' }
            .orEmpty()
        val displayName = call.argument<String>("displayName")
            ?.trim()
            .orEmpty()
            .ifEmpty { registration["SipNumber"].orEmpty().ifEmpty { number } }
        if (number.isEmpty()) {
            result.error("invalid_number", "Enter a number", null)
            return
        }
        try {
            startAudio()
            val uri = MtcUser.Mtc_UserFormUri(3, number)
            val options = JSONObject().apply {
                put(MtcCallConstants.MtcCallInfoHasVideoKey, false)
                put(MtcCallConstants.MtcCallInfoDisplayNameKey, displayName)
                put(MtcCallConstants.MtcCallInfoUserDataKey, "")
            }
            val callId = MtcCall.Mtc_CallJ(uri, 0L, options.toString())
            if (callId == MtcConstants.ZMAXUINT) {
                stopAudio()
                result.error("dial_failed", "The call could not be started", null)
                return
            }
            activeCallId = callId
            peerNumber = number
            callState = "dialing"
            emitCallState(number = number)
            result.success(mapOf("callId" to callId, "state" to callState))
        } catch (error: Throwable) {
            stopAudio()
            result.error("dial_failed", error.message, null)
        }
    }

    private fun hangup(result: MethodChannel.Result) {
        val callId = activeCallId
        if (callId == null) {
            result.success(null)
            return
        }
        val code = MtcCall.Mtc_CallTerm(
            callId,
            if (callState == "incoming") MtcCallConstants.EN_MTC_CALL_TERM_STATUS_DECLINE
            else MtcCallConstants.EN_MTC_CALL_TERM_STATUS_NORMAL,
            "",
        )
        if (code == MtcConstants.ZOK) {
            incomingCalls?.dismiss()
            result.success(null)
        } else {
            result.error("hangup_failed", "The call could not be ended", code)
        }
    }

    private fun startRecording(result: MethodChannel.Result) {
        val callId = activeCallId
        if (callId == null || callState != "connected") {
            result.error("not_connected", "The call is not connected", null)
            return
        }
        if (recordingPath != null) {
            result.success(recordingPath)
            return
        }
        val directory = File(appContext.filesDir, "voice/recordings").apply { mkdirs() }
        val file = File(directory, "call-${System.currentTimeMillis()}.wav")
        val code = MtcCall.Mtc_CallRecCallStart(
            callId,
            file.absolutePath,
            MtcMediaConstants.EN_MTC_MFILE_WAV.toShort(),
        )
        if (code == MtcConstants.ZOK) {
            recordingPath = file.absolutePath
            emitCallState()
            result.success(recordingPath)
        } else {
            result.error("record_failed", "Call recording could not start", code)
        }
    }

    private fun stopRecording(result: MethodChannel.Result) {
        val path = recordingPath
        stopRecordingInternal()
        emitCallState()
        result.success(path)
    }

    private fun stopRecordingInternal() {
        val callId = activeCallId
        if (callId != null && recordingPath != null) {
            try {
                MtcCall.Mtc_CallRecCallStop(callId)
            } catch (_: Throwable) {
            }
        }
        recordingPath = null
    }

    private fun setMuted(call: MethodCall, result: MethodChannel.Result) {
        val callId = activeCallId
        if (callId == null) {
            result.error("no_call", "No active call", null)
            return
        }
        val value = call.argument<Boolean>("muted") == true
        if (MtcCall.Mtc_CallSetMicMute(callId, value) == MtcConstants.ZOK) {
            muted = value
            emitCallState()
            result.success(value)
        } else {
            result.error("mute_failed", "Microphone state could not be changed", null)
        }
    }

    private fun setSpeaker(call: MethodCall, result: MethodChannel.Result) {
        val value = call.argument<Boolean>("speaker") == true
        val audioManager = appContext.getSystemService(AudioManager::class.java)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            val type = if (value) {
                AudioDeviceInfo.TYPE_BUILTIN_SPEAKER
            } else {
                AudioDeviceInfo.TYPE_BUILTIN_EARPIECE
            }
            val device = audioManager.availableCommunicationDevices.firstOrNull { it.type == type }
            if (device == null || !audioManager.setCommunicationDevice(device)) {
                result.error("speaker_failed", "The requested audio route is unavailable", null)
                return
            }
        } else {
            @Suppress("DEPRECATION")
            audioManager.isSpeakerphoneOn = value
        }
        speaker = value
        emitCallState()
        result.success(value)
    }

    private fun playDialTone(call: MethodCall, result: MethodChannel.Result) {
        val digit = call.argument<String>("digit")
        val tone = when (digit) {
            "0", "1", "2", "3", "4", "5", "6", "7", "8", "9" ->
                ToneGenerator.TONE_DTMF_0 + digit.toInt()
            "*" -> ToneGenerator.TONE_DTMF_S
            "#" -> ToneGenerator.TONE_DTMF_P
            "A" -> ToneGenerator.TONE_DTMF_A
            "B" -> ToneGenerator.TONE_DTMF_B
            "C" -> ToneGenerator.TONE_DTMF_C
            "D" -> ToneGenerator.TONE_DTMF_D
            else -> { result.success(null); return }
        }
        try {
            keypadAudio.removeCallbacks(releaseKeypadTone)
            val generator = keypadTone ?: ToneGenerator(AudioManager.STREAM_DTMF, 70).also { keypadTone = it }
            generator.stopTone()
            generator.startTone(tone, 70)
            keypadAudio.postDelayed(releaseKeypadTone, 5_000)
            result.success(null)
        } catch (_: RuntimeException) {
            releaseKeypadTone.run()
            result.success(null)
        }
    }

    private fun sendDtmf(call: MethodCall, result: MethodChannel.Result) {
        val callId = activeCallId
        val digit = call.argument<String>("digit")?.firstOrNull()
        if (callId == null || digit == null) {
            result.error("no_call", "No active call", null)
            return
        }
        val tone = when (digit) {
            '0' -> MtcCallConstants.EN_MTC_CALL_DTMF_0
            '1' -> MtcCallConstants.EN_MTC_CALL_DTMF_1
            '2' -> MtcCallConstants.EN_MTC_CALL_DTMF_2
            '3' -> MtcCallConstants.EN_MTC_CALL_DTMF_3
            '4' -> MtcCallConstants.EN_MTC_CALL_DTMF_4
            '5' -> MtcCallConstants.EN_MTC_CALL_DTMF_5
            '6' -> MtcCallConstants.EN_MTC_CALL_DTMF_6
            '7' -> MtcCallConstants.EN_MTC_CALL_DTMF_7
            '8' -> MtcCallConstants.EN_MTC_CALL_DTMF_8
            '9' -> MtcCallConstants.EN_MTC_CALL_DTMF_9
            '*' -> MtcCallConstants.EN_MTC_CALL_DTMF_STAR
            '#' -> MtcCallConstants.EN_MTC_CALL_DTMF_POUND
            else -> -1
        }
        if (tone < 0 || MtcCall.Mtc_CallDtmf(callId, tone, false, 0) != MtcConstants.ZOK) {
            result.error("dtmf_failed", "The tone could not be sent", null)
        } else {
            result.success(null)
        }
    }

    private fun startAudio() {
        if (audioStarted) return
        val audioManager = appContext.getSystemService(AudioManager::class.java)
        previousAudioMode = audioManager.mode
        audioManager.mode = AudioManager.MODE_IN_COMMUNICATION
        @Suppress("DEPRECATION")
        audioManager.requestAudioFocus(
            null,
            AudioManager.STREAM_VOICE_CALL,
            AudioManager.AUDIOFOCUS_GAIN_TRANSIENT,
        )
        var code = ZmfAudio.outputStart(ZmfAudio.OUTPUT_VOICE_CALL, 16000, 0)
        if (code != 0) code = ZmfAudio.outputStart(ZmfAudio.OUTPUT_VOICE_CALL, 44100, 0)
        if (code == 0) {
            code = ZmfAudio.inputStart(
                ZmfAudio.INPUT_VOICE_COMMUNICATION,
                16000,
                0,
                ZmfAudio.AEC_ON,
                ZmfAudio.AGC_ON,
            )
            if (code != 0) {
                code = ZmfAudio.inputStart(
                    ZmfAudio.INPUT_VOICE_COMMUNICATION,
                    44100,
                    0,
                    ZmfAudio.AEC_ON,
                    ZmfAudio.AGC_ON,
                )
            }
        }
        if (code != 0) {
            ZmfAudio.inputStopAll()
            ZmfAudio.outputStopAll()
            audioManager.mode = previousAudioMode
            throw IllegalStateException("Audio initialization failed ($code)")
        }
        audioStarted = true
        InboxSyncService.setCallActive(appContext, true)
        setSpeaker(MethodCall("setSpeaker", mapOf("speaker" to false)), NoopResult)
    }

    private fun stopAudio() {
        if (!audioStarted) return
        try {
            ZmfAudio.inputStopAll()
            ZmfAudio.outputStopAll()
        } catch (_: Throwable) {
        }
        val audioManager = appContext.getSystemService(AudioManager::class.java)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) audioManager.clearCommunicationDevice()
        @Suppress("DEPRECATION")
        audioManager.abandonAudioFocus(null)
        audioManager.mode = previousAudioMode
        audioStarted = false
        InboxSyncService.setCallActive(appContext, false)
    }

    private fun emitCall(state: String, info: String?) {
        val payload = try {
            JSONObject(info ?: "{}")
        } catch (_: Throwable) {
            JSONObject()
        }
        val id = payload.optInt(MtcCallConstants.MtcCallIdKey, activeCallId ?: -1)
        if (id < 0) return
        if (activeCallId != null && activeCallId != id) {
            if (state == "incoming") {
                MtcCall.Mtc_CallTerm(id, MtcCallConstants.EN_MTC_CALL_TERM_STATUS_BUSY, "")
            }
            return
        }
        val newIncoming = state == "incoming" && callState != "incoming"
        activeCallId = id
        serverCallId = payload.optString(MtcCallConstants.MtcCallServerIdKey)
            .ifEmpty { serverCallId }
        peerNumber = payload.optString(MtcCallConstants.MtcCallPeerNameKey)
            .ifEmpty { MtcCall.Mtc_CallGetPeerName(id).orEmpty() }
            .ifEmpty { peerNumber }
        callState = state
        if (newIncoming) {
            MtcCall.Mtc_CallAlert(id, 0L, MtcCallConstants.EN_MTC_CALL_ALERT_RING, false)
            incomingCalls?.show(id, peerNumber)
        } else if (state != "incoming") {
            incomingCalls?.dismiss()
        }
        emitCallState()
    }

    private fun finishCall(info: String?) {
        val payload = try {
            JSONObject(info ?: "{}")
        } catch (_: Throwable) {
            JSONObject()
        }
        val id = payload.optInt(MtcCallConstants.MtcCallIdKey, activeCallId ?: -1)
        if (activeCallId == null || id != activeCallId) return
        incomingCalls?.dismiss()
        pendingAnswer?.second?.error("call_ended", "The call has ended", null)
        pendingAnswer = null
        val path = recordingPath
        stopRecordingInternal()
        stopAudio()
        if (payload.optInt(MtcCallConstants.MtcCallStatusCodeKey) == CALL_STATUS_NOT_LOGGED_IN) {
            routerReady = false
            registered = false
            emitAccountStatus("failed", "Router session expired")
        }
        callState = "ended"
        val statusCode = payload.optInt(
            MtcCallConstants.MtcCallStatusCodeKey,
            MtcCallConstants.EN_MTC_CALL_TERM_STATUS_NORMAL,
        )
        // The SIP gateway wraps a caller's cancellation in error 1400, even
        // though the SDK description identifies a normal user termination.
        val peerEnded = statusCode == MtcCallConstants.EN_MTC_CALL_TERM_STATUS_ERROR_CALL_SERVER &&
            payload.optString(MtcCallConstants.MtcCallDescriptionKey)
                .equals("User Terminate", ignoreCase = true)
        val failed = statusCode >= MtcCallConstants.EN_MTC_CALL_TERM_STATUS_ERROR_OTHER &&
            statusCode != MtcCallConstants.EN_MTC_CALL_TERM_STATUS_ERROR_REQUEST_TERMED &&
            !peerEnded
        Log.i(TAG, "Call ended: status=$statusCode")
        emitCallState(
            error = if (failed) appContext.getString(R.string.call_failed_with_code, statusCode) else null,
            recording = path,
        )
        activeCallId = null
        serverCallId = ""
        muted = false
        speaker = false
    }

    private fun emitCallState(
        number: String? = null,
        error: String? = null,
        recording: String? = recordingPath,
    ) {
        val callId = activeCallId
        if (serverCallId.isEmpty() && callId != null && callState != "ended") {
            serverCallId = MtcCallExt.Mtc_CallGetServerCallId(callId).orEmpty()
        }
        // Snapshot before posting: a termination callback clears activeCallId,
        // and another notification may change callState before delivery.
        val event = mapOf(
            "accountKey" to activeAccountKey,
            "callId" to callId,
            "serverCallId" to serverCallId,
            "state" to callState,
            "number" to (number ?: peerNumber),
            "error" to error.orEmpty(),
            "recordingPath" to recording,
            "recording" to (recordingPath != null),
            "muted" to muted,
            "speaker" to speaker,
        )
        main.post {
            sendEvent("callState", event)
        }
    }

    private object NoopResult : MethodChannel.Result {
        override fun success(result: Any?) = Unit
        override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) = Unit
        override fun notImplemented() = Unit
    }

    private fun requireArgument(call: MethodCall, name: String): String =
        call.argument<String>(name)?.takeIf { it.isNotEmpty() }
            ?: throw IllegalArgumentException("Missing $name")

    companion object {
        private const val TAG = "RindtConnection"
        private const val REGISTRATION_RENEW_INTERVAL = 20 * 60 * 1000L
        private const val CALL_STATUS_NOT_LOGGED_IN = 1220
        private const val APP_KEY = "50f3e61050214e8e05a44095"
        private const val SERVER =
            "Router:tls -h awstlsa.jegotrip.com.cn -p 10900 -ri 30682;" +
                "tls -h awstlsb.jegotrip.com.cn -p 10900 -ri 30692"
        private const val AUDIO_PERMISSION_REQUEST = 10009
        @Volatile private var instance: JustalkBridge? = null

        fun declineIncoming(callId: Int) {
            val bridge = instance ?: return
            bridge.main.post {
                if (bridge.sessions != null) {
                    bridge.sessions.decline(callId)
                    return@post
                }
                if (bridge.activeCallId == callId && bridge.callState == "incoming") {
                    bridge.hangup(NoopResult)
                }
            }
        }

        fun deliverSms(message: Map<String, Any>): Boolean {
            val bridge = instance ?: return false
            bridge.main.post { bridge.sendEvent("smsMessage", message) }
            return true
        }

        fun deliverAccountStatus(status: Map<String, String>): Boolean {
            val bridge = instance ?: return false
            bridge.main.post { bridge.sendEvent("accountStatus", status) }
            return true
        }

        @JvmStatic
        fun notified(name: String, cookie: Int, info: String?): Int {
            val bridge = instance ?: return 0
            if (!bridge.callbacksEnabled) return 0
            val generation = bridge.sessionGeneration
            bridge.main.post {
                if (generation == bridge.sessionGeneration && bridge.callbacksEnabled) bridge.handleNotify(name, cookie, info)
            }
            return 0
        }
    }
}
