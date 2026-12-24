--[[
On-page toolbar: a small handle at a screen edge that opens a bar with the
tools.

It is no window of its own. The bar is a child of the plugin, so it gets
touches before the reader's own zones, and it is painted onto Screen.bb after
the ink: after every page paint, and after ink was composited straight onto the
screen (paintInkDirect), which may cross it. So it is in no thumbnail and no
export, and dialogs and menus cover it.

Nothing is redrawn while the pen writes. The bar follows BooxPenToolChanged and
BooxPenHistoryChanged, and refreshes its own rectangle only.
]]

local Blitbuffer = require("ffi/blitbuffer")
local Device = require("device")
local Geom = require("ui/geometry")
local IconWidget = require("ui/widget/iconwidget")
local InputContainer = require("ui/widget/container/inputcontainer")
local Size = require("ui/size")
local UIManager = require("ui/uimanager")
local logger = require("logger")
local _ = require("gettext")

local Tools = require("tools")

local Screen = Device.screen

local SETTING = "boox_pen_toolbar"
-- Seconds until the bar looks again whether the pen is done
local RETRY = 1

local EDGES = { "left", "right", "top", "bottom" }
local EDGE_NAMES = {
    left = _("Left edge"), right = _("Right edge"), top = _("Top edge"), bottom = _("Bottom edge"),
}
-- Chevrons pointing off the screen, and into it
local OUTWARD = {
    left = { "chevron.left", 0 }, right = { "chevron.right", 0 },
    top = { "chevron.up", 0 }, bottom = { "chevron.up", 180 },
}
local INWARD = { left = OUTWARD.right, right = OUTWARD.left, top = OUTWARD.bottom, bottom = OUTWARD.top }

-- Buttons in order; true: a separator
local ORDER = {
    "fold", true, "pen", "highlighter", "eraser", "lasso", true, "undo", "redo", true, "notes", "more",
}

local GRAYS = {
    { _("Black"), 0 }, { _("Dark gray"), 0x55 }, { _("Gray"), 0x88 }, { _("Light gray"), 0xBB },
}
local HIGHLIGHTER_GRAYS = { { _("Light"), 0xDD }, { _("Medium"), 0xCC }, { _("Dark"), 0xAA } }

local function optional(name)
    local ok, mod = pcall(require, name)
    return ok and type(mod) == "table" and mod or nil
end

local function contains(r, p, margin)
    margin = margin or 0
    return p.x >= r.x - margin and p.x < r.x + r.w + margin and p.y >= r.y - margin and p.y < r.y + r.h + margin
end

local function overlaps(a, b)
    return a.x < b.x + b.w and b.x < a.x + a.w and a.y < b.y + b.h and b.y < a.y + a.h
end

local Bar = InputContainer:extend{
    name = "boox_pen_toolbar",
    plugin = nil,
}

function Bar:init()
    local saved = G_reader_settings:readSetting(SETTING)
    if type(saved) ~= "table" then saved = {} end
    self.cfg = {
        -- Not right: the X1's floating navigation ball sits there, above KOReader
        edge = EDGE_NAMES[saved.edge] and saved.edge or "left",
        open = saved.open == true,
        show = saved.show ~= false,
    }
    self.icons = {}
    self.retry = function() self:update() end
end

function Bar:save()
    G_reader_settings:saveSetting(SETTING, { edge = self.cfg.edge, open = self.cfg.open, show = self.cfg.show })
end

-- Geometry -------------------------------------------------------------------

