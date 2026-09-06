package com.rinkx.rinkx

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import java.security.MessageDigest
import org.json.JSONArray
import org.json.JSONObject

class SmsMessageReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val accountKey = intent.getStringExtra(EXTRA_ACCOUNT_KEY).orEmpty()
        val account = intent.getStringExtra(EXTRA_ACCOUNT).orEmpty()
        val sender = intent.getStringExtra(EXTRA_SENDER).orEmpty()
        val text = intent.getStringExtra(EXTRA_TEXT).orEmpty()
        val sentTime = intent.getLongExtra(EXTRA_SENT_TIME, System.currentTimeMillis())
        if (accountKey.isEmpty() || sender.isEmpty() || text.isEmpty()) return

        val messageId = MessageDigest.getInstance("SHA-256")
            .digest("$accountKey\u0000$sender\u0000$sentTime\u0000$text".toByteArray())
            .joinToString("") { "%02x".format(it) }
        val message = mapOf(
            "accountKey" to accountKey,
            "messageId" to messageId,
            "userId" to sender,
            "text" to text,
            "sentTime" to sentTime,
            "time" to System.currentTimeMillis(),
            "read" to false,
            "source" to "live",
        )

        if (!JustalkBridge.deliverSms(message)) persist(context, accountKey, message)
        val title = if (account.isEmpty()) sender else "$sender · $account"
        InboxSyncService.notifyMessage(context, title, text)
    }

    private fun persist(
        context: Context,
        accountKey: String,
        message: Map<String, Any>,
    ) {
        val prefs = context.getSharedPreferences("FlutterSharedPreferences", Context.MODE_PRIVATE)
        val key = "flutter.rinkx.messages.$accountKey"
        val messages = try {
            JSONArray(prefs.getString(key, "[]"))
        } catch (_: Throwable) {
            JSONArray()
        }
        val messageId = message["messageId"] as String
        for (index in 0 until messages.length()) {
            if (messages.optJSONObject(index)?.optString("messageId") == messageId) return
        }
        messages.put(JSONObject(message))
        val rows = (0 until messages.length())
            .mapNotNull(messages::optJSONObject)
            .sortedByDescending { it.optLong("sentTime", it.optLong("time")) }
            .take(500)
        val stored = JSONArray()
        rows.forEach(stored::put)
        prefs.edit().putString(key, stored.toString()).apply()
    }

    companion object {
        private const val EXTRA_ACCOUNT_KEY = "accountKey"
        private const val EXTRA_ACCOUNT = "account"
        private const val EXTRA_SENDER = "sender"
        private const val EXTRA_TEXT = "text"
        private const val EXTRA_SENT_TIME = "sentTime"

        fun send(
            context: Context,
            accountKey: String,
            account: String,
            sender: String,
            text: String,
            sentTime: Long,
        ) {
            context.sendBroadcast(Intent(context, SmsMessageReceiver::class.java).apply {
                putExtra(EXTRA_ACCOUNT_KEY, accountKey)
                putExtra(EXTRA_ACCOUNT, account)
                putExtra(EXTRA_SENDER, sender)
                putExtra(EXTRA_TEXT, text)
                putExtra(EXTRA_SENT_TIME, sentTime)
            })
        }
    }
}

class SmsRouterStatusReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val status = mapOf(
            "accountKey" to intent.getStringExtra(EXTRA_ACCOUNT_KEY).orEmpty(),
            "state" to intent.getStringExtra(EXTRA_STATE).orEmpty(),
            "detail" to intent.getStringExtra(EXTRA_DETAIL).orEmpty(),
        )
        if (status["accountKey"].isNullOrEmpty() || status["state"].isNullOrEmpty()) return
        JustalkBridge.deliverAccountStatus(status)
    }

    companion object {
        private const val EXTRA_ACCOUNT_KEY = "accountKey"
        private const val EXTRA_STATE = "state"
        private const val EXTRA_DETAIL = "detail"

        fun send(
            context: Context,
            accountKey: String,
            state: String,
            detail: String = "",
        ) {
            if (accountKey.isEmpty()) return
            context.sendBroadcast(Intent(context, SmsRouterStatusReceiver::class.java).apply {
                putExtra(EXTRA_ACCOUNT_KEY, accountKey)
                putExtra(EXTRA_STATE, state)
                putExtra(EXTRA_DETAIL, detail)
            })
        }
    }
}
