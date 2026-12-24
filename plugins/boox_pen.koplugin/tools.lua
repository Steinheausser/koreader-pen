--[[
Current pen tool and its settings, and the geometry of the erasers.

Settings: boox_pen_width (fountain pen) and boox_pen_ink_weight are the keys
of earlier versions; boox_pen_tools holds everything newer:
    { tool =, kind =, f = {c}, b = {w, c}, p = {w, c}, h = {w, c},
      e = {w, part, hl_only} }
]]

local Renderer = require("renderer")

local Tools = {}
Tools.__index = Tools

Tools.NAMES = { "pen", "highlighter", "eraser", "lasso" }

-- Pen width presets, in hardware (EPD) units, also the px of settled ink;
-- 5 is the long-standing known-good width.
Tools.PEN_WIDTHS = { 3, 5, 7, 10 }
Tools.HIGHLIGHTER_WIDTHS = { 24, 40, 60 }
Tools.ERASER_WIDTHS = { 12, 24, 48, 90 }
Tools.WEIGHTS = { 0.8, 1.0, 1.2, 1.5 }

-- "f" fountain (no `t` in the stroke), "b" ballpoint, "p" pencil
local PEN_KINDS = { f = true, b = true, p = true }

local DEFAULTS = {
    f = { c = 0 },
    b = { w = 4, c = 0 },
    p = { w = 5, c = Renderer.PENCIL_GRAY },
    h = { w = 40, c = Renderer.HIGHLIGHTER_GRAY },
    e = { w = 24, part = false, hl_only = false },
}

function Tools.new(settings)
    local o = setmetatable({ settings = settings }, Tools)
    local saved = settings:readSetting("boox_pen_tools") or {}
    o.data = { tool = saved.tool, kind = saved.kind }
    for k, def in pairs(DEFAULTS) do
        local t = {}
        for name, v in pairs(def) do t[name] = v end
        if type(saved[k]) == "table" then
            for name, v in pairs(saved[k]) do t[name] = v end
        end
        o.data[k] = t
    end
    if not PEN_KINDS[o.data.kind] then o.data.kind = "f" end
    -- A document opens with something that writes
    if o.data.tool ~= "highlighter" then o.data.tool = "pen" end
    o.data.f.w = settings:readSetting("boox_pen_width") or 5
    o.weight = settings:readSetting("boox_pen_ink_weight") or 1.0
    return o
end

function Tools:save()
    local out = {}
    for k, v in pairs(self.data) do
        if type(v) == "table" then
            local t = {}
            for name, value in pairs(v) do t[name] = value end
            out[k] = t
        else
            out[k] = v
        end
    end
    out.f.w = nil
    self.settings:saveSetting("boox_pen_tools", out)
    self.settings:saveSetting("boox_pen_width", self.data.f.w)
    self.settings:saveSetting("boox_pen_ink_weight", self.weight)
end

-- Settings table of a tool (default the current one)
local function slot(self, tool)
    tool = tool or self.data.tool
    if tool == "highlighter" then return self.data.h end
    if tool == "eraser" then return self.data.e end
    if tool == "pen" then return self.data[self.data.kind] end
    return {}
end

-- name: one of Tools.NAMES, nil = the current tool. opts (all optional):
-- kind = "f"|"b"|"p", width, color, part (eraser cuts instead of taking whole
-- strokes), hl_only (eraser leaves pen ink alone).
function Tools:set(name, opts)
    local known
    for _, n in ipairs(Tools.NAMES) do known = known or n == name end
    if name and not known then return false end
    if name then self.data.tool = name end
    opts = opts or {}
    if PEN_KINDS[opts.kind] then self.data.kind = opts.kind end
    local t = slot(self)
    if tonumber(opts.width) and t.w then t.w = math.max(1, math.min(200, opts.width)) end
    if tonumber(opts.color) and t.c then t.c = math.max(0, math.min(255, math.floor(opts.color))) end
    if self.data.tool == "eraser" then
        if opts.part ~= nil then t.part = opts.part and true or false end
        if opts.hl_only ~= nil then t.hl_only = opts.hl_only and true or false end
    end
    self:save()
    return true
