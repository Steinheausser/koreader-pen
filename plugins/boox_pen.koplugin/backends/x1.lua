--[[
Pen backend for the Bigme/XRZ X1 in stock KOReader.

x1pen.dex (sources in x1-pen/) is loaded into KOReader's process through JNI.
It reads raw pen packets from x1pend, the root daemon of the X1 Notes app, and
draws the ink into the vendor's ink service, which shows it at once. That
service shows an opaque canvas, so every rect KOReader refreshes is copied
into it here.

The pen's state is read from memory shared with the Java side, not through
JNI, so asking for it on every touch or poll costs nothing.
]]

local ffi = require("ffi")
local logger = require("logger")
local time = require("ui/time")
local _ = require("gettext")

local loadstring = loadstring or load -- luacheck: ignore

local CLASS = "org.koreader.pen.x1.Bridge"
local VENDOR_JAR = "/system/framework/handwritten.jar"

-- name = { JNI call, signature }
local METHODS = {
    init = { "Object", "(Landroid/app/Activity;)Ljava/lang/String;" },
    state = { "Object", "()Ljava/nio/ByteBuffer;" },
    start = { "Boolean", "()Z" },
    stop = { "Void", "()V" },
    setSuspended = { "Void", "(I)V" },
    setPen = { "Void", "(IIIII)V" },
    setExclude = { "Void", "(Ljava/lang/String;)V" },
    page = { "Boolean", "(Ljava/nio/ByteBuffer;IIIIIIIII)Z" },
    beforePost = { "Void", "(I)V" },
    poll = { "Object", "()Ljava/lang/String;" },
    debug = { "Object", "(Ljava/lang/String;)Ljava/lang/String;" },
}

-- Ink.S_* in Java, as int32 indexes; the times are int64
local S_PENDING, S_DOWN, S_NEED_PAGE, S_LINK, S_LIVE, S_BUSY = 0, 1, 4, 5, 6, 7
local S64_NEAR_MS, S64_INK_MS = 1, 4

local SHOW_NOTHING, SHOW_POLLED, SHOW_RUB, SHOW_LATER = 0, 1, 2, 3
local WHAT = { eraser = 1, lasso = 2 }
local PENCIL_GREY = 0x55

-- The pen reports about every 4 ms while it is in range
local NEAR_MS = 150
local GUARD_MS = 400
-- Pause in writing before KOReader's own window gets the ink as well
local QUIET_DELAY = 0.35
local QUIET_MAX_MS = 1200
-- KOReader's own refreshes stay off the panel for this long after ink
local HOLD_MS = 400
-- Refreshes this soon after the eraser moved take away what it hit
local RUB_MS = 300

-- Everything that posts a frame to the window
local POSTING = {
    "_updateWindow", "refreshFullImp", "refreshPartialImp", "refreshFlashPartialImp",
    "refreshUIImp", "refreshFlashUIImp", "refreshFastImp",
}

local X1 = {
    name = "x1",
    caps = {
        live_ink = true,
        hover = true,
        styles = { fountain = true, ballpoint = true, pencil = true, highlighter = true },
    },
    -- AMotionEvent_getTouchMajor: finger 100, palm 240 (measured)
    palm_size = 170,
    error = nil,    -- why start() returned false, for the user
    active = false,
    pen = nil,
}

local android, UIManager, Screen
local class, methods, state32, state64   -- set once the dex is loaded
local saved = {}                         -- framebuffer functions we replaced
local posting_quietly = false
local window_stale = nil                 -- since when KOReader's window lacks ink that the panel shows, ms
local rubbed_ms                          -- when poll() last returned an eraser path
local refreshing = false                 -- inside a refresh function of KOReader

-- JNI ------------------------------------------------------------------------

-- An exception left pending would end the app when the thread detaches
local function failed(env)
    if env[0].ExceptionCheck(env) == 0 then return false end
    env[0].ExceptionDescribe(env)
    env[0].ExceptionClear(env)
    return true
end

