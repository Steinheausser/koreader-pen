package org.koreader.pen.x1;

import android.net.LocalSocket;
import android.net.LocalSocketAddress;
import android.os.Process;
import android.util.Log;

import java.io.IOException;
import java.io.InputStream;
import java.util.Arrays;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;

/**
 * Reads raw pen packets from x1pend, the root daemon that comes with X1 Notes.
 * The daemon serves one client at a time, so this is only open while inking.
 */
final class PenLink extends Thread {
    interface Listener {
        /** Called on the link thread. The buffer is not reused. */
        void onPackets(byte[] buf, int len);
        void onLink(boolean up);
    }

    private final Listener listener;
    private final CountDownLatch tried = new CountDownLatch(1);
    private volatile boolean stopped;
    private volatile boolean up;
    private volatile LocalSocket socket;

    PenLink(Listener l) {
        super("x1pen-link");
        setDaemon(true);
        listener = l;
    }

    /** True if the daemon accepted the first connection. */
    boolean awaitFirstTry() {
        try {
            return tried.await(500, TimeUnit.MILLISECONDS) && up;
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
            return false;
        }
    }

    @Override public void run() {
        Process.setThreadPriority(Process.THREAD_PRIORITY_URGENT_DISPLAY);
        boolean logged = false;
        while (!stopped) {
            try (LocalSocket s = new LocalSocket()) {
                socket = s;
                s.connect(new LocalSocketAddress("x1notes.pen"));
                InputStream in = s.getInputStream();
                up = true;
                listener.onLink(true);
                tried.countDown();
                byte[] buf = new byte[PenSample.RECORD_BYTES * 64];
                int have = 0;
                while (!stopped) {
                    int n = in.read(buf, have, buf.length - have);
                    if (n < 0) break;
                    have += n;
                    int whole = have - have % PenSample.RECORD_BYTES;
                    if (whole == 0) continue;
                    byte[] out = Arrays.copyOf(buf, whole);
                    System.arraycopy(buf, whole, buf, 0, have - whole);
                    have -= whole;
                    listener.onPackets(out, whole);
                }
            } catch (IOException e) {
                if (!logged && !stopped) Log.w(Bridge.TAG, "pen daemon: " + e);
                logged = true;
            }
            tried.countDown();
            if (up) listener.onLink(false);
            up = false;
            if (stopped) return;
            try {
                sleep(2000);
            } catch (InterruptedException e) {
                return;
            }
        }
    }

    void close() {
        stopped = true;
        interrupt();
        LocalSocket s = socket;
        try {
            // Unlike close(), this also wakes a thread blocked in read().
            if (s != null) s.shutdownInput();
        } catch (IOException ignored) {
        }
    }
}
