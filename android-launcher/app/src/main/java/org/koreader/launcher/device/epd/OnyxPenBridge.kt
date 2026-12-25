package org.koreader.launcher.device.epd

import android.app.Activity
import android.graphics.Color
import android.graphics.PixelFormat
import android.graphics.Rect
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.util.Log
import android.view.SurfaceHolder
import android.view.SurfaceView
import android.view.View
import android.view.ViewGroup
import com.onyx.android.sdk.pen.RawInputCallback
import com.onyx.android.sdk.pen.TouchHelper
import com.onyx.android.sdk.api.device.epd.EpdController
import com.onyx.android.sdk.data.note.TouchPoint
import com.onyx.android.sdk.pen.data.TouchPointList
import org.json.JSONArray
import java.util.concurrent.ConcurrentLinkedQueue

/**
 * OnyxPenBridge manages hardware-accelerated, low-latency stylus drawing
 * via Onyx Boox SDK's TouchHelper for Android 10+ (Boox OS 3.5, Max Lumi, etc.).
 *
 * Uses a transparent SurfaceView overlay attached to the Activity window,
 * ensuring proper SurfaceFlinger hardware-level scribble acceleration.
 *
 * Threads:
 * - KOReader's Lua thread calls the public functions. They only store what is
 *   wanted (volatile fields) and post [sync] or [applyParams] to the UI thread.
 * - The UI thread owns the overlay, the TouchHelper and the session.
 * - The SDK (SFTouchRender) posts its callbacks to the overlay view, so they
 *   also run on the UI thread, but possibly after the session they belong to
 *   was closed: see [SessionCallback].
 * - Everything about the stroke being gathered is guarded by [strokeLock].
 */
object OnyxPenBridge {
    private const val TAG = "OnyxPenBridge"

    // einkUpdate mode the boox_pen plugin uses to hand over the regions of
    // KOReader's ui/partial/fast refreshes while inking (Onyx is "full-only",
    // so those never reach einkUpdate otherwise). Must match the plugin.
    const val PEN_REPAINT_MODE = 0x40000000

    // Pen contacts in these strips always reach KOReader (menus, status bar)
    private const val MENU_STRIP_PX = 120f

    // The SDK's native reader is one global object. After a close, its old
    // thread clears the "running" flag once more on its way out; a session
    // opened before that would be stopped by it. Leave it this long.
    private const val REOPEN_GAP_MS = 100L

    // A pen that is "down" without any event for this long is not trusted
    // any more: a lost pen-up must not block finger input for good.
    private const val PEN_DOWN_TIMEOUT_MS = 3000L

    // How long the pen still counts as active after a lift
    private const val PEN_LIFT_GRACE_MS = 400L

    // Least time between two handwriting repaints. Measured on a Max Lumi:
    // closer together, they queue up and block KOReader for up to a second.
    private const val REPAINT_GAP_MS = 500L

    // A repaint of at least 1/4 of the screen is a page turn or a menu, once
    // the pen has been away for longer than the pen-up refresh takes to come
    private const val BIG_REPAINT = 4
    private const val PEN_AWAY_MS = 700L

    // How long a small repaint waits for others, when nobody is writing
    private const val JOIN_MS = 50L

    // Points closer than this (squared px) to the previous one are skipped
    private const val MIN_STEP_SQ = 9.0f

    private val supported: Boolean by lazy {
        Build.MANUFACTURER.equals("onyx", ignoreCase = true) ||
            Build.BRAND.equals("onyx", ignoreCase = true) ||
            Build.FINGERPRINT.contains("onyx", ignoreCase = true)
    }

    private val mainHandler = Handler(Looper.getMainLooper())

    /*--------------------- wanted state (any thread) ---------------------*/

    // Lua-side desire, independent of transient hardware state. The overlay
    // surface can be destroyed at any time (rotation, screen off/on); when it
    // comes back we must re-establish the session instead of staying dead
    // while Lua still believes inking is on.
    @Volatile private var drawingRequested = false
    @Volatile private var excludeRects: List<Rect> = emptyList()

    // Hardware pen width (EPD units). Lua stores the same value per stroke
    // and derives the vector width from it, so live and settled ink match.
    @Volatile private var currentStrokeWidth: Float = 5.0f
    // Always opaque ARGB. Lua's KOReader gray (0 = black) is converted in
    // setPenColor: a raw 0 here is ARGB transparent and kills live ink.
    @Volatile private var currentStrokeColor: Int = Color.BLACK
    // One of TouchHelper.STROKE_STYLE_*
    @Volatile private var currentStrokeStyle: Int = TouchHelper.STROKE_STYLE_BRUSH

    /*------------------------ session (UI thread) ------------------------*/

    private var activity: Activity? = null
    private var overlaySurfaceView: SurfaceView? = null
    private var isSurfaceReady = false
    private var surfaceWidth = 0
    private var surfaceHeight = 0
    private var touchHelper: TouchHelper? = null
    private var sessionId = 0
    private var lastCloseUptime = 0L
    // Exclusion zones changed while the pen was down; applied at pen-up
    private var rectsPending = false

