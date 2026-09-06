package com.justalk.cloud.avatar;

import android.os.Handler;
import android.os.Looper;

public final class ZpandMod {
    private static final Handler handler = new Handler(Looper.getMainLooper());
    private static final Runnable drive = ZpandMod::driveMsg;

    private static native void driveMsg();

    private static void postDrv() {
        handler.post(drive);
    }
}
