# The bundled ZMF library optionally integrates with this analytics SDK. Rindt
# does not ship or call that optional integration.
-dontwarn com.hzdata.analytics.android.sdk.aop.push.PushAutoTrackHelper

# libmtc.so and libzmf.so look up Java classes, constructors, fields, and
# callbacks by name through JNI. R8 cannot see those references in the native
# binaries. Keep the avatar adapters and media SDK intact in release builds.
-keep class com.justalk.cloud.avatar.** { *; }
-keep class com.justalk.cloud.zmf.** { *; }

# libmtc.so also constructs these SWIG objects and invokes MtcPathCb.onData.
# Ordinary Lemon native downcalls are covered by Android's default JNI rule.
-keep class com.justalk.cloud.lemon.MtcString { *; }
-keep class com.justalk.cloud.lemon.MtcNumber { *; }
-keep class com.justalk.cloud.lemon.MtcPtr { *; }
-keep interface com.justalk.cloud.lemon.MtcPathCb { *; }

# These class/method names are passed to Mtc_CliSetJavaNotify as strings by the
# voice bridge and each SMS router process.
-keep class pm.sox.rin.JustalkBridge {
    public static int notified(java.lang.String, int, java.lang.String);
}
-keep class pm.sox.rin.SmsRouterService {
    public static int notified(java.lang.String, int, java.lang.String);
}
