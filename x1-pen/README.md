# X1 pen backend

Fast ink and palm rejection for stock KOReader on the Bigme/XRZ X1.
`backends/x1.lua` in the plugin loads `x1pen.dex`, which is built here.

## How it works

1. `x1pend`, the root daemon of X1 Notes, reads raw pen packets in the kernel
   and hands them to one app at a time through the socket `x1notes.pen`.
2. The dex decodes the packets and draws the ink into the canvas of the vendor's
   ink service (`com.xrz.HandwrittenClient`, on the device's boot class path).
3. That canvas is opaque, so the backend copies each rect that KOReader
   refreshes from `Screen.bb` into it.
4. `poll()` gives the finished strokes to the plugin. The plugin paints them into
   `Screen.bb` and calls `showInk()`, which replaces the live ink in the canvas.
5. When the pen pauses, KOReader's window gets the same picture without a refresh.
   The window's refresh mode is then `0x504b2`: the compositor skips frames with
   that mode. The vendor's own `0x404b2` still repaints the panel, which stops
   the pen for 0.35 s.
6. A second after the pen has gone, the changed area is shown once more. That
   brings back ink lost to a repaint by another window, such as a toast.

| File | Purpose |
|---|---|
| `Bridge.java` | static methods called from Lua |
| `Ink.java` | threads, canvas, live drawing |
| `Popups.java`, `PopupsOff.java` | no Android popups while KOReader is in front |
| `Path.java` | one stroke; the width formula, which must match `renderer.pointWidth` |
| `PenLink.java` | connection to the daemon |
| `PenSample.java`, `PenFilter.java` | copies from `x1-notes`; only the package differs |
| `stubs/` | signatures of the vendor classes, not part of the dex |

## Requirements

- X1 Notes with a daemon that accepts KOReader (`peer_allowed` in `x1pend.c`).
  Install it with `x1-notes\install.ps1`.
- Without the daemon `start()` returns false and `backend.error` says why.

## Build

`.\build.ps1` runs the Java tests and writes
`plugins\boox_pen.koplugin\backends\x1pen.dex`. The replay test uses the pen
recording in `x1-notes\test`, and is skipped when that file is missing.

## Tests

On a desktop KOReader, in its folder:

```
./luajit <repo>/tests/contacts_spec.lua <repo>/plugins/boox_pen.koplugin
./luajit <repo>/x1-pen/test/backend_spec.lua <repo>/plugins/boox_pen.koplugin
```

On the device, `test/x1pentest.koplugin` runs the backend without the pen plugin.
Copy `x1.lua`, `x1pen.dex` and `contacts.lua` into it, put it in
`/sdcard/koreader/plugins`, and open a document in `/sdcard/koreader-pentest`.
Remove it afterwards. `backend:debug("/path.png")` saves the ink canvas, because
`screencap` does not show the panel's fast ink.
