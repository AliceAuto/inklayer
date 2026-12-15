package app.inklayer.flutter;

import android.content.Context;
import android.graphics.Canvas;
import android.graphics.Color;
import android.graphics.Matrix;
import android.graphics.Paint;
import android.graphics.Path;
import android.view.MotionEvent;
import android.view.View;

import java.util.ArrayList;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.UUID;

import io.flutter.plugin.common.MethodChannel;

/**
 * Transparent native wet-ink overlay for Android.
 *
 * It sits above FlutterView, consumes stylus events inside the PDF canvas,
 * draws the growing stroke directly with the platform Canvas, and sends the
 * finalized stroke back to Dart in canonical PDF coordinates. Touch/mouse
 * events and stylus input outside the canvas are passed through to Flutter.
 */
public class NativeInkOverlayView extends View {
    // Pressure-space resolution of the wet stroke. The old value of 3 made a
    // live stroke visibly stepped; 16 is smooth and still only costs one path
    // per non-empty bucket.
    private static final int BUCKETS = 16;
    private static final int MAX_POINTS = 8192;
    // Pressure conditioning, mirrored from the Dart `PressureShaper`.
    private static final double PRESSURE_MIN_CUTOFF_HZ = 2.0;
    private static final double PRESSURE_SPEED_GAIN = 2.0;
    private static final double PRESSURE_SPEED_CUTOFF_HZ = 8.0;

    private final MethodChannel channel;
    private final Paint strokePaint = new Paint(Paint.ANTI_ALIAS_FLAG);
    private final Paint dotPaint = new Paint(Paint.ANTI_ALIAS_FLAG);
    private final Path[] paths = new Path[BUCKETS];
    private final ArrayList<Double> points = new ArrayList<>();
    private final Matrix drawMatrix = new Matrix();

    private boolean enabled = false;
    private boolean active = false;
    private int color = 0xff111827;
    private float width = 2.2f;
    private float canvasLeft = 0f;
    private float canvasTop = 0f;
    private float canvasRight = 0f;
    private float canvasBottom = 0f;

    // Canonical PDF -> overlay pixels: x' = a*x + c*y + e, y' = b*x + d*y + f.
    private float a = 1f, b = 0f, c = 0f, d = 1f, e = 0f, f = 0f;
    private double pressureExponent = 1.0;
    private double pressureGain = 1.0;

    private boolean hasPoint = false;
    private double lastX = 0, lastY = 0, lastP = 0.5, lastDrawP = 0.5;
    private float lastViewX = 0, lastViewY = 0;
    private double firstX = 0, firstY = 0, firstP = 0.5;
    private long downTimeMs = 0;
    private long lastLiveMs = 0;
    private long lastPressureTickMs = 0;
    private double pressureSpeed = 0;
    private String strokeId = "";

    public NativeInkOverlayView(Context context, MethodChannel channel) {
        super(context);
        this.channel = channel;
        setWillNotDraw(false);
        setBackgroundColor(Color.TRANSPARENT);
        setFocusable(false);
        setClickable(false);
        for (int index = 0; index < BUCKETS; index++) {
            paths[index] = new Path();
        }
        strokePaint.setStyle(Paint.Style.STROKE);
        strokePaint.setStrokeCap(Paint.Cap.ROUND);
        strokePaint.setStrokeJoin(Paint.Join.ROUND);
        strokePaint.setAntiAlias(true);
        dotPaint.setStyle(Paint.Style.FILL);
        dotPaint.setAntiAlias(true);
    }

    public void configure(
            boolean enabled,
            List<Double> matrix,
            List<Double> rect,
            Integer color,
            Double width,
            Double pressureExponent,
            Double pressureGain) {
        if (!enabled && active) {
            cancelStroke();
        }
        this.enabled = enabled;
        if (matrix != null && matrix.size() >= 6) {
            a = matrix.get(0).floatValue();
            b = matrix.get(1).floatValue();
            c = matrix.get(2).floatValue();
            d = matrix.get(3).floatValue();
            e = matrix.get(4).floatValue();
            f = matrix.get(5).floatValue();
        }
        if (rect != null && rect.size() >= 4) {
            canvasLeft = rect.get(0).floatValue();
            canvasTop = rect.get(1).floatValue();
            canvasRight = rect.get(2).floatValue();
            canvasBottom = rect.get(3).floatValue();
        }
        if (color != null) {
            this.color = color;
        }
        if (width != null) {
            this.width = Math.max(0.2f, width.floatValue());
        }
        if (pressureExponent != null && pressureExponent > 0.05 && pressureExponent < 4.0) {
            this.pressureExponent = pressureExponent;
        }
        if (pressureGain != null && pressureGain > 0.1 && pressureGain < 4.0) {
            this.pressureGain = pressureGain;
        }
        invalidate();
    }

