--[[
Tests for contacts.lua. Touch events go through KOReader's own Android input
code and gesture detector; only the Android library below them is fake.

Run in KOReader's folder:  ./luajit <path>/contacts_spec.lua <plugin folder>
]]
local plugin = arg[1]
require("setupkoenv")
package.path = plugin .. "/?.lua;" .. package.path

local ffi = require("ffi")
require("ffi/posix_h")
require("ffi/linux_input_h")
ffi.cdef[[
typedef struct AInputEvent AInputEvent;
struct android_poll_source { int id; };
enum { LOOPER_ID_MAIN = 1, LOOPER_ID_INPUT = 2, LOOPER_ID_USER = 3 };
enum { ALOOPER_POLL_TIMEOUT = -3, ALOOPER_POLL_ERROR = -4 };
enum { AINPUT_EVENT_TYPE_KEY = 1, AINPUT_EVENT_TYPE_MOTION = 2 };
enum { AMOTION_EVENT_ACTION_DOWN = 0, AMOTION_EVENT_ACTION_UP = 1, AMOTION_EVENT_ACTION_MOVE = 2,
       AMOTION_EVENT_ACTION_CANCEL = 3, AMOTION_EVENT_ACTION_POINTER_DOWN = 5,
       AMOTION_EVENT_ACTION_POINTER_UP = 6, AMOTION_EVENT_ACTION_MASK = 0xff,
       AMOTION_EVENT_ACTION_POINTER_INDEX_MASK = 0xff00 };
static const int AMOTION_EVENT_ACTION_POINTER_INDEX_SHIFT = 8;
enum { APP_CMD_LOST_FOCUS = 7 };
]]

-- KOReader's modules, loaded while this is still a desktop
local defaults = dofile("defaults.lua")
_G.G_defaults = { readSetting = function(_s, k) return defaults[k] end, isTrue = function(_s, k) return defaults[k] == true end }
_G.G_reader_settings = { readSetting = function(_s, _k, d) return d end, isTrue = function() return false end,
    nilOrTrue = function() return true end, isFalse = function() return false end, has = function() return false end }
package.loaded["datastorage"] = {}
local GestureDetector = require("device/gesturedetector")
local Input = require("device/input")

-- Fake Android ----------------------------------------------------------------

local FINGER, STYLUS, ERASER = 1, 2, 4
local W, H = 1680, 2240
local clock = 1000 -- ms
local current      -- the motion event being read
local queue = {}

local lib = {
    AMotionEvent_getAction = function() return current.action end,
    AMotionEvent_getEventTime = function() return current.t * 1000000 end,
    AMotionEvent_getPointerCount = function() return #current end,
    AMotionEvent_getPointerId = function(_e, i) return current[tonumber(i) + 1].id end,
    AMotionEvent_getX = function(_e, i) return current[tonumber(i) + 1].x end,
    AMotionEvent_getY = function(_e, i) return current[tonumber(i) + 1].y end,
    AMotionEvent_getToolType = function(_e, i) return current[tonumber(i) + 1].tool end,
    AMotionEvent_getTouchMajor = function(_e, i) return current[tonumber(i) + 1].size end,
    AInputEvent_getType = function() return 2 end,
    AInputQueue_preDispatchEvent = function() return 0 end,
    AInputQueue_finishEvent = function() end,
    AInputQueue_getEvent = function()
        current = table.remove(queue, 1)
        return current and 0 or -1
    end,
    ALooper_pollOnce = function() return #queue > 0 and 2 or -3 end,
}
local android = { lib = lib, app = { destroyRequested = 0 }, isTouchscreenIgnored = function() return false end }
package.loaded["android"] = android

local time = require("ui/time")
time.monotonic = function() return time.ms(clock) end

