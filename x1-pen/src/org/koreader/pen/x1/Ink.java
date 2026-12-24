package org.koreader.pen.x1;

import android.app.Activity;
import android.app.Application;
import android.graphics.Bitmap;
import android.graphics.Canvas;
import android.graphics.ColorMatrixColorFilter;
import android.graphics.Paint;
import android.graphics.PorterDuff;
import android.graphics.PorterDuffXfermode;
import android.graphics.Rect;
import android.os.Bundle;
import android.os.Handler;
import android.os.HandlerThread;
import android.os.Process;
import android.os.SystemClock;
import android.util.Log;
import android.view.Surface;
import android.view.View;
import android.view.ViewTreeObserver;

import com.xrz.HandwrittenClient;

import xrz.framework.manager.XrzEinkManager;

import java.io.FileOutputStream;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.util.ArrayList;
import java.util.Collections;
import java.util.List;
import java.util.Locale;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;

/**
 * Live ink over KOReader's window. The vendor's ink service shows its own
 * opaque canvas on the panel, so that canvas has to hold KOReader's page; Lua
 * hands over every rect it refreshes.
 *
 * Threads: the link thread reads packets, the ink thread filters and draws,
 * Lua's thread copies the page and collects strokes. `lock` guards the canvas
 * and the strokes. inValidate() can sleep, so it only runs on the ink thread
 * and never under the lock.
 */
