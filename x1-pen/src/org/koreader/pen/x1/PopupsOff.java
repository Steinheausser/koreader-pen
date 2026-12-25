package org.koreader.pen.x1;

import android.net.LocalSocket;
import android.net.LocalSocketAddress;

import java.io.IOException;
import java.io.InputStream;

/**
 * Android shows no popups while this is connected to x1pend, the root daemon. One popup
 * that stays, such as "USB debugging connected", holds the system bar over the page.
 * If the app crashes, the connection ends and the popups come back.
 */
final class PopupsOff extends Thread {
    private volatile boolean stopped;
    private volatile LocalSocket socket;

    PopupsOff() {
        super("popups-off");
        setDaemon(true);
        start();
    }

    @Override public void run() {
        while (!stopped) {
            try (LocalSocket s = new LocalSocket()) {
                socket = s;
                s.connect(new LocalSocketAddress("x1notes.quiet"));
                InputStream in = s.getInputStream();
                while (!stopped && in.read() >= 0) { }      // the daemon never sends
            } catch (IOException ignored) {                 // no daemon, or an old one
            }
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
            if (s != null) s.shutdownInput();               // wakes read()
        } catch (IOException ignored) {
        }
    }
}
