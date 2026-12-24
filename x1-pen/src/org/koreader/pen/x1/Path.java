package org.koreader.pen.x1;

import java.util.Arrays;

/**
 * One stroke as the pen makes it: x, y, pressure in window pixels. Plain Java,
 * so it can be tested on the PC.
 */
final class Path {
    static final int FOUNTAIN = 0, BALLPOINT = 'b', PENCIL = 'p', HIGHLIGHTER = 'h';
    static final int INK = 0, ERASE = 1, LASSO = 2;

    final int what;
    final int kind;
    final float width, weight;
    final int grey;

    float[] p = new float[3 * 128];
    int n;
    /** Points already handed out: a piece of an eraser path starts where the last one ended. */
    int old;
    float left = Float.MAX_VALUE, top = Float.MAX_VALUE, right = -1, bottom = -1, widest;

    Path(int what, int kind, float width, float weight, int grey) {
        this.what = what;
        this.kind = kind;
        this.width = width;
        this.weight = weight;
        this.grey = grey;
    }

    void add(float x, float y, float pressure) {
        if (3 * n == p.length) p = Arrays.copyOf(p, p.length * 2);
        p[3 * n] = x;
        p[3 * n + 1] = y;
        p[3 * n + 2] = pressure;
        n++;
        left = Math.min(left, x);
        top = Math.min(top, y);
        right = Math.max(right, x);
        bottom = Math.max(bottom, y);
        widest = Math.max(widest, widthAt(n - 1));
    }

    float distance(float x, float y) {
        return (float) Math.hypot(x - p[3 * n - 3], y - p[3 * n - 2]);
    }

    float widthAt(int i) { return pointWidth(kind, width, p[3 * i + 2], weight); }

    /** Same formula as renderer.pointWidth in the plugin: live ink must look like settled ink. */
    static float pointWidth(int kind, float w, float pressure, float weight) {
        switch (kind) {
            case HIGHLIGHTER: return Math.max(1, w);
            case BALLPOINT: return clamp(w * weight);
            case PENCIL: return clamp(w * weight * (0.6f + 0.5f * pressure));
            default: return clamp(w * weight * (0.75f + 0.6f * pressure));
        }
    }

    private static float clamp(float w) { return Math.max(1, Math.min(24, w)); }

    /** Appends a Lua table: {w=5,p={x,y,p,...}}, {e=1,p={...}} or {l=1,p={...}}. */
    void toLua(StringBuilder b) {
        b.append(what == ERASE ? "{e=1" : what == LASSO ? "{l=1" : "{w=");
        if (what == INK) number(b, width, 100);
        b.append(",p={");
        // Two points at least, so that a dot is a stroke as well.
        for (int i = 0; i < Math.max(2, n); i++) {
            int k = 3 * Math.min(i, n - 1);
            if (i > 0) b.append(',');
            number(b, p[k], 10);
            b.append(',');
            number(b, p[k + 1], 10);
            b.append(',');
            number(b, p[k + 2], 100);
        }
        b.append("}}");
    }

    /** Decimal text without the locale and without an exponent. scale = 10 or 100. */
    static void number(StringBuilder b, float v, int scale) {
        long r = Math.round((double) v * scale);
        if (r < 0) {
            b.append('-');
            r = -r;
        }
        b.append(r / scale);
        long part = r % scale;
        if (part == 0) return;
        b.append('.');
        if (scale == 100 && part < 10) b.append('0');
        b.append(part);
    }
}
