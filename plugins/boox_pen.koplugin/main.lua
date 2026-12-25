local Dispatcher = require("dispatcher")
local Event = require("ui/event")
local Geom = require("ui/geometry")
local Screen = require("device").screen
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local _ = require("gettext")
local logger = require("logger")
local time = require("ui/time")

local Anchor = require("anchor")
local Backends = require("backends/init")
local EpubStorage = require("epub_storage")
local History = require("history")
local InkLayer = require("ink_layer")
local PageSnapshot = require("page_snapshot")
local PageSpace = require("page_space")
local Renderer = require("renderer")
local Tools = require("tools")

-- Parts that may not be installed
local function optional(name)
    local ok, mod = pcall(require, name)
    if ok and type(mod) == "table" then return mod end
    if not ok and not tostring(mod):find("not found", 1, true) then
        logger.warn("BooxPen: cannot load", name, mod)
    end
    return nil
end
local Contacts = optional("contacts")
local Toolbar = optional("toolbar")
local NotesList = optional("notes_list")
local Export = optional("export")

local BooxPen = WidgetContainer:extend{
    name = "boox_pen",
    is_drawing_active = false, -- a pen session is running
    inking_wanted = false,     -- the user has inking on (it may be paused)
    show_annotations = true,
    backend = nil,
    storage = nil,
    space = nil,
    poll_timer = nil,
    patched_view = nil,
    orig_paintTo = nil,
    is_duplicate = false,
    pending_auto_enable = false,
}

local PEN_WIDTHS = {
    { text = _("Fine"), width = 3 },
    { text = _("Medium"), width = 5 },
    { text = _("Bold"), width = 7 },
    { text = _("Heavy"), width = 10 },
}
-- Ink thickness relative to the pen width
local INK_WEIGHTS = {
    { text = _("Thinner"), weight = 0.8 },
    { text = _("Normal"), weight = 1.0 },
    { text = _("Slightly bolder"), weight = 1.2 },
    { text = _("Bolder"), weight = 1.5 },
}
-- What fingers may do on the page during a pen session, see contacts.lua
local TOUCH_MODES = {
    { text = _("Taps pause while writing"), mode = "auto" },
    { text = _("Taps and swipes"), mode = "all" },
    { text = _("Swipes only"), mode = "swipes" },
    { text = _("Nothing (pen only)"), mode = "pen" },
}
local function touchMode()
    return G_reader_settings:readSetting("boox_pen_touch_mode") or "auto"
end
local TOOL_NAMES = {
    pen = _("Pen"), highlighter = _("Highlighter"), eraser = _("Eraser"), lasso = _("Lasso"),
}

-- Linux evdev constants (stable ABI). Used by the gesture suppression hook.
-- The Boox stylus also emits emulated finger (multitouch) events which KOReader
-- would otherwise interpret as pan/swipe and turn pages mid-stroke.
local EV_ABS = 3
local EV_SYN = 0
local SYN_REPORT = 0
local ABS_X = 0
local ABS_Y = 1
local ABS_MT_SLOT = 47
local ABS_MT_POSITION_X = 53
local ABS_MT_POSITION_Y = 54
local ABS_MT_TRACKING_ID = 57
-- Contacts that move less than this stay usable as taps (menu, dismiss, etc.)
local TAP_SLOP_PX = 24
-- Top menu bar / bottom status bar stay fully touchable while inking
local MENU_ZONE_PX = 140
-- No ink there
local EXCLUDE_PX = 120
-- Normalized gap above which one raw stroke is split: pen micro-lifts and
-- stray contacts must not render as long connector lines (~0.05 ~= 80px).
local STROKE_SPLIT_GAP = 0.05
-- Delay between the reader's first paint and auto-enabling inking, so the
-- first page refresh reaches the panel before the pen session starts
local AUTO_ENABLE_DELAY = 1
-- Seconds the pen must rest before new ink is pushed to the panel
local PEN_UP_REFRESH_DELAY = 0.5
-- Seconds the pen must rest before anything else on the screen may change
local UI_DELAY = 1
-- Seconds between polls while the pen is around, and while it is away
local POLL_ACTIVE = 0.05
local POLL_IDLE = 0.14
-- Pieces of an eraser path at most this far apart (seconds) are one pass
local ERASE_PASS_GAP = 0.6
-- Cached ink layers (views) kept, about 2.6 MB each on the Max Lumi: the
-- current page plus the ones just turned away from
local INK_CACHE_SIZE = 3

local EMPTY = {}

-- Events after which the page looks different: ink written before one of them
-- must be placed on the page as it was
local LAYOUT_EVENTS = {}
for _i, name in ipairs({
    "GotoPage", "GotoXPointer", "GotoViewRel", "GotoRelativePage", "GotoPercent", "GotoPos", "PanningRel",
    "ScrollPanRel", "ScrollPageRel", "ChangeSize", "SetFontSize", "SetFont", "SetFontBaseWeight", "SetLineSpace",
    "SetWordSpacing", "SetPageHorizMargins", "SetPageTopMargin", "SetPageBottomMargin", "SetPageMargins",
    "SetPageTopAndBottomMargin", "SetViewMode", "SetVisiblePages", "ApplyStyleSheet", "UpdatePos",
    "SetRotationMode", "SetScreenMode", "SwapScreenMode", "SetDimensions", "SetZoomMode", "ZoomUpdate", "PageCrop",
    "ReflowUpdated", "ToggleReflow", "SetScrollMode", "RestoreBookLocation",
}) do LAYOUT_EVENTS[name] = true end

-- Android system property (debug.* can be set with `adb shell setprop`), or
-- nil when unset or unavailable
local on_android = pcall(require, "android")
local function getprop(name)
    if not on_android then return nil end
    local ok, f = pcall(io.popen, "getprop " .. name)
    if not ok or not f then return nil end
    local v = f:read("*l")
    f:close()
    if v == nil or v == "" then return nil end
    return v
end

-- Read once, when the first document opens on a device with a pen.
-- debug.koreader.boox.ink_cache 0: rasterize the ink again on every repaint.
-- debug.koreader.boox.perf 1: log render and storage timings at info level.
-- debug.koreader.boox.partial_post 0: post the whole screen to the Android
-- window on every refresh (see window_post.lua).
-- debug.koreader.boox.direct_erase 0: repaint the reader after erase/undo
-- instead of restoring the clean page under the removed ink.
local INK_CACHE, PERF, DIRECT_ERASE = true, false, true
local props_read = false
local function readProps(backend)
    if props_read then return end
    props_read = true
    INK_CACHE = getprop("debug.koreader.boox.ink_cache") ~= "0"
    PERF = getprop("debug.koreader.boox.perf") == "1"
    DIRECT_ERASE = INK_CACHE and getprop("debug.koreader.boox.direct_erase") ~= "0"
    if backend.partial_post ~= nil then
        backend.partial_post = getprop("debug.koreader.boox.partial_post") ~= "0"
    end
end

local function perfLog(what, t0, ...)
    if not PERF then return end
    logger.info("BooxPen perf:", what, string.format("%.1fms", (time.monotonic() - t0) / 1000), ...)
end

local function boxesOverlap(a, b)
    return a[1] < b[3] and b[1] < a[3] and a[2] < b[4] and b[2] < a[4]
end

-- Smallest {x, y, w, h} covering both regions; either may be nil.
local function unionRegion(a, b)
    if not a then return b end
    if not b then return a end
    local x0, y0 = math.min(a.x, b.x), math.min(a.y, b.y)
    local x1 = math.max(a.x + a.w, b.x + b.w)
    local y1 = math.max(a.y + a.h, b.y + b.h)
    return { x = x0, y = y0, w = x1 - x0, h = y1 - y0 }
end

local function notify(text, timeout)
    UIManager:show(require("ui/widget/notification"):new{ text = text, timeout = timeout or 1.5 })
end

local function inform(text)
    UIManager:show(require("ui/widget/infomessage"):new{ text = text })
end

-- Input hooks chain forever once registered, so they are installed once per
-- process and act on whichever reader instance is currently active.
local hooks_installed = false
local active_instance = nil
local contact_state = {}
local contact_slot = 0

-- Tells the backend about every refresh, after it was sent to the panel
local REFRESH_IMPS = {
    "refreshPartialImp", "refreshFlashPartialImp",
    "refreshUIImp", "refreshFlashUIImp", "refreshFastImp", "refreshFullImp",
}
local refresh_hooked = false

-- Once per run, never removed: window_post.lua wraps the same functions
local function installRefreshHook()
    if refresh_hooked then return end
    refresh_hooked = true
    for _i, name in ipairs(REFRESH_IMPS) do
        local orig = Screen[name]
        if type(orig) == "function" then
            Screen[name] = function(fb, x, y, w, h, ...)
                orig(fb, x, y, w, h, ...)
                local plugin_self = active_instance
                if not (plugin_self and plugin_self.is_drawing_active) then return end
                if not (x and y and w and h) then
                    x, y, w, h = 0, 0, fb:getWidth(), fb:getHeight()
                end
                plugin_self:callBackend("screenUpdated", x, y, w, h, name == "refreshFullImp")
            end
        end
    end
end