-- KOReader's input, on a small fake device
local screen = {
    DEVICE_ROTATED_UPRIGHT = 0, DEVICE_ROTATED_CLOCKWISE = 1,
    DEVICE_ROTATED_UPSIDE_DOWN = 2, DEVICE_ROTATED_COUNTER_CLOCKWISE = 3,
    getWidth = function() return W end, getHeight = function() return H end,
    getTouchRotation = function() return 0 end, getDPI = function() return 272 end,
    scaleByDPI = function(_s, x) return x * 272 / 160 end,
}
local android_input = require("ffi/input_android")
local input = setmetatable({
    MTSlots = {}, active_slots = {}, main_finger_slot = 0, cur_slot = 0, ev_slots = { [0] = { slot = 0 } },
    timer_callbacks = {}, input = android_input,
}, { __index = Input })
input.gesture_detector = GestureDetector:new{ screen = screen, input = input }
input.setTimeout = function() end   -- holds are driven by hand below
input.clearTimeout = function() end
input.clearTimeouts = function() end
package.loaded["device"] = { screen = screen, input = input }

local Contacts = require("contacts")

local pen_active, active, mode, exclude, last_stroke
local function install()
    Contacts.install{
        backend = { palm_size = 170, isPenActive = function() return pen_active end },
        is_active = function() return active end,
        get_mode = function() return mode end,
        exclude = function() return exclude end,
        last_stroke_ms = function() return last_stroke end,
    }
end
install()
install() -- a second document must not add the hooks again

-- Handles everything in the queue the way Input:waitEvent does
local function pump()
    local out = {}
    local ok, events = android_input.waitForEvent(0, 0)
    if not ok then return out end
    for _i, ev in ipairs(events) do
        input:eventAdjustHook(ev)
        if ev.type == ffi.C.EV_MSC then
            input:resetState()
        else
            for _j, e in ipairs(input:handleTouchEv(ev) or {}) do
                table.insert(out, e.args[1].ges)
            end
        end
    end
    return out
end

local touching = {} -- pointers of the current Android gesture
local got           -- gestures KOReader received

local function send(action, no_pump)
    local ev = { action = action, t = clock }
    for i, p in ipairs(touching) do
        ev[i] = { id = p.id, x = p.x, y = p.y, tool = p.tool, size = p.size }
    end
    table.insert(queue, ev)
    if no_pump then return end
    for _i, g in ipairs(pump()) do table.insert(got, g) end
end