    // Written on the UI thread, read anywhere
    @Volatile private var isDrawingActive = false
    @Volatile private var isPaused = false
    @Volatile private var activityResumed = false

    // Notes mode (default) copies Onyx Notes (knote2, fw 2023-12): no
    // enablePost toggling per stroke; while a session is active, KOReader's
    // refreshes go through the firmware's handwritingRepaint
    // (HANDWRITING_REPAINT -> SurfaceFlinger, always GC16), the only update
    // the panel commits while the handwriting scheme is active
    // (View.refreshScreen with the handwrite flag, e.g. REGAL 0x80006, is
    // dropped). Re-read at every session start; to fall back to toggling
    // scribble mode per stroke without a rebuild:
    //   adb shell setprop debug.koreader.boox.notes_mode 0
    @Volatile private var notesMode = true

    /*---------------------- current stroke (strokeLock) -------------------*/

    private enum class Kind { NONE, INK, ERASE }

    private val strokeLock = Any()

    // Session whose callbacks are accepted; 0 = none (stopped or paused)
    private var liveSession = 0

    private var strokeKind = Kind.NONE
    private var strokeWidth = "w=5"

    // Stroke points (flat "x,y,p," triples) gathered between begin and end
    private val activePoints = StringBuilder()
    private var activePointCount = 0
    private var lastPointText: String? = null
    private var lastAddedX = 0f
    private var lastAddedY = 0f
    private var firstX = 0f
    private var firstY = 0f

    // Eraser: its path is streamed to Lua at every poll instead of at lift,
    // so strokes vanish while the eraser moves (as in Notes).
    // eraseGotMoves: per-move points arrived, so the SDK's repeated full
    // point list adds nothing. chunkCarried: the first gathered point only
    // repeats the end of the previous chunk, to leave no gap between them.
    private var eraseGotMoves = false
    private var chunkCarried = false

    // Digitizer max pressure, used to normalize TouchPoint.pressure to 0..1
    private var maxPressure: Float = 0f
    private var pressureSeen = false

    // Queue of finalized strokes ready to be consumed by the Lua layer.
    // Each entry is a Lua table literal: {w=5,p={x,y,p,x,y,p,...}}
    private val pendingStrokes = ConcurrentLinkedQueue<String>()

    // Physical pen state, exposed to Lua so gesture suppression can tell
    // pen contacts apart from finger taps (the pen also emits emulated
    // finger events, indistinguishable otherwise). Active = down now, or
    // lifted very recently (covers tap/hold recognition latency).
    // Written under strokeLock.
    @Volatile private var penDown = false
    @Volatile private var lastPenEventUptime = 0L
    @Volatile private var lastPenEndUptime = -PEN_LIFT_GRACE_MS

    private fun prop(name: String): String {
        return try {
            Class.forName("android.os.SystemProperties")
                .getMethod("get", String::class.java, String::class.java)
                .invoke(null, name, "") as String
        } catch (_: Throwable) {
            ""
        }
    }

    private fun boolProp(name: String, default: Boolean): Boolean {
        val value = prop(name)
        return if (value.isEmpty()) default else value == "1" || value.equals("true", ignoreCase = true)
    }

    private fun longProp(name: String, default: Long): Long =
        prop(name).toLongOrNull()?.coerceIn(0L, 2000L) ?: default

    // Vendor calls may throw anything, including linkage errors
    private inline fun guarded(what: String, block: () -> Unit) {
        try {
            block()
        } catch (e: Throwable) {
            Log.e(TAG, "$what FAILED", e)
        }
    }

    /*---------------------------------------------------------------
     *                         SDK callbacks                         *
     *--------------------------------------------------------------*/

    /**
     * One object per session. The SDK posts its callbacks to the view, so
     * some still arrive after the session was stopped; without the session
     * check a late "begin" would leave the pen marked as down for good.
     */
    private class SessionCallback(private val session: Int) : RawInputCallback() {
        override fun onBeginRawDrawing(b: Boolean, point: TouchPoint) {
            Log.d(TAG, "onBeginRawDrawing at (${point.x}, ${point.y}, p=${point.pressure})")
            if (!notesMode) {
                guarded("enter scribble on pen-down") {
                    overlaySurfaceView?.let { EpdController.enterScribbleMode(it) }
                }
            }
            begin(session, Kind.INK, point)
        }

        override fun onEndRawDrawing(b: Boolean, point: TouchPoint) {
            end(session, Kind.INK, point)
            // Drop the handwriting scheme at lift: while it is active the
            // firmware gates every panel update, so the Lua layer's vector
            // repaint (polled ~100ms later) would never reach the panel.
            // Re-entered on the next pen-down. Notes mode never enters it.
            if (!notesMode) {
                guarded("leave scribble on pen-up") {
                    overlaySurfaceView?.let { EpdController.leaveScribbleMode(it) }
                }
            }
        }

