package org.koreader.pen.x1;

/**
 * Turns raw pen reports into clean strokes. Decides when the pen is really
 * touching, joins contact that flickers, fills the breaks in very light lines,
 * and smooths jitter without lag on fast strokes. Plain Java so it can be
 * tested on the PC.
 */
final class PenFilter {
    interface Listener {
        void onPenDown(float x, float y, float pressure, boolean eraser);
        void onPenMove(float x, float y, float pressure);
        void onPenUp();
    }

    static final class Config {
        /**
         * Contact lost for less than this, and close by, continues the same stroke.
         * Real handwriting lifts for as little as 17 ms between letters.
         * 0 joins nothing, and leaves the breaks in very light lines too.
         */
        int bridgeMs = 12;
        /** 0 = none, 1 = light, 2 = medium, 3 = strong. */
        int smoothing = 1;
        boolean barrelErases = true;
    }

    /** Counters for the tuning screen. */
    static final class Stats {
        int strokes, bridged, filled;
        int lightest = Integer.MAX_VALUE;   // lowest pressure seen in contact
    }

    /** Reports further apart than this in time and space cannot be one stroke. */
    private static final int LOST_MS = 80;
    private static final float LOST_PX = 60;
    /** A break can only be joined over this distance per millisecond of joining time. */
    private static final float BRIDGE_PX_PER_MS = 1;
    /**
     * Pressed very lightly, the pen reports no pressure for stretches of a line
     * while it still slides along the paper. Its position keeps coming, so when
     * contact returns further along the same straight line, the break is filled
     * with the path the pen really took. The limits are set from a recording:
     * light lines press 150..660 and normal writing 1400..3000, and between
     * letters the pen turns away from where the last stroke was heading.
     */
    private static final int FAINT = 700;
    private static final int FAINT_WINDOW_MS = 100;
    private static final int FILL_MS = 700;
    private static final float FILL_MIN_LINE_PX = 25, FILL_MAX_PX = 320;
    private static final float FILL_DETOUR = 1.08f, FILL_COS = 0.95f;   // 18 degrees
    private static final float HEADING_PX = 12;
    private static final int KEEP = 256;                                // reports, about 0.9 s

    /** The pen counts as near for this long after its last report. */
    private static final long NEAR_US = 150_000;

    final Config cfg;
    Stats stats = new Stats();
    private final Listener out;

    private boolean down;
    private boolean lifting;
    private long lastUs, lastNearUs = Long.MIN_VALUE / 2;
    private float rawX, rawY, fx, fy, fdx, fdy, lastP;

    /** The latest reports in contact, and those since contact was lost. */
    private final Trail line = new Trail(), hover = new Trail();
    private boolean fillable;

    private static final class Trail {
        final float[] x = new float[KEEP], y = new float[KEEP];
        final int[] p = new int[KEEP];
        final long[] t = new long[KEEP];
        int n;               // reports added; the last KEEP are held
        float length;

        void clear() { n = 0; length = 0; }

        void add(PenSample s) {
            if (n > 0) length += (float) Math.hypot(s.x - x[at(n - 1)], s.y - y[at(n - 1)]);
            int i = at(n++);
            x[i] = s.x;
            y[i] = s.y;
            p[i] = s.pressure;
            t[i] = s.tUs;
        }

        int at(int i) { return i % KEEP; }
        int first() { return Math.max(0, n - KEEP); }
    }

    PenFilter(Config cfg, Listener out) {
        this.cfg = cfg;
        this.out = out;
    }

    boolean isDown() { return down; }

    /** True while the pen is in range, or was a moment ago. */
    boolean isNear(long nowUs) { return down || nowUs - lastNearUs < NEAR_US; }

    long lastNearUs() { return lastNearUs; }

    void feed(PenSample s) {
        if (s.inRange) lastNearUs = s.tUs;

        boolean touching = s.inRange && s.tip;

        if (down && !lifting && touching
                && s.tUs - lastUs > LOST_MS * 1000L && dist(s) > LOST_PX) {
            up();
        }
        if (down && lifting) {
            boolean inTime = s.tUs - lastUs <= cfg.bridgeMs * 1000L;
            if (touching && inTime && dist(s) <= cfg.bridgeMs * BRIDGE_PX_PER_MS) {
                lifting = false;
                stats.bridged++;
            } else if (touching || !inTime) {
                up();
            }
        }

        if (touching) {
            if (!down && continuesFaintLine(s)) fill(s);
            stats.lightest = Math.min(stats.lightest, s.pressure);
            lastP = Math.min(1f, s.pressure / 4096f);
            if (!down) {
                down = true;
                lifting = false;
                stats.strokes++;
                line.clear();
                fx = rawX = s.x;
                fy = rawY = s.y;
                fdx = fdy = 0;
                lastUs = s.tUs;
                out.onPenDown(fx, fy, lastP, s.rubber || (cfg.barrelErases && s.barrel));
            } else {
                smooth(s);
                out.onPenMove(fx, fy, lastP);
            }
            line.add(s);
            hover.clear();
            fillable = cfg.bridgeMs > 0;
        } else {
            if (down) lifting = true;
            if (!s.inRange) fillable = false;
            if (fillable) hover.add(s);
        }
    }

