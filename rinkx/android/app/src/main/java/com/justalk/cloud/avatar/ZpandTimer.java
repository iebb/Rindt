package com.justalk.cloud.avatar;

import android.app.AlarmManager;
import android.app.PendingIntent;
import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.content.IntentFilter;
import android.os.Handler;
import android.os.Looper;
import android.os.SystemClock;
import androidx.core.content.ContextCompat;

public final class ZpandTimer {
    static Context sContext;
    private static AlarmManager alarmManager;
    private static PendingIntent operation;
    private static BroadcastReceiver receiver;
    private static volatile boolean wakeup = true;
    private static long deadline;
    private static final Handler handler = new Handler(Looper.getMainLooper());
    private static final Runnable timer = ZpandTimer::fire;

    private static native void active();
    private static native void doDestroy();
    private static native void doInit();

    public static void init(Context context, String applicationName) {
        if (sContext != null) destroy();
        sContext = context.getApplicationContext();
        String action = "com.justalk.cloud.avatar.ACTION_TIMER." + applicationName;
        receiver = new BroadcastReceiver() {
            @Override public void onReceive(Context context, Intent intent) { fire(); }
        };
        ContextCompat.registerReceiver(sContext, receiver,
                new IntentFilter(action), ContextCompat.RECEIVER_NOT_EXPORTED);
        operation = PendingIntent.getBroadcast(sContext, 0,
                new Intent(action).setPackage(sContext.getPackageName()).addFlags(Intent.FLAG_RECEIVER_FOREGROUND),
                PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);
        alarmManager = (AlarmManager) sContext.getSystemService(Context.ALARM_SERVICE);
        doInit();
    }

    public static void destroy() {
        if (sContext == null) return;
        stop();
        doDestroy();
        sContext.unregisterReceiver(receiver);
        operation.cancel();
        receiver = null;
        operation = null;
        alarmManager = null;
        sContext = null;
    }

    public static void setWakeup(boolean value) { wakeup = value; }

    private static void fire() {
        synchronized (ZpandTimer.class) {
            if (deadline == 0 || SystemClock.elapsedRealtime() < deadline) return;
            stop();
        }
        active();
    }

    private static synchronized void start(long delayMs) {
        AlarmManager manager = alarmManager;
        PendingIntent pending = operation;
        if (manager == null || pending == null) return;
        // Keep short timers accurate while awake; the alarm also runs after sleep.
        handler.removeCallbacks(timer);
        long delay = Math.max(0, delayMs);
        deadline = SystemClock.elapsedRealtime() + delay;
        handler.postDelayed(timer, delay);
        if (wakeup) {
            manager.setAndAllowWhileIdle(AlarmManager.ELAPSED_REALTIME_WAKEUP, deadline, pending);
        } else {
            manager.set(AlarmManager.ELAPSED_REALTIME, deadline, pending);
        }
    }

    private static synchronized void stop() {
        deadline = 0;
        handler.removeCallbacks(timer);
        if (alarmManager != null && operation != null) alarmManager.cancel(operation);
    }
}