final class Ink implements PenLink.Listener, Application.ActivityLifecycleCallbacks,
        View.OnLayoutChangeListener, ViewTreeObserver.OnWindowFocusChangeListener {

    static final int MODE_INK = 1029;      // fastest, black on white
    static final int MODE_RUB = 1030;      // same, for erasing
    static final int MODE_GREY = 132;      // full greys, and only pixels that differ from the panel change
    static final int MODE_CLEAN = 1201;    // re-draws an area with full greys

    // Refresh modes of KOReader's window. The compositor skips a frame of a window with the
    // second one; the service's own flag (0x404b2) still lets a frame through that was
    // drawn without the GPU, and KOReader's all are.
    private static final int WINDOW_NORMAL = 0x400b2, WINDOW_HELD = 0x504b2;

    static final int SHOW_NOTHING = 0, SHOW_POLLED = 1, SHOW_RUB = 2, SHOW_LATER = 3;

    // Byte offsets in `state`
    static final int S_PENDING = 0;        // int: poll() has something
    static final int S_DOWN = 4;           // int: pen is touching
    static final int S_NEAR_MS = 8;        // long: uptime when the pen was last in range
    static final int S_NEED_PAGE = 16;     // int: the canvas needs the whole page
    static final int S_LINK = 20;          // int: 1 = the daemon is connected
    static final int S_LIVE = 24;          // int: 1 = the vendor's canvas is connected
    static final int S_BUSY = 28;          // int: live ink that poll() has not handed out yet
    static final int S_INK_MS = 32;        // long: uptime when ink last touched the page, 0 after a tap on a toolbar

    private static final float STEP_PX = 1.5f;
    /** The compositor needs this long to put a posted frame on the panel. */
    private static final int POST_MS = 120;
    private static final int CLEAN_MS = 400;
    // Fast ink goes to the panel behind Android's back. When any window redraws, Android
    // repaints the whole panel from the last frames posted, and newer ink vanishes. So
    // everything changed is shown again after a pause. The panel cannot draw new ink
    // there for half a second, so without a known repaint this waits for the pen to go.
    private static final int REPAIR_MS = 1000, REPAINT_MS = 400, RESTING_MS = 4000;
    private static final int STRIP_ROWS = 256;

    final ByteBuffer state = ByteBuffer.allocateDirect(64).order(ByteOrder.nativeOrder());

    private final Activity activity;
    private final View view;
    private final HandlerThread thread;
    private final Handler ink;
    private final Object lock = new Object();

    // --- Lua and main threads, under `this` ---
    private boolean wanted, suspended, paused, destroyed, running;
    private PenLink link;

    private volatile boolean focused = true;
    private volatile PenLink current;               // packets of any other link are stale

    // --- under `lock` ---
    private HandwrittenClient client;
    private final XrzEinkManager eink = new XrzEinkManager();
    private boolean pageReady, normalOn;
    private int rotation = Surface.ROTATION_0, winX, winY, winW, winH;
    private final List<Path> finished = new ArrayList<>();
    private Path cur;                                // being drawn
    private Path tool = new Path(Path.INK, Path.FOUNTAIN, 5, 1, 0);
    private Rect[] exclude = {};
    private long lastPostMs;
    private final Rect polledInk = new Rect(), polledRub = new Rect();
    private boolean polledMarker;
    private final Rect fresh = new Rect();           // changed since the panel was last made to match the canvas
    private volatile boolean repainted;             // KOReader's window redrew since then
    private final Rect erased = new Rect();          // shown fast, not yet with full greys
    private Bitmap strip;
    private final Paint copy = new Paint(), line = new Paint();
    private ColorMatrixColorFilter invert;

    // --- ink thread only ---
    private final PenFilter filter = new PenFilter(new PenFilter.Config(), new Pen());
    private final PenSample sample = new PenSample();
    private long packets, shows, lagSumUs, lagMaxUs;
    private long sampleUs, downMs, repairs;

    Ink(Activity a) throws InterruptedException {
        activity = a;
        view = a.getWindow().getDecorView();
        copy.setXfermode(new PorterDuffXfermode(PorterDuff.Mode.SRC));
        line.setStyle(Paint.Style.STROKE);
        line.setStrokeCap(Paint.Cap.ROUND);
        line.setAntiAlias(false);
        thread = new HandlerThread("x1pen-ink", Process.THREAD_PRIORITY_URGENT_DISPLAY);
        thread.start();
        ink = new Handler(thread.getLooper());
        a.getApplication().registerActivityLifecycleCallbacks(this);
        a.runOnUiThread(() -> {
            view.addOnLayoutChangeListener(this);
            view.getViewTreeObserver().addOnWindowFocusChangeListener(this);
            focused = view.hasWindowFocus();
        });
    }

    // ---- lifecycle ----

    /** Returns false, and stays off, when the pen daemon does not answer. */
    boolean start() {
        PenLink l;
        synchronized (this) {
            if (destroyed) return false;
            wanted = true;
            update();
            l = link;
        }
        if (l == null || l.awaitFirstTry()) return true;      // null: suspended for now
        stop();
        return false;
    }

    synchronized void stop() {
        wanted = false;
        update();
    }

    synchronized void setSuspended(boolean on) {
        suspended = on;
        update();
    }

    synchronized void destroy() {
        if (destroyed) return;
        destroyed = true;
        wanted = false;
        update();
        activity.getApplication().unregisterActivityLifecycleCallbacks(this);
        activity.runOnUiThread(() -> {
            view.removeOnLayoutChangeListener(this);
            view.getViewTreeObserver().removeOnWindowFocusChangeListener(this);
        });
        thread.quitSafely();
    }

    /** Holds the pen daemon and the ink service only while inking is on and KOReader is in front. */
    private void update() {
        boolean run = wanted && !suspended && !paused && !destroyed;
        if (run == running) return;
        running = run;
        if (run) {
            link = new PenLink(this);
            current = link;
            ink.post(this::connect);
            link.start();
        } else {
            current = null;
            link.close();
            link = null;
            state.putInt(S_LINK, 0);
            CountDownLatch done = new CountDownLatch(1);
            ink.post(() -> {
                try {
                    filter.reset();
                    disconnect();
                } finally {
                    done.countDown();
                }
            });
            try {
                // The next page KOReader posts must not find the panel still held.
                if (!done.await(2, TimeUnit.SECONDS)) Log.w(Bridge.TAG, "ink thread is stuck");
            } catch (InterruptedException e) {
                Thread.currentThread().interrupt();
            }
        }
    }

    private void connect() {
        synchronized (lock) {
            if (client != null || current == null) return;
            try {
                client = new HandwrittenClient(activity);
                client.bindView(view);
                normalOn = true;
                client.setNormalCommitEnable(true);         // bindView turned it off
                if (!client.connect(view.getWidth(), view.getHeight())) throw new IllegalStateException("refused");
                client.setInputEnabled(false);              // we read the pen ourselves
                client.setBlendEnabled(false);
                client.setOverlayEnabled(false);
                client.setAutoCleanControlEnabled(true);
                place();
                state.putInt(S_LIVE, 1);
                Log.i(Bridge.TAG, "ink service " + client.getVersion() + ", window " + winW + "x" + winH
                        + " at " + winX + "," + winY + ", rotation " + rotation);
            } catch (Throwable t) {                         // vendor code: also linkage errors
                Log.w(Bridge.TAG, "fast ink unavailable", t);
                disconnect();
                place();                                    // coordinates are still needed
            }
        }
    }

    private void disconnect() {
        synchronized (lock) {
            state.putInt(S_LIVE, 0);
            state.putInt(S_NEED_PAGE, 0);
            pageReady = false;
            polledInk.setEmpty();
            polledRub.setEmpty();
            erased.setEmpty();
            fresh.setEmpty();
            strip = null;
            if (client == null) return;
            try {
                client.setAutoCleanControlEnabled(false);
                client.disconnect();
            } catch (Throwable t) {
                Log.w(Bridge.TAG, "disconnect", t);
            }
            try {
                if (!normalOn) eink.setRefreshModeByView(view, WINDOW_NORMAL);
                client.unBindView();
            } catch (Throwable t) {
                Log.w(Bridge.TAG, "unbind", t);
            }
            client = null;
            normalOn = true;
        }
    }

    /** Where the window is and how the display is turned. Under `lock`. */
    private void place() {
        int[] at = new int[2];
        view.getLocationOnScreen(at);
        winX = at[0];
        winY = at[1];
        winW = view.getWidth();
        winH = view.getHeight();
        rotation = view.getDisplay() == null ? Surface.ROTATION_0 : view.getDisplay().getRotation();
        pageReady = false;
        fresh.setEmpty();
        if (client == null) return;
        client.updateRotation();
        if (!client.updateLayout()) Log.w(Bridge.TAG, "layout rejected: " + winW + "x" + winH + ", rotation " + rotation);
        state.putInt(S_NEED_PAGE, 1);
    }

    @Override public void onLayoutChange(View v, int l, int t, int r, int b, int ol, int ot, int or, int ob) {
        if (destroyed) return;
        ink.post(() -> {
            if (current == null) return;
            filter.reset();
            synchronized (lock) {
                place();
            }
        });
    }

    @Override public void onWindowFocusChanged(boolean on) {
        focused = on;                       // notification shade or a system dialog is over the page
        if (destroyed) return;
        if (on) repairAfter(REPAINT_MS, true);
        else ink.post(filter::reset);
    }

    @Override public void onActivityPaused(Activity a) {
        if (a == activity) setPaused(true);
    }

    @Override public void onActivityResumed(Activity a) {
        if (a == activity) setPaused(false);
    }

    @Override public void onActivityDestroyed(Activity a) {
        if (a == activity) destroy();
    }

    private synchronized void setPaused(boolean on) {
        paused = on;
        update();
    }

    @Override public void onActivityCreated(Activity a, Bundle b) { }
    @Override public void onActivityStarted(Activity a) { }
    @Override public void onActivityStopped(Activity a) { }
    @Override public void onActivitySaveInstanceState(Activity a, Bundle b) { }

    // ---- settings, Lua's thread ----

    void setPen(int what, int kind, float width, float weight, int grey) {
        synchronized (lock) {
            tool = new Path(what, kind, width, weight, Math.max(0, Math.min(255, grey)));
        }
    }

    void setExclude(String rects) {
        List<Rect> r = new ArrayList<>();
        for (String s : rects.split(";")) {
            String[] v = s.split(",");
            if (v.length != 4) continue;
            int x = Integer.parseInt(v[0]), y = Integer.parseInt(v[1]);
            r.add(new Rect(x, y, x + Integer.parseInt(v[2]), y + Integer.parseInt(v[3])));
        }
        synchronized (lock) {
            exclude = r.toArray(new Rect[0]);
        }
    }

    // ---- pen ----

    @Override public void onPackets(byte[] buf, int len) {
        if (Thread.currentThread() != current) return;
        // Tell Lua's touch filter straight away; drawing waits its turn.
        PenSample s = new PenSample();
        for (int o = 0; o < len; o += PenSample.RECORD_BYTES) {
            if (s.decode(buf, o) && s.inRange) state.putLong(S_NEAR_MS, s.tUs / 1000);
        }
        ink.post(() -> {
            if (current == null) return;
            for (int o = 0; o < len; o += PenSample.RECORD_BYTES) {
                if (sample.decode(buf, o)) pen(sample);
            }
        });
    }

    @Override public void onLink(boolean up) {
        if (Thread.currentThread() != current) return;
        state.putInt(S_LINK, up ? 1 : 0);
        ink.post(filter::reset);
    }

    private void pen(PenSample s) {
        packets++;
        if (!focused) return;
        sampleUs = s.tUs;
        toWindow(s);
        if (s.tip) downMs = s.tUs / 1000;
        filter.feed(s);
        ink.removeCallbacks(tick);
        int wait = filter.pendingMs();
        if (wait >= 0) ink.postDelayed(tick, wait);
    }

    private final Runnable tick = () -> filter.tick(SystemClock.uptimeMillis() * 1000);

    /** Packets are in portrait panel pixels, whatever the rotation. */
    private void toWindow(PenSample s) {
        float x = s.x, y = s.y;
        switch (rotation) {
            case Surface.ROTATION_90:
                s.x = y;
                s.y = 1680 - x;
                break;
            case Surface.ROTATION_180:
                s.x = 1680 - x;
                s.y = 2240 - y;
                break;
            case Surface.ROTATION_270:
                s.x = 2240 - y;
                s.y = x;
                break;
        }
        s.x -= winX;
        s.y -= winY;
    }

    private boolean blocked(float x, float y) {
        if (x < 0 || y < 0 || x >= winW || y >= winH) return true;
        for (Rect r : exclude) if (r.contains((int) x, (int) y)) return true;
        return false;
    }

    /** Draws and stores what the filter decides. Ink thread. */
    private final class Pen implements PenFilter.Listener {
        private boolean rubber;
        private float lastX, lastY, lastP;

        @Override public void onPenDown(float x, float y, float p, boolean eraser) {
            state.putInt(S_DOWN, 1);
            rubber = eraser;
            step(x, y, p);
        }

        @Override public void onPenMove(float x, float y, float p) { step(x, y, p); }

        @Override public void onPenUp() {
            state.putInt(S_DOWN, 0);
            repairAfter(repainted ? REPAINT_MS : REPAIR_MS, false);
            // The last sample may have been skipped for being close to the one before.
            Rect area = null;
            synchronized (lock) {
                if (cur != null && cur.distance(lastX, lastY) > 0.3f) area = extend(lastX, lastY, lastP);
                finish();
            }
            show(area, MODE_INK);
        }

        private void step(float x, float y, float p) {
            Rect area;
            synchronized (lock) {
                lastX = x;
                lastY = y;
                lastP = p;
                if (blocked(x, y)) {            // a stroke ends at a toolbar and may go on behind it
                    finish();
                    state.putLong(S_INK_MS, 0);
                    return;
                }
                if (cur == null) {
                    cur = rubber ? new Path(Path.ERASE, 0, tool.what == Path.ERASE ? tool.width : 0, 1, 0)
                            : new Path(tool.what, tool.kind, tool.width, tool.weight, tool.grey);
                    state.putInt(S_BUSY, 1);
                } else if (cur.distance(x, y) < STEP_PX) {
                    return;
                }
                area = extend(x, y, p);
                if (cur.what == Path.INK) state.putLong(S_INK_MS, sampleUs / 1000);
            }
            show(area, MODE_INK);
        }
    }

    private void repairAfter(int ms, boolean known) {
        if (known) repainted = true;
        ink.removeCallbacks(repair);
        ink.postDelayed(repair, ms);
    }

    private final Runnable repair = this::repair;

    private void repair() {
        Rect area;
        synchronized (lock) {
            // Lifting the pen, or closing what covers the page, schedules it again.
            if (fresh.isEmpty()) repainted = false;
            if (fresh.isEmpty() || state.getInt(S_DOWN) != 0 || !focused) return;
            long now = SystemClock.uptimeMillis();
            boolean near = now - state.getLong(S_NEAR_MS) < 300;
            if (!repainted && near && now - downMs < RESTING_MS) {
                ink.postDelayed(repair, 200);
                return;
            }
            repainted = false;
            area = new Rect(fresh);
            fresh.setEmpty();
        }
        repairs++;
        show(area, MODE_GREY);
    }

    /** Adds a point and draws up to it. Under `lock`. Returns what changed on the canvas. */
    private Rect extend(float x, float y, float p) {
        cur.add(x, y, p);
        if (cur.what == Path.ERASE) {
            state.putInt(S_PENDING, 1);         // its path goes out while it moves
            return null;
        }
        if (client == null || !pageReady) return null;
        Canvas c = client.getCanvas();
        c.save();
        for (Rect r : exclude) c.clipOutRect(r);
        Rect area = piece(c, cur, cur.n - 1);
        c.restore();
        return area;
    }

    private void finish() {
        if (cur == null) return;
        if (cur.n > cur.old) {
            finished.add(cur);
            state.putInt(S_PENDING, 1);
        }
        cur = null;
    }

    /** Draws the piece of a stroke that ends at point i, as the plugin's renderer does. */
    private Rect piece(Canvas c, Path s, int i) {
        boolean lasso = s.what == Path.LASSO;
        float x = s.p[3 * i], y = s.p[3 * i + 1], w = lasso ? 2 : s.widthAt(i);
        float x0 = x, y0 = y;
        if (i > 0) {
            x0 = s.p[3 * i - 3];
            y0 = s.p[3 * i - 2];
            if (!lasso) w = (w + s.widthAt(i - 1)) / 2;
        }
        int g = lasso ? 0 : s.grey;
        line.setColor(0xFF000000 | g << 16 | g << 8 | g);
        line.setStrokeWidth(w);
        // Darken, not multiply: the round ends of neighbouring pieces overlap.
        line.setXfermode(s.kind == Path.HIGHLIGHTER && !lasso ? DARKEN : null);
        if (x0 == x && y0 == y) c.drawPoint(x, y, line);
        else c.drawLine(x0, y0, x, y, line);
        int m = (int) Math.ceil(w / 2) + 2;
        Rect area = new Rect((int) Math.min(x0, x) - m, (int) Math.min(y0, y) - m,
                (int) Math.max(x0, x) + m + 1, (int) Math.max(y0, y) + m + 1);
        return area.intersect(0, 0, winW, winH) ? area : null;
    }

    private static final PorterDuffXfermode DARKEN = new PorterDuffXfermode(PorterDuff.Mode.DARKEN);

    /** Fast erasing leaves traces; this follows once the eraser rests. */
    private final Runnable clean = this::cleanErased;

    private void cleanErased() {
        Rect all;
        synchronized (lock) {
            if (cur != null) {
                ink.postDelayed(clean, CLEAN_MS);
                return;
            }
            all = new Rect(erased);
            erased.setEmpty();
        }
        show(all, MODE_CLEAN);
    }

    /** Sends a canvas area to the panel. Ink thread, without the lock. */
    private void show(Rect area, int mode) {
        if (area == null || area.isEmpty()) return;
        HandwrittenClient c;
        synchronized (lock) {
            c = client;
            if (c == null || !pageReady) return;
            holdNormal();
            if (mode == MODE_INK || mode == MODE_RUB) fresh.union(area);
        }
        try {
            c.inValidate(area, mode);
        } catch (Throwable t) {
            Log.w(Bridge.TAG, "inValidate", t);
        }
        if (mode == MODE_INK) {
            long lag = System.nanoTime() / 1000 - sampleUs;     // same clock
            shows++;
            lagSumUs += lag;
            lagMaxUs = Math.max(lagMaxUs, lag);
        }
    }

    // ---- the page ----

    /** While normal frames are held back, KOReader's own copy of the ink cannot redraw the panel. Under `lock`. */
    private void holdNormal() {
        // A page KOReader posted a moment ago still has to reach the panel.
        if (!normalOn || SystemClock.uptimeMillis() - lastPostMs < POST_MS) return;
        normalOn = false;
        eink.setRefreshModeByView(view, WINDOW_HELD);
    }

    void beforePost(boolean quiet) {
        synchronized (lock) {
            if (client == null) return;
            if (quiet) {
                holdNormal();
                return;
            }
            lastPostMs = SystemClock.uptimeMillis();
            if (!normalOn) {
                normalOn = true;
                eink.setRefreshModeByView(view, WINDOW_NORMAL);
            }
        }
        repairAfter(REPAINT_MS, true);
    }

    boolean page(ByteBuffer pixels, int stride, int w, int h, boolean inverse,
                 int x, int y, int rw, int rh, int show) {
        Rect area = new Rect(x, y, x + rw, y + rh), again = new Rect();
        int mode;
        synchronized (lock) {
            if (client == null) return false;
            if (w != winW || h != winH || !pageReady) {
                if (w != winW || h != winH) {               // in the middle of a rotation
                    state.putInt(S_NEED_PAGE, 1);
                    return false;
                }
                area.set(0, 0, w, h);
            }
            if (!area.intersect(0, 0, w, h)) return true;
            copyPixels(pixels, stride, h, inverse, area);
            if (area.width() == w && area.height() == h) {
                pageReady = true;
                state.putInt(S_NEED_PAGE, 0);
                if (show == SHOW_NOTHING) fresh.setEmpty();      // KOReader refreshes all of it
            }
            if (show == SHOW_LATER) fresh.union(area);
            redrawLive(area, again);
            boolean rub = show == SHOW_RUB || show == SHOW_POLLED && Rect.intersects(polledRub, area);
            boolean ours = show == SHOW_POLLED && Rect.intersects(polledInk, area);
            // Other greys wait for the repair: showing them now would block the pen's next line.
            mode = rub ? MODE_RUB : ours && polledMarker ? MODE_GREY : 0;
            if (rub) erased.union(area);
            if (show == SHOW_POLLED || area.contains(polledInk)) {
                polledInk.setEmpty();
                polledRub.setEmpty();
                polledMarker = false;
            }
            if (show == SHOW_POLLED && !rub && !ours) return false;     // nothing of ours was there
        }
        if (show == SHOW_LATER) repairAfter(REPAIR_MS, false);
        if (mode != 0) {
            ink.post(() -> show(area, mode));
            if (mode == MODE_RUB) {
                ink.removeCallbacks(clean);
                ink.postDelayed(clean, CLEAN_MS);
            }
        } else if (show == SHOW_NOTHING && !again.isEmpty()) {
            // KOReader's frame covers this ink on the panel, and blocks the area until it is done.
            ink.postDelayed(() -> show(again, MODE_INK), REPAINT_MS + 50);
        }
        return true;
    }

    /** Copies whole rows into a strip bitmap and draws the wanted columns. Under `lock`. */
    private void copyPixels(ByteBuffer pixels, int stride, int rows, boolean inverse, Rect area) {
        int across = stride / 4;
        if (strip == null || strip.getWidth() != across) {
            strip = Bitmap.createBitmap(across, STRIP_ROWS, Bitmap.Config.ARGB_8888);
            strip.setHasAlpha(false);
        }
        if (inverse && invert == null) {
            invert = new ColorMatrixColorFilter(new float[] {
                -1, 0, 0, 0, 255, 0, -1, 0, 0, 255, 0, 0, -1, 0, 255, 0, 0, 0, 1, 0 });
        }
        copy.setColorFilter(inverse ? invert : null);
        Canvas c = client.getCanvas();
        for (int y = area.top, n; y < area.bottom; y += n) {
            // The bitmap wants a full strip of bytes, also at the bottom of the page.
            int first = Math.max(0, Math.min(y, rows - STRIP_ROWS));
            int skip = y - first;
            n = Math.min(STRIP_ROWS - skip, area.bottom - y);
            pixels.clear();
            pixels.position(first * stride);
            strip.copyPixelsFromBuffer(pixels);
            c.drawBitmap(strip, new Rect(area.left, skip, area.right, skip + n),
                    new Rect(area.left, y, area.right, y + n), copy);
        }
    }

    /** Ink that Lua has not collected yet is not in its page: draw it again. Under `lock`. */
    private void redrawLive(Rect area, Rect drawn) {
        Canvas c = client.getCanvas();
        c.save();
        c.clipRect(area);
        for (Rect r : exclude) c.clipOutRect(r);
        List<Path> all = new ArrayList<>(finished);
        if (cur != null) all.add(cur);
        for (Path s : all) {
            if (s.what == Path.ERASE || s.n == 0) continue;
            Rect box = box(s);
            if (!box.intersect(area)) continue;
            for (int i = 0; i < s.n; i++) piece(c, s, i);
            drawn.union(box);
        }
        c.restore();
    }

    private static Rect box(Path s) {
        int m = (int) Math.ceil(s.widest / 2) + 3;
        return new Rect((int) s.left - m, (int) s.top - m, (int) s.right + m + 1, (int) s.bottom + m + 1);
    }

    // ---- strokes to Lua ----

    String poll() {
        List<Path> out;
        synchronized (lock) {
            state.putInt(S_PENDING, 0);
            if (cur != null && cur.what == Path.ERASE && cur.n > cur.old) {
                Path rest = new Path(Path.ERASE, 0, cur.width, 1, 0);
                int k = 3 * cur.n - 3;
                rest.add(cur.p[k], cur.p[k + 1], cur.p[k + 2]);
                rest.old = 1;
                finished.add(cur);
                cur = rest;
            }
            if (finished.isEmpty()) return "";
            out = new ArrayList<>(finished);
            finished.clear();
            state.putInt(S_BUSY, cur == null ? 0 : 1);
            for (Path s : out) {
                if (s.what == Path.ERASE) {
                    Rect b = box(s);
                    b.inset((int) -s.width, (int) -s.width);
                    polledRub.union(b);
                } else {
                    polledInk.union(box(s));
                    if (s.what == Path.INK && s.kind == Path.HIGHLIGHTER) polledMarker = true;
                }
            }
        }
        StringBuilder b = new StringBuilder("{");
        for (Path s : out) {
            if (b.length() > 1) b.append(',');
            s.toLua(b);
        }
        return b.append('}').toString();
    }

    // ---- tests ----

    String debug(String png) throws Exception {
        CountDownLatch done = new CountDownLatch(1);
        String[] r = { "" };
        ink.post(() -> {
            r[0] = String.format(Locale.ROOT,
                    "link=%d live=%d page=%b normal=%b packets=%d shows=%d lag_avg_us=%d lag_max_us=%d repairs=%d filled=%d window=%dx%d+%d+%d rotation=%d focus=%b",
                    state.getInt(S_LINK), state.getInt(S_LIVE), pageReady, normalOn, packets, shows,
                    shows == 0 ? 0 : lagSumUs / shows, lagMaxUs, repairs, filter.stats.filled, winW, winH, winX, winY, rotation, focused);
            packets = shows = lagSumUs = lagMaxUs = repairs = 0;
            done.countDown();
        });
        done.await(2, TimeUnit.SECONDS);
        if (png == null || png.isEmpty()) return r[0];
        return r[0] + " dump=" + dump(png);
    }

    /** The canvas cannot be read back through the API; its buffer can, through the vendor's own bitmap. */
    private String dump(String png) throws Exception {
        synchronized (lock) {
            if (client == null) return "no canvas";
            java.lang.reflect.Field f = HandwrittenClient.class.getDeclaredField("mBufferInfo");
            f.setAccessible(true);
            Object info = f.get(client);
            java.io.FileDescriptor fd = (java.io.FileDescriptor) info.getClass().getMethod("getFd").invoke(info);
            long size = 1680L * 2240 * 4;
            long at = android.system.Os.mmap(0, size, android.system.OsConstants.PROT_READ,
                    android.system.OsConstants.MAP_SHARED, fd, 0);
            java.lang.reflect.Method peek = Class.forName("libcore.io.Memory")
                    .getMethod("peekByteArray", long.class, byte[].class, int.class, int.class);
            byte[] b = new byte[(int) size];
            peek.invoke(null, at, b, 0, b.length);
            android.system.Os.munmap(at, size);
            boolean wide = client.getPhyRotation() == 90 || client.getPhyRotation() == 270;
            int w = wide ? winH : winW, h = wide ? winW : winH;
            Bitmap m = Bitmap.createBitmap(w, h, Bitmap.Config.ARGB_8888);
            m.copyPixelsFromBuffer(ByteBuffer.wrap(b));
            try (FileOutputStream o = new FileOutputStream(png)) {
                m.compress(Bitmap.CompressFormat.PNG, 100, o);
            }
            return w + "x" + h + ", panel rotation " + client.getPhyRotation();
        }
    }
}
