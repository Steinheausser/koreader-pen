package org.koreader.pen.x1;

/** One pen report, in portrait screen pixels but at the digitizer's full resolution. */
final class PenSample {
    static final int RAW_LONG = 0x3300;   // digitizer units along the 2240 px side
    static final int RAW_SHORT = 0x2700;  // digitizer units along the 1680 px side
    static final int RECORD_BYTES = 32;

    long tUs;             // CLOCK_MONOTONIC, same base as MotionEvent.getEventTime()
    boolean inRange;
    boolean tip;          // the pen's own "touching" bit
    boolean barrel;
    boolean rubber;
    float x, y;
    int pressure;         // 0..4096
    int tiltX, tiltY;     // degrees

    /**
     * Decodes one x1pend record: u64 time, then 24 bytes of Elan packet.
     * Layout from the driver's elan_ktf_ts_report_data. Returns false for
     * anything that is not a pen report.
     */
    boolean decode(byte[] b, int o) {
        int p = o + 8;
        int type = b[p] & 0xff;
        int tag = b[p + 0x12] & 0xff;
        // The first 0.3 s of pen reports after a long rest carry no tag yet. Android's
        // own driver drops them, and with them the first stroke.
        boolean pen = type == 0x43
                || ((type == 0x0d || type == 0x13 || type == 0x22) && tag == 0x2b)
                || (type == 0x13 && b[p + 2] == 0x07 && tag == 0);
        if (!pen) return false;
        long t = 0;
        for (int i = 7; i >= 0; i--) t = (t << 8) | (b[o + i] & 0xff);
        tUs = t;
        int status = b[p + 3] & 0xff;
        inRange = (status & 0x01) != 0;
        tip = (status & 0x02) != 0;
        barrel = (status & 0x04) != 0;
        rubber = (status & 0x10) != 0;
        int rawLong = u16(b, p + 4);
        int rawShort = u16(b, p + 6);
        // The driver mirrors both axes for the landscape panel; this is that
        // mapping followed by the portrait rotation, without its rounding.
        x = (RAW_SHORT - rawShort) * 1680f / RAW_SHORT;
        y = rawLong * 2240f / RAW_LONG;
        pressure = u16(b, p + 8);
        tiltX = (short) u16(b, p + 0xb) / 100;
        tiltY = (short) u16(b, p + 0xd) / 100;
        return true;
    }

    private static int u16(byte[] b, int i) {
        return (b[i] & 0xff) | ((b[i + 1] & 0xff) << 8);
    }
}