    public void cancelStroke() {
        active = false;
        clearStroke();
        invalidate();
    }

    private void clearStroke() {
        for (Path path : paths) {
            path.reset();
        }
        points.clear();
        hasPoint = false;
        lastPressureTickMs = 0;
        pressureSpeed = 0;
    }

    /** Time-based one-euro filter; must match PressureShaper in Dart. */
    private double filterPressure(double raw, long eventTimeMs) {
        double value = Double.isFinite(raw) ? Math.max(0.0, Math.min(1.0, raw)) : 0.5;
        // A device that reports "no pressure" is drawn at the neutral 0.5,
        // matching the Flutter pointer path.
        if (!(value > 0)) {
            value = 0.5;
        }
        if (lastPressureTickMs == 0) {
            lastPressureTickMs = eventTimeMs;
            pressureSpeed = 0;
            lastP = value;
            return value;
        }
        final double rawDt = (eventTimeMs - lastPressureTickMs) / 1000.0;
        lastPressureTickMs = eventTimeMs;
        final double dt = Math.max(0.001, Math.min(0.064, rawDt));
        final double derivative = (value - lastP) / dt;
        final double speedAlpha =
                1.0 - Math.exp(-2.0 * Math.PI * PRESSURE_SPEED_CUTOFF_HZ * dt);
        pressureSpeed += speedAlpha * (derivative - pressureSpeed);
        final double cutoff =
                PRESSURE_MIN_CUTOFF_HZ + PRESSURE_SPEED_GAIN * Math.abs(pressureSpeed);
        final double alpha = 1.0 - Math.exp(-2.0 * Math.PI * cutoff * dt);
        lastP += alpha * (value - lastP);
        return lastP;
    }

    /** Gain contrast then curve; must match applyPressureContrast in Dart. */
    private double shapedPressure(double pressure) {
        final double p = Math.max(0.0, Math.min(1.0, pressure));
        final double weight = Math.max(-1.0, Math.min(1.0, pressureGain - 1.0));
        final double smooth = p * p * (3.0 - 2.0 * p);
        final double contrasted =
                Math.max(0.0, Math.min(1.0, p + weight * (smooth - p)));
        return Math.pow(contrasted, pressureExponent);
    }

    private boolean insideCanvas(float x, float y) {
        return x >= canvasLeft && x <= canvasRight && y >= canvasTop && y <= canvasBottom;
    }

    @Override
    public boolean onTouchEvent(MotionEvent event) {
        if (!enabled) {
            return false;
        }
        final int action = event.getActionMasked();
        final int toolType = event.getToolType(0);
        final boolean stylus = toolType == MotionEvent.TOOL_TYPE_STYLUS;

        if (action == MotionEvent.ACTION_DOWN) {
            if (!stylus) {
                // While a stylus stroke is active, swallow touches so a palm
                // cannot pan/zoom Flutter underneath.
                return active;
            }
            if (!insideCanvas(event.getX(), event.getY())) {
                return false;
            }
            active = true;
            clearStroke();
            downTimeMs = event.getEventTime();
            lastLiveMs = 0;
            strokeId = UUID.randomUUID().toString();
            appendSample(
                    event.getX(),
                    event.getY(),
                    event.getPressure(),
                    event.getEventTime());
            invalidate();
            return true;
        }

        if (!active) {
            return false;
        }

        if (action == MotionEvent.ACTION_MOVE) {
            if (!stylus) {
                return true;
            }
            final int history = event.getHistorySize();
            for (int index = 0; index < history; index++) {
                appendSample(
                        event.getHistoricalX(0, index),
                        event.getHistoricalY(0, index),
                        event.getHistoricalPressure(0, index),
                        event.getHistoricalEventTime(index));
            }
            appendSample(
                    event.getX(),
                    event.getY(),
                    event.getPressure(),
                    event.getEventTime());
            maybeSendLive(event.getEventTime());
            invalidate();
            return true;
        }

        if (action == MotionEvent.ACTION_UP) {
            if (stylus) {
                appendSample(
                        event.getX(),
                        event.getY(),
                        event.getPressure(),
                        event.getEventTime());
                finishStroke(true);
            } else {
                finishStroke(false);
            }
            return true;
        }

        if (action == MotionEvent.ACTION_CANCEL) {
            finishStroke(false);
            return true;
        }

        // Swallow secondary pointers while the pen is down.
        return action == MotionEvent.ACTION_POINTER_DOWN
                || action == MotionEvent.ACTION_POINTER_UP;
    }