        override fun onRawDrawingTouchPointMoveReceived(point: TouchPoint) =
            move(session, Kind.INK, point)

        override fun onRawDrawingTouchPointListReceived(pointList: TouchPointList) =
            list(session, Kind.INK, pointList)

        // Eraser (rubber end, or side button with enableSideBtnErase): the
        // path is gathered like a stroke and queued with e=1; Lua deletes
        // the strokes it crosses. No scribble-mode toggling: nothing is
        // inked live, and the Lua repaint must reach the panel.
        override fun onBeginRawErasing(b: Boolean, point: TouchPoint) {
            Log.d(TAG, "onBeginRawErasing at (${point.x}, ${point.y})")
            begin(session, Kind.ERASE, point)
        }

        override fun onEndRawErasing(b: Boolean, point: TouchPoint) =
            end(session, Kind.ERASE, point)

        override fun onRawErasingTouchPointMoveReceived(point: TouchPoint) =
            move(session, Kind.ERASE, point)

        override fun onRawErasingTouchPointListReceived(pointList: TouchPointList) =
            list(session, Kind.ERASE, pointList)
    }

    private fun begin(session: Int, kind: Kind, point: TouchPoint) {
        synchronized(strokeLock) {
            if (session != liveSession) return
            // The end of the previous stroke got lost: keep what there is
            queueActiveStroke()
            startStroke(kind)
            addPoint(point, false)
        }
    }

    private fun move(session: Int, kind: Kind, point: TouchPoint) {
        synchronized(strokeLock) {
            if (session != liveSession || !penDown) return
            lastPenEventUptime = SystemClock.uptimeMillis()
            if (strokeKind != kind) {
                // Side button pressed or released in mid-stroke
                queueActiveStroke()
                startStroke(kind)
            }
            if (kind == Kind.ERASE) eraseGotMoves = true
            addPoint(point, false)
        }
    }

    private fun list(session: Int, kind: Kind, pointList: TouchPointList) {
        synchronized(strokeLock) {
            if (session != liveSession || strokeKind != kind) return
            lastPenEventUptime = SystemClock.uptimeMillis()
            val pts = pointList.points
            if (pts.isNullOrEmpty()) return
            if (kind == Kind.ERASE) {
                if (eraseGotMoves) return
            } else if (activePointCount > 0) {
                // The SDK delivers the whole stroke again as one list (before
                // onEnd), on top of the per-move callbacks. Appending it
                // doubled every stroke and drew a straight line from its end
                // back to its start. A list starting at the stroke's first
                // point is that complete copy and replaces what moves
                // gathered; anything else (chunked delivery) is appended.
                val dx = pts[0].x - firstX
                val dy = pts[0].y - firstY
                if (dx * dx + dy * dy < 4f) resetPoints()
            }
            for (p in pts) addPoint(p, false)
        }
    }

    private fun end(session: Int, kind: Kind, point: TouchPoint) {
        synchronized(strokeLock) {
            if (session != liveSession) return
            // Forced: the 3 px downsampling must not eat the end of a stroke,
            // or a whole short one
            if (strokeKind == kind) addPoint(point, true)
            finishStroke()
        }
        if (rectsPending) applyRects()
    }

    // The functions below run with strokeLock held.

    private fun startStroke(kind: Kind) {
        resetPoints()
        strokeKind = kind
        // The width the stroke starts with; the setting may change meanwhile
        strokeWidth = "w=" + fmt(currentStrokeWidth)
        eraseGotMoves = false
        handwritingEntered = true
        penDown = true
        lastPenEventUptime = SystemClock.uptimeMillis()
    }

    /** Queues the current stroke, if any, and marks the pen as lifted. */
    private fun finishStroke() {
        queueActiveStroke()
        strokeKind = Kind.NONE
        if (penDown) {
            penDown = false
            lastPenEndUptime = SystemClock.uptimeMillis()
        }
    }

    // Queues the gathered points as a Lua table literal {<fields>,p={x,y,p,...}}
    private fun queueActiveStroke() {
        val nothingNew = activePointCount == 0 || (activePointCount == 1 && chunkCarried)
        if (strokeKind != Kind.NONE && !nothingNew) {
            // Duplicate a single point so the renderer can draw a dot
            if (activePointCount == 1) activePoints.append(lastPointText)
            // Drop the trailing comma
            activePoints.setLength(activePoints.length - 1)
            val fields = if (strokeKind == Kind.ERASE) "e=1" else strokeWidth
            pendingStrokes.add(
                StringBuilder(activePoints.length + fields.length + 12)
                    .append('{').append(fields)
                    .append(",p={").append(activePoints).append("}}")
                    .toString())
            Log.d(TAG, "Stroke queued ($fields): $activePointCount points")
        }
        resetPoints()
    }