-- Calls a static method of the bridge. String and number arguments are
-- converted; numbers must be integers. nil on failure.
local function call(name, ...)
    if not methods then return nil end
    local args, n = { ... }, select("#", ...)
    local ok, res = pcall(android.jni.context, android.jni, android.app.activity.vm, function(jni)
        local env = jni.env
        for i = 1, n do
            if type(args[i]) == "string" then
                args[i] = env[0].NewStringUTF(env, args[i])
            elseif type(args[i]) == "number" then
                args[i] = ffi.new("int32_t", args[i])
            elseif type(args[i]) == "table" then -- screen buffer
                args[i] = env[0].NewDirectByteBuffer(env, args[i].data, args[i].size)
            end
        end
        local kind = METHODS[name][1]
        local r = env[0]["CallStatic" .. kind .. "Method"](env, class, methods[name], unpack(args, 1, n))
        if failed(env) then return nil end
        if kind == "Boolean" then return r ~= 0 end
        if kind == "Object" then
            if r == nil then return nil end
            return jni:to_string(r)
        end
    end)
    if ok then return res end
    logger.warn("X1 pen:", name, "failed:", res)
end

-- The dex must be in the app's own storage: Android refuses code on /sdcard
local function installDex(source)
    local f = io.open(source, "rb")
    if not f then return nil, "missing " .. source end
    local data = f:read("*a")
    f:close()
    local target = android.dir .. "/x1pen.dex"
    f = io.open(target, "rb")
    if f then
        local same = f:read("*a") == data
        f:close()
        if same then return target end
    end
    -- A new file, not new contents: the old one may still be mapped
    local temp = target .. ".new"
    f = io.open(temp, "wb")
    if not f then return nil, "cannot write " .. temp end
    local ok = f:write(data)
    f:close()
    if not ok or not os.rename(temp, target) then return nil, "cannot write " .. target end
    return target
end

local function loadBridge()
    if methods then return true end
    local source = debug.getinfo(1, "S").source:match("^@(.*)x1%.lua$")
    local dex, err = installDex((source or "") .. "x1pen.dex")
    if not dex then return nil, err end

    local ok, res = pcall(android.jni.context, android.jni, android.app.activity.vm, function(jni)
        local env = jni.env
        local function check(what)
            if failed(env) then error(what .. " threw an exception, see logcat", 0) end
        end
        local parent = jni:callObjectMethod(android.app.activity.clazz,
            "getClassLoader", "()Ljava/lang/ClassLoader;")
        check("getClassLoader")
        local loader_class = env[0].FindClass(env, "dalvik/system/DexClassLoader")
        check("FindClass")
        local ctor = env[0].GetMethodID(env, loader_class, "<init>",
            "(Ljava/lang/String;Ljava/lang/String;Ljava/lang/String;Ljava/lang/ClassLoader;)V")
        check("constructor")
        local null = ffi.cast("jobject", nil)
        local loader = env[0].NewObject(env, loader_class, ctor,
            env[0].NewStringUTF(env, dex), null, null, parent)
        check("DexClassLoader")
        local found = jni:callObjectMethod(loader, "loadClass",
            "(Ljava/lang/String;)Ljava/lang/Class;", env[0].NewStringUTF(env, CLASS))
        check("loadClass")

        local ids = {}
        for name, m in pairs(METHODS) do
            ids[name] = env[0].GetStaticMethodID(env, found, name, m[2])
            check(name)
        end
        local problem = env[0].CallStaticObjectMethod(env, found, ids.init, android.app.activity.clazz)
        check("init")
        problem = jni:to_string(problem)
        if problem ~= "" then error(problem, 0) end

        local buffer = env[0].CallStaticObjectMethod(env, found, ids.state)
        check("state")
        env[0].NewGlobalRef(env, buffer)
        local address = env[0].GetDirectBufferAddress(env, buffer)
        return { ids = ids, class = env[0].NewGlobalRef(env, found), address = address }
    end)
    if not ok then return nil, tostring(res) end
    class = res.class
    state32 = ffi.cast("volatile int32_t*", res.address)
    state64 = ffi.cast("volatile int64_t*", res.address)
    methods = res.ids
    return true
end

-- The page under the ink -----------------------------------------------------

-- Copies a rect of KOReader's screen buffer into the vendor's canvas
local function copyPage(x, y, w, h, show)
    local bb = Screen.full_bb or Screen.bb
    if bb:getRotation() ~= 0 then return false end -- KOReader turns the window on Android
    local x0, y0 = math.max(0, math.floor(x)), math.max(0, math.floor(y))
    local x1, y1 = math.min(bb.w, math.ceil(x + w)), math.min(bb.h, math.ceil(y + h))
    if x1 <= x0 or y1 <= y0 then return false end
    local stride = tonumber(bb.stride)
    return call("page", { data = ffi.cast("void*", bb.data), size = stride * bb.h },
        stride, bb.w, bb.h, bb:getInverse(), x0, y0, x1 - x0, y1 - y0, show) == true
end

local function copyWholePage()
    local bb = Screen.full_bb or Screen.bb
    return copyPage(0, 0, bb.w, bb.h, SHOW_NOTHING)