-- Where everything is: { rect = area without ink that takes touches, frame =
-- what is drawn, cells = { { id, x, y, w, h } } }, or nil when never shown.
function Bar:layout()
    local cfg = self.cfg
    if not cfg.show then return nil end
    local w, h = Screen:getWidth(), Screen:getHeight()
    local view, doc = self.ui.view, self.ui.document
    local top, bottom = 0, 0
    if cfg.edge == "bottom" and view.footer_visible then
        local ok, fh = pcall(view.footer.getHeight, view.footer)
        bottom = ok and tonumber(fh) or 0
    elseif cfg.edge == "top" and doc and doc.getHeaderHeight then
        local ok, hh = pcall(doc.getHeaderHeight, doc)
        top = ok and tonumber(hh) or 0
    end
    local key = table.concat({ w, h, top, bottom, cfg.edge, tostring(cfg.open) }, "|")
    local l = self.cached_layout
    if l and l.key == key then return l end

    local vertical = cfg.edge == "left" or cfg.edge == "right"
    local across, along = w, h
    if not vertical then across, along = h, w end
    local len, thick, gap
    local cells = {}
    if cfg.open then
        local line, border = Size.line.medium, Size.border.window
        local n, lines = 0, 0
        for _i, id in ipairs(ORDER) do
            if id == true then lines = lines + 1 else n = n + 1 end
        end
        gap = Screen:scaleBySize(5)
        local cell = math.min(Screen:scaleBySize(42), math.floor((along - 2 * gap - lines * line - 2 * border) / n))
        local pos = border
        for _i, id in ipairs(ORDER) do
            if id == true then
                cells[#cells + 1] = { line = true, pos = pos, size = line }
                pos = pos + line
            else
                cells[#cells + 1] = { id = id, pos = pos, size = cell }
                pos = pos + cell
            end
        end
        len, thick = pos + border, cell + 2 * border
    else
        gap, len, thick = 0, Screen:scaleBySize(60), Screen:scaleBySize(16)
    end

    local a = math.floor((along - len) / 2)
    local c
    if cfg.edge == "left" then c = gap
    elseif cfg.edge == "top" then c = top + gap
    else c = across - bottom - gap - thick end
    local function geom(from, size, from_c, size_c)
        if vertical then return Geom:new{ x = c + from_c, y = a + from, w = size_c, h = size } end
        return Geom:new{ x = a + from, y = c + from_c, w = size, h = size_c }
    end
    local frame = geom(0, len, 0, thick)
    local rect = frame
    if cfg.open then
        for _i, cell in ipairs(cells) do
            local border = Size.border.window
            cell.box = geom(cell.pos, cell.size, border, thick - 2 * border)
        end
    else
        -- A finger needs more than the drawn tab
        local m, e = Screen:scaleBySize(10), Screen:scaleBySize(12)
        local inward = (cfg.edge == "left" or cfg.edge == "top") and 0 or -m
        rect = geom(-e, len + 2 * e, inward, thick + m)
    end
    l = { key = key, rect = rect, frame = frame, cells = cells, vertical = vertical }
    self.cached_layout = l
    return l
end

function Bar:rect()
    local l = self:layout()
    return l and l.rect
end

-- State ----------------------------------------------------------------------

function Bar:readState()
    if not self.plugin.storage then return self.state or {} end
    local st = self.plugin:getToolState()
    st.on = st.inking and st.shown
    return st
end

local function stateKey(st)
    return table.concat({ st.tool or "", st.tool == "pen" and st.kind or st.pen_kind or "", tostring(st.on),
        tostring(st.can_undo), tostring(st.can_redo) }, "|")
end

-- Painting -------------------------------------------------------------------

function Bar:icon(name, size, dim, angle)
    local key = table.concat({ name, size, tostring(dim), angle or 0 }, "|")
    local icon = self.icons[key]
    if not icon then
        local opts = { width = size, height = size, dim = dim, rotation_angle = angle or 0 }
        local own = self.plugin.path .. "/icons/" .. name .. ".svg"
        local f = io.open(own, "r")
        if f then
            f:close()
            opts.file = own
        else
            opts.icon = name
        end
        icon = IconWidget:new(opts)
        self.icons[key] = icon
    end
    return icon
end

function Bar:freeIcons()
    for _key, icon in pairs(self.icons) do icon:free() end
    self.icons = {}
end

-- Draws the last read state
function Bar:draw(bb)
    local l = self:layout()
    if not l then return end
    local st = self.state or {}
    local f, border = l.frame, Size.border.window
    local radius = self.cfg.open and Size.radius.window or 0
    if radius > 0 then
        bb:paintRoundedRect(f.x, f.y, f.w, f.h, Blitbuffer.COLOR_WHITE, radius)
    else
        bb:paintRect(f.x, f.y, f.w, f.h, Blitbuffer.COLOR_WHITE)
    end
    bb:paintBorder(f.x, f.y, f.w, f.h, border, Blitbuffer.COLOR_BLACK, radius)
    local function put(name, box, size, dim, angle)
        self:icon(name, size, dim, angle):paintTo(bb,
            box.x + math.floor((box.w - size) / 2), box.y + math.floor((box.h - size) / 2))
    end
    if not self.cfg.open then
        local chevron = INWARD[self.cfg.edge]
        put(chevron[1], f, math.min(f.w, f.h) - 2 * border, nil, chevron[2])
        return
    end
    for _i, c in ipairs(l.cells) do
        local b = c.box
        if c.line then
            bb:paintRect(b.x, b.y, b.w, b.h, Blitbuffer.COLOR_DARK_GRAY)
        else
            local name, angle = c.id, nil
            local size = math.floor(math.min(b.w, b.h) * 0.64)
            if c.id == "fold" then
                name, angle = OUTWARD[self.cfg.edge][1], OUTWARD[self.cfg.edge][2]
            elseif c.id == "pen" then
                name = "pen_" .. (st.kind or "f")
            end
            put(name, b, size, c.id == "undo" and not st.can_undo or c.id == "redo" and not st.can_redo, angle)
            if st.on and st.tool == c.id then
                local m = Size.border.thick
                bb:invertRect(b.x + m, b.y + m, b.w - 2 * m, b.h - 2 * m)
            end
        end
    end
end

function Bar:safeDraw(bb)
    local ok, err = pcall(self.draw, self, bb)
    if not ok and not self.told then
        self.told = true
        logger.warn("BooxPen: toolbar:", err)
    end
end

-- The reader painted the page, with or without ink. It refreshes only what it
-- changed itself, so a new state is refreshed separately.
function Bar:readerPainted(bb)
    local l = self:layout()
    if (l and l.key) ~= self.excluded_key then
        self.excluded_key = l and l.key
        UIManager:nextTick(function() if self.plugin.storage then self.plugin:updateExclude() end end)
    end
    if not l then return end
    local st = self:readState()
    local key = stateKey(st)
    local changed = self.drawn_key and self.drawn_key ~= key
    self.state, self.drawn_key = st, key
    self:safeDraw(bb)
    if changed and self.cfg.open then
        UIManager:nextTick(function()
            local r = self:rect()
            if r and self.plugin.storage then UIManager:setDirty(nil, "ui", r) end
        end)
    end
end

-- The bar may be painted over the screen buffer: nothing lies on it there, and
-- no repaint of the page is due
function Bar:isUncovered(r)
    if UIManager._dirty and UIManager._dirty[self.ui] then return false end
    local stack = UIManager._window_stack
    for i = #stack, 1, -1 do
        local w = stack[i].widget
        if w == self.ui then return true end
        local box = w.toast and w.frame and w.frame.dimen
        if not box or overlaps(box, r) then return false end
    end
    return false
end

-- Shows the current state if it is another one
function Bar:update()
    UIManager:unschedule(self.retry)
    if not self.plugin.storage or not self.cfg.open or not self.cfg.show then return end
    -- A window on top: the page is painted again when it closes
    if not self.plugin:readerIsOnTop() then return end
    local st = self:readState()
    local key = stateKey(st)
    if key == self.drawn_key then return end
    if self.plugin:callBackend("penState") == "down" then
        UIManager:scheduleIn(RETRY, self.retry)
        return
    end
    local r = self:rect()
    if self:isUncovered(r) then
        self.state, self.drawn_key = st, key
        self:safeDraw(Screen.bb)
        UIManager:setDirty(nil, "ui", r)
    else
        UIManager:setDirty(self.ui, "ui", r)
    end
end

function Bar:onBooxPenToolChanged()
    self:update()
end

function Bar:onBooxPenHistoryChanged()
    if self.plugin:isPenActive() then
        UIManager:unschedule(self.retry)
        UIManager:scheduleIn(RETRY, self.retry)
    else
        self:update()
    end
end

-- The toolbar takes another shape or place, or goes
function Bar:change(opts)
    self:flushInk()
    local old = self:rect()
    for k, v in pairs(opts) do self.cfg[k] = v end
    self:save()
    local new = self:rect()
    local r = old and new and old:combine(new) or old or new
    self.excluded_key = new and self:layout().key
    self.plugin:setExclude("toolbar", function() return self:rect() end)
    if r then UIManager:setDirty(self.ui, "ui", r) end
end

-- Ink still on its way goes on the page first: a refresh would wipe it
function Bar:flushInk()
    self.plugin:pollStrokes()
    self.plugin:flushPenUpRefresh(true)
end

-- Touch ----------------------------------------------------------------------

local TAPS = { tap = true, double_tap = true, two_finger_tap = true }

function Bar:onGesture(ev)
    if UIManager._input_gestures_disabled or not ev.pos then return end
    local r = self:rect()
    if not r then return end
    local ges = ev.ges
    if ges == "hold_pan" or ges == "hold_release" or ges == "pan_release" then
        -- Belongs to whoever got the start of it
        local ours = self.holds
        if ges ~= "hold_pan" then self.holds = false end
        return ours or nil
    end
    if not contains(r, ev.start_pos or ev.pos) then
        self.holds = false
        return
    end
    if TAPS[ges] then
        self:tap(ev.pos)
    elseif ges == "hold" then
        self.holds = true
        self:hold(ev.pos)
    elseif ges == "pan" then
        self.holds = true
    end
    return true
end

function Bar:cellAt(pos)
    for _i, c in ipairs(self:layout().cells) do
        if c.id and contains(c.box, pos) then return c end
    end
end

function Bar:tap(pos)
    if not self.cfg.open then
        self:change({ open = true })
        return
    end
    local cell = self:cellAt(pos)
    if cell then self:press(cell.id) end
end

function Bar:press(id)
    self:flushInk()
    local plugin, st = self.plugin, self:readState()
    if id == "fold" then
        self:change({ open = false })
        return
    elseif id == "undo" then
        if st.can_undo then plugin:undo() end
    elseif id == "redo" then
        if st.can_redo then plugin:redo() end
    elseif id == "notes" then
        local NotesList = optional("notes_list")
        if NotesList then NotesList:show(plugin) end
    elseif id == "more" then
        self:showMore()
    elseif st.on and st.tool == id then
        self:showOptions(id)
    else
        plugin:setTool(id)
        self:penOn()
    end
    self:update()
end

function Bar:hold(pos)
    if not self.cfg.open then
        self:showPosition()
        return
    end
    local cell = self:cellAt(pos)
    if not cell then return end
    if cell.id == "fold" then
        self:showPosition()
    else
        self:press(cell.id)
    end
end

-- A tool was chosen, so the user wants to write
function Bar:penOn()
    local plugin = self.plugin
    if not plugin.show_annotations then plugin:setShowAnnotations(true) end
    if not plugin.is_drawing_active and not plugin:setDrawingMode(true, true) then
        plugin:setDrawingMode(true) -- once more, telling why it fails
    end
end

-- Dialogs --------------------------------------------------------------------

-- A dialog beside the bar. rows(close) returns the button rows; it is asked
-- again after every button that keeps the dialog open.
function Bar:popup(id, title, rows)
    local ButtonDialog = require("ui/widget/buttondialog")
    local dialog
    local function close() UIManager:close(dialog) end
    local function anchor()
        local l = self:layout()
        local size = dialog.movable.dimen
        local w, h = Screen:getWidth(), Screen:getHeight()
        if not l then return Geom:new{ x = math.floor((w - size.w) / 2), y = math.floor((h - size.h) / 2), w = size.w } end
        local f, gap, at = l.frame, Screen:scaleBySize(6), l.frame
        for _i, c in ipairs(l.cells) do
            if c.id == id then at = c.box end
        end
        local x = at.x + math.floor((at.w - size.w) / 2)
        local y = at.y + math.floor((at.h - size.h) / 2)
        local edge = self.cfg.edge
        if edge == "left" then x = f.x + f.w + gap
        elseif edge == "right" then x = f.x - gap - size.w
        elseif edge == "top" then y = f.y + f.h + gap
        else y = f.y - gap - size.h end
        return Geom:new{
            x = math.max(0, math.min(w - size.w, x)), y = math.max(0, math.min(h - size.h, y)), w = size.w, h = 0,
        }, true
    end
    dialog = ButtonDialog:new{
        title = title,
        title_align = "center",
        width_factor = 0.72,
        anchor = anchor,
        buttons = rows(close),
    }
    dialog.again = function()
        if not UIManager:isWidgetShown(dialog) then return end
        dialog.buttons = rows(close)
        dialog:reinit()
        UIManager:setDirty(dialog, function() return "ui", dialog.movable.dimen end)
    end
    UIManager:show(dialog)
    self.dialog = dialog
end

-- One of several values. The mark goes before the text, so nothing moves.
local function choice(text, chosen, fn)
    return { text = (chosen and "\u{25CF} " or "\u{25CB} ") .. text, callback = fn }
end

function Bar:showOptions(tool)
    local plugin = self.plugin
    local function set(opts)
        return function()
            plugin:setTool(tool, opts)
            self.dialog.again()
        end
    end
    local function row(list, key, st)
        local out = {}
        for i, e in ipairs(list) do out[i] = choice(e[1], st[key] == e[2], set({ [key] = e[2] })) end
        return out
    end
    local function named(widths, names)
        local out = {}
        for i, w in ipairs(widths) do out[i] = { names[i] or tostring(w), w } end
        return out
    end
    if tool == "pen" then
        self:popup(tool, _("Pen"), function()
            local st = plugin:getToolState()
            return {
                row({ { _("Fountain pen"), "f" }, { _("Ballpoint"), "b" }, { _("Pencil"), "p" } }, "kind", st),
                row(named(Tools.PEN_WIDTHS, { _("Fine"), _("Medium"), _("Bold"), _("Heavy") }), "width", st),
                row(GRAYS, "color", st),
            }
        end)
    elseif tool == "highlighter" then
        self:popup(tool, _("Highlighter"), function()
            local st = plugin:getToolState()
            return {
                row(named(Tools.HIGHLIGHTER_WIDTHS, { _("Narrow"), _("Medium"), _("Wide") }), "width", st),
                row(HIGHLIGHTER_GRAYS, "color", st),
            }
        end)
    elseif tool == "eraser" then
        self:popup(tool, _("Eraser"), function()
            local st = plugin:getToolState()
            return {
                row(named(Tools.ERASER_WIDTHS, { _("Small"), _("Medium"), _("Large"), _("Huge") }), "width", st),
                row({ { _("Whole strokes"), false }, { _("Only the part touched"), true } }, "part", st),
                row({ { _("All ink"), false }, { _("Highlighter only"), true } }, "hl_only", st),
            }
        end)
    end
end

function Bar:showMore()
    local plugin = self.plugin
    self:popup("more", nil, function(close)
        local st = plugin:getToolState()
        local function item(text, fn, enabled)
            return { text = text, enabled = enabled ~= false, callback = function()
                close()
                fn()
            end }
        end
        local rows = {
            {
                item(_("Paste ink"), function() plugin:paste() end, st.can_paste),
                item(_("Clear this page"), function() plugin:clearPage() end, st.shown),
            },
            {
                item(st.shown and _("Hide ink") or _("Show ink"), function() plugin:setShowAnnotations(not st.shown) end),
                item(st.inking and _("Pen off") or _("Pen on"), function()
                    if st.inking then plugin:setDrawingMode(false, true) else self:penOn() end
                    self:update()
                end),
            },
            { item(_("Toolbar position"), function() self:showPosition() end) },
        }
        local Export = optional("export")
        if Export then
            table.insert(rows, 1, {
                item(_("Export this page"), function() Export:currentPage(plugin) end),
                item(_("Export all…"), function() Export:showDialog(plugin) end),
            })
        end
        return rows
    end)
end

function Bar:showPosition()
    self:popup("fold", _("Pen toolbar"), function(close)
        local function edge(e)
            return choice(EDGE_NAMES[e], self.cfg.show and self.cfg.edge == e, function()
                close()
                self:change({ edge = e, show = true })
            end)
        end
        return {
            { edge("left"), edge("right") },
            { edge("top"), edge("bottom") },
            { choice(_("Never show (back in the pen menu)"), not self.cfg.show, function()
                close()
                self:change({ show = false })
            end) },
        }
    end)
end

-- Parts interface of main.lua -------------------------------------------------

local Toolbar = {}

local SESSION = { "startSession", "endSession" }

function Toolbar:attach(plugin)
    local bar = Bar:new{ plugin = plugin, ui = plugin.ui }
    plugin.toolbar = bar
    table.insert(plugin, bar)

    -- On top of the ink, whichever way it got there
    local paint_page, paint_direct = plugin.onPaintPage, plugin.paintInkDirect
    plugin.onPaintPage = function(this, bb, x, y)
        local ok, err = pcall(paint_page, this, bb, x, y)
        if bb == Screen.bb and this.storage then
            local bok, berr = pcall(bar.readerPainted, bar, bb)
            if not bok then logger.warn("BooxPen: toolbar:", berr) end
        end
        if not ok then error(err, 0) end
    end
    plugin.paintInkDirect = function(this, region, removed)
        local done = paint_direct(this, region, removed)
        local r = done and bar:rect()
        if r and overlaps(r, region) then bar:safeDraw(Screen.bb) end
        return done
    end
    -- Sessions start and end without an event
    for _i, name in ipairs(SESSION) do
        local orig = plugin[name]
        plugin[name] = function(this, ...)
            UIManager:nextTick(function() bar:onBooxPenToolChanged() end)
            return orig(this, ...)
        end
    end
    plugin:setExclude("toolbar", function() return bar:rect() end)
end

function Toolbar:detach(plugin)
    local bar = plugin.toolbar
    if not bar then return end
    UIManager:unschedule(bar.retry)
    for i = #plugin, 1, -1 do
        if plugin[i] == bar then table.remove(plugin, i) end
    end
    -- The class methods again
    plugin.onPaintPage, plugin.paintInkDirect = nil, nil
    for _i, name in ipairs(SESSION) do plugin[name] = nil end
    if plugin.excludes then plugin.excludes.toolbar = nil end
    bar:freeIcons()
    plugin.toolbar = nil
end

function Toolbar:addToMenu(plugin, items)
    local function cfg() return plugin.toolbar and plugin.toolbar.cfg end
    local sub = { {
        text = _("Show on the page"),
        checked_func = function() return cfg() ~= nil and cfg().show end,
        callback = function() if cfg() then plugin.toolbar:change({ show = not cfg().show }) end end,
        separator = true,
    } }
    for _i, e in ipairs(EDGES) do
        sub[#sub + 1] = {
            text = EDGE_NAMES[e],
            radio = true,
            enabled_func = function() return cfg() ~= nil and cfg().show end,
            checked_func = function() return cfg() ~= nil and cfg().edge == e end,
            callback = function() if cfg() then plugin.toolbar:change({ edge = e }) end end,
        }
    end
    table.insert(items, { text = _("Toolbar"), sub_item_table = sub })
end

return Toolbar
