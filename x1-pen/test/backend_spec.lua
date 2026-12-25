--[[
Drives backends/x1.lua with a fake JNI and a fake framebuffer: finds wrong
calls and wrong rects without a device. It cannot tell what the panel shows.

Run in KOReader's folder:  ./luajit <path>/backend_spec.lua <plugin folder>
]]
local plugin = arg[1]
require("setupkoenv")
package.path = plugin .. "/?.lua;" .. package.path
local ffi = require("ffi")
local Blitbuffer = require("ffi/blitbuffer")
local time = require("ui/time")
pcall(ffi.cdef, "typedef void* jobject;")

local clock = 100000
time.monotonic = function() return time.ms(clock) end

-- Fakes -----------------------------------------------------------------------

local scheduled = {}
local UIManager = {
    scheduleIn = function(_s, delay, fn) table.insert(scheduled, { at = clock + delay * 1000, fn = fn }) end,
    unschedule = function(_s, fn)
        for i = #scheduled, 1, -1 do if scheduled[i].fn == fn then table.remove(scheduled, i) end end
    end,
}
local function pass(ms)
    clock = clock + ms
    for _n = 1, 200 do
        local due
        for i, s in ipairs(scheduled) do if s.at <= clock then due = table.remove(scheduled, i) break end end
        if not due then return end
        due.fn()
    end
    error("endless timer")
end

local posts = 0
local Screen = setmetatable({ bb = Blitbuffer.new(1680, 2240, Blitbuffer.TYPE_BBRGB32) }, { __index = {
    _updateWindow = function() posts = posts + 1 end,
    refreshUIImp = function(fb) fb:_updateWindow() end,
    getWidth = function() return 1680 end, getHeight = function() return 2240 end,
} })

local log = {}                       -- calls that reached Java
local answers = { start = true, poll = "" }
local state = ffi.new("int32_t[16]")
local exception = false
local shorty = {}
local function record(kind)
    return function(_env, _class, id, ...)
        local a = { ... }
        for i = 1, #a do if type(a[i]) == "cdata" then a[i] = tonumber(a[i]) end end
        table.insert(log, id .. "(" .. table.concat((function()
            local t = {}
            for i = 1, select("#", unpack(a)) do t[i] = tostring(a[i]) end
            return t
        end)(), ",") .. ")")
        -- the number of arguments must fit the signature
        local want = 0
        for part in shorty[id]:match("%((.-)%)"):gsub("L[^;]+;", "L"):gmatch("%a") do want = want + (part and 1 or 0) end
        assert(select("#", ...) == want, id .. ": " .. select("#", ...) .. " arguments, signature has " .. want)
        if kind == "Boolean" then return answers[id] == false and 0 or 1 end
        if id == "init" then return "" end
        if id == "state" then return "STATE" end
        return answers[id]
    end
end
local jni_table = {
    ExceptionCheck = function() local e = exception; exception = false; return e and 1 or 0 end,
    ExceptionDescribe = function() end, ExceptionClear = function() end,
    NewStringUTF = function(_e, s) return s end,
    NewDirectByteBuffer = function(_e, _p, size) return "BB" .. tonumber(size) end,
    FindClass = function() return "LOADER" end,
    GetMethodID = function() return "ctor" end,
    NewObject = function() return "loader" end,
    GetStaticMethodID = function(_e, _c, name, sig) shorty[name] = sig; return name end,
    NewGlobalRef = function(_e, o) return o end,
    GetDirectBufferAddress = function() return state end,
    CallStaticObjectMethod = record("Object"),
    CallStaticBooleanMethod = record("Boolean"),
    CallStaticVoidMethod = record("Void"),
}
local dir = os.tmpname()
os.remove(dir)
os.execute("mkdir " .. dir)
package.loaded["android"] = {
    dir = dir,
    app = { activity = { vm = "vm", clazz = "activity" } },
    jni = {
        context = function(self, _vm, fn) self.env = { [0] = jni_table }; return fn(self) end,
        callObjectMethod = function() return "CLASS" end,
        to_string = function(_s, x) return x end,
    },
}
package.loaded["ui/uimanager"] = UIManager
package.loaded["device"] = { screen = Screen }
package.loaded["gettext"] = function(s) return s end
local real_open = io.open
io.open = function(path, ...) -- luacheck: ignore
    return real_open(path:match("handwritten") and "/dev/null" or path, ...)
end

local X1 = dofile(plugin .. "/backends/x1.lua").detect()
assert(X1, "not detected")

local PENDING, DOWN, NEED_PAGE, LINK, LIVE, BUSY = 0, 1, 4, 5, 6, 7
local near = ffi.cast("int64_t*", state) + 1
local ink_ms = near + 3
local function taken()
    local s = table.concat(log, " ")
    log = {}
    return s
end
local checks, failures = 0, 0
local function eq(name, got, want)
    checks = checks + 1
    if got ~= want then failures = failures + 1; print(("FAIL %s:\n  expected %s\n  got      %s"):format(name, tostring(want), tostring(got))) end
end

-- Tests -------------------------------------------------------------------------

X1:appStarted()
X1:appStarted()
eq("the bridge is loaded once at app start", taken(), "init(activity) state()")
local pen = { tool = "pen", width = 5, color = 0, weight = 1 }
answers.start = false
eq("no daemon", X1:start{ pen = pen, exclude = {} }, false)
eq("message", type(X1.error), "string")
eq("framebuffer untouched", rawget(Screen, "refreshUIImp"), nil)
eq("idle", X1:isPenActive(), false)
taken()