local function down(p, no_pump)
    p.tool, p.size = p.tool or FINGER, p.size or 100
    local id = 0
    for _i, q in ipairs(touching) do if q.id == id then id = id + 1 end end
    p.id = id
    table.insert(touching, p)
    send(#touching == 1 and 0 or 5 + 256 * (#touching - 1), no_pump)
    return p
end

local function move(p, x, y, ms, no_pump)
    clock = clock + (ms or 10)
    p.x, p.y = x, y
    send(2, no_pump)
end

local function up(p, no_pump)
    for i, q in ipairs(touching) do
        if q == p then
            send(#touching == 1 and 1 or 6 + 256 * (i - 1), no_pump)
            table.remove(touching, i)
            return
        end
    end
end

local function drag(p, dx, dy, ms, no_pump)
    local x, y = p.x, p.y
    for i = 1, 10 do move(p, x + dx * i / 10, y + dy * i / 10, ms / 10, no_pump) end
end

local checks, failures = 0, 0
local function test(name, expected, fn)
    clock = clock + 5000
    pen_active, active, mode, exclude, last_stroke = false, true, "swipes", {}, nil
    got, touching, queue = {}, {}, {}
    fn()
    -- touch and pan only accompany the gesture that counts
    local seen = {}
    for _i, g in ipairs(got) do
        if g ~= "none" and g ~= "touch" and not g:match("pan$") then table.insert(seen, g) end
    end
    local text = table.concat(seen, " ")
    checks = checks + 1
    if text ~= expected then
        failures = failures + 1
        print(("FAIL %s: expected '%s', got '%s' (all: %s)"):format(name, expected, text, table.concat(got, " ")))
    end
end

local function swipe(p, no_pump) down(p, no_pump); drag(p, -900, 40, 190, no_pump); up(p, no_pump) end
local function tap(p) down(p); clock = clock + 60; up(p) end

-- Fingers ---------------------------------------------------------------------

test("page swipe", "swipe", function() swipe{ x = 1300, y = 1100 } end)
test("swipe read in one batch", "swipe", function()
    swipe({ x = 1300, y = 1100 }, true)
    got = pump()
end)
test("two swipes in one batch", "swipe swipe", function()
    swipe({ x = 1300, y = 1100 }, true)
    clock = clock + 100
    swipe({ x = 1300, y = 1300 }, true)
    got = pump()
end)
test("tap in swipes mode", "", function() tap{ x = 800, y = 1100 } end)
test("nothing at all leaks from a swallowed tap", "", function()
    tap{ x = 800, y = 1100 }
    for _i, g in ipairs(got) do assert(g == "none", g) end
end)
test("tap in all mode", "tap", function() mode = "all"; tap{ x = 800, y = 1100 } end)
-- "auto": taps pause while writing
test("auto: tap before any stroke", "tap", function() mode = "auto"; tap{ x = 800, y = 1100 } end)
test("auto: swipe before any stroke", "swipe", function() mode = "auto"; swipe{ x = 1300, y = 1100 } end)
for _i, case in ipairs({ { 5000, "" }, { 19000, "" }, { 20500, "tap" } }) do
    local name = "auto: %s " .. case[1] / 1000 .. " s after a stroke"
    test(name:format("tap"), case[2], function()
        mode, last_stroke = "auto", clock
        clock = clock + case[1]
        tap{ x = 800, y = 1100 }
    end)
    test(name:format("swipe"), "swipe", function()
        mode, last_stroke = "auto", clock
        clock = clock + case[1]
        swipe{ x = 1300, y = 1100 }
    end)
    test(name:format("palm"), "", function()
        mode, last_stroke = "auto", clock
        clock = clock + case[1]
        tap{ x = 800, y = 1100, size = 240 }
        clock = clock + 100
        swipe{ x = 1300, y = 1100, size = 240 }
    end)
end
test("auto: palm before any stroke", "", function() mode = "auto"; tap{ x = 800, y = 1100, size = 240 } end)
test("auto: a pen that only hovered does not pause taps", "tap", function()
    mode, pen_active = "auto", true
    clock = clock + 1000
    pen_active = false
    tap{ x = 800, y = 1100 }
end)
test("auto: finger while the pen is near", "", function()
    mode, pen_active = "auto", true
    tap{ x = 800, y = 1100 }
end)
test("other modes do not depend on strokes", "tap", function()
    mode, last_stroke = "all", clock
    clock = clock + 5000
    tap{ x = 800, y = 1100 }
end)
test("swipe in pen mode", "", function() mode = "pen"; swipe{ x = 1300, y = 1100 } end)
test("short swipe", "", function()
    local p = down{ x = 800, y = 1100 }
    drag(p, 190, 0, 150)
    up(p)
end)
test("bent swipe", "", function()
    local p = down{ x = 1300, y = 1100 }
    drag(p, -500, 0, 100)
    drag(p, 0, 500, 100)
    up(p)
end)
test("two finger swipe in swipes mode", "", function()
    local a, b = down{ x = 1300, y = 900 }, down{ x = 1300, y = 1300 }
    for i = 1, 10 do move(a, 1300 - 80 * i, 900); move(b, 1300 - 80 * i, 1300) end
    up(a); up(b)
end)
test("two finger swipe in all mode", "two_finger_swipe", function()
    mode = "all"
    local a, b = down{ x = 1300, y = 900 }, down{ x = 1300, y = 1300 }
    for i = 1, 10 do move(a, 1300 - 80 * i, 900); move(b, 1300 - 80 * i, 1300) end
    up(a); up(b)
end)
test("tap on the toolbar", "tap", function()
    exclude = { { x = 0, y = 1000, w = 100, h = 400 } }
    tap{ x = 50, y = 1100 }
end)
test("tap beside the toolbar", "", function()
    exclude = { { x = 0, y = 1000, w = 100, h = 400 } }
    tap{ x = 150, y = 1100 }
end)

-- Palm ------------------------------------------------------------------------

test("palm swipe", "", function() mode = "all"; swipe{ x = 1300, y = 1100, size = 240 } end)
test("palm that lands like a finger", "", function()
    mode = "all"
    local p = down{ x = 1300, y = 1100 }
    drag(p, -300, 0, 60)
    p.size = 240
    drag(p, -300, 0, 60)
    p.size = 100
    drag(p, -300, 0, 60)
    up(p)
end)
test("swipe beside a resting palm", "", function()
    local palm = down{ x = 1500, y = 1900, size = 240 }
    swipe{ x = 1300, y = 1100 }
    up(palm)
end)
test("swipe after the palm left", "swipe", function()
    tap{ x = 1500, y = 1900, size = 240 }
    clock = clock + 100
    swipe{ x = 1300, y = 1100 }
end)

-- Pen -------------------------------------------------------------------------

test("pen on the page", "", function() mode = "all"; swipe{ x = 1300, y = 1100, tool = STYLUS, size = 0 } end)
test("rubber on the page", "", function() mode = "all"; tap{ x = 1300, y = 1100, tool = ERASER, size = 0 } end)
test("pen in the top zone", "tap", function() pen_active = true; tap{ x = 800, y = 60, tool = STYLUS } end)
test("pen in the bottom zone", "tap", function() pen_active = true; tap{ x = 800, y = H - 60, tool = STYLUS } end)
test("pen on the toolbar", "tap", function()
    pen_active = true
    exclude = { { x = 0, y = 1000, w = 100, h = 400 } }
    tap{ x = 50, y = 1100, tool = STYLUS }
end)
test("pen leaves nothing in the gesture detector", "", function()
    local p = down{ x = 800, y = 1100, tool = STYLUS }
    move(p, 900, 1100)
    assert(next(input.gesture_detector.active_contacts) == nil)
    up(p)
    assert(next(input.gesture_detector.active_contacts) == nil)
end)
test("finger while the pen is near", "", function() pen_active = true; swipe{ x = 1300, y = 1100 } end)
test("pen arrives before the finger lifts", "", function()
    local p = down{ x = 1300, y = 1100 }
    drag(p, -400, 0, 80)
    pen_active = true
    drag(p, -200, 0, 40)
    pen_active = false
    drag(p, -300, 0, 60)
    up(p)
end)
test("finger right after a pen contact, backend silent", "", function()
    tap{ x = 800, y = 1100, tool = STYLUS }
    clock = clock + 200
    swipe{ x = 1300, y = 1100 }
end)
test("finger 0.5 s after a pen contact", "swipe", function()
    tap{ x = 800, y = 1100, tool = STYLUS }
    clock = clock + 500
    swipe{ x = 1300, y = 1100 }
end)

-- Menus, cancelled touches ------------------------------------------------------

test("everything passes under a dialog", "tap swipe", function()
    active, pen_active = false, true
    tap{ x = 800, y = 1100, tool = STYLUS }
    clock = clock + 1000
    swipe{ x = 1300, y = 1100 }
end)
test("a tap that closes the dialog", "tap", function()
    active = false
    local p = down{ x = 800, y = 1100 }
    active = true
    clock = clock + 60
    up(p)
end)
test("a pen stroke stays blocked when a dialog opens", "", function()
    local p = down{ x = 800, y = 1100, tool = STYLUS }
    active = false
    drag(p, 300, 0, 60)
    up(p)
    assert(next(input.gesture_detector.active_contacts) == nil)
end)
test("swipe after a cancelled palm", "swipe", function()
    down{ x = 1500, y = 1900, size = 240 }
    down{ x = 1400, y = 1700 }
    send(3)
    touching = {}
    clock = clock + 500
    swipe{ x = 1300, y = 1100 }
end)
test("blocked pen after the window changed", "", function()
    local p = down{ x = 800, y = 1100, tool = STYLUS }
    input:eventAdjustHook{ type = ffi.C.EV_MSC, code = 7, value = 1 }
    input:resetState()
    drag(p, 300, 0, 60)
    up(p)
    assert(next(input.gesture_detector.active_contacts) == nil)
end)

-- Without the Android functions -------------------------------------------------

package.loaded["contacts"] = nil
package.loaded["android"] = nil
package.preload["android"] = nil
input.eventAdjustHook, input.gestureAdjustHook = nil, nil
android.lib = lib
Contacts = require("contacts")
install()
test("swipe without tool types", "swipe", function() swipe{ x = 1300, y = 1100 } end)
test("tap without tool types", "", function() tap{ x = 1300, y = 1100 } end)

print(("contacts: %d checks, %d failed"):format(checks, failures))
os.exit(failures == 0 and 0 or 1)
