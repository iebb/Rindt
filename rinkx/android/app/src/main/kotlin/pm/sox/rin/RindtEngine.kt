package pm.sox.rin

import android.content.Context
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.dart.DartExecutor

// The foreground service and the activity share one account session. Closing
// the activity must not destroy the Dart isolate that receives SDK events.
object RindtEngine {
    private var engine: FlutterEngine? = null
    lateinit var voice: JustalkBridge
        private set

    fun get(context: Context): FlutterEngine {
        engine?.let { return it }
        val appContext = context.applicationContext
        val created = FlutterEngine(appContext)
        engine = created
        voice = JustalkBridge(appContext, created.dartExecutor.binaryMessenger)
        InboxHistoryBridge(appContext, created.dartExecutor.binaryMessenger)
        created.dartExecutor.executeDartEntrypoint(DartExecutor.DartEntrypoint.createDefault())
        return created
    }
}