-- KOReader's file manager moves only its own metadata with a book; take the
-- ink along. For the whole run: files are managed while no book is open.
local docsettings_hooked = false
local function followFileMoves()
    if docsettings_hooked then return end
    docsettings_hooked = true
    local ok, DocSettings = pcall(require, "docsettings")
    if not ok or type(DocSettings.updateLocation) ~= "function" then return end
    local orig = DocSettings.updateLocation
    DocSettings.updateLocation = function(doc_path, new_path, copy, ...)
        local rok, err = pcall(EpubStorage.relocate, doc_path, new_path, copy)
        if not rok then logger.warn("BooxPen: could not take the ink along:", err) end
        orig(doc_path, new_path, copy, ...)
        -- KOReader is done with the folder, unless there was no metadata
        if DocSettings.removeSidecarDir and not copy and doc_path ~= new_path then
            pcall(DocSettings.removeSidecarDir, EpubStorage:getSidecarDir(doc_path))
        end
    end
end

function BooxPen:init()
    local backend = Backends.detect()
    -- Without a pen the plugin must not do anything
    if not backend then return end
    followFileMoves()
    self:onDispatcherRegisterActions()
    if backend.appStarted then
        local ok, err = pcall(backend.appStarted, backend)
        if not ok then logger.warn("BooxPen: backend", backend.name, "appStarted failed:", err) end
    end
    -- Reader only: the file manager has no document to annotate
    if not self.ui or not self.ui.document then return end
    -- A second copy of this plugin (e.g. a stale one in koreader/plugins)
    -- must stay inert: two instances fight over painting, polling and the
    -- sidecar file.
    if self.ui.boox_pen then
        logger.warn("BooxPen: duplicate plugin instance from", self.path, "- disabled")
        self.is_duplicate = true
        return
    end
    readProps(backend)
    self.backend = backend
    self.excludes = {}
    self.tools = Tools.new(G_reader_settings)
    self.ui.menu:registerToMainMenu(self)
    self.auto_enable_drawing = G_reader_settings:nilOrTrue("boox_pen_auto_enable")
    self.show_annotations = G_reader_settings:nilOrTrue("boox_pen_show_annotations")
end

function BooxPen:onDispatcherRegisterActions()
    local function add(name, event, title)
        Dispatcher:registerAction(name, { category = "none", event = event, title = title, reader = true })
    end
    add("boox_pen_toggle", "BooxPenToggle", _("Pen: toggle inking"))
    add("boox_pen_undo", "BooxPenUndo", _("Pen: undo"))
    add("boox_pen_redo", "BooxPenRedo", _("Pen: redo"))
    add("boox_pen_next_tool", "BooxPenNextTool", _("Pen: next tool"))
    add("boox_pen_eraser", "BooxPenEraser", _("Pen: eraser on/off"))
    add("boox_pen_show", "BooxPenShowInk", _("Pen: show/hide ink"))
    add("boox_pen_paste", "BooxPenPaste", _("Pen: paste ink"))
end

function BooxPen:isInert()
    return self.is_duplicate or not self.backend or not self.ui or not self.ui.document
end

-- Every backend call goes through here: vendor code must not take KOReader
-- down. Returns nil on failure.
function BooxPen:callBackend(method, ...)
    local f = self.backend and self.backend[method]
    if not f then return nil end
    local ok, res = pcall(f, self.backend, ...)
    if ok then return res end
    self.backend_errors = (self.backend_errors or 0) + 1
    if self.backend_errors <= 20 then
        logger.warn("BooxPen: backend", self.backend.name, method, "failed:", res)
    end
    return nil
end

-- Menu zones, and what the toolbar or the selection frame covers
function BooxPen:isFreeForTouch(x, y)
    if y < MENU_ZONE_PX or y > Screen:getHeight() - MENU_ZONE_PX then return true end
    for _name, r in pairs(self.excludes) do
        if type(r) == "function" then r = r() end
        if r and x >= r.x and x < r.x + r.w and y >= r.y and y < r.y + r.h then return true end
    end
    return false
end

-- While inking is on, the pen's emulated finger events must not drive the
-- reader (page turns, scrolling, text selection). Two layers:
--   1. evdev layer: pen *movement* is voided so no pan/swipe is recognized
--      (taps keep working, menus stay reachable).
--   2. gesture layer: any residual tap/hold/swipe/pan whose position is in
--      the content area is swallowed, so pen lifts never select text or turn
--      pages. Top/bottom menu zones always pass through untouched.
-- contacts.lua does this better where it is installed; these hooks are the
-- fallback.
function BooxPen:setupGestureSuppression()
    if hooks_installed then return end
    local ok, Device = pcall(require, "device")
    if not ok or not Device or not Device.input then
        logger.warn("BooxPen: input hook API unavailable, pen strokes may turn pages")
        return
    end
    if type(Device.input.registerEventAdjustHook) == "function" then
    Device.input:registerEventAdjustHook(function(_, ev)
        local plugin_self = active_instance
        if not plugin_self or not plugin_self.is_drawing_active then return end
        if ev.type ~= EV_ABS then return end
        local code = ev.code
        if code == ABS_MT_SLOT then
            contact_slot = ev.value
            return
        end
        if code == ABS_MT_TRACKING_ID then
            if ev.value == -1 then
                contact_state[contact_slot] = nil
            else
                contact_state[contact_slot] = {}
            end
            return
        end
        local is_x = (code == ABS_MT_POSITION_X or code == ABS_X)
        local is_y = (code == ABS_MT_POSITION_Y or code == ABS_Y)
        if not (is_x or is_y) then return end

        local st = contact_state[contact_slot]
        if not st then
            st = {}
            contact_state[contact_slot] = st
        end
        if st.menu then return end -- menu-zone contact: leave fully alone

        local val = ev.value
        if is_x then
            if st.x0 == nil then st.x0 = val end
            st.x = val
        else
            if st.y0 == nil then st.y0 = val end
            st.y = val
        end
        if st.x == nil or st.y == nil then return end -- need both axes first
        if st.x0 == nil then st.x0 = st.x end
        if st.y0 == nil then st.y0 = st.y end

        -- Menu zones (top/bottom bars) stay fully touchable
        if plugin_self:isFreeForTouch(st.x, st.y) then
            st.menu = true
            return
        end

        local dx = st.x - st.x0
        local dy = st.y - st.y0
        if (dx * dx + dy * dy) > (TAP_SLOP_PX * TAP_SLOP_PX) then
            -- Real movement: a pen stroke, not a tap. Void the coordinate so
            -- no pan/swipe gesture is recognized. The Onyx SDK raw path still
            -- receives the full stroke independently of this event stream.
            ev.type = EV_SYN
            ev.code = SYN_REPORT
            ev.value = 0
        end
    end)
    end
    if type(Device.input.registerGestureAdjustHook) == "function" then
    Device.input:registerGestureAdjustHook(function(_, ges)
        local plugin_self = active_instance
        if not plugin_self or not plugin_self.is_drawing_active then return end
        if type(ges) ~= "table" or type(ges.pos) ~= "table" then return end
        local pos = ges.pos
        if type(pos.x) ~= "number" or type(pos.y) ~= "number" then return end
        -- Menu zones stay fully interactive so inking can be toggled back off
        if plugin_self:isFreeForTouch(pos.x, pos.y) then return end
        -- Only suppress while the physical pen is involved. The pen also
        -- emits emulated finger events, so shape alone cannot tell pen from
        -- finger: consult the native pen state instead. Finger taps (menus,
        -- dialogs, dismissal) pass through untouched.
        if not plugin_self:isPenActive() then return end
        -- Swallow content-area gestures from the pen's emulated finger
        -- stream. "none" matches no touch zone/handler, so this is a no-op
        -- downstream, while contact bookkeeping stays consistent.
        logger.dbg("BooxPen: swallowing", ges.ges, "gesture at", pos.x, pos.y)
        ges.ges = "none"
    end)
    end
    hooks_installed = true
    logger.info("BooxPen: pen gesture suppression hook installed")
end

-- True while the physical stylus is down (or was, very recently, to cover
-- tap/hold recognition latency).
function BooxPen:isPenActive()
    return self:callBackend("isPenActive") and true or false
end

function BooxPen:readerIsOnTop()
    local stack = UIManager._window_stack
    -- Toasts (notifications) do not take touches
    for i = #stack, 1, -1 do
        local widget = stack[i].widget
        if not widget.toast then return widget == self.ui or widget == self.ui.dialog end
    end
    return false
end

function BooxPen:installContacts()
    if not (Contacts and Contacts.install) then
        self:setupGestureSuppression()
        return
    end
    local ok, err = pcall(Contacts.install, {
        is_active = function()
            return active_instance == self and self.is_drawing_active and self:readerIsOnTop()
        end,
        backend = self.backend,
        get_mode = touchMode,
        last_stroke_ms = function() return self.last_stroke_ms end,
        exclude = function() return self:getExcludeRects() end,
    })
    if not ok then
        logger.warn("BooxPen: contacts not installed:", err)
        self:setupGestureSuppression()
    end
end