    // Queues the eraser points gathered so far and keeps gathering. The next
    // chunk starts with the last point of this one, so that nothing between
    // the two is missed.
    private fun queueEraseChunk() {
        if (activePointCount == 0 || (activePointCount == 1 && chunkCarried)) return
        val carried = lastPointText
        queueActiveStroke()
        activePoints.append(carried)
        activePointCount = 1
        chunkCarried = true
    }

    private fun resetPoints() {
        activePoints.setLength(0)
        activePointCount = 0
        chunkCarried = false
    }

    // Compact, locale-independent number formatting for the Lua literal
    private fun fmt(v: Float): String {
        val r = Math.round(v * 100.0) / 100.0
        return if (r == Math.floor(r)) r.toLong().toString() else r.toString()
    }

    private fun normalizedPressure(raw: Float): Float {
        if (maxPressure <= 0f) {
            maxPressure = try {
                EpdController.getMaxTouchPressure()
            } catch (_: Throwable) {
                0f
            }
            if (maxPressure <= 0f) maxPressure = 4096f
            Log.i(TAG, "Max touch pressure: $maxPressure")
        }
        if (raw > 0f) pressureSeen = true
        // A digitizer that never reports pressure gets a medium one. On any
        // other, 0 is a real reading (landing, lifting) and stays thin.
        if (!pressureSeen) return 0.5f
        return (raw / maxPressure).coerceIn(0f, 1f)
    }

    /** [force] adds a point that is close to the previous one as well. */
    private fun addPoint(point: TouchPoint, force: Boolean) {
        val x = point.x
        val y = point.y
        if (activePointCount > 0) {
            val dx = x - lastAddedX
            val dy = y - lastAddedY
            val distance = dx * dx + dy * dy
            // Downsample to prevent point explosion
            if (distance == 0f || (distance < MIN_STEP_SQ && !force)) return
        } else {
            firstX = x
            firstY = y
        }
        lastAddedX = x
        lastAddedY = y
        // Pressure normalized to 0..1 against the digitizer maximum;
        // the Lua renderer maps it to a width multiplier.
        val text = fmt(x) + "," + fmt(y) + "," + fmt(normalizedPressure(point.pressure)) + ","
        lastPointText = text
        activePoints.append(text)
        activePointCount++
    }

    /** Ends a stroke in progress (its ink is kept) and ignores what follows. */
    private fun stopInput() {
        synchronized(strokeLock) {
            liveSession = 0
            finishStroke()
        }
    }

    /*---------------------------------------------------------------
     *                            session                            *
     *--------------------------------------------------------------*/

    fun isSupported(): Boolean = supported

    fun isDrawingActive(): Boolean = isDrawingActive

    /**
     * True while the physical pen is down, or briefly after lift (covers
     * tap/hold/swipe recognition latency, which resolves after the lift).
     */
    fun isPenActive(): Boolean {
        val now = SystemClock.uptimeMillis()
        if (penDown) return now - lastPenEventUptime < PEN_DOWN_TIMEOUT_MS
        return now - lastPenEndUptime < PEN_LIFT_GRACE_MS
    }

    /** True only while the physical pen is down. */
    fun isStrokeActive(): Boolean =
        penDown && SystemClock.uptimeMillis() - lastPenEventUptime < PEN_DOWN_TIMEOUT_MS

    /**
     * True when a pen contact at this window position belongs to the ink
     * session and must not reach KOReader as a touch.
     */
    fun ownsPenAt(x: Float, y: Float, height: Int): Boolean {
        if (!isDrawingActive || isPaused) return false
        if (y < MENU_STRIP_PX || y > height - MENU_STRIP_PX) return false
        return excludeRects.none { it.contains(x.toInt(), y.toInt()) }
    }

    /**
     * No eager overlay creation: the overlay SurfaceView is created lazily on
     * the first setDrawingMode(true) call. Creating it in onCreate puts a
     * fullscreen clickable SurfaceView above NativeActivity's content view,
     * which blanks the display and swallows touches (e.g. first-run dialogs).
     */
    fun init(activity: Activity) {
        if (!supported) return
        // The overlay belongs to one activity. Clean up if the old one is not
        // destroyed yet.
        this.activity?.let { if (it !== activity) onDestroy(it) }
        this.activity = activity
        Log.d(TAG, "OnyxPenBridge supported on this device; overlay will be created lazily")
    }

