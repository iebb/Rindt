package com.rinkx.rinkx

import android.content.Context
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.realm.DynamicRealm
import io.realm.Realm
import io.realm.RealmConfiguration
import java.io.File
import java.security.MessageDigest
import java.util.concurrent.Executors

class InboxHistoryBridge(
    private val context: Context,
    messenger: BinaryMessenger,
) : MethodChannel.MethodCallHandler {
    private val channel = MethodChannel(messenger, "rinkx/inbox-history")
    private val main = Handler(Looper.getMainLooper())
    private val io = Executors.newSingleThreadExecutor()

    init {
        Realm.init(context.applicationContext)
        channel.setMethodCallHandler(this)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        if (call.method != "import") {
            result.notImplemented()
            return
        }
        val accountId = call.argument<String>("accountId").orEmpty()
        if (accountId.isEmpty()) {
            result.error("invalid_argument", "Missing accountId", null)
            return
        }
        io.execute {
            try {
                val messages = importHistory(accountId)
                main.post { result.success(messages) }
            } catch (error: Throwable) {
                main.post {
                    result.error(
                        "history_import_failed",
                        error.message ?: error.javaClass.simpleName,
                        null,
                    )
                }
            }
        }
    }

    private fun importHistory(accountId: String): List<Map<String, Any?>> {
        val source = officialRealmFile(accountId) ?: return emptyList()
        val workDir = File(context.filesDir, "history").apply { mkdirs() }
        val copy = File(workDir, "encrypted_$accountId.realm")
        source.copyTo(copy, overwrite = true)
        val config = RealmConfiguration.Builder()
            .directory(workDir)
            .name(copy.name)
            .encryptionKey(realmKey(accountId))
            .schemaVersion(4)
            .allowQueriesOnUiThread(true)
            .allowWritesOnUiThread(true)
            .build()
        val realm = DynamicRealm.getInstance(config)
        try {
            if (!realm.schema.contains("MessageLog")) return emptyList()
            return realm.where("MessageLog").findAll().map { obj ->
                val sender = obj.getString("userId").orEmpty()
                val text = obj.getString("text").orEmpty()
                val time = obj.getLong("time")
                val storedId = obj.getString("messageId").orEmpty()
                val messageId = storedId.ifEmpty { stableId(sender, time, text) }
                mapOf(
                    "messageId" to messageId,
                    "userId" to sender,
                    "displayName" to obj.getString("displayName").orEmpty(),
                    "text" to text,
                    "sentTime" to time,
                    "time" to time,
                    "read" to obj.getBoolean("read"),
                    "source" to "history",
                )
            }
        } finally {
            realm.close()
        }
    }

    private fun officialRealmFile(accountId: String): File? {
        val name = "encrypted_$accountId.realm"
        val candidates = mutableListOf<File>()
        try {
            val official = context.createPackageContext(
                OFFICIAL_PACKAGE,
                Context.CONTEXT_IGNORE_SECURITY,
            )
            candidates += File(official.filesDir, name)
        } catch (_: Throwable) {
        }
        candidates += File("/data/user/0/$OFFICIAL_PACKAGE/files/$name")
        candidates += File("/data/data/$OFFICIAL_PACKAGE/files/$name")
        candidates.firstOrNull { it.exists() && it.canRead() }?.let { return it }
        val dest = File(context.cacheDir, name)
        val sourcePath = "/data/user/0/$OFFICIAL_PACKAGE/files/$name"
        val process = Runtime.getRuntime().exec(arrayOf("su", "-c", "cat $sourcePath"))
        val copied = process.inputStream.use { input ->
            dest.outputStream().use { output -> input.copyTo(output) }
        }
        process.waitFor()
        return dest.takeIf { copied > 0 && dest.length() > 0 }
    }

    private fun realmKey(accountId: String): ByteArray {
        val seed = (accountId + KEY_SUFFIX).let { if (it.length > 16) it.substring(0, 16) else it }
        return seed.repeat(4).toByteArray(Charsets.UTF_8)
    }

    private fun stableId(sender: String, time: Long, text: String): String =
        MessageDigest.getInstance("SHA-256")
            .digest("$sender\u0000$time\u0000$text".toByteArray())
            .joinToString("") { "%02x".format(it) }

    companion object {
        private const val OFFICIAL_PACKAGE = "com.cmi.jegotrip"
        private const val KEY_SUFFIX = "@android-dev-key"
    }
}