    /** True if this contact picks up a light line where the pen had only lost pressure. */
    private boolean continuesFaintLine(PenSample s) {
        if (!fillable || hover.n == 0 || hover.n >= KEEP || line.length < FILL_MIN_LINE_PX) return false;
        int end = line.at(line.n - 1);
        if (s.tUs - line.t[end] > FILL_MS * 1000L) return false;
        float dx = s.x - line.x[end], dy = s.y - line.y[end], straight = (float) Math.hypot(dx, dy);
        if (straight < 1 || straight > FILL_MAX_PX) return false;

        int last = hover.n - 1;
        double path = Math.hypot(hover.x[0] - line.x[end], hover.y[0] - line.y[end]) + hover.length
                + Math.hypot(s.x - hover.x[last], s.y - hover.y[last]);
        if (path > straight * FILL_DETOUR) return false;

        float hx = 0, hy = 0;
        for (int i = line.n - 1; i >= line.first(); i--) {
            int k = line.at(i);
            boolean recent = line.t[end] - line.t[k] <= FAINT_WINDOW_MS * 1000L;
            if (recent && line.p[k] > FAINT) return false;
            if (Math.hypot(hx, hy) < HEADING_PX) {
                hx = line.x[end] - line.x[k];
                hy = line.y[end] - line.y[k];
            } else if (!recent) {
                break;
            }
        }
        return hx * dx + hy * dy >= FILL_COS * straight * Math.hypot(hx, hy);
    }

    /** Draws the break as the start of the new stroke. */
    private void fill(PenSample s) {
        int end = line.at(line.n - 1);
        lastP = line.p[end] / 4096f;
        down = true;
        lifting = false;
        stats.strokes++;
        stats.filled++;
        fx = rawX = line.x[end];
        fy = rawY = line.y[end];
        fdx = fdy = 0;
        lastUs = line.t[end];
        out.onPenDown(fx, fy, lastP, s.rubber || (cfg.barrelErases && s.barrel));
        PenSample h = new PenSample();
        for (int i = 0; i < hover.n; i++) {
            h.x = hover.x[i];
            h.y = hover.y[i];
            h.tUs = hover.t[i];
            smooth(h);
            out.onPenMove(fx, fy, lastP);
        }
    }

    /** Milliseconds until tick() may be needed, or -1 if no lift is pending. */
    int pendingMs() { return down && lifting ? cfg.bridgeMs + 5 : -1; }

    /** Ends a stroke whose lift was never followed by another report. */
    void tick(long nowUs) {
        if (down && lifting && nowUs - lastUs > cfg.bridgeMs * 1000L) up();
    }

    /** Pen input stopped (link lost, window covered): close any open stroke. */
    void reset() {
        if (down) up();
        fillable = false;
        lastNearUs = Long.MIN_VALUE / 2;
    }

    void resetStats() { stats = new Stats(); }

    private void up() {
        // Smoothing trails the nib slightly; finish where the pen really was.
        if (Math.hypot(rawX - fx, rawY - fy) > 0.5) out.onPenMove(rawX, rawY, lastP);
        down = false;
        lifting = false;
        out.onPenUp();
    }

    private float dist(PenSample s) { return (float) Math.hypot(s.x - rawX, s.y - rawY); }

    /** One Euro filter: steady when slow, no visible lag when fast. */
    private void smooth(PenSample s) {
        float dt = Math.max(0.001f, Math.min(0.05f, (s.tUs - lastUs) / 1e6f));
        lastUs = s.tUs;
        rawX = s.x;
        rawY = s.y;
        if (cfg.smoothing <= 0) {
            fx = s.x;
            fy = s.y;
            return;
        }
        float minCutoff = cfg.smoothing == 1 ? 12f : cfg.smoothing == 2 ? 6f : 3f;
        float ad = alpha(dt, 10f);
        fdx += ad * ((s.x - fx) / dt - fdx);
        fdy += ad * ((s.y - fy) / dt - fdy);
        float speed = (float) Math.hypot(fdx, fdy);
        float a = alpha(dt, minCutoff + 0.05f * speed);
        fx += a * (s.x - fx);
        fy += a * (s.y - fy);
    }

    private static float alpha(float dt, float cutoffHz) {
        float tau = 1f / (2f * (float) Math.PI * cutoffHz);
        return dt / (dt + tau);
    }
}
