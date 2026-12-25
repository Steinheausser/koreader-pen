--[[
Pen backend for Onyx Boox devices: OnyxPenBridge.kt in our own KOReader APK,
reached through the android.boox* functions. Live ink is drawn by the Onyx
SDK; see BOOX_INK_NOTES.md.
]]

local JSON = require("json")
local logger = require("logger")

local WindowPost = require("window_post")

local loadstring = loadstring or load -- luacheck: ignore

-- KOReader's Android framebuffer sends only full refreshes to the Onyx EPD
-- ("full-only" mode, ffi/framebuffer_android.lua); ui/partial/fast ones are
-- left to the firmware, which flashes the whole screen in GC16 and, while the
-- handwriting scheme is active, drops them altogether. While inking, every
-- refresh region is also handed to the pen bridge under this mode value,
-- which only MainActivity.einkUpdate understands (OnyxPenBridge.PEN_REPAINT_MODE;
-- it acts on it in notes mode only). It takes x, y, width, height.
local PEN_REPAINT_MODE = 0x40000000

-- android.booxSetPenStyle; missing in older builds, which always draw a brush
local STYLES = { p = 0, h = 2, b = 3 }
local STYLE_BRUSH = 1

local Onyx = {
    name = "onyx",
    caps = {
        live_ink = true,
        hover = false,
        styles = { fountain = true, ballpoint = true, pencil = true, highlighter = true },
    },
    -- setprop debug.koreader.boox.partial_post 0: post the whole screen to the
    -- Android window on every refresh (stock KOReader), see window_post.lua
    partial_post = true,
    -- Taps work again this soon after a pen stroke (contacts.lua). The
    -- touch panel is quiet while the pen is near, so only a hand put down
    -- right after writing has to be kept out.
    writing_ms = 2000,
    -- Seconds between two updates while erasing. Every update takes the panel
    -- about half a second while the handwriting scheme is active; window posts
    -- that come faster block KOReader until it has caught up.
    erase_gap = 0.5,
    active = false,
    pen = nil,
}

local android, Screen

-- JNI booleans may arrive as numbers, and 0 is true in Lua
local function truthy(v)
    return v == true or (type(v) == "number" and v ~= 0) or false
end

-- Calls android.<name>; nil when it is missing or fails
local function call(name, ...)
    local f = android and android[name]
    if not f then return nil end
    local ok, res = pcall(f, ...)
    if not ok then
        logger.warn("BooxPen:", name, "failed:", res)
        return nil
    end
    return res
end

function Onyx.detect()
    local ok, mod = pcall(require, "android")
    if not ok or type(mod) ~= "table" then mod = package.loaded.android end
    if type(mod) ~= "table" or not mod.booxSetDrawingMode or not mod.booxPollStrokes then return nil end
    android = mod
    if not truthy(call("booxIsSupported")) then return nil end
    Screen = require("device").screen
    return Onyx
end

local function excludeJson(rects)
    local out = {}
    for i, r in ipairs(rects or {}) do
        out[i] = {
            x = math.floor(r.x), y = math.floor(r.y),
            w = math.ceil(r.w), h = math.ceil(r.h),
        }
    end
    return #out > 0 and JSON.encode(out) or "[]"
end

function Onyx:start(opts)
    self.exclude = opts.exclude
    -- Pen params first: the native enable runs later on the UI thread
    -- and reads them when configuring the hardware pen.
    self:setPen(opts.pen)
    if self.partial_post and android.einkUpdate then
        local ok, err = pcall(WindowPost.install, Screen, android, function() return self.active end)
        if not ok then logger.warn("BooxPen: window posts not patched:", err) end
    end
    local ok, err = pcall(android.booxSetDrawingMode, true, excludeJson(opts.exclude))
    if not ok then
        logger.warn("BooxPen: cannot start the pen session:", err)
        return false
    end
    self.active = true
    return true
end

function Onyx:stop()
    self.active = false
    call("booxSetDrawingMode", false, "[]")
end

function Onyx:setPen(pen)
    self.pen = pen
    if not pen then return end
    -- The settled ink's weight applies to the live ink as well
    call("booxSetPenWidth", (pen.width or 5) * (pen.weight or 1))
    call("booxSetPenColor", pen.color or 0)
    call("booxSetPenStyle", pen.tool == "highlighter" and STYLES.h or STYLES[pen.style] or STYLE_BRUSH)
end

function Onyx:setExclude(rects)
    self.exclude = rects
    if not self.active then return end
    if android.booxSetExcludeRects then
        call("booxSetExcludeRects", excludeJson(rects))
    else
        -- Older builds read the rects only when a session starts
        call("booxSetDrawingMode", false, "[]")
        call("booxSetDrawingMode", true, excludeJson(rects))
    end
end

-- Decodes the native stroke batch into { {w=, p={x,y,p,...}}, ... } in
-- screen pixels. Native sends a Lua table literal; a JSON array of
-- {width, points={{x,y,p}}} objects is accepted from older builds.
local function decodeStrokes(s)
    if s:sub(1, 1) == "{" then
        local chunk = loadstring("return " .. s, "boox_strokes")
        if not chunk then return nil end
        local ok, res = pcall(chunk)
        return ok and type(res) == "table" and res or nil
    end
    local ok, arr = pcall(JSON.decode, s)
    if not ok or type(arr) ~= "table" then return nil end
    local out = {}
    for _, st in ipairs(arr) do
        if type(st) == "table" and type(st.points) == "table" then
            local flat = {}
            for _, pt in ipairs(st.points) do
                local n = #flat
                flat[n + 1] = pt.x or 0
                flat[n + 2] = pt.y or 0
                flat[n + 3] = math.max(0, math.min(1, (pt.p or 1) / 2))
            end
            table.insert(out, { w = st.width, p = flat })
        end
    end
    return out
end

function Onyx:poll()
    local raw = call("booxPollStrokes")
    if not raw or raw == "" or raw == "[]" then return nil end
    local strokes = decodeStrokes(raw)
    if not strokes or #strokes == 0 then return nil end
    -- The bridge only knows ink and the rubber end
    local tool = self.pen and self.pen.tool
    for _, s in ipairs(strokes) do
        if not s.e then
            if tool == "eraser" then s.e = 1 elseif tool == "lasso" then s.l = 1 end
        end
    end
    return strokes
end

-- booxIsPenDown includes 400 ms after the pen lifted
function Onyx:penState()
    return self:isPenActive() and "down" or "away"
end

-- Fail-open: on any JNI trouble, report inactive so finger input keeps
-- working.
function Onyx:isPenActive()
    return truthy(call("booxIsPenDown"))
end

-- The pen is on the screen right now; nil in builds that cannot tell
function Onyx:inStroke()
    if not android.booxIsStrokeActive then return nil end
    return truthy(call("booxIsStrokeActive"))
end

function Onyx:screenUpdated(x, y, w, h, full)
    -- KOReader hands full refreshes to einkUpdate itself
    if full or not self.active or not android.einkUpdate then return end
    local bb = Screen.full_bb or Screen.bb
    x, y, w, h = bb:getBoundedRect(x, y, w, h)
    x, y, w, h = bb:getPhysicalRect(x, y, w, h)
    if w > 0 and h > 0 then
        pcall(android.einkUpdate, PEN_REPAINT_MODE, 0, x, y, w, h)
    end
end

-- The panel shows the live ink, but the next update of the area would drop it
function Onyx:showInk()
    return false
end

-- MainActivity pauses and resumes the native session itself
function Onyx:suspend() end
function Onyx:resume() end

return Onyx