    private void appendSample(float viewX, float viewY, float pressure, long eventTimeMs) {
        final float det = a * d - b * c;
        if (Math.abs(det) < 1e-6f) {
            return;
        }
        final float dx = viewX - e;
        final float dy = viewY - f;
        final double canonicalX = (d * dx - b * dy) / det;
        final double canonicalY = (-c * dx + a * dy) / det;
        if (!Double.isFinite(canonicalX) || !Double.isFinite(canonicalY)) {
            return;
        }
        final int t = (int) Math.max(0, Math.min(65535, eventTimeMs - downTimeMs));

        if (!hasPoint) {
            hasPoint = true;
            final double p = filterPressure(pressure, eventTimeMs);
            firstX = lastX = canonicalX;
            firstY = lastY = canonicalY;
            firstP = lastP = p;
            lastDrawP = shapedPressure(p);
            lastViewX = viewX;
            lastViewY = viewY;
            addFlatPoint(canonicalX, canonicalY, p, t);
            return;
        }
        final float ddxView = viewX - lastViewX;
        final float ddyView = viewY - lastViewY;
        if (ddxView * ddxView + ddyView * ddyView < 0.0625f) {
            return;
        }
        lastViewX = viewX;
        lastViewY = viewY;
        // Filter only accepted samples, matching the Flutter/Windows paths.
        final double p = filterPressure(pressure, eventTimeMs);
        final double drawP = shapedPressure(p);
        final double avgP = (lastDrawP + drawP) * 0.5;
        int bucket = (int) Math.floor(avgP * BUCKETS);
        if (bucket < 0) bucket = 0;
        if (bucket >= BUCKETS) bucket = BUCKETS - 1;
        final Path path = paths[bucket];
        path.moveTo((float) lastX, (float) lastY);
        path.lineTo((float) canonicalX, (float) canonicalY);
        addFlatPoint(canonicalX, canonicalY, p, t);
        lastX = canonicalX;
        lastY = canonicalY;
        lastP = p;
        lastDrawP = drawP;
    }

    private void addFlatPoint(double x, double y, double p, int t) {
        if (points.size() >= MAX_POINTS * 4) {
            return;
        }
        points.add(x);
        points.add(y);
        points.add(p);
        points.add((double) t);
    }

    private ArrayList<Double> liveSample() {
        final int count = points.size() / 4;
        if (count <= 384) {
            return new ArrayList<>(points);
        }
        final ArrayList<Double> out = new ArrayList<>(384 * 4);
        final double stride = (double) (count - 1) / 383.0;
        for (int index = 0; index < 383; index++) {
            final int source = (int) Math.floor(index * stride) * 4;
            out.add(points.get(source));
            out.add(points.get(source + 1));
            out.add(points.get(source + 2));
            out.add(points.get(source + 3));
        }
        final int last = (count - 1) * 4;
        out.add(points.get(last));
        out.add(points.get(last + 1));
        out.add(points.get(last + 2));
        out.add(points.get(last + 3));
        return out;
    }

    private void maybeSendLive(long eventTimeMs) {
        if (channel == null || !active || points.size() < 8) {
            return;
        }
        if (lastLiveMs != 0 && eventTimeMs - lastLiveMs < 50) {
            return;
        }
        lastLiveMs = eventTimeMs;
        final Map<String, Object> args = new HashMap<>();
        args.put("strokeId", strokeId);
        args.put("points", liveSample());
        channel.invokeMethod("liveStroke", args);
    }

    private void finishStroke(boolean commit) {
        if (commit && hasPoint && !points.isEmpty() && channel != null) {
            final Map<String, Object> args = new HashMap<>();
            args.put("strokeId", strokeId);
            args.put("points", new ArrayList<>(points));
            channel.invokeMethod("commitStroke", args);
        }
        active = false;
        clearStroke();
        invalidate();
    }

    @Override
    protected void onDraw(Canvas canvas) {
        super.onDraw(canvas);
        if (!hasPoint) {
            return;
        }
        drawMatrix.setValues(new float[] {
                a, c, e,
                b, d, f,
                0f, 0f, 1f
        });
        canvas.save();
        canvas.concat(drawMatrix);
        final int count = points.size() / 4;
        if (count <= 1) {
            dotPaint.setColor(color);
            final double curved = shapedPressure(firstP);
            final float radius = width * 0.5f * (0.2f + 0.8f * (float) curved);
            canvas.drawCircle((float) firstX, (float) firstY, radius, dotPaint);
        } else {
            strokePaint.setColor(color);
            for (int bucket = 0; bucket < BUCKETS; bucket++) {
                if (paths[bucket].isEmpty()) {
                    continue;
                }
                final float pressure = (bucket + 0.5f) / BUCKETS;
                strokePaint.setStrokeWidth(width * (0.2f + 0.8f * pressure));
                canvas.drawPath(paths[bucket], strokePaint);
            }
        }
        canvas.restore();
    }
}
