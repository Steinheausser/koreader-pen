--[[
Lasso selection: picking strokes, changing them, the clipboard, and the frame
shown around them.

All geometry works on screen px: strokes are taken out of their own
coordinates with the transform they are drawn with, changed, and put back
through space:place() (page_space.lua, anchor.lua), like new ink. So they can
land on another page or text position. Every change is one undo step
(plugin:editInk).
]]

local Blitbuffer = require("ffi/blitbuffer")
local ButtonTable = require("ui/widget/buttontable")
local Device = require("device")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local InputContainer = require("ui/widget/container/inputcontainer")
local Size = require("ui/size")
local UIManager = require("ui/uimanager")
local time = require("ui/time")
local _ = require("gettext")

local Renderer = require("renderer")
local Tools = require("tools")

local Screen = Device.screen

local Selection = {}
Selection.__index = Selection

-- Share of a stroke's length that must lie inside the lasso
local INSIDE_SHARE = 0.6
local MIN_SCALE, MAX_SCALE = 0.1, 10

-- Strokes in screen px, kept while KOReader runs: { strokes =, box = }
local clipboard = nil

-- Even-odd rule; poly = flat {x,y,p, ...}
local function insidePolygon(x, y, poly)
    local inside = false
    local n = #poly
    local xj, yj = poly[n - 2], poly[n - 1]
    for i = 1, n - 2, 3 do
        local xi, yi = poly[i], poly[i + 1]
        if (yi > y) ~= (yj > y) and x < (xj - xi) * (y - yi) / (yj - yi) + xi then
            inside = not inside
        end
        xj, yj = xi, yi
    end
    return inside
end

