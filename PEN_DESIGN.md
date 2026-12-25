# Pen plugin design (shared by the Boox Max Lumi and the Bigme/XRZ X1)

One KOReader plugin, `plugins/boox_pen.koplugin`, runs on both devices. The
name, the settings keys (`boox_pen_*`) and the sidecar file names stay as they
are, so ink already written keeps working.

```
main.lua            coordinator: lifecycle, paint hook, menu, settings
backends/init.lua   picks the backend for this device
backends/onyx.lua   Boox: OnyxPenBridge.kt in our own APK, through JNI
backends/x1.lua     X1: x1pen.dex (shipped in the plugin) in stock KOReader
backends/stylus.lua devices where KOReader itself reports a stylus
backends/bench.lua  fake pen for the tests, selected by an environment variable
epub_storage.lua    sidecar file (format 6) and journal
ink_file.lua        the snapshot as a file: its blocks and their index
page_space.lua      PDF/CBZ coordinates: native page units <-> screen
anchor.lua          EPUB coordinates: offsets from a word
renderer.lua        strokes -> spans
ink_layer.lua, page_snapshot.lua, window_post.lua   cached drawing
tools.lua           pen kinds, widths, greys, eraser kinds, current tool
history.lua         undo / redo
selection.lua       lasso: select, move, resize, copy, cut, paste, restyle
contacts.lua        pen/finger/palm decisions
toolbar.lua         on-page toolbar
notes_list.lua      pages with ink, jump to one
export.lua          PDF with ink annotations, PNG pages
tests/              runs on a desktop KOReader without a display
```

## Rules

