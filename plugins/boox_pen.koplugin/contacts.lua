--[[
Decides which touches reach KOReader while the pen is in use.

KOReader's Android input drops the tool type and the size of a contact, so
AMotionEvent_getX, which it calls for every contact of every touch event, is
wrapped to remember both.

Touches are filtered in two places. A contact that can be judged when it lands
(the pen, a palm, a finger beside the pen) never reaches the gesture detector.
All others are judged again when they become a gesture, because a palm often
lands as small as a finger, and the pen may arrive before the finger lifts.

The contacts between "nothing touches" and "nothing touches again" are a group,
and the group is judged as a whole.
]]

local Contacts = {
    -- AMotionEvent_getTouchMajor from which a contact is a palm; the scale
    -- differs between devices, so the backend sets it (`palm_size`)
    PALM_SIZE = math.huge,
    -- Height of the zones at the top and bottom where the pen can use KOReader
    EDGE_ZONE = 120,
    GUARD_MS = 400,
    ASK_MS = 25,            -- the state of the pen is asked for this often
    -- "auto": no taps for so long after a pen stroke; a backend may set its
    -- own `writing_ms`
    WRITING_MS = 20000,
    SWIPE_MIN = 0.12,       -- of the screen width
    SWIPE_MAX_MS = 1000,
    SWIPE_MAX_BEND = 1.3,   -- length of the path / distance between its ends
}

local DEFAULT_WRITING_MS = Contacts.WRITING_MS

-- Decisions, without any state ------------------------------------------------

function Contacts.inRects(rects, x, y)
    for _i, r in ipairs(rects or {}) do
        if x >= r.x and x < r.x + r.w and y >= r.y and y < r.y + r.h then return true end
    end
    return false
end

function Contacts.isPalm(c)
    return (c.size or 0) >= Contacts.PALM_SIZE
end

-- c = { x0, y0, pen, size }: true if KOReader must not see this contact at all.
-- c.free is set for contacts that are KOReader's whatever the mode.
function Contacts.blocksAtLanding(c, pen_active, exclude, screen_h)
    local in_exclude = Contacts.inRects(exclude, c.x0, c.y0)
    if c.pen then
        c.free = in_exclude or c.y0 < Contacts.EDGE_ZONE or c.y0 >= screen_h - Contacts.EDGE_ZONE
        return not c.free
    end
    c.free = in_exclude
    if Contacts.isPalm(c) then return true end
    return not in_exclude and pen_active
end

-- c = { x0, y0, x, y, len, t0, t }: a deliberate page swipe?
function Contacts.isSwipe(c, screen_w)
    local dx, dy = c.x - c.x0, c.y - c.y0
    local dist = math.sqrt(dx * dx + dy * dy)
    return dist >= Contacts.SWIPE_MIN * screen_w
        and c.t - c.t0 < Contacts.SWIPE_MAX_MS
        and c.len <= dist * Contacts.SWIPE_MAX_BEND
end

-- "auto" -> "swipes" while the user writes, "all" otherwise.
-- idle_ms: time since the last finished pen stroke, nil without one
function Contacts.resolveMode(mode, idle_ms)
    if mode ~= "auto" then return mode end
    return idle_ms and idle_ms < Contacts.WRITING_MS and "swipes" or "all"
end

-- May KOReader have this gesture?
-- group = { [1..n] = contacts, spoiled = the pen was active meanwhile }
-- mode = "swipes", "all" or "pen"
function Contacts.allows(ges, group, mode, screen_w)
    local free = false
    for _i, c in ipairs(group) do
        if not c.pen and Contacts.isPalm(c) then return false end
        free = free or c.free
    end
    if free then return true end
    if group.spoiled or mode == "pen" then return false end
    if mode == "all" then return true end
    return ges == "swipe" and #group == 1 and Contacts.isSwipe(group[1], screen_w)
end

-- Following the contacts ------------------------------------------------------

local host                -- what install() was given
local hooked = false
local ffi, C, Screen, time

local landed = {}         -- [slot] = contacts seen by getX, not yet by the event hook
local seen = {}           -- [slot] = newest contact seen by getX
local down = {}           -- [slot] = contact on the screen
local group = {}
local slot = 0            -- slot of the current events
local last_pen_ms
local asked_ms, answer    -- isPenActive() is a call into Java on some devices

local function nowMs()
    return time.to_ms(time.monotonic())
end

local function penActive()
    if host.backend then
        local now = nowMs()
        if not asked_ms or now - asked_ms >= Contacts.ASK_MS then
            asked_ms, answer = now, host.backend:isPenActive()
        end
        if answer then return true end
    end
    for _slot, c in pairs(down) do
        if c.pen then return true end
    end
    return last_pen_ms ~= nil and nowMs() - last_pen_ms < Contacts.GUARD_MS
end

