package app.inklayer.flutter;

import android.content.Intent;
import android.net.Uri;
import android.os.Build;
import android.os.Bundle;
import android.view.Display;
import android.view.WindowManager;

import androidx.annotation.NonNull;

import io.flutter.embedding.android.FlutterActivity;
import io.flutter.embedding.engine.FlutterEngine;
import io.flutter.plugin.common.MethodChannel;

/**
 * Flutter host with native deep-link handling and maximum refresh-rate request.
 *
 * All ink input, prediction and rendering stay in Flutter. The experimental
 * native stylus overlay was removed because it could not share the tested
 * Kalman/PID predictor and caused UI hit-testing regressions.
 */
public class MainActivity extends FlutterActivity {
    private static final String DEEP_LINK_CHANNEL =
            "app.inklayer.flutter/deeplink";

    private MethodChannel deepLinkChannel;
    private String pendingLink;

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        pendingLink = extractLink(getIntent());
        super.onCreate(savedInstanceState);
        applyMaxRefreshRate();
    }

    @Override
    public void configureFlutterEngine(@NonNull FlutterEngine flutterEngine) {
        super.configureFlutterEngine(flutterEngine);
        deepLinkChannel = new MethodChannel(
                flutterEngine.getDartExecutor().getBinaryMessenger(),
                DEEP_LINK_CHANNEL);
        deepLinkChannel.setMethodCallHandler((call, result) -> {
            if ("getInitialLink".equals(call.method)) {
                String link = pendingLink;
                pendingLink = null;
                result.success(link);
            } else if ("bringToFront".equals(call.method)) {
                bringTaskToFront();
                result.success(null);
            } else {
                result.notImplemented();
            }
        });
    }

    @Override
    protected void onNewIntent(@NonNull Intent intent) {
        super.onNewIntent(intent);
        setIntent(intent);
        String link = extractLink(intent);
        if (link == null) {
            return;
        }
        pendingLink = link;
        if (deepLinkChannel != null) {
            deepLinkChannel.invokeMethod("link", link);
        }
    }

    private void bringTaskToFront() {
        Intent intent = new Intent(this, MainActivity.class);
        intent.addFlags(Intent.FLAG_ACTIVITY_REORDER_TO_FRONT
                | Intent.FLAG_ACTIVITY_NEW_TASK);
        startActivity(intent);
    }

    private static String extractLink(Intent intent) {
        if (intent == null || !Intent.ACTION_VIEW.equals(intent.getAction())) {
            return null;
        }
        Uri data = intent.getData();
        if (data == null || !"inklayer".equalsIgnoreCase(data.getScheme())) {
            return null;
        }
        return data.toString();
    }

    private void applyMaxRefreshRate() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) {
            return;
        }
        Display display = getWindowManager().getDefaultDisplay();
        Display.Mode[] modes = display.getSupportedModes();
        float maxRefresh = display.getRefreshRate();
        for (Display.Mode mode : modes) {
            if (mode.getRefreshRate() > maxRefresh) {
                maxRefresh = mode.getRefreshRate();
            }
        }
        WindowManager.LayoutParams attrs = getWindow().getAttributes();
        attrs.preferredRefreshRate = maxRefresh;
        getWindow().setAttributes(attrs);
    }
}