-- Items ({ stroke=, tx= }) mostly inside the lasso path (screen px).
function Selection.pick(items, poly)
    local out = {}
    if #poly < 9 then return out end
    local lx0, ly0, lx1, ly1 = math.huge, math.huge, -math.huge, -math.huge
    for i = 1, #poly - 2, 3 do
        lx0, lx1 = math.min(lx0, poly[i]), math.max(lx1, poly[i])
        ly0, ly1 = math.min(ly0, poly[i + 1]), math.max(ly1, poly[i + 1])
    end
    for _, it in ipairs(items) do
        local b = Renderer.screenBox(it.stroke, it.tx)
        if b[1] <= lx1 and b[3] >= lx0 and b[2] <= ly1 and b[4] >= ly0 then
            local pts, tx = it.stroke.p, it.tx
            local total, inside = 0, 0
            local px, py = tx.ox + pts[1] * tx.sx, tx.oy + pts[2] * tx.sy
            for j = 4, #pts - 2, 3 do
                local x, y = tx.ox + pts[j] * tx.sx, tx.oy + pts[j + 1] * tx.sy
                local len = math.sqrt((x - px) ^ 2 + (y - py) ^ 2)
                total = total + len
                if len > 0 and insidePolygon((x + px) / 2, (y + py) / 2, poly) then inside = inside + len end
                px, py = x, y
            end
            if total == 0 then
                total, inside = 1, insidePolygon(px, py, poly) and 1 or 0
            end
            if inside / total >= INSIDE_SHARE then out[#out + 1] = it end
        end
    end
    return out
end

-- Copy of an item in screen px
function Selection.toPx(it)
    local s, tx, p = it.stroke, it.tx, {}
    for j = 1, #s.p - 2, 3 do
        p[j] = tx.ox + s.p[j] * tx.sx
        p[j + 1] = tx.oy + s.p[j + 1] * tx.sy
        p[j + 2] = s.p[j + 2]
    end
    return { w = (s.w or 5) * (tx.ws or 1), c = s.c, t = s.t, p = p }
end

-- Box {x0, y0, x1, y1} around the points of px strokes
function Selection.pxBox(strokes)
    local x0, y0, x1, y1 = math.huge, math.huge, -math.huge, -math.huge
    for _, s in ipairs(strokes) do
        for j = 1, #s.p - 2, 3 do
            x0, x1 = math.min(x0, s.p[j]), math.max(x1, s.p[j])
            y0, y1 = math.min(y0, s.p[j + 1]), math.max(y1, s.p[j + 1])
        end
    end
    return { x0, y0, x1, y1 }
end

-- Scales by `scale` around (cx, cy), then moves by (dx, dy)
function Selection.transform(strokes, scale, cx, cy, dx, dy)
    local out = {}
    for i, s in ipairs(strokes) do
        local p = {}
        for j = 1, #s.p - 2, 3 do
            p[j] = cx + (s.p[j] - cx) * scale + dx
            p[j + 1] = cy + (s.p[j + 1] - cy) * scale + dy
            p[j + 2] = s.p[j + 2]
        end
        out[i] = { w = s.w * scale, c = s.c, t = s.t, p = p }
    end
    return out
end

-- px strokes -> items in the document's coordinates, all on one page / anchor
function Selection.placeAll(space, strokes)
    local box = Selection.pxBox(strokes)
    local opts = { group = {}, box = box, y = (box[2] + box[4]) / 2 }
    local items = {}
    for _, s in ipairs(strokes) do
        local stroke, tx = space:place(s.p, s, opts)
        if not stroke then return nil end
        items[#items + 1] = { stroke = stroke, tx = tx }
    end
    return items
end

local function strokesOf(items)
    local out = {}
    for i, it in ipairs(items) do out[i] = it.stroke end
    return out
end

-- A selection of items of the plugin's current view
function Selection.new(plugin, items)
    return setmetatable({ plugin = plugin, items = items }, Selection)
end

function Selection:pxStrokes()
    local out = {}
    for i, it in ipairs(self.items) do out[i] = Selection.toPx(it) end
    return out
end

-- Screen region { x, y, w, h } of the selected ink, or nil when off screen
function Selection:region()
    return Renderer.itemsBounds(self.items, Screen:getWidth(), Screen:getHeight(), self.plugin.tools.weight)
end

local function replaceAll(self, items)
    if not items then return false end
    if not self.plugin:editInk(strokesOf(self.items), strokesOf(items)) then return false end
    self.items = items
    return true
end

function Selection:move(dx, dy)
    return replaceAll(self, Selection.placeAll(self.plugin.space,
        Selection.transform(self:pxStrokes(), 1, 0, 0, dx, dy)))
end

-- Uniform resize around the fixed point (cx, cy)
function Selection:resize(scale, cx, cy)
    scale = math.max(MIN_SCALE, math.min(MAX_SCALE, scale))
    return replaceAll(self, Selection.placeAll(self.plugin.space,
        Selection.transform(self:pxStrokes(), scale, cx, cy, 0, 0)))
end

function Selection:copy()
    local strokes = self:pxStrokes()
    clipboard = { strokes = strokes, box = Selection.pxBox(strokes) }
end

function Selection:delete()
    local ok = self.plugin:editInk(strokesOf(self.items), {})
    self.items = {}
    return ok
end

function Selection:cut()
    self:copy()
    return self:delete()
end

-- opts: kind = "f"|"b"|"p"|"h", color, width (px), width_factor
function Selection:restyle(opts)
    local items = {}
    for i, it in ipairs(self.items) do
        local s, ws = it.stroke, it.tx.ws or 1
        local new = {}
        for k, v in pairs(s) do new[k] = v end
        new.id, new._b, new.m = nil, nil, nil
        if opts.kind then
            new.t = opts.kind ~= "f" and opts.kind or nil
            if (new.t == "h") ~= (s.t == "h") then
                -- Neither width nor gray of the one suits the other
                local w, c = self.plugin.tools:defaults(opts.kind)
                new.w, new.c = w / ws, c
            end
        end
        if opts.color then new.c = opts.color end
        if opts.width then new.w = opts.width / ws end
        if opts.width_factor then new.w = new.w * opts.width_factor end
        new.w = math.floor(new.w * 1000 + 0.5) / 1000
        items[i] = { stroke = new, tx = it.tx }
    end
    return replaceAll(self, items)
end

function Selection.hasClipboard()
    return clipboard ~= nil
end

-- Puts the clipboard into the current view, centred at (x, y) or where it was
-- copied. Returns the new selection, or nil.
function Selection.paste(plugin, x, y)
    if not clipboard then return nil end
    local b = clipboard.box
    local w, h = Screen:getWidth(), Screen:getHeight()
    local dx, dy = 0, 0
    if x and y then dx, dy = x - (b[1] + b[3]) / 2, y - (b[2] + b[4]) / 2 end
    -- Keep it on the screen, whatever screen it came from
    dx = math.max(-b[1], math.min(w - b[3], dx))
    dy = math.max(-b[2], math.min(h - b[4], dy))
    local items = Selection.placeAll(plugin.space, Selection.transform(clipboard.strokes, 1, 0, 0, dx, dy))
    if not items or not plugin:editInk({}, strokesOf(items)) then return nil end
    return Selection.new(plugin, items)
end

-- Frame ----------------------------------------------------------------------

-- Shown over the page around the selection. Dragging inside moves it, dragging
-- a corner resizes, a tap outside ends it. While dragging, only the frame
-- moves (over a copy of the page); the ink follows when it is dropped.
local Frame = InputContainer:extend{
    name = "boox_pen_selection",
    selection = nil,
    plugin = nil,
}
Selection.Frame = Frame

-- Between two frame positions while dragging: the panel cannot follow faster
local DRAG_INTERVAL = time.ms(120)

function Frame:init()
    self.dimen = Geom:new{ x = 0, y = 0, w = Screen:getWidth(), h = Screen:getHeight() }
    self.border = Size.border.thick
    self.handle = Screen:scaleBySize(12)
    self.grab = Screen:scaleBySize(26)
    self.ges_events = {}
    for name, ges in pairs({
        SelTap = "tap", SelPan = "pan", SelPanRelease = "pan_release", SelSwipe = "swipe",
        SelHold = "hold", SelHoldPan = "hold_pan", SelHoldRelease = "hold_release",
    }) do
        self.ges_events[name] = { GestureRange:new{ ges = ges, range = self.dimen } }
    end
    self.key_events = { Close = { { Device.input.group.Back } } }
    self.buttons = FrameContainer:new{
        padding = 0,
        margin = 0,
        bordersize = Size.border.window,
        radius = Size.radius.window,
        background = Blitbuffer.COLOR_WHITE,
        ButtonTable:new{
            width = math.floor(math.min(self.dimen.w, self.dimen.h) * 0.8),
            show_parent = self,
            buttons = { {
                { text = _("Copy"), callback = function() self:onCopy() end },
                { text = _("Cut"), callback = function() self:onCut() end },
                { text = _("Delete"), callback = function() self:onDelete() end },
                { text = _("Style"), callback = function() self:onStyle() end },
                { text = _("Done"), callback = function() self:onClose() end },
            } },
        },
    }
    self[1] = self.buttons
    self:setBox()
end

-- Frame around the ink, from the selection
function Frame:setBox()
    local r = self.selection:region() or { x = 0, y = 0, w = 1, h = 1 }
    local min = self.handle * 3
    local w, h = math.max(min, r.w), math.max(min, r.h)
    self.box = {
        x = math.floor(r.x + (r.w - w) / 2), y = math.floor(r.y + (r.h - h) / 2), w = w, h = h,
    }
end

local function outer(self, box)
    local m = self.handle
    return Geom:new{ x = box.x - m, y = box.y - m, w = box.w + 2 * m, h = box.h + 2 * m }
        :intersect(self.dimen)
end

function Frame:drawFrame(bb, box)
    local b, m = self.border, self.handle
    bb:paintBorder(box.x, box.y, box.w, box.h, b, Blitbuffer.COLOR_BLACK)
    for _i, c in ipairs({ { 0, 0 }, { box.w, 0 }, { 0, box.h }, { box.w, box.h } }) do
        local x, y = box.x + c[1] - m / 2, box.y + c[2] - m / 2
        bb:paintRect(math.floor(x), math.floor(y), m, m, Blitbuffer.COLOR_BLACK)
    end
    self.drawn = outer(self, box)
end

function Frame:buttonsPos()
    local size = self.buttons:getSize()
    local gap = self.handle * 2
    local x = math.max(0, math.min(self.dimen.w - size.w, math.floor(self.box.x + self.box.w / 2 - size.w / 2)))
    local y = self.box.y + self.box.h + gap
    if y + size.h > self.dimen.h then y = self.box.y - gap - size.h end
    if y < 0 then y = self.dimen.h - size.h - gap end
    return x, y
end

-- Always painted after the reader below (it is never set dirty alone), so bb
-- holds the page with its ink here
function Frame:paintTo(bb)
    if self.page and (self.page:getType() ~= bb:getType() or self.page:getInverse() ~= bb:getInverse()) then
        self.page:free()
        self.page = nil
    end
    if not self.page then
        self.page = Blitbuffer.new(self.dimen.w, self.dimen.h, bb:getType())
        if bb:getInverse() == 1 then self.page:setInverse(1) end
    end
    self.page:blitFrom(bb, 0, 0, 0, 0, self.dimen.w, self.dimen.h)
    self:drawFrame(bb, self.box)
    self.buttons:paintTo(bb, self:buttonsPos())
end

function Frame:region()
    local r = outer(self, self.box)
    local x, y = self:buttonsPos()
    local size = self.buttons:getSize()
    return r:combine(Geom:new{ x = x, y = y, w = size.w, h = size.h })
end

function Frame:show()
    UIManager:show(self)
    -- The frame needs the page under it: repaint from the reader up
    self:repaint(nil)
end

-- Repaints page and frame where either was (`old`) or is now
function Frame:repaint(old)
    local r = self:region()
    if old then r = r:combine(old) end
    UIManager:setDirty(self.plugin.ui, "ui", r)
end

-- Moves the drawn frame to `box`, without the page being painted
function Frame:drag(box)
    if not self.page then return end
    local bb = Screen.bb
    local old = self.drawn
    if not self.dragging then
        self.dragging = true
        old = self:region()
    end
    bb:blitFrom(self.page, old.x, old.y, old.x, old.y, old.w, old.h)
    self:drawFrame(bb, box)
    UIManager:setDirty(nil, "fast", old:combine(self.drawn))
end

-- What a contact at `pos` takes hold of
function Frame:startDrag(pos)
    local b, g = self.box, self.grab
    local best, best_d
    for _i, c in ipairs({ { 0, 0 }, { 1, 0 }, { 0, 1 }, { 1, 1 } }) do
        local dx, dy = pos.x - (b.x + c[1] * b.w), pos.y - (b.y + c[2] * b.h)
        local d = math.sqrt(dx * dx + dy * dy)
        if d <= g and (not best or d < best_d) then best, best_d = c, d end
    end
    if best then
        return { corner = best, from = pos, cx = b.x + (1 - best[1]) * b.w, cy = b.y + (1 - best[2]) * b.h }
    end
    if pos.x >= b.x and pos.x < b.x + b.w and pos.y >= b.y and pos.y < b.y + b.h then
        return { from = pos }
    end
    return {}
end

-- Box, and the change it stands for: scale (resize) or dx, dy (move)
function Frame:dragged(d, pos)
    local b = self.box
    if d.corner then
        local bx, by = b.x + d.corner[1] * b.w - d.cx, b.y + d.corner[2] * b.h - d.cy
        local nx, ny = pos.x - d.cx, pos.y - d.cy
        -- Along the diagonal, so the shape stays
        local scale = (nx * bx + ny * by) / (bx * bx + by * by)
        scale = math.max(self.handle * 3 / math.max(b.w, b.h), MIN_SCALE, math.min(MAX_SCALE, scale))
        return {
            x = math.floor(d.cx + (b.x - d.cx) * scale), y = math.floor(d.cy + (b.y - d.cy) * scale),
            w = math.floor(b.w * scale), h = math.floor(b.h * scale),
        }, scale
    end
    local dx, dy = pos.x - d.from.x, pos.y - d.from.y
    return { x = math.floor(b.x + dx), y = math.floor(b.y + dy), w = b.w, h = b.h }, nil, dx, dy
end

function Frame:onSelPan(_arg, ges)
    local start = ges.start_pos or ges.pos
    if not self.active_drag then self.active_drag = self:startDrag({ x = start.x, y = start.y }) end
    local d = self.active_drag
    if not d.from then return true end
    d.last = { x = ges.pos.x, y = ges.pos.y }
    local now = time.now()
    if not d.shown or now - d.shown >= DRAG_INTERVAL then
        d.shown = now
        self:drag((self:dragged(d, d.last)))
    end
    return true
end

function Frame:drop(pos)
    local d = self.active_drag
    self.active_drag = nil
    pos = pos or d and d.last
    if not d or not d.from or not pos then return true end
    local _box, scale, dx, dy = self:dragged(d, pos)
    local old = self.drawn and self.drawn:combine(self:region()) or self:region()
    self.dragging = false
    if scale then
        self.selection:resize(scale, d.cx, d.cy)
    elseif dx ~= 0 or dy ~= 0 then
        self.selection:move(dx, dy)
    end
    self:setBox()
    self:repaint(old)
    return true
end

function Frame:onSelPanRelease(_arg, ges)
    return self:drop(ges.pos and { x = ges.pos.x, y = ges.pos.y })
end

-- A quick drag ends as a swipe
function Frame:onSelSwipe(_arg, ges)
    local to = ges.end_pos
    if not to then return self:drop() end
    if not self.active_drag then self.active_drag = self:startDrag({ x = ges.pos.x, y = ges.pos.y }) end
    return self:drop({ x = to.x, y = to.y })
end

function Frame:onSelHold(_arg, ges)
    self.active_drag = self:startDrag({ x = ges.pos.x, y = ges.pos.y })
    return true
end

function Frame:onSelHoldPan(_arg, ges)
    if not self.active_drag then return true end
    return self:onSelPan(_arg, ges)
end

function Frame:onSelHoldRelease(_arg, ges)
    return self:drop(self.dragging and { x = ges.pos.x, y = ges.pos.y } or nil)
end

function Frame:onSelTap(_arg, ges)
    local p, b = ges.pos, self.box
    if p.x < b.x or p.x >= b.x + b.w or p.y < b.y or p.y >= b.y + b.h then self:onClose() end
    return true
end

function Frame:onCopy()
    self.selection:copy()
    self:onClose()
end

function Frame:onCut()
    self.selection:cut()
    self:onClose()
end

function Frame:onDelete()
    self.selection:delete()
    self:onClose()
end

function Frame:onStyle()
    local ButtonDialog = require("ui/widget/buttondialog")
    local dialog
    local function item(text, opts)
        return { text = text, callback = function()
            UIManager:close(dialog)
            local old = self:region()
            self.selection:restyle(opts)
            self:setBox()
            self:repaint(old)
        end }
    end
    dialog = ButtonDialog:new{
        title = _("Style of the selected ink"),
        buttons = {
            {
                item(_("Fountain pen"), { kind = "f" }), item(_("Ballpoint"), { kind = "b" }),
                item(_("Pencil"), { kind = "p" }), item(_("Highlighter"), { kind = "h" }),
            },
            {
                item(_("Black"), { color = 0 }), item(_("Dark gray"), { color = 0x55 }),
                item(_("Gray"), { color = 0x88 }), item(_("Light gray"), { color = 0xCC }),
            },
            { item(_("Thinner"), { width_factor = 0.75 }), item(_("Thicker"), { width_factor = 4 / 3 }) },
        },
    }
    UIManager:show(dialog)
end

function Frame:onClose()
    UIManager:close(self, "ui", self.drawn and self:region():combine(self.drawn) or self:region())
    return true
end

-- The screen changed under it
function Frame:onSetDimensions() self:onClose() end
function Frame:onCloseDocument() self:onClose() end

function Frame:onCloseWidget()
    if self.page then
        self.page:free()
        self.page = nil
    end
    self.plugin:onSelectionClosed(self)
end

return Selection
