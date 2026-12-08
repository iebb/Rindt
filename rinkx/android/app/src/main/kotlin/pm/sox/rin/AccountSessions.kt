package pm.sox.rin

import android.app.Service
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.ResultReceiver
import android.util.Log
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.StandardMessageCodec
import java.nio.ByteBuffer
import java.util.UUID
import kotlin.random.Random

internal object AccountWire {
    const val CONFIGURE = "pm.sox.rin.CONFIGURE_ACCOUNT"
    const val COMMAND = "pm.sox.rin.ACCOUNT_COMMAND"
    const val PAYLOAD = "payload"
    const val GENERATION = "generation"
    const val ACCOUNT = "account"
    const val CALL_ID = "callId"
    const val METHOD = "method"
    const val REPLY = "reply"

    fun encode(value: Any?): ByteArray {
        val buffer = StandardMessageCodec.INSTANCE.encodeMessage(value ?: emptyMap<String, Any>())!!
        buffer.flip()
        return ByteArray(buffer.remaining()).also { buffer.get(it) }
    }

    @Suppress("UNCHECKED_CAST")
    fun decode(bytes: ByteArray?): Map<String, Any?> =
        if (bytes == null) emptyMap()
        else StandardMessageCodec.INSTANCE.decodeMessage(ByteBuffer.wrap(bytes)) as Map<String, Any?>
}

