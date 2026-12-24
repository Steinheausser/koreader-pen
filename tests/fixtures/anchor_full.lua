--[[
Ties strokes in reflowable (crengine) documents to a text position instead
of a screen position, so ink follows its text through rotation, font size,
margin and spacing changes, the same way KOReader's own highlights do.

A stroke stores the xpointer of the word nearest to it (`a`), the font size
at capture (`fs`) and its points as px offsets from that word's screen
position. On render, the offsets and the stroke width are scaled by the
font-size ratio and placed at the word's current screen position. The font
size is crengine's, in px (KOReader hands it Screen:scaleBySize(setting)), so
the ratio also covers a screen with another resolution.

Anchor holds the helpers, AnchorSpace (Anchor.newSpace) places the ink of one
open document; see page_space.lua for its interface.
]]

local Renderer = require("renderer")

local Anchor = {}

-- A stroke written within this many seconds and px of the previous stroke
-- shares its text anchor, so a handwritten word or sentence moves as one
-- piece when the text reflows instead of being torn apart across lines.
-- Groups stop growing past GROUP_MAX_H tall (about two lines of
-- handwriting), so separate marks further down get their own anchors.
local GROUP_SECONDS = 4
local GROUP_GAP_PX = 120
local GROUP_MAX_H = 260

local EMPTY = {}

-- Probe offsets around a point, nearest first; vertical before horizontal
-- (strokes usually sit just above/below or on a line of text). The far
-- horizontal probes reach text from notes written in the page margins.
local SEARCH = { { 0, 0 } }
for _, r in ipairs({ 12, 24, 40, 60, 90, 130, 180, 250, 340, 450, 600 }) do
    table.insert(SEARCH, { 0, r })
    table.insert(SEARCH, { 0, -r })
    table.insert(SEARCH, { -r, 0 })
    table.insert(SEARCH, { r, 0 })
end

function Anchor.isSupported(ui)
    local doc = ui and ui.document
    return ui and ui.rolling ~= nil and doc ~= nil
        and type(doc.getDocumentRenderingHash) == "function"
        and type(doc.getWordFromPosition) == "function"
        and type(doc.getScreenPositionFromXPointer) == "function"
        and type(doc.getPosFromXPointer) == "function"
        or false
end

-- Identifies the current layout: changes whenever the text reflows
-- (rotation, font, margins, spacing...).
function Anchor.layoutKey(doc)
    local ok, hash = pcall(doc.getDocumentRenderingHash, doc)
    return ok and tostring(hash) or "?"
end

-- Screen position (x, y) of an xpointer in the current view, or nil.
function Anchor.screenPos(doc, xp)
    local ok, y, x = pcall(doc.getScreenPositionFromXPointer, doc, xp)
    if ok and y and x then return x, y end
    return nil
end

function Anchor.fontSize(doc)
    local ok, fs = pcall(doc.getFontSize, doc)
    return ok and tonumber(fs) or 0
end