- `Screen.bb` is the truth. A backend only shows ink early.
- The plugin must do nothing at all on a device without a backend, and must
  never leave KOReader unusable when a vendor call fails (`pcall` around every
  JNI call; on failure fall back to KOReader's normal refresh).
- KOReader's own code is patched only at run time and restored on close.
- Stock KOReader modules are for v2026.07.1. Check that a function exists
  before patching it.
- LuaJIT 5.1 syntax. No globals.
- KOReader makes page thumbnails in a forked child, where any call into Java hangs.
  Painting onto a buffer other than `Screen.bb` must not reach a backend, `android.*`
  or `Screen:getRotationMode()`.

## Backend interface

`require("backends/init").detect()` returns a backend object or nil. It asks
bench, onyx, x1 and stylus in this order: each `backends/<name>.lua` returns a
table whose `detect()` gives the backend object, or nil on other devices.
`backend.error` holds the reason, for the user, when `start()` returned false.

```lua
backend.name                     -- "onyx" | "x1" | "stylus" | "bench"
backend.caps = {
    live_ink = true,             -- the device shows ink under the pen itself
    hover = false,               -- penState() can say "near"
    styles = { fountain=true, ballpoint=true, pencil=true, highlighter=true },
}
backend:start{ pen = pen, exclude = rects }   -- true when a session was asked for
backend:stop()
backend:setPen(pen)              -- may be called with or without a session
backend:setExclude(rects)        -- { {x=,y=,w=,h=}, ... } screen px: no ink here,
                                 -- touches there go to KOReader as usual
backend:poll()                   -- array of raw strokes since the last call, or nil
backend:penState()               -- "away" | "near" | "down"
backend:isPenActive()            -- down, near, or lifted less than 400 ms ago
backend:appStarted()             -- optional. At plugin start, in the file manager too.
backend:screenUpdated(x, y, w, h, full)
                                 -- after KOReader sent this screen rect to the panel;
                                 -- full = by a full (flashing) refresh
backend:showInk(x, y, w, h)      -- Screen.bb now holds the polled ink in this rect.
                                 -- true: the panel already shows it, no refresh needed
backend:suspend(), backend:resume()  -- app left / came back
```

`pen` is `{ tool = "pen"|"highlighter"|"eraser"|"lasso", style = <kind letter>,
width = px, color = 0..255, weight = number }`. For the eraser, `width` is its
size in px. For the lasso, the backend shows a thin line or nothing.

Raw strokes, in screen px of the current rotation, pressure 0..1:

```lua
{ w = 5, p = { x,y,pr, x,y,pr, ... } }   -- ink, one per pen-down..pen-up
{ e = 1, p = {...} }                     -- eraser path; may come in pieces while it moves
{ l = 1, p = {...} }                     -- lasso path, one piece
```

A piece of an eraser path starts with the last point of the piece before it.
The core joins nothing: a gap between two strokes or paths is a real lift
(as short as 17 ms over 3 px).

The rubber end of the pen (and the side button where there is one) always gives
`e = 1`, whatever the tool is.

`w` is only informative: `main.lua` stores the width of the current tool, without
the weight, which is applied when the ink is drawn. After `stop()` it polls once
more, for a stroke that was still in progress.

Live ink must look like the settled ink. The width at one point is
`renderer.pointWidth(kind, w, pressure, weight)`; the Java side copies the same formula.

## Stroke kinds

| `t` | kind | width | grey |
|---|---|---|---|
| nil | fountain (all ink from format 5 and older) | `w * weight * (0.75 + 0.6 * pr)`, 1..24 px | `c` |
| `"b"` | ballpoint | `w * weight`, constant | `c` |
| `"p"` | pencil | `w * weight * (0.6 + 0.5 * pr)` | `c`, default 0x55 |
| `"h"` | highlighter | `w`, constant, no upper limit of 24 | multiplied into the page, so text stays readable; drawn under pen ink |

## Sidecar format 6

Files in the folder of the book (`<book>.sdr`):
`boox_stylus_annotations.lua` (snapshot), `boox_stylus_annotations.journal`.

Stroke: `{ id, w, c, t, p }` plus one coordinate system:

- **EPUB** (`anchored` list): `a` = xpointer of the nearest word, `fs` = crengine
  font size in px at capture, `p` = px offsets from the word. Drawn scaled by
  `font size now / fs`; the width scales the same way. This is what makes ink
  from a 207 dpi Lumi look right on the 272 dpi X1.
- **PDF, CBZ, DjVu** (`pages[page]` with `u = 1`): `p` and `w` in native page units
  (page size at zoom 1). Follows zoom, crop, pan, rotation and scrolling.
- **Old** (`pages[page]` without `u`): normalised screen coordinates. Converted
  when its page is first shown, using the view on the screen at that moment.

Other additions:

- `m` = time of writing (os.time), optional.
- Ids are unique across devices: `device number * 2^32 + counter`, written with
  `%.0f`. The device number is random, 1..2^20, kept in the KOReader settings.
- `gone` = ids of removed strokes, so that two copies can be merged. On disk as
  ranges of counters per device number: `gone={["7"]="1-40,57"}`.
- `merge(path)` joins another snapshot: every stroke of both, minus `gone` of both.
  On load, `boox_stylus_annotations*sync-conflict*.lua` files (Syncthing) in the
  same folder are merged, then renamed to `.merged`.
- The snapshot starts with `local ink = function()` and ends with `return ink`.
  A format 5 plugin sees a function instead of a table, treats the file as
  unreadable and leaves it alone, so an old install cannot damage new ink.
  A version above 6 is opened read-only by this plugin for the same reason. When
  one arrives while the book is open, unsaved ink goes into a file named like a
  Syncthing conflict copy, which the newer plugin merges; writing stops and the
  user is told.
- An older file is upgraded on the first change, not when it is only read. Before
  that it is copied to `boox_stylus_annotations.v5.bak` (format 1: `.v1.json.bak`),
  a leftover journal to `.v5.journal.bak`.
- Journal lines: `S(page,stroke)`, `A(stroke)` (anchored), `U(page or nil,stroke)`
  (same id, other coordinates), `R{ids}`. Replay ignores ids that are present or
  `gone`, so a stroke put back by undo gets a new id.
- When the snapshot or the journal was replaced on disk while the book is open
  (Syncthing), it is merged on resume and before the next snapshot is written. A
  journal that is not as we left it is never appended to: it is merged and folded
  into a new snapshot.
- Two devices may share a device number (copied settings). When one id stands for
  two different strokes, both stay: one gets a new id, and this device takes a new
  number.
- After a failed write everything is in memory, and saved with the next suspend,
  settings flush or close.
- KOReader moves only its own metadata with a book. The plugin wraps
  `DocSettings.updateLocation` and moves, copies or deletes the ink files too,
  backups included (under a free name if the target has one). Ink
  stays next to the book whatever `document_metadata_folder` says.
- Known limit: `gone` holds only ids. Two format 5 files of one book, written
  independently, both count from 1, so a stroke erased in one can take away
  another one when they are merged. It is still in `.v5.bak` or the `.merged` file.
- Known limit: `x.epub` and `x.pdf` in one folder share `x.sdr`, and so one ink
  file. EPUB and PDF ink use different lists, so they do not mix; two paged
  documents of the same name (`x.pdf`, `x.cbz`) would.

### Blocks and index of the snapshot

The snapshot stays one Lua chunk that every format 6 plugin can run as a whole.
Since December 2026 it is also laid out so that parts of it can be read alone:

- One block per page, `addp("12",(function() return {...} end)())`, and one per up
  to 200 anchored strokes of a **bucket**: `add((function() return {...} end)())`. The
  bucket is the `/body/DocFragment[n]` of the xpointer, or one for a document
  without fragments.
- Comment lines just before the final `return ink` say where they are:

  ```
  --BOOXPEN INDEX 1
  --A <strokes> <newest m> <xpointer>                  anchors of an anchored block
  --S P <page> <offset> <length> <strokes> <newest m> <ids>
  --S A <bucket> ... <ids> <first> <last> <offset> <length>   and of its --A lines
  --G <offset> <length>                                the line with d.gone
  --E <offset> <length> <hash> <file size>             the --S and --G lines
  return ink
  ```

  `<ids>` = counters per device number, `7:1-40,57;9:3`; it may cover more ids than
  the block has, never fewer. `<first> <last>` = place in the document order
  (`InkFile.pathKey`).
- The index is used only when the file size, the hash, the first line and the
  positions of all blocks fit. Otherwise the whole file is run, as before. The
  first snapshot written by this version has an index; a file over 2 MB without one is
  rewritten when the book is closed, even without changes.

Loading and writing (`LARGE_FILE` = 2 MB, `LARGE_JOURNAL` = 1 MB):

- A snapshot up to 2 MB is read at once and stays in memory. Of a larger one only
  the index is read; a block is read when its page, anchors or ids are asked for.
  `summary()` needs only the index.
- The file stays open, so blocks not read yet are still there when Syncthing renames
  another file over it. Blocks are read with `pread`: forked children share
  the file position.
- Unchanged blocks are dropped again: the last 8 pages and 16 anchored blocks stay (more when
  one view needs more). `EpubStorage.shadow` (weak) knows the stroke tables that the undo
  history or the selection still holds, so the same tables come back.
- A block must have the head, end, page, number of strokes and ids that the index
  says. If not, the whole file is run. If that fails too, the book is **read-only**: no
  snapshot is written, the file stays as it is, the user is told once (`on_damage`), and ink
  that is not in the journal goes into a file named like a conflict copy.
- Writing copies unchanged blocks byte by byte, 256 KB at a time, and
  serializes only changed ones; then flush, fsync, open and check the new file, rename.
- A journal is folded into a large snapshot only when it is at least 1 MB and a
  quarter of the snapshot. Else it **stays on disk** when the book is closed, and is
  replayed the next time. Upgrades, merges, replaced files and failed writes always
  cause a new snapshot.
- Go through `getStrokes(page)`, `each(f)`, `summary()`, `find(id)`, `hasPageInk()`,
  `hasAnchored()`; there is no table with all strokes any more. `getAnchored()` and
  `loadAll()` read everything.

## Finding anchored ink

crengine takes about 2 ms on the X1 to look up one anchor, and a book can have
thousands. `AnchorSpace` in `anchor.lua`:

- looks only at buckets that reach into the view. `/body/DocFragment[n]` is an xpointer
  itself, so the first and last one are found by binary search over their
  positions. Buckets that start below the view are left out. Ink whose text
  is gone counts as at the start of the document, so the first page looks
  at all others too, last.
- asks crengine once per anchor (`getPosFromXPointer`). The page follows from the
  position and the bottoms of all pages; the first one in every layout is compared with
  `getPageFromXPointer`, and if they differ, or in scroll mode, crengine is asked.
- waits at most about 80 ms per view (`PAINT_MS`), nearest anchors first. The rest
  follows in slices of 40 ms (`SLICE_MS`) with pauses, not while the pen writes, until
  done or until the view, the layout or the document changes. When a slice finds ink of
  the view, `on_found(anchors)` repaints it. An ink layer made before that is known by
  `progress()` and is not used again.
- `visible(true)` and `pageItems()` look up all they need at once, for exports and
  thumbnails in a forked child. `whenComplete(f)` waits for the rest of the view
  (Clear page). `resolveAll(ms)` works through the whole book in steps: the list
  of pages does that behind a message that a tap closes.
- keeps positions until the layout changes. A new stroke's anchor is known at once.

## Tests

`tests/run_tests.sh`: lint, unit, anchor (made-up document and clock, compared with
the earlier code), fuzz (random changes, crashes, damage, conflicts and replaced
files against a simple model, fixed seeds), contacts, e2e. `tests/ui_e2e.sh`: toolbar,
list, export. `tests/bench.sh <data> [plugin ...]` prints times for very large ink files.
`tests/fixtures/` has the storage and anchor code from before the index.

## Pen, finger and palm

While a session is on, and the reader is the topmost window:

1. A contact made by the pen never becomes a KOReader gesture, except inside
   `exclude` rects, the top 120 px and the bottom 120 px.
2. A finger contact is dropped if the pen is near or down, was so less than
   400 ms ago, or arrives before the finger lifts.
3. Otherwise the setting (`boox_pen_touch_mode`) decides:
   - **Taps pause while writing** (`auto`, default): everything passes, but only
     swipes for 20 s after the last finished pen stroke (also of the eraser or
     lasso). A pen that only hovers does not count.
   - **Taps and swipes** (`all`), **Swipes only** (`swipes`), **Nothing** (`pen`).

   Where only swipes pass, a swipe must be one finger, at least 12 % of the
   screen width long, mostly straight and quicker than 1 s.
4. A contact wider than a finger (`AMotionEvent_getTouchMajor`) is a palm.

`contacts.lua` learns the tool type (pen, rubber, finger) and the contact size by
wrapping `android.lib.AMotionEvent_getX`, because KOReader's Android input drops both.
When a dialog, menu or the keyboard is on top, everything passes.

## While the pen writes

Confirmed on the X1: any redraw of a window makes Android repaint the whole
panel from the last buffer of each window. Fast ink that is not in KOReader's
window yet disappears, and nothing brings it back. So on both devices:

- Copy a finished stroke to `Screen.bb` before anything refreshes the screen.
- No footer, clock, toolbar or status refresh while writing. Change such things
  once the pen has been up for about a second.
- X1 only: when the pen has left the page, show the changed area once more in
  mode 132 (GU16). That also restores greys around the ink. It blocks new ink on
  those pixels for about 0.45 s, so never do it while the pen is near.
- Finish the stroke in progress before EPUB text is laid out again.

## Export

- **PDF:** the ink goes into a copy, `<name> (ink).pdf`, next to the book. The
  book itself is never changed. `page:addInkAnnotation(strokes, colour, width,
  opacity)`, one annotation per stroke width and grey, then save straight away.
  KOReader cannot read ink back from a PDF, so our sidecar stays the master.
- **EPUB and every other format:** PNG images of the pages with ink.
- **Notes list as text:** excerpt, page and time of each note.

## What the Bigme apps offer, and where it is here

| Bigme reader / notes | Here |
|---|---|
| Pen, brush, ballpoint, highlighter, widths, colours | `tools.lua`; greys, plus red and blue on colour panels if cheap |
| Erase by touch, by area, whole page, rubber end, side button | `tools.lua`, backends |
| Ink tied to the text, also in margins | `anchor.lua`, `page_space.lua` |
| Text highlight, underline, typed notes | KOReader has these; the plugin leaves them alone |
| List of handwriting that jumps to the page | `notes_list.lua` |
| Lasso: move, resize, copy, delete | `selection.lua` |
| Undo, redo | `history.lua` |
| Export page, notes, PDF | `export.lua` |
| Split-view notepad, handwriting to text, templates | not planned; X1 Notes covers note pages |

## Other projects

Checked December 2026. None of them shares an ink format; `/Ink` annotations in
a PDF are the only thing other programs can read.

- **Ink Away** (MIT): Onyx firmware ink from Lua, ink tied to the nearest words,
  PDF export to a copy.
- **KOPencil** (MIT): finds the pen by wrapping Android's input functions.
- **Pencil**, **Fingerink** (AGPL): stylus drawing; Fingerink writes ink into the
  original PDF and saves at once, because closing the book can lose the edit.
- **Kalamos** (AGPL, ink parts GPL-3.0): the only one for Bigme devices, but it
  needs a patched KOReader.
- **Stylus Annotations**: no licence, so nothing may be copied from it.

KOReader v2026.07.1 allows one stylus callback, so two pen plugins cannot run
together.
