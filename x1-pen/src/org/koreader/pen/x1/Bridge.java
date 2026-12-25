package org.koreader.pen.x1;

import android.app.Activity;
import android.util.Log;

import java.nio.ByteBuffer;

/**
 * What backends/x1.lua calls through JNI. Nothing here may throw: an exception
 * left pending when KOReader detaches its thread would end the app.
 */
public final class Bridge {
    static final String TAG = "X1Pen";
    /** Where an earlier copy of this class, from an earlier Lua state, can be found. */
    private static final String OWNER = "org.koreader.pen.x1.stop";

    private static Ink ink;

    private Bridge() { }

    /** Returns "" or the reason why this cannot work. */
    public static String init(Activity a) {
        try {
            Object old = System.getProperties().get(OWNER);
            if (old instanceof Runnable) ((Runnable) old).run();
            Class.forName("com.xrz.HandwrittenClient");
            Ink i = new Ink(a);
            Popups p = new Popups(a);
            System.getProperties().put(OWNER, (Runnable) () -> {
                i.destroy();
                p.destroy();
            });
            ink = i;
            return "";
        } catch (Throwable t) {
            Log.w(TAG, "init", t);
            return String.valueOf(t);
        }
    }

    /** Memory that Lua reads without a JNI call. Layout: see Ink.S_*. */
    public static ByteBuffer state() { return ink == null ? null : ink.state; }

    /** False when the pen daemon does not answer. */
    public static boolean start() {
        try {
            return ink.start();
        } catch (Throwable t) {
            Log.w(TAG, "start", t);
            return false;
        }
    }

    public static void stop() {
        try {
            ink.stop();
        } catch (Throwable t) {
            Log.w(TAG, "stop", t);
        }
    }

    public static void setSuspended(int on) {
        try {
            ink.setSuspended(on != 0);
        } catch (Throwable t) {
            Log.w(TAG, "suspend", t);
        }
    }

    /** what: Path.INK, ERASE or LASSO. kind: letter of the stroke kind, 0 = fountain. Sizes in 1/100. */
    public static void setPen(int what, int kind, int width100, int weight100, int grey) {
        try {
            ink.setPen(what, kind, width100 / 100f, weight100 / 100f, grey);
        } catch (Throwable t) {
            Log.w(TAG, "pen", t);
        }
    }

    /** "x,y,w,h;x,y,w,h;" in window pixels. */
    public static void setExclude(String rects) {
        try {
            ink.setExclude(rects);
        } catch (Throwable t) {
            Log.w(TAG, "exclude", t);
        }
    }

    /**
     * Copies a part of KOReader's screen buffer (RGBA) under the live ink. The
     * buffer is only read during the call. show: Ink.SHOW_*. False: no canvas yet.
     */
    public static boolean page(ByteBuffer pixels, int stride, int width, int height, int inverse,
                               int x, int y, int w, int h, int show) {
        try {
            return ink.page(pixels, stride, width, height, inverse != 0, x, y, w, h, show);
        } catch (Throwable t) {
            Log.w(TAG, "page", t);
            return false;
        }
    }

    /** KOReader is about to post a frame. quiet: the panel shows it already. */
    public static void beforePost(int quiet) {
        try {
            ink.beforePost(quiet != 0);
        } catch (Throwable t) {
            Log.w(TAG, "post", t);
        }
    }

    /** Finished strokes as a Lua table literal, or "". */
    public static String poll() {
        try {
            return ink.poll();
        } catch (Throwable t) {
            Log.w(TAG, "poll", t);
            return "";
        }
    }

    /** For tests: one line of state, and the canvas as a PNG if a path is given. */
    public static String debug(String png) {
        try {
            return ink.debug(png);
        } catch (Throwable t) {
            return String.valueOf(t);
        }
    }
}