// Each SDK instance lives in its own Android process and keeps its account
// connected while the user opens another inbox or dial pad.
internal class AccountSessions(
    private val context: Context,
    private val emit: (String, Any?) -> Unit,
) {
    private class Session(
        val slot: Int,
        val generation: String,
        val config: Map<String, Any?>,
    ) {
        var state = "connecting"
        var detail = ""
        var stopAfterCall = false
        val waiting = mutableListOf<MethodChannel.Result>()
    }

    private val main = Handler(Looper.getMainLooper())
    private val sessions = linkedMapOf<String, Session>()
    private val incoming = IncomingCallNotifier(context)
    private var callOwner = ""
    private var providerCallId: Int? = null
    private var nextCallId = Random.nextInt(1, Int.MAX_VALUE / 2)
    private var staleSlotsStopped = false
    var callId: Int? = null
        private set
    var callState = "idle"
        private set

    fun sync(call: MethodCall, result: MethodChannel.Result) {
        val accounts = call.argument<List<Map<String, Any?>>>("accounts").orEmpty().take(savedAccountCapacity)
        // Retire services left running if Android recreated the main process.
        // The newly bootstrapped Flutter engine supplies the current accounts.
        if (!staleSlotsStopped) {
            staleSlotsStopped = true
            val used = sessions.values.map { it.slot }.toSet()
            services.indices.filterNot(used::contains).forEach { slot ->
                context.stopService(Intent(context, services[slot]))
            }
        }
        val wanted = accounts.map { it["accountKey"].toString() }.toSet()
        for ((key, session) in sessions.toMap()) {
            if (session.config["registerGateway"] == true && key !in wanted) remove(key)
        }
        val deferred = accounts.filter { configure(it, false) == null }
        result.success(mapOf(
            "capacity" to savedAccountCapacity,
            "deferred" to deferred.map { it["accountKey"] },
        ))
    }

    fun stopAccount(call: MethodCall, result: MethodChannel.Result) {
        remove(call.argument<String>("accountKey").orEmpty())
        result.success(null)
    }

    fun login(call: MethodCall, result: MethodChannel.Result) {
        @Suppress("UNCHECKED_CAST")
        val config = call.arguments as Map<String, Any?>
        val key = config["accountKey"].toString()
        val session = configure(config, config["forceReconnect"] == true)
        if (session == null) {
            result.error("account_unavailable", "Could not start the account connection", null)
            return
        }
        if (session.state in setOf("online", "failed")) {
            result.success(loginStatus(session))
            return
        }
        session.waiting.add(result)
        main.postDelayed({
            if (session.waiting.remove(result)) {
                result.error("timeout", "Account connection timed out", null)
            }
        }, 35_000)
    }

    private fun configure(config: Map<String, Any?>, force: Boolean): Session? {
        val key = config["accountKey"].toString()
        val gateway = config["registerGateway"] != false
        val connection = config.filterKeys {
            it in setOf("accountKey", "e164", "password", "sipPwd", "rootDer")
        } + mapOf("registerGateway" to gateway, "deviceId" to config["deviceId"]?.toString().orEmpty())
        val existing = sessions[key]
        existing?.stopAfterCall = false
        if (existing != null && (key == callOwner || existing.config == connection && !force)) return existing
        val used = sessions.values.map { it.slot }.toSet()
        val eligible = if (gateway) 0 until savedAccountCapacity else savedAccountCapacity..savedAccountCapacity
        val slot = existing?.slot ?: eligible.firstOrNull { it !in used } ?: return null
        val session = Session(slot, UUID.randomUUID().toString(), connection)
        sessions[key] = session
        val intent = Intent(context, services[slot]).apply {
            action = AccountWire.CONFIGURE
            putExtra(AccountWire.PAYLOAD, AccountWire.encode(connection))
            putExtra(AccountWire.GENERATION, session.generation)
        }
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) context.startForegroundService(intent)
            else context.startService(intent)
        } catch (error: RuntimeException) {
            sessions.remove(key)
            context.stopService(Intent(context, services[slot]))
            existing?.let { failWaiters(it, "account_changed", "Account connection changed") }
            Log.w(TAG, "Could not start account foreground service", error)
            emit("accountStatus", mapOf("accountKey" to key, "state" to "failed", "detail" to "Could not start the account connection"))
            return null
        }
        existing?.let { failWaiters(it, "account_changed", "Account connection changed") }
        return session
    }

    private fun remove(key: String) {
        if (key == callOwner) {
            sessions[key]?.stopAfterCall = true
            return
        }
        val session = sessions.remove(key) ?: return
        context.stopService(Intent(context, services[session.slot]))
        failWaiters(session, "account_removed", "Account was removed")
        emit("accountStatus", mapOf("accountKey" to key, "state" to "offline"))
    }

    private fun failWaiters(session: Session, code: String, message: String) {
        session.waiting.forEach { it.error(code, message, null) }
        session.waiting.clear()
    }

    fun logout(result: MethodChannel.Result) {
        incoming.dismiss()
        clearCall()
        sessions.keys.toList().forEach(::remove)
        services.forEach { context.stopService(Intent(context, it)) }
        context.stopService(Intent(context, InboxSyncService::class.java))
        result.success(null)
    }

    fun command(call: MethodCall, result: MethodChannel.Result, expectedCall: Int? = null) {
        if (expectedCall != null && (callId != expectedCall || callState != "incoming")) {
            result.error("no_incoming_call", "The incoming call has ended", null)
            return
        }
        val dialing = call.method == "dial"
        val number = if (dialing) call.argument<String>("e164").orEmpty() else ""
        val key = if (dialing) {
            sessions.entries.firstOrNull { it.value.config["e164"] == number }?.key.orEmpty()
        } else callOwner
        val session = sessions[key]
        if (session == null) {
            result.error("not_connected", "The account is not connected", null)
            return
        }
        if (dialing) {
            if (callOwner.isNotEmpty()) {
                result.error("call_in_progress", "Another call is active", null)
                return
            }
            callOwner = key
            callId = ++nextCallId
        } else if (providerCallId == null) {
            result.error("no_call", "No active call", null)
            return
        }
        send(key, session, call, result, expectedCall = if (dialing) null else providerCallId)
    }

    private fun send(
        key: String,
        session: Session,
        call: MethodCall,
        result: MethodChannel.Result,
        expectedCall: Int? = null,
    ) {
        fun releaseDial() {
            if (call.method == "dial" && callOwner == key && providerCallId == null) {
                clearCall()
                if (session.stopAfterCall) remove(key)
            }
        }
        var completed = false
        val timeout = Runnable {
            if (!completed) {
                completed = true
                releaseDial()
                result.error("timeout", "Account operation timed out", null)
            }
        }
        val reply = object : ResultReceiver(main) {
            override fun onReceiveResult(code: Int, data: Bundle?) {
                if (completed) return
                completed = true
                main.removeCallbacks(timeout)
                val response = AccountWire.decode(data?.getByteArray(AccountWire.PAYLOAD))
                if (code == 0) {
                    val value = response["value"]
                    if (call.method == "dial" && callOwner == key && value is Map<*, *>) {
                        providerCallId = (value["callId"] as? Number)?.toInt() ?: providerCallId
                        result.success(mapOf("callId" to callId, "state" to value["state"]))
                    } else result.success(value)
                }
                else {
                    releaseDial()
                    result.error(response["code"].toString(), response["message"]?.toString(), null)
                }
            }
        }
        val intent = Intent(context, services[session.slot]).apply {
            action = AccountWire.COMMAND
            putExtra(AccountWire.ACCOUNT, key)
            putExtra(AccountWire.GENERATION, session.generation)
            putExtra(AccountWire.METHOD, call.method)
            putExtra(AccountWire.PAYLOAD, AccountWire.encode(call.arguments))
            putExtra(AccountWire.REPLY, reply)
            if (expectedCall != null) putExtra(AccountWire.CALL_ID, expectedCall)
        }
        try {
            context.startService(intent)
            main.postDelayed(timeout, 30_000)
        } catch (error: RuntimeException) {
            completed = true
            releaseDial()
            Log.w(TAG, "Could not send account command ${call.method}", error)
            result.error("account_unavailable", "Could not reach the account connection", null)
        }
    }

    fun receive(key: String, generation: String, method: String, value: Map<String, Any?>) {
        val session = sessions[key] ?: return
        if (session.generation != generation) return
        val event = value + ("accountKey" to key)
        if (method == "accountStatus") {
            session.state = event["state"].toString()
            session.detail = event["detail"]?.toString().orEmpty()
            InboxSyncService.updateConnectionState(if (sessions.values.any { it.state == "online" }) "online" else session.state)
            if (session.state == "online" || session.state == "failed") {
                val waiting = session.waiting.toList()
                session.waiting.clear()
                // Deliver the account event before completing pending login calls.
                emit(method, event)
                waiting.forEach { it.success(loginStatus(session)) }
                return
            }
        } else if (method == "callState") {
            val state = event["state"].toString()
            val id = (event["callId"] as? Number)?.toInt()
            val ended = state == "ended" || state == "idle"
            if (!ended) {
                if (callOwner.isNotEmpty() && callOwner != key) {
                    if (state == "incoming" && id != null) {
                        send(key, session, MethodCall("rejectBusy", null), ignoredResult, expectedCall = id)
                    }
                    return
                }
                callOwner = key
            }
            if (callOwner != key) return
            if (!ended && id != null) {
                providerCallId = id
                if (callId == null) callId = ++nextCallId
            }
            val firstRing = state == "incoming" && callState != "incoming"
            callState = state
            if (firstRing) callId?.let { incoming.show(it, event["number"]?.toString().orEmpty()) }
            if (state != "incoming") incoming.dismiss()
            emit(method, event + ("callId" to callId))
            if (ended) {
                clearCall()
                if (session.stopAfterCall) remove(key)
            }
            return
        }
        emit(method, event)
    }

    fun decline(id: Int) {
        command(MethodCall("hangup", null), ignoredResult, expectedCall = id)
    }

    fun queryMissedCalls() {
        sessions.forEach { (key, session) ->
            if (session.state == "online") send(key, session, MethodCall("queryMissedCalls", null), ignoredResult)
        }
    }

    private fun clearCall() {
        callOwner = ""
        providerCallId = null
        callId = null
        callState = "idle"
    }

    private fun loginStatus(session: Session) = mapOf(
        "loggedIn" to (session.state == "online"),
        "status" to session.state,
        "detail" to session.detail,
    )

    companion object {
        private const val TAG = "RindtAccount"
        private val services: List<Class<out Service>> = listOf(
            SmsRouter0Service::class.java, SmsRouter1Service::class.java,
            SmsRouter2Service::class.java, SmsRouter3Service::class.java,
            SmsRouter4Service::class.java,
            TemporaryCallService::class.java,
        )
        private val savedAccountCapacity = services.size - 1
        private val ignoredResult = object : MethodChannel.Result {
            override fun success(result: Any?) = Unit
            override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) = Unit
            override fun notImplemented() = Unit
        }
    }
}

class AccountSessionReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        RindtEngine.get(context)
        RindtEngine.voice.receiveAccountEvent(
            intent.getStringExtra(AccountWire.ACCOUNT).orEmpty(),
            intent.getStringExtra(AccountWire.GENERATION).orEmpty(),
            intent.getStringExtra(AccountWire.METHOD).orEmpty(),
            AccountWire.decode(intent.getByteArrayExtra(AccountWire.PAYLOAD)),
        )
    }
}
