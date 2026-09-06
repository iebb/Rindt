package com.justalk.cloud.avatar;

import android.content.Context;
import android.os.Handler;
import android.os.Looper;

public final class ZpandTimer {
    static Context sContext;
    private static final Handler handler = new Handler(Looper.getMainLooper());
    private static final Runnable timer = ZpandTimer::active;

    private static native void active();
    private static native void doDestroy();
    private static native void doInit();

    public static void init(Context context, String applicationName) {
        sContext = context.getApplicationContext();
        doInit();
    }

    public static void destroy() {
        handler.removeCallbacks(timer);
        doDestroy();
        sContext = null;
    }

    public static void setWakeup(boolean wakeup) {}

    private static void start(long delayMs) {
        handler.removeCallbacks(timer);
        handler.postDelayed(timer, delayMs);
    }

    private static void stop() {
        handler.removeCallbacks(timer);
    }
}
