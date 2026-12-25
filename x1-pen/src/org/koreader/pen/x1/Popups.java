package org.koreader.pen.x1;

import android.app.Activity;
import android.app.ActivityManager;
import android.app.Application;
import android.os.Bundle;

/** No Android popups while KOReader is in front, in the file manager too. */
final class Popups implements Application.ActivityLifecycleCallbacks {
    private final Activity activity;
    private PopupsOff off;              // main thread only, like destroyed
    private boolean destroyed;

    Popups(Activity a) {
        activity = a;
        a.getApplication().registerActivityLifecycleCallbacks(this);
        a.runOnUiThread(() -> { if (inFront()) quiet(true); });    // onResume was before this
    }

    void destroy() {
        activity.getApplication().unregisterActivityLifecycleCallbacks(this);
        activity.runOnUiThread(() -> {
            quiet(false);
            destroyed = true;
        });
    }

    private static boolean inFront() {
        ActivityManager.RunningAppProcessInfo me = new ActivityManager.RunningAppProcessInfo();
        ActivityManager.getMyMemoryState(me);
        return me.importance == ActivityManager.RunningAppProcessInfo.IMPORTANCE_FOREGROUND;
    }

    private void quiet(boolean on) {
        if (destroyed || on == (off != null)) return;
        if (on) {
            off = new PopupsOff();
        } else {
            off.close();
            off = null;
        }
    }

    @Override public void onActivityResumed(Activity a) { if (a == activity) quiet(true); }
    @Override public void onActivityPaused(Activity a) { if (a == activity) quiet(false); }
    @Override public void onActivityCreated(Activity a, Bundle b) { }
    @Override public void onActivityStarted(Activity a) { }
    @Override public void onActivityStopped(Activity a) { }
    @Override public void onActivitySaveInstanceState(Activity a, Bundle b) { }
    @Override public void onActivityDestroyed(Activity a) { }
}
