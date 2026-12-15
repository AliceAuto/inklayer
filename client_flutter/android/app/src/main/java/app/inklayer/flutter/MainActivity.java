package app.inklayer.flutter;

import android.content.Intent;
import android.database.Cursor;
import android.net.Uri;
import android.os.Build;
import android.os.Bundle;
import android.provider.OpenableColumns;
import android.view.Display;
import android.view.ViewGroup;
import android.view.WindowManager;

import java.io.File;
import java.io.FileOutputStream;
import java.io.InputStream;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.UUID;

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
    private static final String PDF_CHANNEL =
            "app.inklayer.flutter/pdf";

    private MethodChannel deepLinkChannel;
    private MethodChannel inkOverlayChannel;
    private MethodChannel pdfChannel;
    private NativeInkOverlayView inkOverlayView;
    private String pendingLink;
    private Map<String, String> pendingPdf;

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        pendingLink = extractLink(getIntent());
        pendingPdf = extractPdf(getIntent());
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
        pdfChannel = new MethodChannel(
                flutterEngine.getDartExecutor().getBinaryMessenger(),
                PDF_CHANNEL);
        pdfChannel.setMethodCallHandler((call, result) -> {
            if ("getInitialPdf".equals(call.method)) {
                Map<String, String> pdf = pendingPdf;
                pendingPdf = null;
                result.success(pdf);
            } else {
                result.notImplemented();
            }
        });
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
        if (link != null) {
            pendingLink = link;
            if (deepLinkChannel != null) {
                deepLinkChannel.invokeMethod("link", link);
            }
        }
        Map<String, String> pdf = extractPdf(intent);
        if (pdf != null) {
            pendingPdf = pdf;
            if (pdfChannel != null) {
                pdfChannel.invokeMethod("pdf", pdf);
            }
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
        if (data == null) {
            return null;
        }
        String scheme = data.getScheme();
        if (scheme == null) {
            return null;
        }
        if (!"inklayer".equalsIgnoreCase(scheme)
                && !"vesselpdf".equalsIgnoreCase(scheme)) {
            return null;
        }
        return data.toString();
    }

    /**
     * Copies an inbound PDF (VIEW or SEND) into the app cache so Dart can
     * upload it through the normal managed-import API.
     */
    private Map<String, String> extractPdf(Intent intent) {
        if (intent == null) {
            return null;
        }
        Uri uri = null;
        String action = intent.getAction();
        if (Intent.ACTION_VIEW.equals(action)) {
            uri = intent.getData();
        } else if (Intent.ACTION_SEND.equals(action)) {
            Object extra;
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                extra = intent.getParcelableExtra(Intent.EXTRA_STREAM, Uri.class);
            } else {
                extra = intent.getParcelableExtra(Intent.EXTRA_STREAM);
            }
            if (extra instanceof Uri) {
                uri = (Uri) extra;
            }
        }
        if (uri == null) {
            return null;
        }
        String scheme = uri.getScheme();
        if (scheme == null
                || "inklayer".equalsIgnoreCase(scheme)
                || "vesselpdf".equalsIgnoreCase(scheme)) {
            return null;
        }
        String mime = intent.getType();
        if (mime == null) {
            try {
                mime = getContentResolver().getType(uri);
            } catch (Exception ignored) {
                // Fall through to the display-name check.
            }
        }
        String name = queryDisplayName(uri);
        boolean looksPdf = (name != null && name.toLowerCase().endsWith(".pdf"))
                || (mime != null && mime.toLowerCase().contains("pdf"));
        if (!looksPdf) {
            return null;
        }
        if (name == null || name.trim().isEmpty()) {
            String last = uri.getLastPathSegment();
            name = last == null || last.trim().isEmpty() ? "import.pdf" : last;
        }
        if (!name.toLowerCase().endsWith(".pdf")) {
            name = name + ".pdf";
        }
        File dir = new File(getCacheDir(), "incoming");
        if (!dir.exists() && !dir.mkdirs()) {
            return null;
        }
        File target = new File(dir, "pdf-" + UUID.randomUUID() + ".pdf");
        try (InputStream in = getContentResolver().openInputStream(uri);
             FileOutputStream out = new FileOutputStream(target)) {
            if (in == null) {
                return null;
            }
            byte[] buffer = new byte[64 * 1024];
            int read;
            while ((read = in.read(buffer)) > 0) {
                out.write(buffer, 0, read);
            }
        } catch (Exception error) {
            //noinspection ResultOfMethodCallIgnored
            target.delete();
            return null;
        }
        Map<String, String> result = new HashMap<>();
        result.put("path", target.getAbsolutePath());
        result.put("name", name);
        return result;
    }

    private String queryDisplayName(Uri uri) {
        try (Cursor cursor = getContentResolver().query(
                uri,
                new String[]{OpenableColumns.DISPLAY_NAME},
                null,
                null,
                null)) {
            if (cursor != null && cursor.moveToFirst()) {
                int index = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME);
                if (index >= 0) {
                    return cursor.getString(index);
                }
            }
        } catch (Exception ignored) {
            // Some providers do not expose a display name.
        }
        return null;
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