function BooxPen:onReaderReady()
    if self:isInert() or not self.ui.document.file then return end
    active_instance = self
    self:installContacts()
    installRefreshHook()

    -- Initialize document sidecar storage
    local t0 = time.monotonic()
    self.storage = EpubStorage:new(self.ui.document.file)
    perfLog("storage load", t0)
    self.history = History.new()
    self.history_told = "falsefalse"
    self.ink_layers = {}
    self.legacy_tried = {}
    -- Reflowable documents (EPUB, FB2, ...) anchor ink to the text;
    -- fixed-layout ones (PDF, CBZ) to the page.
    self.anchored_mode = Anchor.isSupported(self.ui)
    self.space = self.anchored_mode and Anchor.newSpace(self.ui, self.storage, Screen)
        or PageSpace.new(self.ui, self.storage, Screen)
    self.space.on_found = function(anchors) self:onInkFound(anchors) end
    self.space.busy = function() return self:isWriting() end
    self.storage.on_damage = function() UIManager:nextTick(function() self:onInkDamaged() end) end
    logger.info("BooxPen: text-anchored ink", self.anchored_mode and "enabled" or "disabled")

    -- Hook into ReaderView:paintTo to render vector ink over the document page
    local reader_view = self.ui.view
    if reader_view and reader_view.paintTo and self.patched_view ~= reader_view then
        self.orig_paintTo = rawget(reader_view, "paintTo")
        local orig = reader_view.paintTo
        local plugin_self = self
        local depth = 0
        reader_view.paintTo = function(this, bb, x, y)
            local t1 = PERF and time.monotonic()
            -- ReaderView repaints itself through this very function when
            -- crengine rerendered; the ink goes on once, at the end
            depth = depth + 1
            local ok, err = pcall(orig, this, bb, x, y)
            depth = depth - 1
            if not ok then error(err, 0) end
            if depth > 0 then return end
            if PERF then perfLog("page paint (KOReader)", t1) end
            local pok, perr = pcall(plugin_self.onPaintPage, plugin_self, bb, x, y)
            if not pok then logger.err("BooxPen: painting ink failed:", perr) end
        end
        self.patched_view = reader_view
        logger.info("BooxPen: successfully hooked into ReaderView:paintTo")
    end

    self:hookEvents()
    self.told_newer = self.storage.newer
    if self.storage.read_only then
        UIManager:nextTick(function()
            if self.storage and self.storage.newer then
                inform(_("The ink in this book was written by a newer version of the pen plugin. It is shown, but cannot be changed here."))
            else
                self:onInkDamaged()
            end
        end)
    end

    -- Developer benchmark, test documents only (see runInkBench)
    local bench = tonumber(getprop("debug.koreader.boox.bench") or "")
    if bench and self.ui.document.file:find("/inktest/", 1, true) then
        UIManager:scheduleIn(5, function() self:runInkBench(bench) end)
    end
    -- Test documents: jump to the first anchored stroke
    if self.anchored_mode and self.ui.document.file:find("/inktest/", 1, true)
            and getprop("debug.koreader.boox.goto_ink") == "1" then
        local first = self.storage:getAnchored()[1]
        if first then
            UIManager:scheduleIn(2, function()
                self.ui:handleEvent(Event:new("GotoXPointer", first.a))
            end)
        end
    end

    -- Started from the first paint (see onPaintPage), not from a fixed timer:
    -- starting the pen session before the first page refresh reached the
    -- panel left a stale screen until a touch.
    self.inking_wanted = self.auto_enable_drawing
    self.pending_auto_enable = self.auto_enable_drawing
    self:callParts("attach")
end

-- Calls part:<method>(plugin, ...) of toolbar.lua, notes_list.lua and
-- export.lua, where they have it
function BooxPen:callParts(method, ...)
    for _i, part in ipairs({ Toolbar or EMPTY, NotesList or EMPTY, Export or EMPTY }) do
        if type(part[method]) == "function" then
            local ok, err = pcall(part[method], part, self, ...)
            if not ok then logger.warn("BooxPen: plugin part", method, "failed:", err) end
        end
    end
end

-- Reader events that change the page first wait for the ink written on it, and
-- the footer does not repaint while the pen writes: on both devices any
-- refresh of the window wipes live ink that is not on the page yet.
function BooxPen:hookEvents()
    local ui = self.ui
    local own, orig = rawget(ui, "handleEvent"), ui.handleEvent
    local wrapper = function(this, ev, ...)
        if self.is_drawing_active and ev and ev.handler and LAYOUT_EVENTS[ev.handler:sub(3)] then
            self:finishStroke()
        end
        return orig(this, ev, ...)
    end
    ui.handleEvent = wrapper
    local undo = { function() if rawget(ui, "handleEvent") == wrapper then ui.handleEvent = own end end }

    local footer = ui.view and ui.view.footer
    if footer and footer.onUpdateFooter then
        local fown, forig = rawget(footer, "onUpdateFooter"), footer.onUpdateFooter
        local fwrapper = function(this, force_repaint, full_repaint)
            if force_repaint and self:isWriting() then
                -- The text is brought up to date, the repaint comes later
                self.footer_due = true
                self:scheduleQuietWork()
                force_repaint = false
            end
            return forig(this, force_repaint, full_repaint)
        end
        footer.onUpdateFooter = fwrapper
        undo[2] = function() if rawget(footer, "onUpdateFooter") == fwrapper then footer.onUpdateFooter = fown end end
    end
    self.unhookEvents = function()
        for _i, f in ipairs(undo) do f() end
        self.unhookEvents = nil
    end
end

-- Pen down, or lifted a moment ago
function BooxPen:isWriting()
    if not self.is_drawing_active then return false end
    return self:isPenActive()
        or self.last_ink ~= nil and time.monotonic() - self.last_ink < time.s(UI_DELAY)
end

-- Takes in everything written so far, also a stroke in progress
function BooxPen:finishStroke()
    if self.finishing or not self.is_drawing_active then return end
    self.finishing = true
    -- Must not stay set after an error: strokes would be left behind for good
    local ok, err = pcall(self.cutStroke, self)
    self.finishing = false
    if not ok then logger.err("BooxPen: could not finish the stroke:", err) end
end

function BooxPen:cutStroke()
    self:pollStrokes()
    -- One change of the page comes as several events
    local now = time.monotonic()
    -- Not for a pen that has just lifted: restarting costs a panel update
    local busy = self:callBackend("inStroke")
    if busy == nil then busy = self:callBackend("penState") == "down" end
    if busy and not (self.cut_at and now - self.cut_at < time.ms(300)) then
        self.cut_at = now
        self:callBackend("stop")
        self:pollStrokes()
        if not self:callBackend("start", { pen = self.tools:pen(), exclude = self:excludeForBackend() }) then
            self:endSession()
        end
    end
end

-- Once the pen has rested for a while: a footer repaint that had to wait, and
-- the event BooxPenHistoryChanged when undo or redo became (im)possible.
function BooxPen:scheduleQuietWork()
    if not self.quiet_work then
        self.quiet_work = function()
            if not self.storage then return end
            if self:isWriting() then
                UIManager:scheduleIn(UI_DELAY / 2, self.quiet_work)
                return
            end
            if self.footer_due then
                self.footer_due = false
                self.ui.view.footer:maybeUpdateFooter()
            end
            local now = tostring(self.history:canUndo()) .. tostring(self.history:canRedo())
            if now ~= self.history_told then
                self.history_told = now
                self.ui:handleEvent(Event:new("BooxPenHistoryChanged"))
            end
        end
    end
    UIManager:unschedule(self.quiet_work)
    UIManager:scheduleIn(UI_DELAY, self.quiet_work)
end

function BooxPen:onCloseDocument()
    if self:isInert() or not self.storage then return end
    self:callParts("detach")
    self.pending_auto_enable = false
    self.inking_wanted = false
    self:endSession()
    -- After the session: it may have ended with a lasso
    if self.selection_frame then UIManager:close(self.selection_frame) end
    if self.pen_up_refresh then UIManager:unschedule(self.pen_up_refresh) end
    if self.erase_refresh then UIManager:unschedule(self.erase_refresh) end
    if self.quiet_work then UIManager:unschedule(self.quiet_work) end
    if self.unhookEvents then self.unhookEvents() end
    self.pending_refresh = nil
    local t0 = time.monotonic()
    self.storage:close()
    perfLog("storage close", t0)
    if self.storage.write_failed then
        inform(_("The ink of this book could not be saved."))
    end
    if self.space.close then self.space:close() end
    self.storage = nil
    self.history = nil
    self.space = nil
    self.ink_pages = nil
    for _i, layer in ipairs(self.ink_layers or EMPTY) do layer:free() end
    self.ink_layers = nil
    if self.clean_page then
        self.clean_page:free()
        self.clean_page = nil
    end
    if self.patched_view then
        self.patched_view.paintTo = self.orig_paintTo -- nil: the class method again
        self.patched_view = nil
        self.orig_paintTo = nil
    end
    if active_instance == self then
        active_instance = nil
        if Contacts and Contacts.uninstall then pcall(Contacts.uninstall) end
    end
end

-- Persist pending strokes whenever KOReader flushes its own settings
-- (app backgrounded, suspend) instead of waiting for the debounce timer.
function BooxPen:onFlushSettings()
    if self.storage then self.storage:flush() end
