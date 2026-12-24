--[[
Fake pen for the tests, active only with BOOX_PEN_BENCH=1 in the environment.
Tests push raw strokes and set the pen state; every call of the plugin is
recorded in Bench.calls as { name, args... }.
]]

local Bench = {
    name = "bench",
    caps = {
        live_ink = false,
        hover = true,
        styles = { fountain = true, ballpoint = true, pencil = true, highlighter = true },
    },
    palm_size = 170,
    calls = {},
    queue = {},
    state = "away",
    active = false,
    fail_start = false,      -- start() returns false
    panel_shows_ink = false, -- what showInk() returns
}

local function record(name, ...)
    Bench.calls[#Bench.calls + 1] = { name, ... }
end

function Bench.detect()
    if os.getenv("BOOX_PEN_BENCH") == "1" then return Bench end
    return nil
end

-- For tests: raw strokes for the next poll()
function Bench.push(...)
    for _, stroke in ipairs({ ... }) do Bench.queue[#Bench.queue + 1] = stroke end
end

-- For tests: number of recorded calls of a function
function Bench.count(name)
    local n = 0
    for _, c in ipairs(Bench.calls) do if c[1] == name then n = n + 1 end end
    return n
end

function Bench:start(opts)
    record("start", opts.pen, opts.exclude)
    if self.fail_start then return false end
    self.pen, self.exclude = opts.pen, opts.exclude
    self.active = true
    return true
end

function Bench:stop()
    record("stop")
    self.active = false
end

function Bench:setPen(pen)
    record("setPen", pen)
    self.pen = pen
end

function Bench:setExclude(rects)
    record("setExclude", rects)
    self.exclude = rects
end

function Bench:poll()
    if #self.queue == 0 then return nil end
    local out = self.queue
    self.queue = {}
    return out
end

function Bench:penState() return self.state end
function Bench:isPenActive() return self.state ~= "away" end

function Bench:screenUpdated(x, y, w, h, full)
    record("screenUpdated", x, y, w, h, full)
end

function Bench:showInk(x, y, w, h)
    record("showInk", x, y, w, h)
    return self.panel_shows_ink
end

function Bench:suspend() record("suspend") end
function Bench:resume() record("resume") end

return Bench