end

function Tools:setWeight(weight)
    self.weight = weight
    self:save()
end

-- The tool after the current one
function Tools:next()
    for i, name in ipairs(Tools.NAMES) do
        if name == self.data.tool then return Tools.NAMES[i % #Tools.NAMES + 1] end
    end
    return "pen"
end

-- Stroke attributes for new ink: width, gray, `t`
function Tools:ink()
    if self.data.tool == "highlighter" then
        return self.data.h.w, self.data.h.c, "h"
    end
    local kind = self.data.kind
    return self.data[kind].w, self.data[kind].c, kind ~= "f" and kind or nil
end

-- The `pen` table of the backend interface
function Tools:pen()
    local tool = self.data.tool
    if tool == "eraser" then
        return { tool = tool, width = self.data.e.w, color = 255, weight = 1 }
    elseif tool == "lasso" then
        return { tool = tool, width = 2, color = 0x80, weight = 1 }
    end
    local w, c, t = self:ink()
    return { tool = tool, style = t, width = w, color = c, weight = tool == "pen" and self.weight or 1 }
end

-- Width and gray set for a kind ("f", "b", "p", "h")
function Tools:defaults(kind)
    local t = self.data[kind]
    return t.w, t.c
end

function Tools:eraser()
    return self.data.e
end

-- Copy of the state for a user interface
function Tools:state()
    local t = slot(self)
    return {
        tool = self.data.tool, kind = self.data.kind, width = t.w, color = t.c,
        part = self.data.e.part, hl_only = self.data.e.hl_only,
        eraser_width = self.data.e.w, weight = self.weight,
    }
end

-- Part [t0, t1] of the segment a-b (t in 0..1) that lies within r of the
-- segment c-d, or nil. The area around c-d is convex, so it is one interval:
-- the span of what falls into the two end discs and the band between.
function Tools.coveredPart(ax, ay, bx, by, cx, cy, dx, dy, r)
    local vx, vy = bx - ax, by - ay
    local vv = vx * vx + vy * vy
    local t0, t1
    local function join(lo, hi)
        if lo < 0 then lo = 0 end
        if hi > 1 then hi = 1 end
        if lo > hi then return end
        if not t0 or lo < t0 then t0 = lo end
        if not t1 or hi > t1 then t1 = hi end
    end
    local function disc(x, y)
        local wx, wy = ax - x, ay - y
        local c = wx * wx + wy * wy - r * r
        if vv < 1e-9 then
            if c <= 0 then join(0, 1) end
            return
        end
        local b = wx * vx + wy * vy
        local q = b * b - vv * c
        if q >= 0 then
            q = math.sqrt(q)
            join((-b - q) / vv, (-b + q) / vv)
        end
    end
    disc(cx, cy)
    local ux, uy = dx - cx, dy - cy
    local len = math.sqrt(ux * ux + uy * uy)
    if len > 1e-6 then
        disc(dx, dy)
        ux, uy = ux / len, uy / len
        local lo, hi = 0, 1
        -- lower <= base + t * slope <= upper
        local function limit(base, slope, lower, upper)
            if math.abs(slope) < 1e-9 then
                if base < lower or base > upper then lo, hi = 1, 0 end
                return
            end
            local a, b = (lower - base) / slope, (upper - base) / slope
            if a > b then a, b = b, a end
            lo, hi = math.max(lo, a), math.min(hi, b)
        end
        local wx, wy = ax - cx, ay - cy
        limit(wx * ux + wy * uy, vx * ux + vy * uy, 0, len)
        limit(wy * ux - wx * uy, vy * ux - vx * uy, -r, r)
        if lo <= hi then join(lo, hi) end
    end
    return t0, t1
end

-- Calls fn(i, t0, t1) for every covered part of segment i (points i, i+1) of
-- `stroke`, drawn with tx, under the eraser path ex (flat screen px), whose
-- box is ebox. fn returning true ends it.
local function eachCovered(stroke, tx, ex, ebox, reach, fn)
    local pts = stroke.p
    local sx, sy, ox, oy = tx.sx, tx.sy, tx.ox, tx.oy
    local ne = #ex
    local ax, ay = ox + pts[1] * sx, oy + pts[2] * sy
    for j = 1, math.max(1, #pts - 5), 3 do
        local bx, by = ax, ay
        if pts[j + 3] then bx, by = ox + pts[j + 3] * sx, oy + pts[j + 4] * sy end
        if math.max(ax, bx) >= ebox[1] - reach and math.min(ax, bx) <= ebox[3] + reach
                and math.max(ay, by) >= ebox[2] - reach and math.min(ay, by) <= ebox[4] + reach then
            for k = 1, math.max(1, ne - 5), 3 do
                local cx, cy = ex[k], ex[k + 1]
                local dx, dy = ex[k + 3] or cx, ex[k + 4] or cy
                if math.max(ax, bx) >= math.min(cx, dx) - reach and math.min(ax, bx) <= math.max(cx, dx) + reach
                        and math.max(ay, by) >= math.min(cy, dy) - reach
                        and math.min(ay, by) <= math.max(cy, dy) + reach then
                    local t0, t1 = Tools.coveredPart(ax, ay, bx, by, cx, cy, dx, dy, reach)
                    if t0 and fn((j + 2) / 3, t0, t1) then return end
                end
            end
        end
        ax, ay = bx, by
    end
end

-- True when the stroke passes within `reach` px of the eraser path.
function Tools.strokeHit(stroke, tx, ex, ebox, reach)
    local hit = false
    eachCovered(stroke, tx, ex, ebox, reach, function()
        hit = true
        return true
    end)
    return hit
end

-- What the eraser leaves of a stroke: nil when it does not touch it, else a
-- list (maybe empty) of point lists in the stroke's own coordinates.
function Tools.cutStroke(stroke, tx, ex, ebox, reach)
    local covered = {}
    eachCovered(stroke, tx, ex, ebox, reach, function(i, t0, t1)
        covered[i] = covered[i] or {}
        table.insert(covered[i], { t0, t1 })
    end)
    if next(covered) == nil then return nil end

    local pts = stroke.p
    -- Decimals as in the coordinates written by anchor.lua / page_space.lua
    local prec = stroke.a and 10 or stroke.u and 100 or 10000
    local function r(v, scale) return math.floor(v * scale + 0.5) / scale end
    local pieces, cur = {}, nil
    local function finish()
        if cur and #cur >= 6 then
            local len = 0
            for j = 4, #cur - 2, 3 do
                local dx, dy = (cur[j] - cur[j - 3]) * tx.sx, (cur[j + 1] - cur[j - 2]) * tx.sy
                len = len + math.sqrt(dx * dx + dy * dy)
            end
            -- No specks
            if len >= 1.5 then pieces[#pieces + 1] = cur end
        end
        cur = nil
    end
    local function put(i, t)
        local a, b = (i - 1) * 3, i * 3
        local n = #cur
        for k = 1, 3 do
            local v = pts[a + k]
            if t == 1 then
                v = pts[b + k]
            elseif t > 0 then
                v = r(v + (pts[b + k] - v) * t, k == 3 and 100 or prec)
            end
            cur[n + k] = v
        end
    end
    for i = 1, #pts / 3 - 1 do
        local list = covered[i] or {}
        table.sort(list, function(a, b) return a[1] < b[1] end)
        local t = 0
        for _, c in ipairs(list) do
            if c[1] > t then
                if not cur then
                    cur = {}
                    put(i, t)
                end
                put(i, c[1])
            end
            if c[2] >= t then
                finish()
                t = c[2]
            end
        end
        if t < 1 then
            if not cur then
                cur = {}
                put(i, t)
            end
            put(i, 1)
        end
    end
    finish()
    return pieces
end

return Tools
