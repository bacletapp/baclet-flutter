package app.baclet.push;

import android.app.Notification;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.content.Context;
import android.content.Intent;
import android.content.pm.ApplicationInfo;
import android.content.pm.PackageManager;
import androidx.annotation.NonNull;
import androidx.core.app.NotificationCompat;
import com.google.firebase.messaging.FirebaseMessagingService;
import com.google.firebase.messaging.RemoteMessage;
import java.util.HashMap;
import java.util.Map;

/** Google shows notifications itself while the app is closed. This gets the ones for the open app. */
public final class BacletMessagingService extends FirebaseMessagingService {
    private static final String ICON = "com.google.firebase.messaging.default_notification_icon";

    @Override
    public void onNewToken(@NonNull String token) {
        BacletPushPlugin.onToken(token);
    }

    @Override
    public void onMessageReceived(@NonNull RemoteMessage remote) {
        RemoteMessage.Notification notification = remote.getNotification();
        if (notification == null) return;
        Map<String, String> message = new HashMap<>();
        message.put("id", remote.getMessageId());
        message.put("title", notification.getTitle());
        message.put("body", notification.getBody());
        message.put("data", remote.getData().get("body"));
        Context context = getApplicationContext();
        BacletPushPlugin.askToShow(message, () -> show(context, message));
    }

    private static void show(Context context, Map<String, String> message) {
        Intent intent = context.getPackageManager().getLaunchIntentForPackage(context.getPackageName());
        String id = String.valueOf(message.get("id"));
        PendingIntent tap = null;
        if (intent != null) {
            // The same as Google puts in the ones that it shows.
            intent.addFlags(Intent.FLAG_ACTIVITY_CLEAR_TOP);
            intent.putExtra("google.message_id", id);
            intent.putExtra("title", message.get("title"));
            intent.putExtra("message", message.get("body"));
            intent.putExtra("body", message.get("data"));
            tap = PendingIntent.getActivity(
                    context, id.hashCode(), intent, PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);
        }
        Notification shown = new NotificationCompat.Builder(context, BacletPushPlugin.CHANNEL)
                .setSmallIcon(icon(context))
                .setContentTitle(message.get("title"))
                .setContentText(message.get("body"))
                .setStyle(new NotificationCompat.BigTextStyle().bigText(message.get("body")))
                .setPriority(NotificationCompat.PRIORITY_HIGH)
                .setDefaults(NotificationCompat.DEFAULT_ALL)
                .setAutoCancel(true)
                .setContentIntent(tap)
                .build();
        NotificationManager manager = (NotificationManager) context.getSystemService(Context.NOTIFICATION_SERVICE);
        manager.notify(id, 0, shown);
    }

    /** The icon that the app chose for Google's notifications, or its own. */
    private static int icon(Context context) {
        try {
            ApplicationInfo app = context.getPackageManager()
                    .getApplicationInfo(context.getPackageName(), PackageManager.GET_META_DATA);
            int chosen = app.metaData == null ? 0 : app.metaData.getInt(ICON);
            if (chosen != 0) return chosen;
            if (app.icon != 0) return app.icon;
        } catch (PackageManager.NameNotFoundException ignored) {
            // This app is always there.
        }
        return android.R.drawable.sym_def_app_icon;
    }
}
