package pm.sox.rin

import android.Manifest
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine

class MainActivity : FlutterActivity() {
    private lateinit var mobileAuthBridge: MobileAuthBridge
    private lateinit var justalkBridge: JustalkBridge
    private var notificationPermissionRequested = false

    override fun provideFlutterEngine(context: Context): FlutterEngine = RindtEngine.get(context)

    override fun shouldDestroyEngineWithHost(): Boolean = false

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        justalkBridge = RindtEngine.voice
        justalkBridge.attachActivity(this)
        mobileAuthBridge = MobileAuthBridge(this, flutterEngine.dartExecutor.binaryMessenger)
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        justalkBridge.detachActivity(this)
        mobileAuthBridge.detach()
        super.cleanUpFlutterEngine(flutterEngine)
    }

    override fun onResume() {
        super.onResume()
        InboxSyncService.appVisible = true
        justalkBridge.queryMissedCalls()
        if (
            Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
                !notificationPermissionRequested &&
                checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED
        ) {
            notificationPermissionRequested = true
            requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), 10008)
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
    }

    override fun onPostResume() {
        super.onPostResume()
        val action = intent.action
        if (action != IncomingCallNotifier.ACTION_SHOW && action != IncomingCallNotifier.ACTION_ANSWER) return
        if (action == IncomingCallNotifier.ACTION_ANSWER && ::justalkBridge.isInitialized) {
            justalkBridge.answerFromNotification(intent.getIntExtra(IncomingCallNotifier.EXTRA_CALL_ID, -1))
        }
        intent.action = Intent.ACTION_MAIN
    }

    override fun onPause() {
        InboxSyncService.appVisible = false
        super.onPause()
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (::mobileAuthBridge.isInitialized) {
            mobileAuthBridge.onRequestPermissionsResult(requestCode, grantResults)
        }
        if (::justalkBridge.isInitialized) {
            justalkBridge.onRequestPermissionsResult(requestCode, grantResults)
        }
    }
}
