package app.baclet.push;

import android.Manifest;
import android.app.Activity;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.content.Context;
import android.content.Intent;
import android.net.Uri;
import android.os.Build;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.provider.Settings;
import androidx.annotation.NonNull;
import androidx.annotation.Nullable;
import androidx.core.app.ActivityCompat;
import androidx.core.app.NotificationManagerCompat;
import com.google.firebase.messaging.FirebaseMessaging;
import io.flutter.embedding.engine.plugins.FlutterPlugin;
import io.flutter.embedding.engine.plugins.activity.ActivityAware;
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding;
import io.flutter.plugin.common.MethodCall;
import io.flutter.plugin.common.MethodChannel;
import io.flutter.plugin.common.PluginRegistry;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.List;
import java.util.Map;

public final class BacletPushPlugin
        implements FlutterPlugin,
                ActivityAware,
                MethodChannel.MethodCallHandler,
                PluginRegistry.NewIntentListener,
                PluginRegistry.RequestPermissionsResultListener {
    static final String CHANNEL = "default";
    private static final int PERMISSION = 27182;

    private static final Handler main = new Handler(Looper.getMainLooper());

    /** The one that Dart listens to. Only the main thread uses it. */
    private static @Nullable BacletPushPlugin listening;

    private Context context;
    private MethodChannel channel;
    private @Nullable ActivityPluginBinding activity;
    private @Nullable Map<String, String> waiting;
    private final List<MethodChannel.Result> asking = new ArrayList<>();

    @Override
    public void onAttachedToEngine(@NonNull FlutterPluginBinding binding) {
        context = binding.getApplicationContext();
        channel = new MethodChannel(binding.getBinaryMessenger(), "baclet_push");
        channel.setMethodCallHandler(this);
    }

    @Override
    public void onDetachedFromEngine(@NonNull FlutterPluginBinding binding) {
        channel.setMethodCallHandler(null);
        if (listening == this) listening = null;
    }

    @Override
    public void onMethodCall(@NonNull MethodCall call, @NonNull MethodChannel.Result result) {
        try {
            switch (call.method) {
                case "info":
                    Map<String, Object> info = new HashMap<>();
                    info.put("package", context.getPackageName());
                    info.put("name", phoneName());
                    info.put("ready", Setup.ready());
                    result.success(info);
                    break;
                case "start":
                    Map<String, String> values = call.arguments();
                    Setup.start(context, values);
                    result.success(null);
                    break;
                case "channel":
                    makeChannel((String) call.arguments);
                    result.success(null);
                    break;
                case "token":
                    FirebaseMessaging.getInstance().getToken().addOnCompleteListener(task -> {
                        if (task.isSuccessful()) {
                            result.success(task.getResult());
                        } else {
                            result.error("no_token", "This phone gave no push token. It needs Google Play and a connection. " + task.getException(), null);
                        }
                    });
                    break;
                case "deleteToken":
                    if (!Setup.ready()) {
                        result.success(null);
                        break;
                    }
                    FirebaseMessaging.getInstance().deleteToken().addOnCompleteListener(task -> result.success(null));
                    break;
                case "listen":
                    listening = this;
                    result.success(waiting);
                    waiting = null;
                    break;
                case "permission":
                    askPermission(result);
                    break;
                case "openSettings":
                    Intent settings = new Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.fromParts("package", context.getPackageName(), null));
                    context.startActivity(settings.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK));
                    result.success(true);
                    break;
                default:
                    result.notImplemented();
            }
        } catch (RuntimeException error) {
            result.error("failed", error.getMessage(), null);
        }
    }

    private void makeChannel(String name) {
        if (Build.VERSION.SDK_INT < 26) return;
        NotificationManager manager = (NotificationManager) context.getSystemService(Context.NOTIFICATION_SERVICE);
        manager.createNotificationChannel(new NotificationChannel(CHANNEL, name, NotificationManager.IMPORTANCE_HIGH));
    }

    private String phoneName() {
        String name = Build.VERSION.SDK_INT >= 25 ? Settings.Global.getString(context.getContentResolver(), Settings.Global.DEVICE_NAME) : null;
        return name == null || name.isEmpty() ? Build.MODEL : name;
    }

    private void askPermission(MethodChannel.Result result) {
        boolean granted = NotificationManagerCompat.from(context).areNotificationsEnabled();
        if (granted || Build.VERSION.SDK_INT < 33 || activity == null) {
            answer(result, granted);
            return;
        }
        asking.add(result);
        // Android answers at once, and shows nothing, when the person said no for good.
        if (asking.size() == 1) {
            ActivityCompat.requestPermissions(activity.getActivity(), new String[] {Manifest.permission.POST_NOTIFICATIONS}, PERMISSION);
        }
    }

    private void answer(MethodChannel.Result result, boolean granted) {
        Map<String, Object> permission = new HashMap<>();
        permission.put("granted", granted);
        permission.put(
                "canAskAgain",
                !granted
                        && Build.VERSION.SDK_INT >= 33
                        && activity != null
                        && ActivityCompat.shouldShowRequestPermissionRationale(activity.getActivity(), Manifest.permission.POST_NOTIFICATIONS));
        result.success(permission);
    }

    @Override
    public boolean onRequestPermissionsResult(int code, @NonNull String[] permissions, @NonNull int[] results) {
        if (code != PERMISSION) return false;
        boolean granted = NotificationManagerCompat.from(context).areNotificationsEnabled();
        List<MethodChannel.Result> all = new ArrayList<>(asking);
        asking.clear();
        for (MethodChannel.Result result : all) answer(result, granted);
        return true;
    }

    // Taps

    @Override
    public void onAttachedToActivity(@NonNull ActivityPluginBinding binding) {
        attach(binding);
        tapped(binding.getActivity().getIntent());
    }

    @Override
    public void onReattachedToActivityForConfigChanges(@NonNull ActivityPluginBinding binding) {
        attach(binding);
    }

    private void attach(ActivityPluginBinding binding) {
        activity = binding;
        binding.addOnNewIntentListener(this);
        binding.addRequestPermissionsResultListener(this);
    }

    @Override
    public void onDetachedFromActivity() {
        if (activity == null) return;
        activity.removeOnNewIntentListener(this);
        activity.removeRequestPermissionsResultListener(this);
        activity = null;
    }

    @Override
    public void onDetachedFromActivityForConfigChanges() {
        onDetachedFromActivity();
    }

    @Override
    public boolean onNewIntent(@NonNull Intent intent) {
        return tapped(intent);
    }

    private boolean tapped(@Nullable Intent intent) {
        if (intent == null || (intent.getFlags() & Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY) != 0) return false;
        Bundle extras = intent.getExtras();
        if (extras == null) return false;
        String id = extras.getString("google.message_id", extras.getString("message_id"));
        // Baclet's messages have all of these. Others are not ours.
        if (id == null || !extras.containsKey("title") || !extras.containsKey("message") || !extras.containsKey("body")) return false;
        Map<String, String> message = new HashMap<>();
        message.put("id", id);
        message.put("title", extras.getString("title"));
        message.put("body", extras.getString("message"));
        message.put("data", extras.getString("body"));
        if (listening == this) channel.invokeMethod("onTap", message);
        else waiting = message;
        return true;
    }

    // From the messaging service, on its own thread

    static void onToken(String token) {
        main.post(() -> {
            if (listening != null) listening.channel.invokeMethod("onToken", token);
        });
    }

    /** Shows the message unless the app says no. An app that does not answer gets it shown. */
    static void askToShow(Map<String, String> message, Runnable show) {
        main.post(() -> {
            if (listening == null) {
                show.run();
                return;
            }
            boolean[] done = {false};
            Runnable once = () -> {
                if (done[0]) return;
                done[0] = true;
                show.run();
            };
            main.postDelayed(once, 3000);
            listening.channel.invokeMethod("shouldShow", message, new MethodChannel.Result() {
                @Override
                public void success(@Nullable Object answer) {
                    if (Boolean.FALSE.equals(answer)) done[0] = true;
                    else once.run();
                }

                @Override
                public void error(@NonNull String code, @Nullable String text, @Nullable Object details) {
                    once.run();
                }

                @Override
                public void notImplemented() {
                    once.run();
                }
            });
        });
    }
}