-- Finds the text position nearest to screen point (cx, cy) on the current
-- page. Returns xpointer, x, y (the xpointer's screen position) or nil.
-- `flat`: a line, most likely under a word: look above it first.
function Anchor.find(doc, cx, cy, screen_w, screen_h, flat)
    local dir = 1
    if flat then
        -- Off the line below, but still inside a word that is struck through
        dir, cy = -1, cy - Anchor.fontSize(doc) / 4
    end
    for _, o in ipairs(SEARCH) do
        local x, y = cx + o[1], cy + o[2] * dir
        if x >= 0 and y >= 0 and x < screen_w and y < screen_h then
            local ok, wb = pcall(doc.getWordFromPosition, doc, { x = x, y = y }, true)
            if ok and wb and wb.pos0 then
                local rx, ry = Anchor.screenPos(doc, wb.pos0)
                if rx then return wb.pos0, rx, ry end
            end
        end
    end
    -- No text nearby (image, blank page): anchor to the page start
    local ok, xp = pcall(doc.getXPointer, doc)
    if ok and xp then
        local rx, ry = Anchor.screenPos(doc, xp)
        if rx then return xp, rx, ry end
    end
    return nil
end

-- Converts screen-px points {x,y,p,...} to an anchored stroke.
function Anchor.makeStroke(px_points, attrs, xp, rx, ry, fs)
    local offs = {}
    for j = 1, #px_points - 2, 3 do
        offs[j] = math.floor((px_points[j] - rx) * 10 + 0.5) / 10
        offs[j + 1] = math.floor((px_points[j + 1] - ry) * 10 + 0.5) / 10
        offs[j + 2] = px_points[j + 2]
    end
    return { w = attrs.w, c = attrs.c, t = attrs.t, m = attrs.m, a = xp, fs = fs, p = offs }
end

-- Screen-px bounding box of a point list: x0, y0, x1, y1.
function Anchor.bbox(px_points)
    local x0, y0, x1, y1 = math.huge, math.huge, -math.huge, -math.huge
    for j = 1, #px_points - 2, 3 do
        local x, y = px_points[j], px_points[j + 1]
        if x < x0 then x0 = x end
        if x > x1 then x1 = x end
        if y < y0 then y0 = y end
        if y > y1 then y1 = y end
    end
    return x0, y0, x1, y1
end

-- Gap in px between two boxes (0 when they overlap).
function Anchor.boxGap(a, b)
    local dx = math.max(0, math.max(a[1], b[1]) - math.min(a[3], b[3]))
    local dy = math.max(0, math.max(a[2], b[2]) - math.min(a[4], b[4]))
    return math.sqrt(dx * dx + dy * dy)
end

local AnchorSpace = {}
AnchorSpace.__index = AnchorSpace

function Anchor.newSpace(ui, storage, screen)
    return setmetatable({ ui = ui, view = ui.view, storage = storage, screen = screen }, AnchorSpace)
end

function AnchorSpace:blocked()
    return nil
end

function AnchorSpace:currentPage()
    return self.view.state and self.view.state.page or self.ui.document:getCurrentPage()
end

function AnchorSpace:viewKey()
    local doc = self.ui.document
    local parts = { self.screen:getWidth(), self.screen:getHeight(), self:currentPage(), Anchor.layoutKey(doc) }
    if self.view.view_mode ~= "page" then
        local ok, pos = pcall(doc.getCurrentPos, doc)
        parts[#parts + 1] = ok and tostring(pos) or "?"
    end
    return table.concat(parts, "|")
end

-- Page and document position of an anchor in the current layout, looked up
-- lazily and kept until the layout changes. Strokes of one burst share an
-- anchor, so a new stroke costs at most one lookup.
function AnchorSpace:lookup(a)
    local doc = self.ui.document
    local key = Anchor.layoutKey(doc)
    local cache = self.cache
    if not cache or cache.key ~= key then
        cache = { key = key, pos = {} }
        self.cache = cache
    end
    local e = cache.pos[a]
    if not e then
        local ok, ay, ax = pcall(doc.getPosFromXPointer, doc, a)
        local okp, pg = pcall(doc.getPageFromXPointer, doc, a)
        e = { ay = ok and ay or nil, ax = ok and ax or nil, page = okp and pg or nil }
        cache.pos[a] = e
    end
    return e
end

local function scaleOf(s, fs_now)
    return (s.fs and s.fs > 0 and fs_now > 0) and fs_now / s.fs or 1
end

local function anchorTx(s, fs_now, x, y)
    local scale = scaleOf(s, fs_now)
    return { sx = scale, sy = scale, ws = scale, ox = x, oy = y }
end

-- Anchored strokes in the current view, each at its anchor's screen position
function AnchorSpace:visibleAnchored()
    local list = self.storage:getAnchored()
    if #list == 0 then return EMPTY end
    local doc = self.ui.document
    local layout = Anchor.layoutKey(doc)

    -- Page mode: the pages on screen (two in dual-page view). Scroll mode:
    -- anchors within a screen above/below the current position.
    local page_mode = self.view.view_mode == "page"
    local first_page, last_page, lo, hi, top
    if page_mode then
        first_page = doc:getCurrentPage()
        local okn, n = pcall(doc.getVisiblePageNumberCount, doc)
        last_page = first_page + ((okn and tonumber(n) or 1) - 1)
    else
        top = doc:getCurrentPos()
        local screen_h = self.screen:getHeight()
        lo, hi = top - screen_h, top + screen_h
    end

    -- The result only changes with the view and the anchored strokes; an
    -- erase or undo asks for it twice (hit test, then layer repair), a
    -- page turn once for the layer build.
    local view_key = table.concat({ layout, page_mode and "p" or "s", first_page or top, last_page or "",
        self.storage.anchored_rev, self.screen:getWidth(), self.screen:getHeight() }, "|")
    local cached = self.visible_cache
    if cached and cached.key == view_key and cached.list == list then
        return cached.items
    end

    local fs_now = Anchor.fontSize(doc)
    local screen = {} -- xpointer -> {x, y} on screen, or false
    local out = {}
    for _, s in ipairs(list) do
        if s.a then
            local sp = screen[s.a]
            if sp == nil then
                local e = self:lookup(s.a)
                local visible
                if page_mode then
                    visible = e.page and e.page >= first_page and e.page <= last_page
                else
                    visible = e.ay and e.ay >= lo and e.ay < hi
                end
                sp = false
                if visible then
                    local rx, ry = Anchor.screenPos(doc, s.a)
                    sp = rx and { rx, ry } or false
                end
                screen[s.a] = sp
            end
            if sp then
                out[#out + 1] = { stroke = s, tx = anchorTx(s, fs_now, sp[1], sp[2]) }
            end
        end
    end
    self.visible_cache = { key = view_key, list = list, items = out }
    return out
end

function AnchorSpace:visible()
    local anchored = self:visibleAnchored()
    local strokes = self.storage:getStrokes(self:currentPage())
    if #strokes == 0 then return anchored end
    -- Old ink not converted yet, or written where no text position was found
    local tx = Renderer.screenTransform(self.screen:getWidth(), self.screen:getHeight())
    local out = {}
    for _, s in ipairs(strokes) do out[#out + 1] = { stroke = s, tx = tx } end
    for _, it in ipairs(anchored) do out[#out + 1] = it end
    return out
end

-- Screen-positioned strokes of the current page that can be tied to the text.
-- They were captured per screen in page mode (one key per screen, also in
-- dual-page view), so only on that screen.
function AnchorSpace:legacy()
    if self.view.view_mode ~= "page" then return EMPTY end
    return self.storage:getStrokes(self:currentPage())
end

-- Ties a stroke given in screen px to the text, sharing the previous stroke's
-- anchor when it belongs to the same burst of writing.
-- opts.ignore_time: group by distance only; opts.group: a table shared by
-- strokes that must get one anchor, opts.box: the box to look for it around.
-- opts.no_fallback: nil instead of a screen-positioned stroke when there is no
-- text position. Returns the stroke and its transform.
function AnchorSpace:place(px, attrs, opts)
    opts = opts or EMPTY
    local doc = self.ui.document
    local box = { Anchor.bbox(px) }
    local g
    if opts.group then
        g = opts.group.anchor
    else
        local now = os.time()
        local view_key = Anchor.layoutKey(doc) .. "@" .. tostring(doc:getCurrentPos())
        local last = self.group
        if last and last.view_key == view_key
                and (opts.ignore_time or now - last.t <= GROUP_SECONDS)
                and Anchor.boxGap(last.last_box, box) <= GROUP_GAP_PX
                and math.max(last.box[4], box[4]) - math.min(last.box[2], box[2]) <= GROUP_MAX_H then
            g = last
            g.box = { math.min(g.box[1], box[1]), math.min(g.box[2], box[2]),
                      math.max(g.box[3], box[3]), math.max(g.box[4], box[4]) }
            g.last_box, g.t = box, now
        end
    end
    if not g then
        local at = opts.box or box
        local xp, rx, ry = Anchor.find(doc, (at[1] + at[3]) / 2, (at[2] + at[4]) / 2,
            self.screen:getWidth(), self.screen:getHeight(), at[3] - at[1] > 4 * (at[4] - at[2]))
        if xp then
            g = { xp = xp, rx = rx, ry = ry, fs = Anchor.fontSize(doc) }
            if opts.group then
                opts.group.anchor = g
            else
                g.view_key = Anchor.layoutKey(doc) .. "@" .. tostring(doc:getCurrentPos())
                g.box, g.last_box, g.t = box, box, os.time()
                self.group = g
            end
        end
    end
    if g then
        return Anchor.makeStroke(px, attrs, g.xp, g.rx, g.ry, g.fs),
            { sx = 1, sy = 1, ws = 1, ox = g.rx, oy = g.ry }
    end
    if opts.no_fallback then return nil end
    local w, h = self.screen:getWidth(), self.screen:getHeight()
    local p = {}
    for j = 1, #px - 2, 3 do
        p[j] = math.floor(px[j] / w * 10000 + 0.5) / 10000
        p[j + 1] = math.floor(px[j + 1] / h * 10000 + 0.5) / 10000
        p[j + 2] = px[j + 2]
    end
    return { w = attrs.w, c = attrs.c, t = attrs.t, m = attrs.m, p = p, _k = tostring(self:currentPage()) },
        Renderer.screenTransform(w, h)
end

function AnchorSpace:resetGroup()
    self.group = nil
end

-- Items of one page (numbered as by getPageFromXPointer) as if it was on
-- screen now, for drawing it elsewhere. transform = { zoom, ox, oy }: px of
-- this screen to px of the target. Page mode only.
function AnchorSpace:pageItems(page, transform)
    local out = {}
    local doc = self.ui.document
    local ok, top = pcall(function() return doc._document:getPageStartY(page) end)
    local okm, margins = pcall(doc.getPageMargins, doc)
    if not (ok and top and okm and margins) then return out end
    local okh, header = pcall(doc.getHeaderHeight, doc)
    top = top - (margins.top or 0) - (okh and header or 0)
    local fs_now, zoom = Anchor.fontSize(doc), transform.zoom or 1
    for _, s in ipairs(self.storage:getAnchored()) do
        local e = s.a and self:lookup(s.a)
        if e and e.page == page and e.ay and e.ax then
            local scale = scaleOf(s, fs_now) * zoom
            out[#out + 1] = { stroke = s, tx = {
                sx = scale, sy = scale, ws = scale,
                ox = (transform.ox or 0) + (e.ax + (margins.left or 0)) * zoom,
                oy = (transform.oy or 0) + (e.ay - top) * zoom,
            } }
        end
    end
    local tx = {
        sx = self.screen:getWidth() * zoom, sy = self.screen:getHeight() * zoom, ws = zoom,
        ox = transform.ox or 0, oy = transform.oy or 0,
    }
    for _, s in ipairs(self.storage:getStrokes(page)) do
        out[#out + 1] = { stroke = s, tx = tx }
    end
    return out
end

-- An EPUB page is as large as the screen
function AnchorSpace:pageSize()
    return self.screen:getWidth(), self.screen:getHeight()
end

return Anchor