end

-- The canvas is connected on another thread; fill it as soon as it is there
local tries = 0
local function fillCanvas()
    if not X1.active then return end
    if state32[S_LIVE] == 1 and (state32[S_NEED_PAGE] == 0 or copyWholePage()) then
        X1.caps.live_ink = true
        return
    end
    tries = tries - 1
    if tries > 0 then
        UIManager:scheduleIn(0.05, fillCanvas)
    elseif state32[S_LIVE] == 0 and state32[S_LINK] == 1 then
        logger.warn("X1 pen: no fast ink, strokes appear when the pen lifts")
        X1.caps.live_ink = false
    end
end

local function fillCanvasSoon()
    UIManager:unschedule(fillCanvas)
    tries = 40
    fillCanvas()
end

-- Frames of KOReader ---------------------------------------------------------

local function nowMs()
    return time.to_ms(time.monotonic())
end

local function rubbing()
    return rubbed_ms ~= nil and nowMs() - rubbed_ms < RUB_MS
        and state32[S_LIVE] == 1 and state32[S_NEED_PAGE] == 0
end

-- Is a refresh of KOReader (a clock in the footer, say) in the way of the pen?
local function writing()
    return state32[S_LIVE] == 1 and state32[S_NEED_PAGE] == 0
        and (state32[S_DOWN] == 1 and state32[S_BUSY] == 1
            or nowMs() - tonumber(state64[S64_INK_MS]) < HOLD_MS)
end

-- Gives KOReader's window the ink that the panel already shows, without a refresh.
-- Otherwise any later frame of the system would bring the page back without it.
local function syncWindow()
    window_stale = nil
    call("beforePost", 1)
    posting_quietly = true
    local ok, err = pcall(Screen._updateWindow, Screen)
    posting_quietly = false
    if not ok then logger.warn("X1 pen: post failed:", err) end
end

local function postQuietly()
    if not X1.active or not window_stale then return end
    if (state32[S_BUSY] ~= 0 or state32[S_DOWN] ~= 0) and nowMs() - window_stale < QUIET_MAX_MS then
        UIManager:scheduleIn(QUIET_DELAY, postQuietly)
        return
    end
    syncWindow()
end

-- KOReader's screen buffer has ink, or gets it now, that its window lacks
local function postSoon()
    window_stale = window_stale or nowMs()
    UIManager:unschedule(postQuietly)
    UIManager:scheduleIn(nowMs() - window_stale >= QUIET_MAX_MS and 0 or QUIET_DELAY, postQuietly)
end

local function hookPosts()
    for _i, name in ipairs(POSTING) do
        local orig = Screen[name]
        if type(orig) == "function" then
            local wrapper = function(fb, x, y, w, h, ...)
                if not X1.active or posting_quietly or refreshing then return orig(fb, x, y, w, h, ...) end
                -- window_post.lua posts only the refreshed rect, on top of the last
                -- frame, so that frame must have the ink first
                if window_stale and name ~= "_updateWindow" then syncWindow() end
                -- A normal frame repaints the whole panel and stops the pen for 0.35 s.
                -- While writing, the ink service shows the change instead, after a pause.
                -- What the eraser took away goes the same way, but at once.
                local show = rubbing() and SHOW_RUB or writing() and SHOW_LATER
                call("beforePost", show and 1 or 0)
                refreshing = true
                local ok, err = pcall(orig, fb, x, y, w, h, ...)
                refreshing = false
                if show then
                    copyPage(x or 0, y or 0, w or fb:getWidth(), h or fb:getHeight(), show)
                end
                if not ok then error(err, 0) end
            end
            saved[name] = { own = rawget(Screen, name), wrapper = wrapper }
            Screen[name] = wrapper
        end
    end
end

local function unhookPosts()
    for name, s in pairs(saved) do
        -- Somebody may have wrapped ours; then it stays, and only passes calls on
        if rawget(Screen, name) == s.wrapper then Screen[name] = s.own end
    end
    saved = {}
end

-- Interface, see PEN_DESIGN.md -----------------------------------------------

function X1.detect()
    local ok, mod = pcall(require, "android")
    if not ok or type(mod) ~= "table" or not mod.jni or not mod.app then return nil end
    local f = io.open(VENDOR_JAR, "rb")
    if not f then return nil end
    f:close()
    android = mod
    UIManager = require("ui/uimanager")
    Screen = require("device").screen
    return X1
end