    /**
     * Ensures the transparent SurfaceView overlay exists and is attached to the Activity.
     * The overlay stays GONE (fully detached from compositing and touch dispatch)
     * until drawing mode is actually enabled, so normal KOReader startup, dialogs
     * and touch handling are never affected.
     */
    private fun ensureOverlayView(activity: Activity): SurfaceView {
        overlaySurfaceView?.let { return it }

        val surfaceView = SurfaceView(activity).apply {
            setZOrderOnTop(true)
            holder.setFormat(PixelFormat.TRANSPARENT)
            setBackgroundColor(Color.TRANSPARENT)
            visibility = View.GONE
            // Consume input so NativeActivity does not interpret pen strokes as page flips
            setOnTouchListener { v, event -> ownsPenAt(event.x, event.y, v.height) }
            isClickable = false
            isFocusable = false
        }

        surfaceView.holder.addCallback(object : SurfaceHolder.Callback {
            override fun surfaceCreated(holder: SurfaceHolder) {
                if (surfaceView !== overlaySurfaceView) return
                Log.i(TAG, "Overlay surface created (${surfaceView.width}x${surfaceView.height})")
                isSurfaceReady = true
                surfaceWidth = surfaceView.width
                surfaceHeight = surfaceView.height
                // Opens a session that waits for the surface, or revives one
                // whose surface was destroyed (rotation, screen off/on)
                sync()
            }

            override fun surfaceChanged(holder: SurfaceHolder, format: Int, width: Int, height: Int) {
                if (surfaceView !== overlaySurfaceView) return
                Log.d(TAG, "Overlay surface changed: ${width}x${height}")
                if (width == surfaceWidth && height == surfaceHeight) return
                // Rotated without losing the surface: the old limit rect
                // would leave a part of the page without ink
                surfaceWidth = width
                surfaceHeight = height
                requestRects()
            }

            override fun surfaceDestroyed(holder: SurfaceHolder) {
                if (surfaceView !== overlaySurfaceView) return
                isSurfaceReady = false
                // Lua's wish (drawingRequested) stays, surfaceCreated revives it
                closeSession("surface gone, requested=$drawingRequested")
            }
        })

        val params = ViewGroup.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT,
            ViewGroup.LayoutParams.MATCH_PARENT
        )
        activity.addContentView(surfaceView, params)
        overlaySurfaceView = surfaceView
        Log.i(TAG, "Overlay SurfaceView added to window")
        return surfaceView
    }

    private val syncRunnable = Runnable { sync() }

    private fun requestSync() {
        mainHandler.removeCallbacks(syncRunnable)
        mainHandler.post(syncRunnable)
    }

    /**
     * UI thread. Brings the session in line with what Lua asked for. Safe to
     * call at any time: quick off/on switches, a surface that is still being
     * created and a paused activity all end up here.
     */
    private fun sync() {
        val activity = activity ?: return
        if (!drawingRequested) {
            closeSession("not requested")
            hideOverlay()
            return
        }
        // Never read the pen for another app; onResume calls sync again
        if (!activityResumed) return
        try {
            if (isDrawingActive) {
                if (isPaused) resumeSession() else requestRects()
                acceptInput()
                return
            }
            val surfaceView = ensureOverlayView(activity)
            // Make the overlay part of layout/compositing so its Surface is
            // created; surfaceCreated() calls sync again.
            if (surfaceView.visibility != View.VISIBLE) {
                surfaceView.visibility = View.VISIBLE
                surfaceView.isClickable = true
            }
            if (!isSurfaceReady) {
                Log.i(TAG, "Overlay surface not ready yet, drawing mode starts when it is")
                return
            }
            val wait = lastCloseUptime + REOPEN_GAP_MS - SystemClock.uptimeMillis()
            if (lastCloseUptime > 0L && wait > 0L) {
                mainHandler.removeCallbacks(syncRunnable)
                mainHandler.postDelayed(syncRunnable, wait)
                return
            }
            openSession(surfaceView)
            acceptInput()
        } catch (e: Throwable) {
            Log.e(TAG, "Error enabling drawing mode on SurfaceView", e)
            closeSession("enable failed")
            hideOverlay()
        }
    }

    private fun acceptInput() {
        synchronized(strokeLock) {
            // Lua may have asked to stop since sync() looked
            if (drawingRequested) liveSession = sessionId
        }
    }

    private fun openSession(surfaceView: SurfaceView) {
        notesMode = boolProp("debug.koreader.boox.notes_mode", true)
        repaintGap = longProp("debug.koreader.boox.repaint_gap", REPAINT_GAP_MS)
        leaveOnBigRepaint = boolProp("debug.koreader.boox.leave_scheme", true)
        handwritingEntered = false
        Log.i(TAG, "session flags notesMode=$notesMode repaintGap=$repaintGap leaveScheme=$leaveOnBigRepaint")

        sessionId++
        val helper = TouchHelper.create(surfaceView, true, SessionCallback(sessionId))
        touchHelper = helper
        helper.debugLog(false)
        helper.setPostInputEvent(false)
        helper.setPenUpRefreshEnabled(false)
        applyRects()
        helper.openRawDrawing()
        helper.setRawDrawingEnabled(true)
        helper.setRawDrawingRenderEnabled(true)
        // Pen-only: keep finger/palm contacts out of the raw stream
        // (they used to merge into strokes as long teleport jumps).
        helper.enableFingerTouch(false)
        // Side button held = erase (the rubber end erases regardless)
        helper.enableSideBtnErase(true)
        // Scribble mode is NOT entered here: while the handwriting scheme is
        // active the panel executes no updates, which froze the first book
        // refresh at startup until a touch. Without notes mode,
        // onBeginRawDrawing enters it at every pen-down (and onEndRawDrawing
        // leaves it), which covers the first stroke as well.
        //
        // State 2 (DRAWING), not 1 (START): openRawDrawing() already sent 1
        // and setRawDrawingEnabled(true) moved SurfaceFlinger on to 2
        // (EpdPenManager.startDrawing/resumeDrawing in onyxsdk-pen 1.3.6).
        // Sending 1 here knocked it back to START, which is why live ink used
        // to need a delayed startStroke "prime" (removed: instant with state 2).
        EpdController.setScreenHandWritingPenState(surfaceView, 2)
        // openRawDrawing() resets the stroke style to PENCIL: apply AFTER open
        applyStrokeParams(helper)
        isPaused = false
        isDrawingActive = true
        Log.i(TAG, "Drawing mode ENABLED (${surfaceWidth}x${surfaceHeight}, ${excludeRects.size} exclusion zones)")
    }

    private fun resumeSession() {
        val helper = touchHelper ?: return
        // Another app may have used the pen meanwhile; the stroke settings
        // and regions in SurfaceFlinger are global.
        applyRects()
        // No enterScribbleMode here (see openSession): it would freeze panel
        // updates after wake until the next pen stroke.
        overlaySurfaceView?.let { EpdController.setScreenHandWritingPenState(it, 2) }
        helper.setRawDrawingEnabled(true)
        applyStrokeParams(helper)
        isPaused = false
    }

    private fun closeSession(reason: String) {
        stopInput()
        rectsPending = false
        val helper = touchHelper
        if (helper == null && !isDrawingActive) return
        isDrawingActive = false
        isPaused = false
        touchHelper = null
        overlaySurfaceView?.let { view ->
            guarded("leaving scribble mode") { EpdController.leaveScribbleMode(view) }
            guarded("pen state 0") { EpdController.setScreenHandWritingPenState(view, 0) }
        }
        if (helper != null) {
            guarded("disabling raw drawing") { helper.setRawDrawingEnabled(false) }
            guarded("closing raw drawing") { helper.closeRawDrawing() }
        }
        lastCloseUptime = SystemClock.uptimeMillis()
        Log.i(TAG, "Drawing mode DISABLED ($reason)")
    }

    // Hidden, the overlay neither composites over KOReader nor intercepts touches
    private fun hideOverlay() {
        overlaySurfaceView?.let {
            it.visibility = View.GONE
            it.isClickable = false
        }
    }

    // The hardware EPD render params live on EpdController. TouchHelper passes
    // most of them on; setting them explicitly as well is known to work.
    private fun applyStrokeParams(helper: TouchHelper) {
        val style = currentStrokeStyle
        val width = currentStrokeWidth
        val color = currentStrokeColor
        guarded("setting hardware stroke params") {
            helper.setStrokeStyle(style)
            helper.setStrokeWidth(width)
            helper.setStrokeColor(color)
            EpdController.setStrokeStyle(style)
            EpdController.setStrokeWidth(width)
            EpdController.setStrokeColor(color)
            Log.i(TAG, "hardware stroke params set (style=$style, w=$width)")
        }
    }

    private val applyParams = Runnable {
        // Without a session they are applied when one opens or resumes
        if (isDrawingActive && !isPaused) touchHelper?.let { applyStrokeParams(it) }
    }

    private fun requestParams() {
        if (!supported) return
        mainHandler.removeCallbacks(applyParams)
        mainHandler.post(applyParams)
    }

    /**
     * UI thread. Sends the drawing area and the exclusion zones. Works on a
     * running session: SDK 1.3.6 writes them to its native reader and to
     * SurfaceFlinger at once, and Onyx Notes changes them the same way,
     * without pausing the pen.
     */
    private fun applyRects() {
        rectsPending = false
        val helper = touchHelper ?: return
        val limit = Rect(0, 0, surfaceWidth, surfaceHeight)
        // The SDK ignores an empty list, which would keep the old zones.
        // One empty rect clears them (Onyx Notes does the same).
        val exclude = excludeRects.ifEmpty { listOf(Rect()) }
        guarded("setting limit and exclude rects") {
            helper.setLimitRect(listOf(limit), exclude)
            Log.d(TAG, "exclusion zones: ${excludeRects.size}")
        }
    }

    // Changing the regions under a moving pen could cut its stroke in two
    private fun requestRects() {
        if (!isDrawingActive) return
        if (penDown && isPenActive()) rectsPending = true else applyRects()
    }

    /** JSON array of {x, y, w, h}, or null when it cannot be read. */
    private fun parseRects(json: String?): List<Rect>? {
        if (json.isNullOrEmpty()) return emptyList()
        return try {
            val array = JSONArray(json)
            (0 until array.length()).map { i ->
                val item = array.getJSONObject(i)
                val x = item.getInt("x")
                val y = item.getInt("y")
                Rect(x, y, x + item.getInt("w"), y + item.getInt("h"))
            }.filter { !it.isEmpty }
        } catch (e: Exception) {
            // Lua encoders write an empty table as {}
            if (json.trim() == "{}") return emptyList()
            Log.w(TAG, "Failed parsing exclude rects", e)
            null
        }
    }

    /*---------------------------------------------------------------
     *                      called from Lua (JNI)                    *
     *--------------------------------------------------------------*/

    /**
     * Toggles hardware inking mode on/off.
     * excludeRectsJson: JSON array of [{x, y, w, h}], regions without ink.
     *
     * Switching off ends a stroke in progress right away, so a poll after
     * this call returns everything that was written. What has not been polled
     * when inking is switched on again is dropped: it may belong to another
     * page or book.
     */
    fun setDrawingMode(enabled: Boolean, excludeRectsJson: String?) {
        if (!supported) return
        if (enabled) {
            parseRects(excludeRectsJson)?.let { excludeRects = it }
            if (!drawingRequested) clearPendingStrokes()
            drawingRequested = true
        } else {
            drawingRequested = false
            stopInput()
        }
        requestSync()
    }

    /**
     * Replaces the exclusion zones of a running session without closing it.
     * Also sends the drawing area again, so call it after a rotation too (a
     * half turn does not change the surface size and is not noticed here).
     */
    fun setExcludeRects(excludeRectsJson: String?) {
        if (!supported) return
        excludeRects = parseRects(excludeRectsJson) ?: return
        mainHandler.post { requestRects() }
    }

    fun setPenWidth(width: Float) {
        currentStrokeWidth = width
        requestParams()
    }

    /**
     * color: KOReader 8-bit gray (0 = black, 255 = white), converted to opaque
     * ARGB. Values outside 0..255 are taken as ARGB already.
     */
    fun setPenColor(color: Int) {
        currentStrokeColor = if (color in 0..255) Color.rgb(color, color, color) else color
        requestParams()
    }

    /**
     * style: 0 pencil, 1 brush (fountain pen), 2 marker, 3 ballpoint.
     * SDK 1.3.6 has PENCIL, BRUSH, MARKER, NEO_BRUSH and CHARCOAL, so no
     * ballpoint. Onyx Notes uses PENCIL for its pencil and its ballpoint.
     */
    fun setPenStyle(style: Int) {
        currentStrokeStyle = when (style) {
            0, 3 -> TouchHelper.STROKE_STYLE_PENCIL
            2 -> TouchHelper.STROKE_STYLE_MARKER
            else -> TouchHelper.STROKE_STYLE_BRUSH
        }
        requestParams()
    }

    /**
     * Drains all pending completed strokes and returns them as one Lua table
     * literal ({{w=5,p={...}},...}), or "" when nothing is pending.
     */
    fun pollStrokesJson(): String {
        synchronized(strokeLock) {
            if (strokeKind == Kind.ERASE) queueEraseChunk()
        }
        if (pendingStrokes.isEmpty()) return ""

        val sb = StringBuilder("{")
        while (true) {
            val stroke = pendingStrokes.poll() ?: break
            if (sb.length > 1) sb.append(',')
            sb.append(stroke)
        }
        return sb.append('}').toString()
    }

    fun clearPendingStrokes() {
        synchronized(strokeLock) {
            pendingStrokes.clear()
            resetPoints()
        }
    }

    /*---------------------------------------------------------------
     *                         screen refreshes                      *
     *--------------------------------------------------------------*/

    /**
     * Notes mode only: sends an eink refresh request as a handwriting repaint,
     * so it reaches the panel while the handwriting scheme is active.
     * Coordinates are relative to [view], like View.refreshScreen. An empty
     * region means the whole view. Returns false when the caller should use
     * its normal refresh path; [fallback] is that path, for a session that
     * ends before [delay] is over.
     *
     * Each repaint updates the whole panel and takes a few hundred ms, so
     * requests that come faster are joined into one over all their regions:
     * the call sends a region only, and the panel gets the newest content. The
     * first one goes out at once, the last one is never dropped.
     */
    fun routeRefresh(view: View, delay: Long, left: Int, top: Int, right: Int, bottom: Int,
                     fallback: (() -> Unit)? = null): Boolean {
        if (!notesMode || !isDrawingActive || isPaused) return false
        synchronized(repaintLock) {
            if (right <= left || bottom <= top) repaintFull = true
            else repaintRegion.union(left, top, right, bottom)
            repaintView = view
            if (fallback != null) repaintFallbacks.add(fallback)
            val now = SystemClock.uptimeMillis()
            // In the normal scheme updates may overlap
            val gap = if (handwritingEntered) repaintGap else repaintGap / 2
            var due = maxOf(now + delay.coerceAtLeast(0L), lastRepaintUptime + gap)
            // A menu comes as several regions, the small one first: without
            // this it went out alone and the rest had to wait for the gap
            if (!repaintFull && !isBig(view, repaintRegion) && penAway(now)) due = maxOf(due, now + JOIN_MS)
            // Never later than already planned, or fast turns would starve it
            if (repaintDue == 0L || due < repaintDue) {
                repaintDue = due
                mainHandler.removeCallbacks(repaintRunnable)
                mainHandler.postAtTime(repaintRunnable, due)
            }
        }
        return true
    }

    /**
     * UI thread. The first pen-down of a session switches the panel to the
     * handwriting scheme, and it stays there after the pen has lifted. Its
     * updates never overlap: each one holds up SurfaceFlinger until the panel
     * is done, and with it KOReader, which waits up to a second for a free
     * window buffer (ANativeWindow_lock). Page turns after writing crawled.
     *
     * Pausing the pen in SurfaceFlinger (state 3) brings the normal scheme
     * back without a panel update, and state 2 arms the pen again: this is
     * how it is between opening a session and the first stroke. The raw input
     * reader is not touched, and the next pen-down enters the scheme as usual.
     */
    private fun leaveHandwriting() {
        if (!handwritingEntered || !leaveOnBigRepaint || isStrokeActive()) return
        if (!penAway(SystemClock.uptimeMillis())) return
        val view = overlaySurfaceView ?: return
        handwritingEntered = false
        guarded("leaving the handwriting scheme") {
            EpdController.setScreenHandWritingPenState(view, 3)
            EpdController.setScreenHandWritingPenState(view, 2)
        }
    }

    private fun penAway(now: Long): Boolean = !penDown && now - lastPenEndUptime >= PEN_AWAY_MS

    private fun isBig(view: View, r: Rect): Boolean =
        r.width().toLong() * r.height() >= view.width.toLong() * view.height / BIG_REPAINT

    // A pen went down since the panel was last in the normal scheme
    @Volatile private var handwritingEntered = false
    // adb shell setprop debug.koreader.boox.leave_scheme 0: stay in it
    @Volatile private var leaveOnBigRepaint = true

    private val repaintLock = Any()
    private val repaintRegion = Rect()
    private var repaintFull = false
    private var repaintView: View? = null
    private val repaintFallbacks = ArrayList<() -> Unit>()
    private var repaintDue = 0L
    private var lastRepaintUptime = 0L
    // adb shell setprop debug.koreader.boox.repaint_gap 0: send every request
    @Volatile private var repaintGap = REPAINT_GAP_MS

    private val repaintRunnable = Runnable { repaint() }

    private fun repaint() {
        val view: View
        val region: Rect
        val fallbacks: List<() -> Unit>
        synchronized(repaintLock) {
            view = repaintView ?: return
            region = if (repaintFull) Rect(0, 0, view.width, view.height) else Rect(repaintRegion)
            fallbacks = ArrayList(repaintFallbacks)
            repaintView = null
            repaintFallbacks.clear()
            repaintFull = false
            repaintRegion.setEmpty()
            repaintDue = 0L
            lastRepaintUptime = SystemClock.uptimeMillis()
        }
        if (!isDrawingActive || isPaused) {
            guarded("refresh after the session") { fallbacks.forEach { it() } }
        } else {
            if (isBig(view, region)) leaveHandwriting()
            guarded("handwritingRepaint") {
                EpdController.handwritingRepaint(view, region.left, region.top, region.right, region.bottom)
            }
        }
    }

    /*---------------------------------------------------------------
     *                       activity lifecycle                      *
     *--------------------------------------------------------------*/

    fun onPause() {
        activityResumed = false
        if (!isDrawingActive || isPaused) return
        stopInput()
        isPaused = true
        guarded("pausing raw drawing") { touchHelper?.setRawDrawingEnabled(false) }
        overlaySurfaceView?.let { view ->
            guarded("leaving scribble mode") { EpdController.leaveScribbleMode(view) }
            guarded("pen state 3") { EpdController.setScreenHandWritingPenState(view, 3) }
            handwritingEntered = false
        }
    }

    fun onResume() {
        activityResumed = true
        if (supported) sync()
    }

    fun onDestroy(activity: Activity) {
        // A new activity may have taken over already
        if (activity !== this.activity) return
        drawingRequested = false
        mainHandler.removeCallbacks(syncRunnable)
        closeSession("activity destroyed")
        overlaySurfaceView?.let { v ->
            guarded("removing overlay view") { (v.parent as? ViewGroup)?.removeView(v) }
        }
        overlaySurfaceView = null
        isSurfaceReady = false
        excludeRects = emptyList()
        this.activity = null
        clearPendingStrokes()
    }
}
