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
import android.os.SystemClock
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.StandardMessageCodec
import java.nio.ByteBuffer

internal object AccountWire {
    const val CONFIGURE = "pm.sox.rin.CONFIGURE_ACCOUNT"
    const val COMMAND = "pm.sox.rin.ACCOUNT_COMMAND"
    const val PAYLOAD = "payload"
    const val GENERATION = "generation"
    const val ACCOUNT = "account"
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
        val generation: Long,
        var config: Map<String, Any?>,
    ) {
        var state = "connecting"
        var detail = ""
        val waiting = mutableListOf<MethodChannel.Result>()
    }

    private val main = Handler(Looper.getMainLooper())
    private val sessions = linkedMapOf<String, Session>()
    private val slots = context.getSharedPreferences("account-service-slots", Context.MODE_PRIVATE)
    private val incoming = IncomingCallNotifier(context)
    private var callOwner = ""
    var callId: Int? = null
        private set
    var callState = "idle"
        private set

    fun sync(call: MethodCall, result: MethodChannel.Result) {
        val accounts = call.argument<List<Map<String, Any?>>>("accounts").orEmpty()
        val wanted = accounts.map { it["accountKey"].toString() }.toSet()
        for (key in sessions.keys.toList()) {
            if (key !in wanted && key != callOwner) remove(key)
        }
        for (config in accounts.take(services.size)) configure(config, false)
        result.success(mapOf("configured" to sessions.size, "capacity" to services.size))
    }

    fun login(call: MethodCall, result: MethodChannel.Result) {
        @Suppress("UNCHECKED_CAST")
        val config = call.arguments as Map<String, Any?>
        val key = config["accountKey"].toString()
        val session = configure(config, config["forceReconnect"] == true)
        if (session == null) {
            result.error("account_limit", "Account connection limit reached", null)
            return
        }
        if (session.state == "online") {
            result.success(mapOf("loggedIn" to true, "status" to "online"))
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
        val connection = config.filterKeys {
            it in setOf("accountKey", "e164", "password", "sipPwd", "rootDer", "deviceId", "registerGateway")
        } + mapOf("registerGateway" to (config["registerGateway"] != false), "deviceId" to config["deviceId"]?.toString().orEmpty())
        val existing = sessions[key]
        if (existing != null && existing.config == connection && !force) return existing
        val used = sessions.values.map { it.slot }.toSet()
        val saved = slots.getInt(key, -1)
        val slot = existing?.slot ?: saved.takeIf { it in services.indices && it !in used }
            ?: services.indices.firstOrNull { it !in used } ?: return null
        val session = existing ?: Session(slot, SystemClock.elapsedRealtimeNanos(), connection)
        session.config = connection
        session.state = "connecting"
        sessions[key] = session
        slots.edit().putInt(key, slot).apply()
        val intent = Intent(context, services[slot]).apply {
            action = AccountWire.CONFIGURE
            putExtra(AccountWire.PAYLOAD, AccountWire.encode(connection))
            putExtra(AccountWire.GENERATION, session.generation)
            putExtra("force", force)
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) context.startForegroundService(intent)
        else context.startService(intent)
        return session
    }

    private fun remove(key: String) {
        val session = sessions.remove(key) ?: return
        context.stopService(Intent(context, services[session.slot]))
        session.waiting.forEach { it.error("account_removed", "Account was removed", null) }
        session.waiting.clear()
        emit("accountStatus", mapOf("accountKey" to key, "state" to "offline"))
    }

    fun logout(result: MethodChannel.Result) {
        sessions.keys.toList().forEach(::remove)
        incoming.dismiss()
        callOwner = ""
        callId = null
        callState = "idle"
        context.stopService(Intent(context, InboxSyncService::class.java))
        result.success(null)
    }

    fun command(call: MethodCall, result: MethodChannel.Result) {
        val number = call.argument<String>("e164").orEmpty()
        val key = if (call.method == "dial") sessions.entries.firstOrNull {
            it.key == number || it.value.config["e164"] == number
        }?.key.orEmpty() else callOwner
        val session = sessions[key]
        if (session == null) {
            result.error("not_connected", "The account is not connected", null)
            return
        }
        if (call.method == "dial") {
            if (callOwner.isNotEmpty()) {
                result.error("call_in_progress", "Another call is active", null)
                return
            }
            callOwner = key
        }
        send(key, session, call, result)
    }

    private fun send(key: String, session: Session, call: MethodCall, result: MethodChannel.Result) {
        var completed = false
        val timeout = Runnable {
            if (!completed) {
                completed = true
                result.error("timeout", "Account operation timed out", null)
            }
        }
        val reply = object : ResultReceiver(main) {
            override fun onReceiveResult(code: Int, data: Bundle?) {
                if (completed) return
                completed = true
                main.removeCallbacks(timeout)
                val response = AccountWire.decode(data?.getByteArray(AccountWire.PAYLOAD))
                if (code == 0) result.success(response["value"])
                else {
                    if (call.method == "dial" && callOwner == key && callId == null) callOwner = ""
                    result.error(response["code"].toString(), response["message"]?.toString(), null)
                }
            }
        }
        context.startService(Intent(context, services[session.slot]).apply {
            action = AccountWire.COMMAND
            putExtra(AccountWire.ACCOUNT, key)
            putExtra(AccountWire.GENERATION, session.generation)
            putExtra(AccountWire.METHOD, call.method)
            putExtra(AccountWire.PAYLOAD, AccountWire.encode(call.arguments))
            putExtra(AccountWire.REPLY, reply)
        })
        main.postDelayed(timeout, 30_000)
    }

    fun receive(key: String, generation: Long, method: String, value: Map<String, Any?>) {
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
                waiting.forEach { it.success(mapOf(
                    "loggedIn" to (session.state == "online"),
                    "status" to session.state,
                    "detail" to session.detail,
                )) }
                return
            }
        } else if (method == "callState") {
            val state = event["state"].toString()
            if (state != "ended" && state != "idle") {
                if (callOwner.isNotEmpty() && callOwner != key) {
                    send(key, session, MethodCall("hangup", null), ignoredResult)
                    return
                }
                callOwner = key
            }
            if (callOwner != key) return
            callId = (event["callId"] as? Number)?.toInt()
            callState = state
            if (state == "incoming") incoming.show(callId ?: return, event["number"]?.toString().orEmpty())
            else incoming.dismiss()
            emit(method, event)
            if (state == "ended" || state == "idle") {
                callOwner = ""
                callId = null
            }
            return
        }
        emit(method, event)
    }

    fun decline(id: Int) {
        if (id == callId && callState == "incoming") command(MethodCall("hangup", null), ignoredResult)
    }

    fun queryMissedCalls() {
        sessions.forEach { (key, session) ->
            if (session.state == "online") send(key, session, MethodCall("queryMissedCalls", null), ignoredResult)
        }
    }

    companion object {
        private val services: List<Class<out Service>> = listOf(
            SmsRouter0Service::class.java, SmsRouter1Service::class.java,
            SmsRouter2Service::class.java, SmsRouter3Service::class.java,
            SmsRouter4Service::class.java,
        )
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
            intent.getLongExtra(AccountWire.GENERATION, 0),
            intent.getStringExtra(AccountWire.METHOD).orEmpty(),
            AccountWire.decode(intent.getByteArrayExtra(AccountWire.PAYLOAD)),
        )
    }
}
