package app.baclet.push;

import android.content.Context;
import android.content.SharedPreferences;
import com.google.firebase.FirebaseApp;
import com.google.firebase.FirebaseOptions;
import java.util.Map;

/** Connects this app to Google's push service with what Baclet knows about it, and no google-services.json. */
final class Setup {
    private static final String[] NAMES = {"appId", "apiKey", "projectId", "senderId"};

    /** Whether Baclet made the connection, and not a Firebase project of the app's own. */
    private static boolean ours;

    private Setup() {}

    /** Connects again when Android starts the app, so that notifications arrive while nobody opened it. */
    static synchronized void restore(Context context) {
        if (exists(context)) return;
        SharedPreferences saved = saved(context);
        for (String name : NAMES) {
            if (saved.getString(name, null) == null) return;
        }
        connect(context, saved);
    }

    static synchronized boolean ready() {
        return ours;
    }

    static synchronized void start(Context context, Map<String, String> values) {
        if (exists(context)) {
            if (!ours) {
                throw new IllegalStateException(
                        "This app has a Firebase project of its own. Remove google-services.json and firebase_core to use Baclet's push notifications.");
            }
            FirebaseApp.getInstance().delete();
            ours = false;
        }
        SharedPreferences.Editor editor = saved(context).edit();
        for (String name : NAMES) editor.putString(name, values.get(name));
        editor.apply();
        connect(context, saved(context));
    }

    private static void connect(Context context, SharedPreferences saved) {
        FirebaseApp.initializeApp(
                context,
                new FirebaseOptions.Builder()
                        .setApplicationId(saved.getString("appId", ""))
                        .setApiKey(saved.getString("apiKey", ""))
                        .setProjectId(saved.getString("projectId", ""))
                        .setGcmSenderId(saved.getString("senderId", ""))
                        .build());
        ours = true;
    }

    private static boolean exists(Context context) {
        for (FirebaseApp app : FirebaseApp.getApps(context)) {
            if (app.getName().equals(FirebaseApp.DEFAULT_APP_NAME)) return true;
        }
        return false;
    }

    private static SharedPreferences saved(Context context) {
        return context.getSharedPreferences("baclet_push", Context.MODE_PRIVATE);
    }
}