end

function BooxPen:onSuspend()
    if not self.storage then return end
    if self.is_drawing_active and not self.suspended then
        self.suspended = true
        self:pollStrokes()
        self:stopPolling()
        self:callBackend("suspend")
        -- Suspending finishes a stroke in progress
        self:pollStrokes()
    end
    self.storage:flush()
    self:checkNewer()
end

-- Android only announces that the app leaves the front
function BooxPen:onRequestSuspend()
    self:onSuspend()
end

function BooxPen:onResume()
    if not self.storage then return end
    if self.suspended then
        self.suspended = false
        if self.is_drawing_active then
            self:callBackend("resume")
            self:startPolling()
        end
    end
    -- Syncthing may have brought ink from another device
    if self.storage:mergeExternal() then
        self:invalidateInk()
        self:refreshView()
        self.storage:flush()
    end
    self:checkNewer()
end

-- The ink file, or a part of it that was needed only now, cannot be read:
-- the storage does not write to it any more
function BooxPen:onInkDamaged()
    if not self.storage or self.told_damaged == self.storage then return end
    self.told_damaged = self.storage
    self:updateSession()
    inform(_("The ink file of this book cannot be read. It is left untouched, and writing is off."))
end

-- A newer plugin's file took the place of ours while the book is open: the
-- storage has put our ink aside, and nothing more can be written.
function BooxPen:checkNewer()
    if not self.storage.newer or self.told_newer then return end
    self.told_newer = true
    self:updateSession()
    inform(_("Another device saved the ink of this book with a newer version of the pen plugin. Writing is off until this one is updated. Ink written here is kept, and will be merged then."))
end

function BooxPen:getCurrentPageNumber()
    return self.space and self.space:currentPage() or 1
end

