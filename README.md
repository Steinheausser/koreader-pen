# KOReader pen annotations for E Ink tablets

Work in progress. Also, this is entirely vibe-coded slop. Please, if you wish to use this, take your usual precautions / avoidance.

Current State: Near-native writing works. However, it has a few large issues that I would say make neoreader still much better. 
~~1. It behaves a bit like pen tool in photoshop where it will try to connect the start of your stroke to the end.
2. No eraser support.
3. Toggling annotations does not work. they only go away when clearing it.
4. Long sentences sometimes just have parts disappear. No clue why.~~
1. Not great performance turning pages, and erasing takes awhile.

This project adds handwriting to KOReader. The ink follows the pen without the usual delay, because the device's own pen hardware draws it. The strokes are saved next to the book as vectors.

It has two parts:

- `boox_pen.koplugin`, a KOReader plugin that stores, draws, erases and undoes the ink.
- A modified KOReader Android launcher for Onyx Boox. It gives the plugin access to the Onyx pen SDK.

## Devices

| Device | What you install | State |
|---|---|---|
| Onyx Boox Max Lumi (2020), Android 10 | The APK built from this repository | Used with a real pen in earlier builds. The current build was tested on the device with injected pen strokes and very large books, not yet with a real pen. |
| Other Onyx Boox with a pen | The same APK | Never tried. |
| Bigme / XRZ X1, Android 11, rooted | Stock KOReader, this plugin, and the pen service of X1 Notes | Tested on the device with recorded pen strokes. Not yet used with a real pen. |

On other devices the plugin does nothing.

## Current state

Works on the Max Lumi in earlier builds:

- Live ink while writing.
- Ink is saved per book and drawn again when the book is opened.
- In EPUBs, ink is attached to the nearest word. It moves with the text when the font size or the layout changes.
- Rubber end or side button erases whole strokes.
- Undo, clear page, pen width, show and hide annotations.

New, tried on the X1 and the Max Lumi with recorded or injected pen strokes:

- Fountain pen, ballpoint, pencil and highlighter. An eraser for whole strokes or for parts of them.
- Redo, and a lasso to move, copy, cut, delete or restyle ink.
- A toolbar on the page, a list of all pages with ink, and export.

The design is in [PEN_DESIGN.md](PEN_DESIGN.md).

- Page turns after writing are as fast as without the pen on the Max Lumi. Twelve quick turns in 3 seconds all appear. Earlier builds showed 7 or 8 of them and stopped for up to 1.2 seconds per page.
- Books with a lot of ink open without a freeze. An EPUB with 50000 strokes used to freeze for 20 seconds.
- Erased strokes start to disappear after about 0.15 seconds on the Max Lumi.

The numbers are in [BOOX_INK_NOTES.md](BOOX_INK_NOTES.md).

Known problems:

- The first change in a large book with ink from an old version takes up to 10 seconds, once. The ink is converted then.
- On the Max Lumi, a very fast series of page turns can still stop once for about half a second, at KOReader's regular full refresh.
- Letters can lose parts when you write fast. NeoReader loses them on the same device too, so the cause is below this app.

Not tested on a device yet:

- The current build with a real pen and a resting hand, on either device.
- On the Max Lumi: sleep and wake during a stroke, and quick switching of the pen off and on.
- Replacing an older installed plugin when the APK is updated.
- On both: night mode, comics (CBZ) and DjVu, a full disk.

More details are in [BOOX_INK_NOTES.md](BOOX_INK_NOTES.md) and [boox-pen-fastpath.md](boox-pen-fastpath.md).

## Use

The small tab at the left edge opens the toolbar. Tap the active tool again for its width and gray. Hold the tab to put it at another edge. "..." has export, clear page, hide ink, pen off, and the position of the toolbar. The same settings are in KOReader's menu under "Pen annotations".

Fingers keep working while the pen is on. After a pen stroke, taps pause for 20 seconds on the X1 and 2 seconds on the Boox, so that a resting hand turns no page; swipes always work. Contacts as wide as a palm are ignored on the X1; the size of a palm on the Boox still has to be measured. You can change this in the menu.

Export writes next to the book and never changes the book itself:

- Images of the current page or of all pages with ink.
- For a PDF, a copy with the ink as normal PDF annotations.
- A text list of the pages with ink.

On the X1, Bigme's floating navigation ball lies above KOReader at the right edge. Keep the toolbar at another edge, or move the ball.

## How it works

