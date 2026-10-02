package pm.sox.rin

import android.Manifest
import android.content.Context
import android.content.ContextWrapper
import android.content.pm.PackageManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import com.cmic.sso.sdk.auth.AuthnHelper
import com.cmic.sso.sdk.auth.TokenListener
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

class MobileAuthBridge(
    private val activity: MainActivity,
    messenger: BinaryMessenger,
) : MethodChannel.MethodCallHandler {
    private val channel = MethodChannel(messenger, "rinkx/device-verification")
    private val main = Handler(Looper.getMainLooper())
    private var pending: MethodChannel.Result? = null

    init {
        channel.setMethodCallHandler(this)
    }

    fun detach() {
        channel.setMethodCallHandler(null)
        finishError("activity_closed", "Device verification requires an open activity")
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        if (call.method != "getSsoToken") {
            result.notImplemented()
            return
        }
        if (pending != null) {
            result.error("verification_in_progress", "Verification is already running", null)
            return
        }
        pending = result
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M ||
            activity.checkSelfPermission(Manifest.permission.READ_PHONE_STATE) ==
            PackageManager.PERMISSION_GRANTED
        ) {
            getToken()
        } else {
            activity.requestPermissions(arrayOf(Manifest.permission.READ_PHONE_STATE), PHONE_PERMISSION_REQUEST)
        }
    }

    fun onRequestPermissionsResult(requestCode: Int, grantResults: IntArray) {
        if (requestCode != PHONE_PERMISSION_REQUEST || pending == null) return
        if (grantResults.isNotEmpty() && grantResults[0] == PackageManager.PERMISSION_GRANTED) {
            getToken()
        } else {
            finishError("phone_permission_denied", "Phone permission is required for CMCC verification")
        }
    }

    private fun getToken() {
        try {
            activity.packageManager.getPackageInfo(REGISTERED_PACKAGE, 0)
            val helper = AuthnHelper.getInstance(RegisteredAppContext(activity.applicationContext))
            helper.setTimeOut(10_000)
            helper.init(APP_ID, APP_KEY)
            helper.setDebugMode(true)
            helper.getTokenImp("3", TokenListener { response ->
                main.post {
                    val token = response?.optString("token").orEmpty()
                    if (token.isEmpty()) {
                        finishError(
                            "cmcc_token_failed",
                            response?.toString() ?: "One-click login information could not be obtained",
                        )
                    } else {
                        val result = pending
                        pending = null
                        result?.success(
                            mapOf(
                                "resultCode" to response.optString("resultCode"),
                                "token" to token,
                                "securityphone" to response.optString("securityphone"),
                            ),
                        )
                    }
                }
            }, false)
        } catch (error: Throwable) {
            finishError("cmcc_sdk_error", error.message ?: error.javaClass.simpleName)
        }
    }

    private fun finishError(code: String, message: String) {
        val result = pending
        pending = null
        main.post { result?.error(code, message, null) }
    }

    companion object {
        private const val PHONE_PERMISSION_REQUEST = 10006
        private const val APP_ID = "05400101"
        private const val APP_KEY = "83CF9EBEEE61E561"
        private const val REGISTERED_PACKAGE = "com.cmi.jegotrip"
    }

    private class RegisteredAppContext(base: Context) : ContextWrapper(base) {
        override fun getApplicationContext(): Context = this

        override fun getPackageName(): String = REGISTERED_PACKAGE
    }
}
