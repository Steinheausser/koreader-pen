package org.koreader.pen.x1;

import java.io.BufferedReader;
import java.io.FileInputStream;
import java.io.IOException;
import java.io.InputStreamReader;
import java.nio.charset.StandardCharsets;
import java.util.zip.GZIPInputStream;

/** Runs on the PC, from build.ps1. */
public final class Tests {
    private static int run;

    private static void check(boolean ok, String what) {
        run++;
        if (!ok) throw new AssertionError(what);
    }

    private static void near(float a, float b, String what) { check(Math.abs(a - b) < 1e-3, what + ": " + a + ", expected " + b); }

    private static void widths() {
        near(Path.pointWidth(Path.FOUNTAIN, 5, 0.5f, 1), 5.25f, "fountain");
        near(Path.pointWidth(Path.FOUNTAIN, 40, 1, 1), 24, "fountain, upper limit");
        near(Path.pointWidth(Path.BALLPOINT, 5, 0.9f, 1.2f), 6, "ballpoint");
        near(Path.pointWidth(Path.PENCIL, 10, 0.5f, 1), 8.5f, "pencil");
        near(Path.pointWidth(Path.HIGHLIGHTER, 40, 0.1f, 1.5f), 40, "highlighter");
    }

    private static String lua(Path p) {
        StringBuilder b = new StringBuilder();
        p.toLua(b);
        return b.toString();
    }

    private static void lua() {
        Path p = new Path(Path.INK, 0, 5, 1, 0);
        p.add(10.04f, 0.96f, 0.056f);
        check(lua(p).equals("{w=5,p={10,1,0.06,10,1,0.06}}"), "dot: " + lua(p));
        p.add(1234.56f, 7, 1);
        check(lua(p).equals("{w=5,p={10,1,0.06,1234.6,7,1}}"), "line: " + lua(p));
        p = new Path(Path.ERASE, 0, 0, 1, 0);
        p.add(-0.26f, 2, 0.5f);
        check(lua(p).startsWith("{e=1,p={-0.3,2,0.50,"), "eraser: " + lua(p));
    }

    /** Four minutes of real writing, recorded on the X1. */
    private static void recorded(String path) throws IOException {
        int[] n = new int[3];
        PenFilter f = new PenFilter(new PenFilter.Config(), new PenFilter.Listener() {
            @Override public void onPenDown(float x, float y, float p, boolean eraser) { n[0]++; }
            @Override public void onPenMove(float x, float y, float p) {
                if (x < 0 || y < 0 || x > 1680 || y > 2240 || p <= 0) n[2]++;
            }
            @Override public void onPenUp() { n[1]++; }
        });
        PenSample s = new PenSample();
        byte[] rec = new byte[PenSample.RECORD_BYTES];
        int packets = 0, refused = 0;
        try (BufferedReader r = new BufferedReader(new InputStreamReader(
                new GZIPInputStream(new FileInputStream(path)), StandardCharsets.US_ASCII))) {
            for (String line; (line = r.readLine()) != null; packets++) {
                String[] w = line.split(" ");
                long t = Long.parseLong(w[0]);
                for (int i = 0; i < 8; i++) rec[i] = (byte) (t >> (8 * i));
                for (int i = 0; i < 24; i++) rec[8 + i] = (byte) Integer.parseInt(w[i + 1], 16);
                if (!s.decode(rec, 0)) {
                    refused++;
                    continue;
                }
                f.tick(s.tUs);
                f.feed(s);
            }
        }
        f.reset();
        check(packets == 33803, "packets: " + packets);
        check(refused == 0, "refused: " + refused);
        check(n[0] == 198 && n[1] == 198, "strokes: " + n[0] + " down, " + n[1] + " up");
        check(f.stats.filled == 12, "filled: " + f.stats.filled);
        check(n[2] == 0, "points out of range: " + n[2]);
    }

    public static void main(String[] a) throws IOException {
        widths();
        lua();
        if (a.length > 0) recorded(a[0]);
        else System.out.println("No recording: replay test skipped");
        System.out.println("Tests passed: " + run + " checks");
    }
}