answers.start = true
state[LINK] = 1
eq("start", X1:start{ pen = pen, exclude = { { x = 1.5, y = 2, w = 3.2, h = 4 } } }, true)
eq("start calls", taken(), "setPen(0,0,500,100,0) setExclude(1,2,4,4) start()")
state[LIVE], state[NEED_PAGE] = 1, 1
pass(60)
state[NEED_PAGE] = 0
eq("whole page goes to the canvas", taken(), "page(BB15052800,6720,1680,2240,0,0,0,1680,2240,0)")
pass(60)
eq("then nothing", taken(), "")

X1:setPen{ tool = "eraser", width = 40 }
X1:setPen{ tool = "lasso", width = 2 }
X1:setPen{ tool = "highlighter", width = 30, color = 0xBB }
X1:setPen{ tool = "pen", style = "p", width = 4, weight = 1.2 }
eq("pens", taken(), "setPen(1,0,4000,100,0) setPen(2,0,200,100,0) setPen(0,104,3000,100,187) setPen(0,112,400,120,85)")

Screen:refreshUIImp()
eq("KOReader's frame", taken(), "beforePost(0)")
X1:screenUpdated(-5, 2200, 100, 100)
eq("clipped rect", taken(), "page(BB15052800,6720,1680,2240,0,0,2200,95,40,0)")

eq("no strokes", X1:poll(), nil)
eq("no JNI for that", taken(), "")
state[PENDING] = 1
answers.poll = "{{w=5,p={10,20,0.5,30,40,0.6}},{l=1,p={100,100,1,200,150,1}}}"
local strokes = X1:poll()
eq("strokes", #strokes, 2)
eq("coordinates", strokes[1].p[4], 30)
eq("lasso is wiped", taken(), "poll() page(BB15052800,6720,1680,2240,0,96,96,108,58,2)")
exception = true
eq("exception in poll", X1:poll(), nil)
answers.poll = "{{"
eq("broken strokes", X1:poll(), nil)
state[PENDING] = 0
taken()

posts = 0
eq("showInk", X1:showInk(10, 10, 50, 50), true)
eq("showInk copies", taken(), "page(BB15052800,6720,1680,2240,0,10,10,50,50,1)")
state[BUSY] = 1
pass(400)
eq("no post while busy", posts, 0)
state[BUSY] = 0
pass(400)
eq("quiet post", posts .. taken(), "1beforePost(1)")

posts = 0
X1:showInk(10, 10, 50, 50)
taken()
Screen:refreshUIImp()
eq("the ink reaches the window before a small frame", posts .. taken(), "2beforePost(1) beforePost(0)")
pass(400)
eq("no second quiet post", posts .. taken(), "2")

ink_ms[0] = clock - 100
Screen:refreshUIImp(5, 6, 7, 8)
eq("a refresh while writing waits", taken(), "beforePost(1) page(BB15052800,6720,1680,2240,0,5,6,7,8,3)")
ink_ms[0] = 0
Screen:refreshUIImp(5, 6, 7, 8)
eq("a refresh after a tap on the toolbar does not", taken(), "beforePost(0)")

posts = 0
state[PENDING] = 1
answers.poll = "{{w=5,p={10,20,0.5,30,40,0.6}}}"
X1:poll()
pass(400)
eq("collected ink reaches the window without showInk", posts .. taken(), "1poll() beforePost(1)")

answers.poll = "{{e=1,p={10,20,0.5,30,40,0.6}}}"
X1:poll()
state[PENDING] = 0
taken()
Screen:refreshUIImp(5, 6, 7, 8)
eq("erasing shows at once", taken(), "beforePost(1) page(BB15052800,6720,1680,2240,0,5,6,7,8,2)")
clock = clock + 400
Screen:refreshUIImp(5, 6, 7, 8)
eq("a refresh after erasing is normal", taken(), "beforePost(0)")

posts = 0
state[BUSY], state[DOWN] = 1, 1
for _i = 1, 7 do X1:showInk(10, 10, 50, 50); pass(200) end
eq("the window follows during long writing", posts, 1)
state[BUSY], state[DOWN] = 0, 0
pass(400)
taken()

near[0] = clock
eq("near", X1:penState(), "near")
state[DOWN] = 1
eq("down", X1:penState(), "down")
state[DOWN] = 0
clock = clock + 300
eq("away", X1:penState(), "away")
eq("still guarded", X1:isPenActive(), true)
clock = clock + 200
eq("over", X1:isPenActive(), false)

X1:suspend()
X1:resume()
eq("suspend, resume", taken(), "setSuspended(1) setSuspended(0)")
X1:showInk(10, 10, 50, 50)
X1:stop()
X1:stop()
posts = 0
pass(2000)
eq("stop", taken(), "page(BB15052800,6720,1680,2240,0,10,10,50,50,1) stop()")
eq("no post after stop", posts, 0)
Screen:refreshUIImp()
eq("hooks are gone", taken() .. tostring(rawget(Screen, "refreshUIImp")), "nil")

os.execute("rm -r " .. dir)
print(("x1 backend: %d checks, %d failed"):format(checks, failures))
os.exit(failures == 0 and 0 or 1)