```
plugins/boox_pen.koplugin/      The plugin. The only copy to edit.
android-launcher/               Fork of KOReader's android-luajit-launcher
  app/src/main/java/org/koreader/launcher/
    device/epd/OnyxPenBridge.kt   Onyx pen SDK: live ink, strokes, eraser, refreshes
    MainActivity.kt, LuaInterface.kt   The boox* methods the plugin calls
    Assets.kt                     Installs the bundled plugin
scripts/
  fetch_upstream_koreader.ps1   Gets KOReader's assets and libraries from the official APK
  build_apk.ps1                 Builds the APK
  boox_android_bindings.lua     Lua side of the boox* methods
  inject_bindings.ps1           Puts these bindings into KOReader's android.lua
```

1. On a Boox, the firmware draws the live ink straight to the panel. The app only starts and stops this.
2. The bridge collects the points of every stroke. The plugin asks for new strokes several times a second.
3. The plugin saves the strokes and draws them into KOReader's page. After a short pause it refreshes that area, and the saved ink replaces the live ink.

No C or C++ is compiled. KOReader's own libraries and Lua code come unchanged from the official APK, apart from the bindings added to `android.lua`.

### Where the ink is stored

In the book's `.sdr` folder:

- `boox_stylus_annotations.lua`: all strokes of the book.
- `boox_stylus_annotations.journal`: changes since that file was last written. It must stay together with the file above.

An update of KOReader or of this APK does not touch these files. Back them up anyway.

## Build the APK

You need Windows with PowerShell, the Android SDK (platform 34), and a JDK from 17 to 21. The scripts find an installed JDK and the SDK themselves. The project path may contain spaces and `&`.

1. Get KOReader's files:

   ```powershell
   .\scripts\fetch_upstream_koreader.ps1
   ```

   This uses the newest KOReader release. An APK that is already in the project folder is not downloaded again. Without a connection, the newest APK in the project folder is used. Options: `-Offline`, `-ApkPath <file>`.

2. Build:

   ```powershell
   .\scripts\build_apk.ps1
   ```

   The result is `output\KOReader-Boox-Stylus-Debug.apk`. The build before it is kept as `.prev.apk`. Options: `-JavaHome <folder>`, `-MaxWorkers <n>`, `-LowPriority`, `-BuildType Release`. A Release APK is not signed, so you must sign it before you can install it.

3. Install:

   ```powershell
   adb install -r output\KOReader-Boox-Stylus-Debug.apk
   ```

If Windows refuses to run the scripts, start them with `powershell -ExecutionPolicy Bypass -File scripts\build_apk.ps1`.

Every build copies `plugins/` to `android-launcher/assets/plugins/`, without `tests` folders. That copy is not in git. Do not edit it, the next build replaces it.

The debug APK has its own app ID (`org.koreader.launcher.debug`), so it installs next to the official KOReader. Both use the same `koreader` folder on the device.

### The plugin on a Boox

The APK brings the plugin with it. At the first start after an update, it replaces the plugin in the app's private storage. It also deletes `koreader/plugins/boox_pen.koplugin` from the shared storage, because KOReader would load both copies. Do not put your own copy there.

### The plugin on the X1

The X1 needs no special KOReader. The plugin brings a small Java part (`backends/x1pen.dex`) that draws the live ink with the vendor's own ink service. It gets the pen from `x1pend`, the root service of X1 Notes.

1. Install X1 Notes from the `x1-notes` folder of the X1 project: `install.ps1`.
2. Copy the plugin to the X1 and restart KOReader:

   ```powershell
   adb push plugins\boox_pen.koplugin /sdcard/koreader/plugins/
   ```

While KOReader is in front, Android shows no popups. A popup that stays, such as "USB debugging connected", would hold the system bar over the page. Notifications still reach the list, and popups come back when you leave KOReader. The pen service does the switching; with an older version of it, popups stay on. After an update of the plugin, run `install.ps1` of X1 Notes again.

If the pen service is not running, the plugin says so and KOReader works as usual. How this part works, how to build and how to test it: [x1-pen/README.md](x1-pen/README.md).

### One book on both devices

Copy or sync the book together with its `.sdr` folder. Ink in EPUBs is tied to the words and ink in PDFs to the page, so it lands in the right place on either screen. If Syncthing sets aside a conflict copy of the ink file, the plugin merges it the next time the book is opened.

Two files with the same name in one folder, such as `x.pdf` and `x.cbz`, share one `.sdr` folder and so one ink file. Keep such files in separate folders.

## Update to a new KOReader release

On the X1, update KOReader as usual. On a Boox, run both scripts again and install the new APK.

- On a Boox, do not use the update function inside KOReader. It offers the official APK, which has no pen support.
- The launcher's Kotlin code does not come from the official APK. If a new KOReader needs new launcher functions, they must be merged into `android-launcher/` by hand.
- If KOReader changes the part of `android.lua` that the script looks for, the script stops with an error and leaves the old files in place.
