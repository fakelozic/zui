// Posts Tempo's notifications while the app is away, and handles their buttons.
//
// The app's Zig side (src/notify.zig) sets the alarms with AlarmManager when Tempo goes to the
// background: the end of a running session, and each reminder still due. It can't post them
// itself, because Android freezes a backgrounded app's process within seconds. An alarm starts
// this receiver (in a fresh process if need be) with what to show in the intent's extras.
//
// A reminder gets the in-app banner's two buttons, "+15 min" and "Done". This side doesn't touch
// Tempo's SQLite database: a second copy of SQLite in one process can corrupt it (sqlite.org,
// "How To Corrupt An SQLite Database File", 2.2.1). Each press is written as one line to
// files/actions.txt, and the app applies it when it next comes to the front
// (`State.applyActions`). "+15 min" also sets the next alarm here, so the reminder comes back
// even if Tempo isn't opened.
//
// When the phone is locked or asleep, Android opens the full-screen intent instead of only
// showing the notification: TempoActivity, which then shows over the lock screen with the
// reminder's real banner.
package io.github.fakelozic.tempo;

import android.app.AlarmManager;
import android.app.Notification;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.graphics.drawable.Icon;
import java.io.File;
import java.io.FileOutputStream;
import java.io.IOException;
import java.nio.charset.StandardCharsets;

public final class Alarm extends BroadcastReceiver {
    static final String ALARM = "io.github.fakelozic.tempo.ALARM";
    static final String DONE = "io.github.fakelozic.tempo.DONE";
    static final String SNOOZE = "io.github.fakelozic.tempo.SNOOZE";
    static final long SNOOZE_MS = 15 * 60_000L;
    /// Focus vermilion, the Paper theme's accent (src/theme.zig).
    static final int ACCENT = 0xFFC8401B;

    @Override
    public void onReceive(Context context, Intent intent) {
        String action = intent.getAction();
        if (DONE.equals(action)) {
            record(context, "done " + intent.getIntExtra("index", -1) + " " + intent.getLongExtra("due", 0));
            cancel(context, intent);
        } else if (SNOOZE.equals(action)) {
            long next = System.currentTimeMillis() + SNOOZE_MS;
            record(context, "snooze " + intent.getIntExtra("index", -1) + " " + intent.getLongExtra("due", 0) + " " + next);
            cancel(context, intent);
            snooze(context, intent, next);
        } else {
            post(context, intent);
        }
    }

    private static void post(Context context, Intent intent) {
        NotificationManager nm = context.getSystemService(NotificationManager.class);
        String channel = intent.getStringExtra("channel");
        if (nm == null || channel == null || nm.getNotificationChannel(channel) == null) return;
        int id = intent.getIntExtra("id", 1);
        boolean reminder = intent.getIntExtra("index", -1) >= 0;

        // A tap opens Tempo (or brings it back to the front).
        Intent open = new Intent(context, TempoActivity.class)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK | Intent.FLAG_ACTIVITY_RESET_TASK_IF_NEEDED);
        PendingIntent tap = PendingIntent.getActivity(context, 0, open,
                PendingIntent.FLAG_IMMUTABLE | PendingIntent.FLAG_UPDATE_CURRENT);
        // Locked or asleep: Tempo itself, over the lock screen.
        Intent alert = new Intent(context, TempoActivity.class)
                .putExtra(TempoActivity.ALERT, true)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK | Intent.FLAG_ACTIVITY_RESET_TASK_IF_NEEDED);
        PendingIntent full = PendingIntent.getActivity(context, id, alert,
                PendingIntent.FLAG_IMMUTABLE | PendingIntent.FLAG_UPDATE_CURRENT);

        Icon icon = Icon.createWithResource(context, iconId(context));
        Notification.Builder b = new Notification.Builder(context, channel)
                .setSmallIcon(icon)
                .setColor(ACCENT)
                .setContentTitle(intent.getStringExtra("title"))
                .setContentText(intent.getStringExtra("text"))
                .setCategory(reminder ? Notification.CATEGORY_REMINDER : Notification.CATEGORY_ALARM)
                .setWhen(System.currentTimeMillis())
                .setShowWhen(true)
                .setContentIntent(tap)
                .setFullScreenIntent(full, true)
                .setAutoCancel(true);
        if (reminder) {
            b.addAction(new Notification.Action.Builder(icon, "+15 min", button(context, intent, SNOOZE)).build());
            b.addAction(new Notification.Action.Builder(icon, "Done", button(context, intent, DONE)).build());
        }
        nm.notify(id, b.build());
    }

    /// A button's broadcast back to this receiver, carrying the alarm's extras. Its action makes it
    /// a different PendingIntent from the alarm's, though both use the notification's id.
    private static PendingIntent button(Context context, Intent from, String action) {
        Intent i = new Intent(action).setClass(context, Alarm.class).putExtras(from);
        return PendingIntent.getBroadcast(context, from.getIntExtra("id", 1), i,
                PendingIntent.FLAG_IMMUTABLE | PendingIntent.FLAG_UPDATE_CURRENT);
    }

    /// The same reminder again at `next`, under the same alarm as notify.zig sets (same action,
    /// receiver and id), so the app's `clear` cancels it like the others.
    private static void snooze(Context context, Intent from, long next) {
        AlarmManager am = context.getSystemService(AlarmManager.class);
        if (am == null) return;
        Intent i = new Intent(ALARM).setClass(context, Alarm.class).putExtras(from).putExtra("due", next);
        PendingIntent pi = PendingIntent.getBroadcast(context, from.getIntExtra("id", 1), i,
                PendingIntent.FLAG_IMMUTABLE | PendingIntent.FLAG_UPDATE_CURRENT);
        if (am.canScheduleExactAlarms()) am.setExactAndAllowWhileIdle(AlarmManager.RTC_WAKEUP, next, pi);
        else am.setAndAllowWhileIdle(AlarmManager.RTC_WAKEUP, next, pi);
    }

    private static void cancel(Context context, Intent intent) {
        NotificationManager nm = context.getSystemService(NotificationManager.class);
        if (nm != null) nm.cancel(intent.getIntExtra("id", 1));
    }

    /// One line for the app to apply (see `State.applyActions`). Appending is atomic for a line
    /// this short; the app renames the file before reading it.
    private static void record(Context context, String line) {
        try (FileOutputStream out = new FileOutputStream(new File(context.getFilesDir(), "actions.txt"), true)) {
            out.write((line + "\n").getBytes(StandardCharsets.UTF_8));
        } catch (IOException e) {
            android.util.Log.w("tempo", "notify: couldn't record " + line, e);
        }
    }

    private static int iconId(Context context) {
        return context.getResources().getIdentifier("icon_mono", "drawable", context.getPackageName());
    }
}