-- KOReader reads a whole batch of touch events before it handles the first, so
-- the contacts wait in `landed` for their events.
local function watchTouches()
    local ok, android = pcall(require, "android")
    if not ok or type(android) ~= "table" or not android.lib then return end
    local lib = android.lib
    pcall(ffi.cdef, "int32_t AMotionEvent_getToolType(const AInputEvent*, size_t);")
    local usable = pcall(function()
        return lib.AMotionEvent_getToolType, lib.AMotionEvent_getTouchMajor,
            lib.AMotionEvent_getPointerId, lib.AMotionEvent_getAction, lib.AMotionEvent_getX
    end)
    if not usable then return end

    local function look(event, index, x)
        local id = lib.AMotionEvent_getPointerId(event, index)
        local action = lib.AMotionEvent_getAction(event)
        local kind = action % 256
        if kind == 0 or (kind == 5 and math.floor(action / 256) == tonumber(index)) then
            local tool = lib.AMotionEvent_getToolType(event, index)
            local c = {
                x0 = x,
                y0 = lib.AMotionEvent_getY(event, index),
                pen = tool == 2 or tool == 4,     -- stylus, eraser
                size = 0,
            }
            seen[id] = c
            landed[id] = landed[id] or {}
            table.insert(landed[id], c)
        end
        local c = seen[id]
        if c then c.size = math.max(c.size, lib.AMotionEvent_getTouchMajor(event, index)) end
    end

    android.lib = setmetatable({
        AMotionEvent_getX = function(event, index)
            local x = lib.AMotionEvent_getX(event, index)
            pcall(look, event, index, x)
            return x
        end,
    }, { __index = lib })
end

local function eventMs(ev)
    return ev.time.sec * 1000 + ev.time.usec / 1000
end

local function land(ev)
    local c = landed[slot] and table.remove(landed[slot], 1) or { size = 0 }
    c.t0, c.t, c.len, c.fresh = eventMs(ev), eventMs(ev), 0, true
    for s, other in pairs(down) do
        if other.unsure then down[s] = nil end
    end
    if next(down) == nil then
        -- What begins in a menu or dialog stays KOReader's until all fingers lift
        group = { passes = not host.is_active() }
    end
    if not group.passes and c.x0 then
        c.blocked = Contacts.blocksAtLanding(c, penActive(), host.exclude(), Screen:getHeight())
    end
    down[slot] = c
    table.insert(group, c)
end

local function checkPen()
    if #group > 0 and not group.spoiled and penActive() then group.spoiled = true end
end

local function onEvent(_input, ev)
    if ev.type == C.EV_MSC then
        -- Perhaps the touches were cancelled; then they never lift
        for _slot, c in pairs(down) do c.unsure = true end
        return
    end
    if ev.type == C.EV_SYN then
        if ev.code ~= C.SYN_REPORT then return end
        for s, c in pairs(down) do
            if c.x then
                if not c.x0 then
                    c.x0, c.y0 = c.x, c.y
                elseif c.px then
                    c.len = c.len + math.sqrt((c.x - c.px) ^ 2 + (c.y - c.py) ^ 2)
                end
                c.px, c.py = c.x, c.y
            end
            c.fresh = nil
            if c.pen then last_pen_ms = nowMs() end
            if c.lifted then down[s] = nil end
        end
        checkPen()
        return
    end
    if ev.type ~= C.EV_ABS then return end

    if ev.code == C.ABS_MT_SLOT then
        slot = ev.value
        -- KOReader must not even see the slot of a contact that is blocked
        local c = down[slot]
        if (not c or c.unsure) and landed[slot] and landed[slot][1] then land(ev) end
    elseif ev.code == C.ABS_MT_TRACKING_ID then
        if ev.value >= 0 then
            if not down[slot] or not down[slot].fresh then land(ev) end
        elseif down[slot] then
            down[slot].lifted = true
            down[slot].t = eventMs(ev)
        end
    end
    local c = down[slot]
    if not c then return end
    if ev.code ~= C.ABS_MT_SLOT then c.unsure = nil end
    if ev.code == C.ABS_MT_POSITION_X then
        c.x, c.t = ev.value, eventMs(ev)
        c.y = c.y or c.y0 or 0
    elseif ev.code == C.ABS_MT_POSITION_Y then
        c.y = ev.value
        c.x = c.x or c.x0 or 0
    end
    if c.blocked then
        -- An event that KOReader ignores
        ev.type, ev.code, ev.value = C.EV_SYN, C.SYN_DROPPED, 0
    end
end

local function onGesture(_input, ges)
    if group.passes or #group == 0 or not ges.ges then return end
    checkPen()
    local last = host.last_stroke_ms and host.last_stroke_ms()
    local mode = Contacts.resolveMode(host.get_mode(), last and nowMs() - last)
    if not Contacts.allows(ges.ges, group, mode, Screen:getWidth()) then
        ges.ges = "none"
    end
end

--[[
Starts filtering. KOReader's input hooks cannot be taken out again, so they are
installed once and later calls only replace the functions:
  is_active()  a pen session is on and the page is the topmost window
  backend      for isPenActive(), may be nil
  get_mode()   "auto", "swipes", "all" or "pen": what fingers may do
  last_stroke_ms()  when the last pen stroke was finished (time.monotonic in
               ms), nil before the first; for "auto", may be missing
  exclude()    rects that always belong to KOReader
]]
function Contacts.install(opts)
    host = opts
    asked_ms = nil
    Contacts.PALM_SIZE = opts.backend and opts.backend.palm_size or math.huge
    Contacts.WRITING_MS = opts.backend and opts.backend.writing_ms or DEFAULT_WRITING_MS
    if hooked then return end
    hooked = true
    ffi = require("ffi")
    C = ffi.C
    require("ffi/linux_input_h")
    time = require("ui/time")
    local Device = require("device")
    Screen = Device.screen
    watchTouches()
    Device.input:registerEventAdjustHook(onEvent)
    Device.input:registerGestureAdjustHook(onGesture)
end

return Contacts