-- Loading the bridge is enough: it switches Android's popups off while KOReader
-- is in front, in the file manager too (Popups.java)
function X1:appStarted()
    local ok, err = loadBridge()
    if not ok then logger.warn("X1 pen:", err) end
end

function X1:start(opts)
    if self.active then
        self:setPen(opts.pen)
        self:setExclude(opts.exclude)
        return true
    end
    self.error = nil
    local ok, err = loadBridge()
    if not ok then
        logger.warn("X1 pen:", err)
        self.error = _("The pen cannot be used: ") .. tostring(err)
        return false
    end
    self:setPen(opts.pen)
    self:setExclude(opts.exclude)
    if not call("start") then
        self.error = _("The pen service of X1 Notes is not running. Install X1 Notes, or restart the device.")
        return false
    end
    self.active = true
    hookPosts()
    fillCanvasSoon()
    return true
end

-- A stroke that was being written is finished; poll() once more to get it
function X1:stop()
    if not self.active then return end
    self.active = false
    window_stale = nil
    unhookPosts()
    UIManager:unschedule(fillCanvas)
    UIManager:unschedule(postQuietly)
    call("stop")
end

function X1:setPen(pen)
    self.pen = pen or self.pen
    if not methods or not self.pen then return end
    pen = self.pen
    local style = pen.tool == "highlighter" and "h" or pen.style
    local kind = (style == "b" or style == "p" or style == "h") and style:byte() or 0
    local grey = tonumber(pen.color) or (kind == ("p"):byte() and PENCIL_GREY or 0)
    call("setPen", WHAT[pen.tool] or 0, kind, math.floor((pen.width or 5) * 100 + 0.5),
        math.floor((pen.weight or 1) * 100 + 0.5), math.floor(grey))
end

function X1:setExclude(rects)
    if not methods then return end
    local out = {}
    for _i, r in ipairs(rects or {}) do
        out[#out + 1] = string.format("%d,%d,%d,%d", math.floor(r.x), math.floor(r.y),
            math.ceil(r.w), math.ceil(r.h))
    end
    call("setExclude", table.concat(out, ";"))
end

function X1:poll()
    if not methods then return nil end
    if self.active and state32[S_NEED_PAGE] == 1 then copyWholePage() end
    if state32[S_PENDING] == 0 then return nil end
    local text = call("poll")
    if not text or text == "" then return nil end
    local chunk, err = loadstring("return " .. text)
    if not chunk then
        logger.warn("X1 pen: bad strokes:", err)
        return nil
    end
    local strokes = chunk()
    for _i, s in ipairs(strokes) do
        if s.e then
            rubbed_ms = nowMs()
        elseif self.active and s.l then
            self:_wipeLasso(s.p)
        elseif self.active then
            postSoon() -- the plugin paints it before this runs
        end
    end
    return strokes
end

-- The lasso's line was never part of the page: bring the page back under it
function X1:_wipeLasso(p)
    local x0, y0, x1, y1 = math.huge, math.huge, -math.huge, -math.huge
    for i = 1, #p, 3 do
        x0, x1 = math.min(x0, p[i]), math.max(x1, p[i])
        y0, y1 = math.min(y0, p[i + 1]), math.max(y1, p[i + 1])
    end
    copyPage(x0 - 4, y0 - 4, x1 - x0 + 8, y1 - y0 + 8, SHOW_RUB)
end

local function sinceNear()
    return nowMs() - tonumber(state64[S64_NEAR_MS])
end

function X1:penState()
    if not self.active then return "away" end
    if state32[S_DOWN] == 1 then return "down" end
    return sinceNear() < NEAR_MS and "near" or "away"
end

function X1:isPenActive()
    if not self.active then return false end
    return state32[S_DOWN] == 1 or sinceNear() < GUARD_MS
end

function X1:screenUpdated(x, y, w, h)
    if not self.active or state32[S_LIVE] == 0 then return end
    copyPage(x, y, w, h, SHOW_NOTHING)
end

function X1:showInk(x, y, w, h)
    if not self.active or state32[S_LIVE] == 0 then return false end
    if not copyPage(x, y, w, h, SHOW_POLLED) then return false end
    postSoon()
    return true
end

-- The Java side also lets go of the pen by itself when KOReader leaves the front
function X1:suspend()
    if self.active then call("setSuspended", 1) end
end

function X1:resume()
    if not self.active then return end
    call("setSuspended", 0)
    fillCanvasSoon()
end

-- For tests: a line of counters, and the canvas as a PNG when a path is given
function X1:debug(png)
    return call("debug", png or "")
end

return X1
