package com.justalk.cloud.avatar;

import android.content.Context;
import android.content.SharedPreferences;
import java.util.UUID;

public final class ZpandDevice {
    private static String value(String key) {
        SharedPreferences prefs = ZpandTimer.sContext.getSharedPreferences(
                "com.justalk.cloud.avatar.ZpandDevice", Context.MODE_PRIVATE);
        String value = prefs.getString(key, null);
        if (value == null || value.isEmpty()) {
            value = UUID.randomUUID().toString();
            prefs.edit().putString(key, value).apply();
        }
        return value;
    }

    public static String getId() { return value("id"); }
    public static String getUuid() { return value("uuid"); }
}
