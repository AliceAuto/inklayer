package app.inklayer.flutter;

import android.content.Intent;
import android.net.Uri;
import android.os.Build;
import android.os.Bundle;
import android.view.Display;
import android.view.ViewGroup;
import android.view.WindowManager;

import java.util.List;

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
    private static final String INK_OVERLAY_CHANNEL =
            "app.inklayer.flutter/ink_overlay";

    private MethodChannel deepLinkChannel;
    private MethodChannel inkOverlayChannel;
    private NativeInkOverlayView inkOverlayView;
    private String pendingLink;

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        pendingLink = extractLink(getIntent());
        super.onCreate(savedInstanceState);
        applyMaxRefreshRate();
        ensureOverlayAttached();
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

        inkOverlayChannel = new MethodChannel(
                flutterEngine.getDartExecutor().getBinaryMessenger(),
                INK_OVERLAY_CHANNEL);
        inkOverlayView = new NativeInkOverlayView(this, inkOverlayChannel);
        inkOverlayChannel.setMethodCallHandler((call, result) -> {
            if ("configure".equals(call.method)) {
                boolean enabled = Boolean.TRUE.equals(call.argument("enabled"));
                @SuppressWarnings("unchecked")
                List<Double> matrix = call.argument("matrix");
                @SuppressWarnings("unchecked")
                List<Double> rect = call.argument("rect");
                Integer color = call.argument("color");
                Double width = call.argument("width");
                Double pressureExponent = call.argument("pressureExponent");
                Double pressureGain = call.argument("pressureGain");
                inkOverlayView.configure(
                        enabled, matrix, rect, color, width, pressureExponent, pressureGain);
                result.success(null);
            } else if ("cancel".equals(call.method)) {
                inkOverlayView.cancelStroke();
                result.success(null);
            } else {
                result.notImplemented();
            }
        });
        ensureOverlayAttached();
    }

    private void ensureOverlayAttached() {
        if (inkOverlayView == null) {
            return;
        }
        ViewGroup content = findViewById(android.R.id.content);
        if (content == null) {
            return;
        }
        if (inkOverlayView.getParent() == null) {
            content.addView(
                    inkOverlayView,
                    new ViewGroup.LayoutParams(
                            ViewGroup.LayoutParams.MATCH_PARENT,
                            ViewGroup.LayoutParams.MATCH_PARENT));
        }
        content.bringChildToFront(inkOverlayView);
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
