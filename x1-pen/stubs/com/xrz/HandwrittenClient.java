package com.xrz;

/** Compile-time shape of the X1's ink library. The real one is on the device's boot class path. */
public class HandwrittenClient {
    public HandwrittenClient(android.content.Context c) { throw new RuntimeException("stub"); }
    public int bindView(android.view.View v) { return 0; }
    public int unBindView() { return 0; }
    public boolean updateRotation() { return false; }
    public boolean updateLayout() { return false; }
    public int getPhyRotation() { return 0; }
    public boolean connect(int w, int h) { return false; }
    public void disconnect() { }
    public android.graphics.Canvas getCanvas() { return null; }
    public void inValidate(android.graphics.Rect r, int mode) { }
    public void setNormalCommitEnable(boolean on) { }
    public void setInputEnabled(boolean on) { }
    public void setBlendEnabled(boolean on) { }
    public void setOverlayEnabled(boolean on) { }
    public void setAutoCleanControlEnabled(boolean on) { }
    public String getVersion() { return null; }
}
