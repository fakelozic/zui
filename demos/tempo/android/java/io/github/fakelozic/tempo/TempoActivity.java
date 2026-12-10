// Tempo's activity: Android's NativeActivity (which loads libtempo.so and hands it the window,
// input and lifecycle), plus one thing native code can't do in time: showing over the lock
// screen when a reminder or the timer goes off.
//
// Only an alert opens it that way (Alarm.java's full-screen intent, with ALERT set), and it
// stops as soon as Tempo leaves the screen. Declaring showWhenLocked in the manifest would put
// Tempo over the lock screen every time it was in front, for anyone who picks up the phone.
package io.github.fakelozic.tempo;

import android.app.NativeActivity;
import android.content.Intent;
import android.os.Bundle;

public final class TempoActivity extends NativeActivity {
    static final String ALERT = "io.github.fakelozic.tempo.ALERT";

    @Override
    protected void onCreate(Bundle saved) {
        overLockScreen(getIntent());
        super.onCreate(saved);
    }

    @Override
    protected void onNewIntent(Intent intent) {
        super.onNewIntent(intent);
        setIntent(intent);
        overLockScreen(intent);
    }

    @Override
    protected void onStop() {
        super.onStop();
        setShowWhenLocked(false);
        setTurnScreenOn(false);
    }

    private void overLockScreen(Intent intent) {
        if (intent != null && intent.getBooleanExtra(ALERT, false)) {
            setShowWhenLocked(true);
            setTurnScreenOn(true);
        }
    }
}