-- Ink written before strokes were tied to the text or the page is
-- screen-positioned per page number. Convert the current page's, assuming the
-- view they were written in is the one on screen now.
function BooxPen:convertLegacyPage(page)
    if not self.storage or page ~= self:getCurrentPageNumber() then return end
    local list = self.space:legacy()
    if #list == 0 then return end
    self.legacy_tried[page] = true
    local screen_w, screen_h = Screen:getWidth(), Screen:getHeight()
    local tx = Renderer.screenTransform(screen_w, screen_h)
    local converted = {}
    -- Legacy strokes carry no timing: group them by proximity only
    if self.space.resetGroup then self.space:resetGroup() end
    for _i, s in ipairs(list) do
        local px = {}
        for j = 1, #s.p - 2, 3 do
            px[j], px[j + 1], px[j + 2] = tx.ox + s.p[j] * tx.sx, tx.oy + s.p[j + 1] * tx.sy, s.p[j + 2]
        end
        local new = self.space:place(px, { w = s.w or 5, c = s.c, t = s.t },
            { ignore_time = true, no_fallback = true })
        if new then converted[#converted + 1] = { s, new._k, new } end
    end
    if self.space.resetGroup then self.space:resetGroup() end
    local total = #list
    self.storage:convert(converted)
    logger.info("BooxPen: anchored", #converted, "of", total, "legacy strokes on page", page)
    self:invalidateInk()
    self:refreshView()
end

-- Identifies what the ink on screen depends on: a cached ink layer is
-- valid exactly as long as this stays the same (and no stroke is removed
-- behind its back, see invalidateInk / repairInk).
function BooxPen:inkViewKey()
    return self.tools.weight .. "|" .. self.space:viewKey()
end

-- The cached ink layer for view `key`, built on a miss (reusing the least
-- recently used layer's buffers when the cache is full). `all`: with all ink,
-- even if finding it takes long.
function BooxPen:inkLayerFor(key, all)
    local layers = self.ink_layers
    for i, layer in ipairs(layers) do
        if layer.key == key then
            if layer.progress and layer.progress ~= self.space:progress() then
                -- Made before all ink of the view was found (see anchor.lua)
                layer:clear()
                break
            end
            if i > 1 then
                table.remove(layers, i)
                table.insert(layers, 1, layer)
            end
            return layer
        end
    end
    local w, h = Screen:getWidth(), Screen:getHeight()
    local layer
    if #layers >= INK_CACHE_SIZE then
        layer = table.remove(layers)
        if layer.w ~= w or layer.h ~= h then
            layer:free()
            layer = nil
        else
            layer:clear()
        end
    end
    layer = layer or InkLayer.new(w, h)
    local t0 = time.monotonic()
    -- In a forked child (see onPaintPage) there is no later
    local items = self.space:visible(all)
    for _i, it in ipairs(items) do
        layer:addStroke(it.stroke, it.tx, self.tools.weight)
    end
    perfLog("ink layer build", t0, #items, "strokes")
    layer.key = key
    layer.progress = self.space.progress and self.space:progress()
    table.insert(layers, 1, layer)
    return layer
end

-- The layer showing the current view, if it is cached (nil otherwise: the
-- next paint builds it from storage, so there is nothing to update).
function BooxPen:currentInkLayer()
    local layers = self.ink_layers
    local layer = layers and layers[1]
    if layer and layer.key and layer.key == self:inkViewKey() then
        return layer
    end
    return nil
end

-- Drops every cached layer except `keep`: they may show strokes that just
-- changed (dual-page or scroll views overlapping the current one).
function BooxPen:dropOtherInkLayers(keep)
    for _i, layer in ipairs(self.ink_layers or EMPTY) do
        if layer ~= keep then layer:clear() end
    end
end

-- Forgets all cached ink; the next paint re-rasterizes the view.
function BooxPen:invalidateInk()
    self:dropOtherInkLayers(nil)
end

-- More ink of the current view turned up: { [anchor] = true }
function BooxPen:onInkFound(anchors)
    if not self.storage or not self.show_annotations then return end
    self:invalidateInk()
    local items = {}
    for _i, it in ipairs(self.space:visible()) do
        if anchors[it.stroke.a] then items[#items + 1] = it end
    end
    local region = Renderer.itemsBounds(items, Screen:getWidth(), Screen:getHeight(), self.tools.weight)
    if region then self:refreshView(region) end
end

local function regionBox(r)
    return { r.x, r.y, r.x + r.w, r.y + r.h }
end

-- After strokes changed: erases the screen region from the current layer and
-- redraws the strokes overlapping it, as Onyx Notes does, instead of
-- re-rasterizing the whole view.
function BooxPen:repairInk(region)
    local layer = self:currentInkLayer()
    self:dropOtherInkLayers(layer)
    if not layer then return end
    local t0 = time.monotonic()
    local weight = self.tools.weight
    local box = regionBox(region)
    -- Strokes redrawn as a whole also land outside the box, on themselves
    layer:clearRect(box)
    local redrawn = 0
    for _i, it in ipairs(self.space:visible()) do
        local pad = Renderer.maxWidth(it.stroke, it.tx, weight)
        if boxesOverlap(Renderer.screenBox(it.stroke, it.tx, pad), box) then
            layer:addStroke(it.stroke, it.tx, weight)
            redrawn = redrawn + 1
        end
    end
    perfLog("ink repair", t0, redrawn, "strokes redrawn")
end

function BooxPen:onPaintPage(bb, x, y)
    if not self.storage then return end
    -- Thumbnails and exported images are painted in a forked child, where a
    -- call into Java (backend, rotation) hangs on Android
    local on_screen = bb == Screen.bb
    if on_screen and self.pending_auto_enable then
        self.pending_auto_enable = false
        UIManager:scheduleIn(AUTO_ENABLE_DELAY, function()
            if self.storage and self.inking_wanted then
                -- Forced: re-asserts the native session even if our flag
                -- claims it is already on (native side may have lost it).
                self:updateSession(true)
            end
        end)
    end
    -- Outside of painting: sessions and messages
    local blocked = self.space:blocked()
    -- With the rotation: half a turn keeps the size
    local size = on_screen and Screen:getWidth() .. "x" .. Screen:getHeight() .. "@" .. Screen:getRotationMode()
    if on_screen and (blocked ~= self.was_blocked or size ~= self.screen_size) then
        local resized = self.screen_size ~= nil and size ~= self.screen_size
        local changed = blocked ~= self.was_blocked
        self.was_blocked, self.screen_size = blocked, size
        UIManager:nextTick(function()
            if not self.storage then return end
            if resized then self:updateExclude() end
            if changed then self:onBlockedChanged(blocked) end
        end)
    end
    if not self.show_annotations or blocked then return end

    local page = self:getCurrentPageNumber()
    if not self.storage.read_only and not self.legacy_pending and not self.legacy_tried[page]
            and #self.space:legacy() > 0 then
        -- Converted outside of painting; drawn as-is in the meantime.
        -- Once per page per session: strokes that cannot be anchored
        -- stay screen-positioned instead of retrying on every repaint.
        self.legacy_pending = true
        UIManager:nextTick(function()
            self.legacy_pending = false
            self:convertLegacyPage(page)
        end)
    end

    local t0 = time.monotonic()
    if not INK_CACHE then self:invalidateInk() end
    -- Where the view went on screen, for direct pen-up compositing
    self.last_paint_x, self.last_paint_y = x, y
    local layer = self:inkLayerFor(self:inkViewKey(), not on_screen)
    if on_screen then self:captureCleanPage(bb, x, y, layer) end
    layer:compose(bb, x, y)
    perfLog("ink paint", t0)
end

-- Ink on pages of a paged document disappears while its text is reflowed
function BooxPen:onBlockedChanged(blocked)
    self:updateSession()
    if blocked and not self.told_blocked and (self.inking_wanted or self.storage:hasPageInk()) then
        self.told_blocked = true
        inform(_("Ink belongs to the original pages. It is hidden, and writing is off, while the text is reflowed."))
    end
end

-- Keeps the reader's pixels under the ink (before it is composited), so
-- erased ink can be wiped without repainting the reader. Only while inking:
-- the eraser only works then, and pages turned while reading skip the copy.
function BooxPen:captureCleanPage(bb, x, y, layer)
    local snap = self.clean_page
    if not DIRECT_ERASE or not self.is_drawing_active then
        if snap then
            snap:free()
            self.clean_page = nil
        end
        return
    end
    local t0 = time.monotonic()
    if snap and (snap.w ~= layer.w or snap.h ~= layer.h) then
        snap:free()
        snap = nil
    end
    if not snap then
        snap = PageSnapshot.new(layer.w, layer.h)
        self.clean_page = snap
    end
    snap:capture(bb, x, y, layer.box)
    perfLog("clean page capture", t0)
end

-- Repaints the reader and refreshes `region` (whole screen when nil).
-- ReaderUI is the top-level widget; UIManager ignores dirty flags on
-- anything below it (such as ReaderView).
function BooxPen:refreshView(region)
    UIManager:setDirty(self.ui, "ui", region and Geom:new(region) or nil)
end

function BooxPen:isSupported()
    return self.backend ~= nil
end

-- Pen session ----------------------------------------------------------------

-- Areas without ink, where touches reach KOReader: the menu zones, and those
-- registered with setExclude (toolbar, selection frame). Everything while a
-- menu or dialog covers the page.
function BooxPen:getExcludeRects()
    local w, h = Screen:getWidth(), Screen:getHeight()
    if not self:readerIsOnTop() then return { { x = 0, y = 0, w = w, h = h } } end
    local rects = {
        { x = 0, y = 0, w = w, h = EXCLUDE_PX },
        { x = 0, y = h - EXCLUDE_PX, w = w, h = EXCLUDE_PX },
    }
    for _name, rect in pairs(self.excludes or EMPTY) do
        if type(rect) == "function" then rect = rect() end
        if rect then rects[#rects + 1] = { x = rect.x, y = rect.y, w = rect.w, h = rect.h } end
    end
    return rects
end

-- Remembers what the backend was told, so that the poll sees every change
function BooxPen:excludeForBackend()
    self.was_on_top = self:readerIsOnTop()
    return self:getExcludeRects()
end

-- rect: { x, y, w, h }, a function returning one (or nil), or nil to remove
function BooxPen:setExclude(name, rect)
    self.excludes[name] = rect
    self:updateExclude()
end

function BooxPen:updateExclude()
    if self.is_drawing_active then self:callBackend("setExclude", self:excludeForBackend()) end
end

-- Turns inking on or off, as the user wants it. It pauses by itself while the
-- ink is hidden or cannot be placed. Returns whether a session is running.
function BooxPen:setDrawingMode(enable, silent, force)
    if not self.storage then return false end
    enable = enable and true or false
    if self.inking_wanted == enable and self.is_drawing_active == enable and not force then
        return self.is_drawing_active
    end
    self.inking_wanted = enable
    self.pending_auto_enable = false
    self.told_backend_error = nil
    self:updateSession(force)
    if not silent then
        if enable and not self.is_drawing_active then
            if self.told_backend_error then return false end
            inform(self.storage.read_only and _("The ink of this book cannot be changed.")
                or self.space:blocked() and _("Writing is not possible while the text is reflowed.")
                or not self.show_annotations and _("Writing is off while the ink is hidden.")
                or _("The pen could not be started."))
        else
            notify(enable and _("Stylus Drawing Active (Write with Pen)") or _("Stylus Drawing Deactivated"))
        end
    end
    return self.is_drawing_active
end

-- Starts or ends the pen session to match the state
function BooxPen:updateSession(force)
    local run = self.storage and self.inking_wanted and self.show_annotations
        and not self.storage.read_only and not self.space:blocked() or false
    if run and (force or not self.is_drawing_active) then
        self:startSession()
    elseif not run and self.is_drawing_active then
        self:endSession()
    end
end

function BooxPen:startSession()
    if not self:callBackend("start", { pen = self.tools:pen(), exclude = self:excludeForBackend() }) then
        logger.warn("BooxPen: no pen session:", self.backend.error or "")
        if self.is_drawing_active then self:endSession() end
        if self.backend.error and not self.told_backend_error then
            self.told_backend_error = true
            inform(self.backend.error)
        end
        -- Not again on every page; the menu tries again
        self.inking_wanted = false
        return
    end
    self.is_drawing_active = true
    self.suspended = false
    self:startPolling()
end

function BooxPen:endSession()
    if not self.is_drawing_active then return end
    self:stopPolling()
    self:pollStrokes()
    self:callBackend("stop")
    self.is_drawing_active = false
    -- Stopping finishes a stroke in progress
    self:pollStrokes()
    self:flushPenUpRefresh(true)
end

function BooxPen:startPolling()
    if self.poll_timer then return end
    self.poll_timer = function()
        if not self.is_drawing_active then return end
        self:pollStrokes()
        if not self.poll_timer then return end
        if self:readerIsOnTop() ~= self.was_on_top then self:updateExclude() end
        local near = self:callBackend("penState")
        local around
        if near == nil then around = self:isPenActive() else around = near ~= "away" end
        UIManager:scheduleIn(around and POLL_ACTIVE or POLL_IDLE, self.poll_timer)
    end
    UIManager:scheduleIn(POLL_ACTIVE, self.poll_timer)
end

function BooxPen:stopPolling()
    if self.poll_timer then
        UIManager:unschedule(self.poll_timer)
        self.poll_timer = nil
    end
end

-- Pen-up refresh, as in Onyx Notes (500 ms default): new and erased ink is
-- pushed to the panel once the pen has rested, as one update over the union
-- of everything written meanwhile. Live hardware ink covers the gap; a panel
-- update per stroke cost time and repainted the area next to the letter
-- being written.
function BooxPen:schedulePenUpRefresh()
    if not self.pen_up_refresh then
        self.pen_up_refresh = function() self:flushPenUpRefresh() end
    end
    UIManager:unschedule(self.pen_up_refresh)
    UIManager:scheduleIn(PEN_UP_REFRESH_DELAY, self.pen_up_refresh)
end

-- Adds a region of the current view to the pen-up refresh. What is left from
-- another view is dropped: turning the page has repainted all of it.
function BooxPen:addPending(region)
    local key = self:inkViewKey()
    if self.pending_key ~= key then
        self.pending_key = key
        self.pending_refresh, self.pending_erase, self.pending_painted = nil, nil, nil
    end
    self.pending_refresh = unionRegion(self.pending_refresh, region)
end

-- Refreshes what the eraser took away: at once, but no more often than the
-- backend's `erase_gap` (seconds) allows. The rest goes out as one update.
function BooxPen:showErased()
    local gap = self.backend and self.backend.erase_gap or 0
    local wait = self.erase_shown and gap - time.to_s(time.monotonic() - self.erase_shown) or 0
    if wait <= 0 then
        self.erase_shown = time.monotonic()
        self:flushPenUpRefresh(true)
        return
    end
    if not self.erase_refresh then
        self.erase_refresh = function()
            self.erase_shown = time.monotonic()
            self:flushPenUpRefresh(true)
        end
    end
    -- Not put off by the next piece of the eraser's path
    UIManager:unschedule(self.erase_refresh)
    UIManager:scheduleIn(wait, self.erase_refresh)
end

-- force: refresh now even if the pen is still active (session ending)
function BooxPen:flushPenUpRefresh(force)
    if self.pen_up_refresh then
        UIManager:unschedule(self.pen_up_refresh)
    end
    if self.erase_refresh then
        UIManager:unschedule(self.erase_refresh)
    end
    local region = self.pending_refresh
    if not region then return end
    if self.pending_key ~= self:inkViewKey() then
        self.pending_refresh, self.pending_erase, self.pending_painted = nil, nil, nil
        return
    end
    if not force and self:isPenActive() then
        -- Still writing: wait for the pen to rest
        self:schedulePenUpRefresh()
        return
    end
    self.pending_refresh = nil
    logger.dbg("BooxPen: pen-up refresh", region.x, region.y, region.w, region.h)
    self:showInk(region, self.pending_erase, self.pending_painted)
    self.pending_erase, self.pending_painted = nil, nil
end

-- Puts the current ink of `region` on the panel: composited straight onto
-- the screen buffer when possible (see paintInkDirect), otherwise by
-- repainting the reader. `removed`: ink was taken away there. `painted`: it is
-- on the screen buffer already.
function BooxPen:showInk(region, removed, painted)
    if painted or self:paintInkDirect(region, removed) then
        if not removed and self.is_drawing_active
                and self:callBackend("showInk", region.x, region.y, region.w, region.h) then
            return
        end
        -- Screen refresh only: the page itself did not change
        UIManager:setDirty(nil, "ui", Geom:new(region))
    else
        self:refreshView(region)
    end
end

-- New ink only adds pixels, so instead of having KOReader repaint the
-- whole reader (a full crengine re-render for reflowable books) it is
-- composited from the cached layer straight onto the screen buffer, over
-- the region the new strokes cover. Removed ink (`removed`) is wiped first
-- by copying back the clean page kept at paint time (see captureCleanPage);
-- so is everything where a highlighter is, which must not be multiplied into
-- the page twice, nor onto pen ink.
-- Only possible while the reader is the topmost window (anything above it
-- would be painted over) and the cached layer is the one on screen.
-- Returns false when the caller must repaint.
function BooxPen:paintInkDirect(region, removed)
    if not INK_CACHE or not self.last_paint_x or not self.show_annotations then return false end
    local stack = UIManager._window_stack
    local top = stack and stack[#stack]
    if not top or top.widget ~= self.ui then return false end
    -- A repaint is due anyway, and the page may not be the one on screen yet
    if UIManager._dirty and UIManager._dirty[self.ui] then return false end
    local layer = self:currentInkLayer()
    if not layer then return false end
    local t0 = time.monotonic()
    local box = regionBox(region)
    -- Before any ink lands there: the clean page must cover every pixel
    -- ink is ever composited onto, or a later erase could not wipe it
    local snap = self.clean_page
    if snap and snap.src ~= Screen.bb then
        -- The screen buffer was replaced (rotation, resize) since the paint
        snap:invalidate()
    end
    local covered = snap and snap:cover(box)
    if removed or layer.hl_used then
        if not covered then return false end
        snap:restore(box)
    end
    layer:composeRect(Screen.bb, self.last_paint_x, self.last_paint_y, box)
    perfLog(removed and "erase direct compose" or "pen-up direct compose", t0, region.w .. "x" .. region.h)
    return true
end

function BooxPen:pollStrokes()
    if not self.storage then return end
    local strokes = self:callBackend("poll")
    if strokes and #strokes > 0 then
        self.last_stroke_ms = time.to_ms(time.monotonic())
        -- Called from a timer and from event handling, where an error would
        -- end KOReader
        local ok, err = pcall(self.ingestStrokes, self, strokes)
        if not ok then logger.err("BooxPen: could not take in", #strokes, "strokes:", err) end
    end
end

-- Developer benchmark: writes `n` synthetic handwriting strokes through the
-- real ingest and pen-up refresh path, as bursts of 10 strokes (0.1 s
-- apart, like the 100 ms poll) with a pause after each burst so its pen-up
-- refresh runs. Timings go to the log with debug.koreader.boox.perf 1.
-- Only started for documents under an /inktest/ folder (it adds ink).
function BooxPen:runInkBench(n)
    logger.info("BooxPen: ink benchmark,", n, "strokes")
    local i = 0
    local function step()
        if not self.storage then return end
        i = i + 1
        local cx = 140 + ((i - 1) % 30) * 42
        local cy = 1500 + math.floor((i - 1) / 30) * 70
        local pts = {}
        for k = 0, 24 do
            local t = k / 24
            pts[#pts + 1] = cx + 30 * (t - 0.5) + 10 * math.sin(9.4 * t)
            pts[#pts + 1] = cy + 14 * math.cos(6.28 * t)
            pts[#pts + 1] = 0.35 + 0.4 * math.sin(3.14 * t)
        end
        local t0 = time.monotonic()
        self:ingestStrokes({ { p = pts } })
        perfLog("bench stroke", t0, i)
        if i < n then
            UIManager:scheduleIn(i % 10 == 0 and 1.5 or 0.1, step)
        else
            UIManager:scheduleIn(2, function()
                if not self.storage then return end
                -- Eraser pass over the first 5 strokes of the first row,
                -- then undo of the newest stroke
                local ex = {}
                for x = 110, 330, 4 do
                    ex[#ex + 1] = x
                    ex[#ex + 1] = 1500
                    ex[#ex + 1] = 0.5
                end
                local t0 = time.monotonic()
                self:ingestStrokes({ { e = 1, p = ex } })
                perfLog("bench erase", t0)
                UIManager:scheduleIn(2, function()
                    if not self.storage then return end
                    t0 = time.monotonic()
                    self:undo()
                    perfLog("bench undo", t0)
                end)
            end)
        end
    end
    step()
end

-- Ink ------------------------------------------------------------------------

-- Cleans one raw point list: drops broken points, undoes a doubled list, and
-- splits on teleport jumps (pen micro-lifts, stray contacts), which would
-- otherwise show as a long straight line across the page.
local function rawSegments(pts, screen_w, screen_h)
    local round = EpubStorage.round
    local flat = {}
    for j = 1, #pts - 2, 3 do
        local x, y, p = tonumber(pts[j]), tonumber(pts[j + 1]), tonumber(pts[j + 2]) or 0.5
        -- Also false for NaN
        if x and y and math.abs(x) < 1e5 and math.abs(y) < 1e5 then
            local n = #flat
            flat[n + 1], flat[n + 2] = round(x, 10), round(y, 10)
            flat[n + 3] = round(math.max(0, math.min(1, p)), 100)
        end
    end
    flat = EpubStorage.undouble(flat)
    local out, cur = {}, {}
    for j = 1, #flat - 2, 3 do
        if j > 1 then
            local dx, dy = (flat[j] - flat[j - 3]) / screen_w, (flat[j + 1] - flat[j - 2]) / screen_h
            if dx * dx + dy * dy > STROKE_SPLIT_GAP * STROKE_SPLIT_GAP then
                out[#out + 1] = cur
                cur = {}
            end
        end
        local n = #cur
        cur[n + 1], cur[n + 2], cur[n + 3] = flat[j], flat[j + 1], flat[j + 2]
    end
    out[#out + 1] = cur
    for i = #out, 1, -1 do
        local seg = out[i]
        if #seg == 0 then
            table.remove(out, i)
        elseif #seg == 3 then
            seg[4], seg[5], seg[6] = seg[1], seg[2], seg[3]
        end
    end
    return out
end

-- Stores, rasterizes and schedules the pen-up refresh for a batch of raw
-- strokes in screen px (see "Backend interface" in PEN_DESIGN.md).
function BooxPen:ingestStrokes(strokes)
    if self.storage.read_only or self.space:blocked() then return end
    local t0 = time.monotonic()
    local screen_w, screen_h = Screen:getWidth(), Screen:getHeight()
    -- New ink goes straight into the cached layer of this view, so the
    -- pen-up repaint only composites it (see onPaintPage)
    local layer = self:currentInkLayer()
    local tool = self.tools.data.tool
    local width, color, kind = self.tools:ink()
    local added, erased = {}, nil
    local lasso

    local function store()
        if #added == 0 then return end
        local list = {}
        for i, it in ipairs(added) do list[i] = it.stroke end
        self.storage:edit(nil, list)
        for _i, s in ipairs(list) do self.history:add(nil, { s }) end
        self:dropOtherInkLayers(layer)
        local region = Renderer.itemsBounds(added, screen_w, screen_h, self.tools.weight)
        -- On the screen buffer at once, without a refresh: whatever makes the
        -- panel update before the pen rests shows the new ink too
        if region then
            local painted = self:paintInkDirect(region)
            self:addPending(nil)
            self.pending_painted = painted and (not self.pending_refresh or self.pending_painted) or false
            self:addPending(region)
        end
        added = {}
    end

    local n_added = 0
    for _i, stroke in ipairs(strokes) do
        local pts = stroke.p
        if type(pts) == "table" and #pts >= 3 then
            if stroke.e or tool == "eraser" then
                store() -- the eraser may pass over ink of this very batch
                erased = unionRegion(erased, self:eraseAlong(pts))
            elseif stroke.l or tool == "lasso" then
                lasso = pts
            else
                for _j, seg in ipairs(rawSegments(pts, screen_w, screen_h)) do
                    local s, tx = self.space:place(seg, { w = width, c = color, t = kind })
                    if s then
                        n_added = n_added + 1
                        added[#added + 1] = { stroke = s, tx = tx }
                        if layer then layer:addStroke(s, tx, self.tools.weight) end
                    end
                end
            end
        end
    end
    store()
    perfLog("ingest", t0, n_added, "strokes")
    if n_added > 0 or erased then
        self.last_ink = time.monotonic()
        self:scheduleQuietWork()
    end

    if self.storage.write_failed and not self.told_write_failed then
        self.told_write_failed = true
        inform(_("The ink of this book could not be saved. Is the storage full or read-only?"))
    end
    if erased then
        -- The eraser leaves no live ink behind: waiting for the pen to
        -- rest would only delay the strokes disappearing. Ink written
        -- just before goes out with it.
        self:addPending(erased)
        self.pending_erase, self.pending_painted = true, false
        self:showErased()
    elseif n_added > 0 then
        self:schedulePenUpRefresh()
    end
    -- Not when it ended because the page is about to change
    if lasso and not self.finishing then self:selectAlong(lasso) end
    self:checkNewer()
end

-- Applies one change to the document's ink: `removed` and `added` are lists
-- of stroke tables (added ones as made by space:place). One undo step, or part
-- of the previous one with the same `tag`. Updates the cached layer; returns
-- whether anything changed and the screen region it covers (nil when off
-- screen).
function BooxPen:applyEdit(removed, added, tag, no_history)
    if not self.storage then return false end
    local screen_w, screen_h = Screen:getWidth(), Screen:getHeight()
    local function bounds(list)
        local set, hits = {}, {}
        for _i, s in ipairs(list) do set[s] = true end
        if next(set) then
            for _i, it in ipairs(self.space:visible()) do
                if set[it.stroke] then hits[#hits + 1] = it end
            end
        end
        return Renderer.itemsBounds(hits, screen_w, screen_h, self.tools.weight)
    end
    local region = bounds(removed)
    if not self.storage:edit(removed, added) then return false end
    region = unionRegion(region, bounds(added))
    if not no_history then self.history:add(removed, added, tag) end
    if region then
        self:repairInk(region)
    else
        self:dropOtherInkLayers(self:currentInkLayer())
    end
    return true, region
end

-- applyEdit, and shows the result
function BooxPen:editInk(removed, added)
    local ok, region = self:applyEdit(removed, added)
    if region then self:showInk(region, true) end
    if ok then self:scheduleQuietWork() end
    return ok
end

-- Eraser: deletes every visible stroke the eraser path (screen px, flat
-- {x,y,p,...}) passes over, or cuts out the part it covers. Returns the
-- screen region that changed, or nil.
function BooxPen:eraseAlong(path)
    local ex = {}
    for j = 1, #path - 2, 3 do
        if tonumber(path[j]) and tonumber(path[j + 1]) then
            local n = #ex
            ex[n + 1], ex[n + 2], ex[n + 3] = path[j], path[j + 1], 0
        end
    end
    if #ex == 0 then return nil end
    -- Backends start each piece of a path where the last one ended, so a gap
    -- between two paths is a real lift and is not closed.
    local now = time.monotonic()
    local last = self.last_erase
    local fresh = last and now - last.t < time.s(ERASE_PASS_GAP)
    self.last_erase = { t = now, tag = fresh and last.tag or {} }

    local eraser = self.tools:eraser()
    local weight = self.tools.weight
    local ebox = { Anchor.bbox(ex) }
    local removed, added = {}, {}
    for _i, it in ipairs(self.space:visible()) do
        local s, tx = it.stroke, it.tx
        if not eraser.hl_only or s.t == "h" then
            local reach = (eraser.w + Renderer.maxWidth(s, tx, weight)) / 2
            -- Bounding boxes first: only strokes near the eraser get the
            -- segment-by-segment test
            if boxesOverlap(Renderer.screenBox(s, tx, reach), ebox) then
                if eraser.part then
                    local pieces = Tools.cutStroke(s, tx, ex, ebox, reach)
                    if pieces then
                        removed[#removed + 1] = s
                        for _j, p in ipairs(pieces) do
                            added[#added + 1] = {
                                w = s.w, c = s.c, t = s.t, a = s.a, fs = s.fs, u = s.u, _k = s._k, p = p,
                            }
                        end
                    end
                elseif Tools.strokeHit(s, tx, ex, ebox, reach) then
                    removed[#removed + 1] = s
                end
            end
        end
    end
    if #removed == 0 then return nil end
    logger.dbg("BooxPen: eraser hit", #removed, "strokes, left", #added, "pieces")
    local _ok, region = self:applyEdit(removed, added, self.last_erase.tag)
    return region
end

local function stepBack(self, removed, added, done, nothing)
    if not removed then
        notify(nothing, 1)
        return false
    end
    local _ok, region = self:applyEdit(removed, added, nil, true)
    self:scheduleQuietWork()
    if region then
        self:showInk(region, true)
        notify(done, 1)
    else
        notify(_("Changed on another page"), 1)
    end
    return true
end

function BooxPen:undo()
    if not self.storage or self.storage.read_only then return false end
    self:pollStrokes()
    self:flushPenUpRefresh(true)
    local removed, added = self.history:undo()
    return stepBack(self, removed, added, _("Undone"), _("Nothing to undo"))
end

function BooxPen:redo()
    if not self.storage or self.storage.read_only then return false end
    self:pollStrokes()
    local removed, added = self.history:redo()
    return stepBack(self, removed, added, _("Redone"), _("Nothing to redo"))
end

-- Removes all ink in view (one undo step)
function BooxPen:clearPage()
    if not self.storage or self.storage.read_only then return end
    self:pollStrokes()
    -- Not what is written while the last ink of the page is still being found
    local mark = self.storage:mark()
    local space = self.space
    local function clear()
        if self.space ~= space then return end
        local list = {}
        for _i, it in ipairs(space:visible()) do
            if not self.storage:isSince(it.stroke, mark) then list[#list + 1] = it.stroke end
        end
        self:editInk(list, {})
        notify(_("Cleared page annotations"), 1)
    end
    if space.whenComplete then space:whenComplete(clear) else clear() end
end

-- Lasso ----------------------------------------------------------------------

function BooxPen:selectAlong(path)
    local Selection = require("selection")
    -- The lasso line of the device stays on the panel until a refresh
    local box = { Anchor.bbox(path) }
    local line = Geom:new{
        x = math.max(0, math.floor(box[1]) - 4), y = math.max(0, math.floor(box[2]) - 4),
        w = math.ceil(box[3] - box[1]) + 8, h = math.ceil(box[4] - box[2]) + 8,
    }
    UIManager:setDirty(nil, "ui", line)
    self:flushPenUpRefresh(true)
    local items = self.show_annotations and Selection.pick(self.space:visible(), path) or EMPTY
    if #items == 0 then
        notify(_("No ink inside the lasso"), 1)
        return
    end
    self:showSelection(Selection.new(self, items))
end

function BooxPen:showSelection(selection)
    if self.selection_frame then UIManager:close(self.selection_frame) end
    local frame = require("selection").Frame:new{ plugin = self, selection = selection }
    self.selection_frame = frame
    -- The pen moves the frame now, it does not write
    self:setExclude("selection", { x = 0, y = 0, w = Screen:getWidth(), h = Screen:getHeight() })
    frame:show()
end

function BooxPen:onSelectionClosed(frame)
    if self.selection_frame ~= frame then return end
    self.selection_frame = nil
    self:setExclude("selection", nil)
end

function BooxPen:canPaste()
    return self.storage ~= nil and not self.storage.read_only and not self.space:blocked()
        and require("selection").hasClipboard()
end

-- Pastes copied ink (from any document of this run) and selects it
function BooxPen:paste(x, y)
    if not self:canPaste() then
        notify(_("No ink to paste"), 1)
        return false
    end
    local selection = require("selection").paste(self, x, y)
    if selection then self:showSelection(selection) end
    return selection ~= nil
end

-- Tools ----------------------------------------------------------------------

-- { tool, kind, width, color, part, hl_only, eraser_width, weight, inking,
--   shown, can_undo, can_redo, can_paste }
function BooxPen:getToolState()
    local st = self.tools:state()
    st.inking = self.inking_wanted
    st.active = self.is_drawing_active
    st.shown = self.show_annotations
    st.can_undo = self.history ~= nil and self.history:canUndo()
    st.can_redo = self.history ~= nil and self.history:canRedo()
    st.can_paste = self:canPaste()
    return st
end

local function toolChanged(self)
    if self.is_drawing_active then self:callBackend("setPen", self.tools:pen()) end
    self.ui:handleEvent(Event:new("BooxPenToolChanged"))
end

-- name = "pen" | "highlighter" | "eraser" | "lasso", nil = current one;
-- opts see Tools:set. False for an unknown tool.
function BooxPen:setTool(name, opts)
    -- What was written so far belongs to the old tool
    self:pollStrokes()
    if name and name ~= self.tools.data.tool then self.last_tool = self.tools.data.tool end
    if not self.tools:set(name, opts) then return false end
    toolChanged(self)
    return true
end

function BooxPen:setPenWidth(width)
    self:pollStrokes()
    self.tools.data.f.w = width
    self.tools:save()
    toolChanged(self)
end

-- Applies to all pen ink, already written or not
function BooxPen:setInkWeight(weight)
    self:pollStrokes()
    self.tools:setWeight(weight)
    self:invalidateInk()
    toolChanged(self)
    self:refreshView()
end

function BooxPen:setShowAnnotations(show)
    self:pollStrokes()
    self.show_annotations = show
    G_reader_settings:saveSetting("boox_pen_show_annotations", show)
    -- Inking pauses: strokes written now would vanish on pen lift
    self:updateSession()
    self:invalidateInk()
    self:refreshView()
end

function BooxPen:onBooxPenToggle()
    if self:isInert() then return end
    self:setDrawingMode(not self.inking_wanted)
    return true
end

function BooxPen:onBooxPenUndo()
    if self:isInert() then return end
    self:undo()
    return true
end

function BooxPen:onBooxPenRedo()
    if self:isInert() then return end
    self:redo()
    return true
end

function BooxPen:onBooxPenNextTool()
    if self:isInert() then return end
    self:setTool(self.tools:next())
    notify(TOOL_NAMES[self.tools.data.tool], 1)
    return true
end

function BooxPen:onBooxPenEraser()
    if self:isInert() then return end
    local back = self.tools.data.tool == "eraser"
    self:setTool(back and (self.last_tool or "pen") or "eraser")
    notify(TOOL_NAMES[self.tools.data.tool], 1)
    return true
end

function BooxPen:onBooxPenShowInk()
    if self:isInert() then return end
    self:setShowAnnotations(not self.show_annotations)
    return true
end

function BooxPen:onBooxPenPaste()
    if self:isInert() then return end
    self:paste()
    return true
end

-- Overview and export --------------------------------------------------------

-- True when getInkPages() can answer without a long wait. Else, for books with
-- ink at thousands of places, those are looked up while a message is shown,
-- then `callback` is called, unless the message was closed before.
function BooxPen:prepareInkPages(callback)
    if not self.storage or not self.anchored_mode or self.space:resolveAll(100) then return true end
    local space = self.space
    local stopped = false
    local message = require("ui/widget/infomessage"):new{
        text = _("Looking for the pages with handwriting…\nTap to stop."),
        dismiss_callback = function() stopped = true end,
    }
    UIManager:show(message)
    local function step()
        if stopped then return end
        if self.space ~= space then return UIManager:close(message) end
        if not space:resolveAll(100) then return UIManager:scheduleIn(0.02, step) end
        UIManager:close(message)
        callback()
    end
    UIManager:scheduleIn(0.1, step)
    return false
end

-- Pages with ink, sorted: { page, count, last_modified, xpointer (EPUB only),
-- chapter }. Kept until the ink or the layout changes. Looks up all anchors
-- that prepareInkPages() has not.
function BooxPen:getInkPages()
    if not self.storage then return {} end
    local doc = self.ui.document
    local key = self.storage.rev .. "|" .. (self.anchored_mode and Anchor.layoutKey(doc) or "")
    if self.ink_pages and self.ink_pages.key == key then return self.ink_pages.list end
    local by_page, list = {}, {}
    local function add(page, e)
        local entry = by_page[page]
        if not entry then
            entry = { page = page, count = 0, last_modified = 0 }
            by_page[page] = entry
            list[#list + 1] = entry
        end
        entry.count = entry.count + e.count
        entry.last_modified = math.max(entry.last_modified, e.last_modified)
        return entry
    end
    local pages, anchors = self.storage:summary()
    for page, e in pairs(pages) do
        if tonumber(page) then add(tonumber(page), e) end
    end
    local tops = {}
    for a, e in pairs(anchors) do
        local at = self.anchored_mode and self.space:lookup(a)
        if at and at.page then
            local entry = add(at.page, e)
            local y = at.ay or math.huge
            if not entry.xpointer or y < tops[entry] then
                entry.xpointer, tops[entry] = a, y
            end
        end
    end
    table.sort(list, function(a, b) return a.page < b.page end)
    local toc = self.ui.toc
    for _i, entry in ipairs(list) do
        if entry.last_modified == 0 then entry.last_modified = nil end
        local ok, title = pcall(function() return toc:getTocTitleByPage(entry.page) end)
        entry.chapter = ok and title or ""
    end
    self.ink_pages = { key = key, list = list }
    return list
end

function BooxPen:gotoInkPage(entry)
    if self.ui.link and self.ui.link.addCurrentLocationToStack then
        self.ui.link:addCurrentLocationToStack()
    end
    if entry.xpointer then
        self.ui:handleEvent(Event:new("GotoXPointer", entry.xpointer))
    else
        self.ui:handleEvent(Event:new("GotoPage", entry.page))
    end
end

-- Draws ink onto any blitbuffer, highlighter under pen ink. `page`: a page
-- number, or nil for the view on screen. transform = { zoom =, ox =, oy = }
-- maps page units (PDF: native; EPUB: px of the page as on screen) to px of
-- bb; default: the page fills bb. Returns the number of strokes.
function BooxPen:renderInkTo(bb, page, transform)
    if not self.storage then return 0 end
    local w, h = bb:getWidth(), bb:getHeight()
    local items
    if page == nil then
        local t = transform or { zoom = math.min(w / Screen:getWidth(), h / Screen:getHeight()) }
        items = {}
        for i, it in ipairs(self.space:visible(true)) do
            local tx = it.tx
            items[i] = { stroke = it.stroke, tx = {
                sx = tx.sx * t.zoom, sy = tx.sy * t.zoom, ws = (tx.ws or 1) * t.zoom,
                ox = (t.ox or 0) + tx.ox * t.zoom, oy = (t.oy or 0) + tx.oy * t.zoom,
            } }
        end
    else
        if not transform then
            local pw, ph = self.space:pageSize(page)
            if not pw then return 0 end
            transform = { zoom = math.min(w / pw, h / ph) }
        end
        items = self.space:pageItems(page, transform)
    end
    if #items == 0 then return 0 end
    local layer = InkLayer.new(w, h)
    for _i, it in ipairs(items) do layer:addStroke(it.stroke, it.tx, self.tools.weight) end
    layer:compose(bb, 0, 0)
    layer:free()
    return #items
end

function BooxPen:addToMainMenu(menu_items)
    local width_items = {}
    for _i, preset in ipairs(PEN_WIDTHS) do
        table.insert(width_items, {
            text = preset.text,
            checked_func = function() return self.tools.data.f.w == preset.width end,
            callback = function() self:setPenWidth(preset.width) end,
        })
    end
    local weight_items = {}
    for _i, preset in ipairs(INK_WEIGHTS) do
        table.insert(weight_items, {
            text = preset.text,
            checked_func = function() return self.tools.weight == preset.weight end,
            callback = function() self:setInkWeight(preset.weight) end,
        })
    end
    local touch_items = {}
    for _i, mode in ipairs(TOUCH_MODES) do
        table.insert(touch_items, {
            text = mode.text,
            checked_func = function() return touchMode() == mode.mode end,
            callback = function() G_reader_settings:saveSetting("boox_pen_touch_mode", mode.mode) end,
        })
    end
    local function toolItem(text, tool, opts)
        return {
            text = text,
            checked_func = function()
                local st = self.tools:state()
                return st.tool == tool and (not opts or not opts.kind or st.kind == opts.kind)
                    and (not opts or opts.part == nil or st.part == opts.part)
            end,
            callback = function() self:setTool(tool, opts) end,
        }
    end

    menu_items.boox_pen = {
        text = _("Pen annotations"),
        sorting_hint = "tools",
        sub_item_table = {
            {
                text = _("Enable Stylus Inking"),
                enabled_func = function() return self.show_annotations end,
                checked_func = function() return self.is_drawing_active end,
                callback = function()
                    self:setDrawingMode(not self.is_drawing_active)
                end,
            },
            {
                text = _("Auto-enable on document open"),
                checked_func = function() return self.auto_enable_drawing end,
                callback = function()
                    self.auto_enable_drawing = not self.auto_enable_drawing
                    G_reader_settings:saveSetting("boox_pen_auto_enable", self.auto_enable_drawing)
                end,
            },
            {
                text = _("Show Annotations"),
                checked_func = function() return self.show_annotations end,
                callback = function()
                    self:setShowAnnotations(not self.show_annotations)
                end,
            },
            {
                text = _("Tool"),
                sub_item_table = {
                    toolItem(_("Fountain pen"), "pen", { kind = "f" }),
                    toolItem(_("Ballpoint"), "pen", { kind = "b" }),
                    toolItem(_("Pencil"), "pen", { kind = "p" }),
                    toolItem(_("Highlighter"), "highlighter"),
                    toolItem(_("Eraser, whole strokes"), "eraser", { part = false }),
                    toolItem(_("Eraser, part of a stroke"), "eraser", { part = true }),
                    toolItem(_("Lasso"), "lasso"),
                    {
                        text = _("Erase highlighter only"),
                        checked_func = function() return self.tools:eraser().hl_only end,
                        callback = function()
                            local eraser = self.tools:eraser()
                            eraser.hl_only = not eraser.hl_only
                            self.tools:save()
                        end,
                    },
                },
            },
            {
                text = _("Undo"),
                enabled_func = function() return self.history ~= nil and self.history:canUndo() end,
                callback = function() self:undo() end,
            },
            {
                text = _("Redo"),
                enabled_func = function() return self.history ~= nil and self.history:canRedo() end,
                callback = function() self:redo() end,
            },
            {
                text = _("Paste ink"),
                enabled_func = function() return self:canPaste() end,
                callback = function(touchmenu)
                    if touchmenu and touchmenu.closeMenu then touchmenu:closeMenu() end
                    self:paste()
                end,
            },
            {
                text = _("Clear Page"),
                callback = function()
                    self:clearPage()
                end,
            },
            {
                text = _("Fingers while the pen is on"),
                sub_item_table = touch_items,
            },
            {
                text = _("Pen Width"),
                sub_item_table = width_items,
            },
            {
                text = _("Ink thickness"),
                sub_item_table = weight_items,
            },
        }
    }
    self:callParts("addToMenu", menu_items.boox_pen.sub_item_table)
end

return BooxPen
