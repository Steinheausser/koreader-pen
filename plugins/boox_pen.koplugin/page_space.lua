--[[
Ink on paged documents (PDF, DjVu, CBZ): strokes are kept in native page units
(page size at zoom 1) and follow the page through zoom, crop, pan, scrolling
and screen size.

ReaderView draws a page with its (already scaled and cropped) `visible_area`
at `offset`, so a page point v is on screen at

    offset - visible_area + v * zoom

The view is read here directly: ReaderView:pageToScreenTransform returns nil
for anything outside the visible area, which ink may well reach into.

PageSpace and AnchorSpace (anchor.lua) have the same methods; main.lua uses
whichever fits the document:
    visible()             items { stroke=, tx= } to draw in the current view
    place(px, attrs, opts) stroke for screen px points, ready for storage
    viewKey()             changes whenever visible() places ink elsewhere
    blocked()             reason why there can be no ink now, or nil
]]

local Renderer = require("renderer")

local PageSpace = {}
PageSpace.__index = PageSpace

local EMPTY = {}

function PageSpace.new(ui, storage, screen)
    return setmetatable({ ui = ui, view = ui.view, storage = storage, screen = screen }, PageSpace)
end

local function round(v, scale)
    return math.floor(v * scale + 0.5) / scale
end

-- Reflowed pages (KOpt text wrap) are new bitmaps without any mapping back
function PageSpace:blocked()
    local doc = self.ui.document
    local conf = doc and doc.configurable
    if conf and conf.text_wrap == 1 then return "reflow" end
    return nil
end

local function makeView(page, state, area, top, bottom)
    local zoom = tonumber(state.zoom)
    if not (page and zoom and zoom > 0 and area and state.offset) then return nil end
    -- The pages themselves are never rotated by KOReader (only the screen is)
    if (state.rotation or 0) ~= 0 then return nil end
    return {
        page = page,
        top = top,
        bottom = bottom,
        tx = {
            sx = zoom, sy = zoom, ws = zoom,
            ox = state.offset.x - area.x,
            oy = top + state.offset.y - area.y,
        },
    }
end

-- Pages on screen, top to bottom: { page, tx, top, bottom } (screen rows)
function PageSpace:views()
    local out = {}
    if self:blocked() then return out end
    local view = self.view
    if view.page_scroll then
        local y = 0
        local gap = view.page_gap and view.page_gap.height or 0
        for _, state in ipairs(view.page_states or EMPTY) do
            local h = state.visible_area and state.visible_area.h or 0
            out[#out + 1] = makeView(state.page, state, state.visible_area, y, y + h)
            y = y + h + gap
        end
    else
        out[1] = makeView(view.state.page, view.state, view.visible_area, 0, self.screen:getHeight())
    end
    return out
end

-- The page a screen row belongs to; gaps and the space around count for the
-- nearest page.
function PageSpace:viewAt(y)
    local best, best_d
    for _, v in ipairs(self:views()) do
        local d = y < v.top and v.top - y or y >= v.bottom and y - v.bottom or 0
        if not best or d < best_d then best, best_d = v, d end
    end
    return best
end

function PageSpace:currentPage()
    return self.view.state.page
end

function PageSpace:viewKey()
    local parts = { self.screen:getWidth(), self.screen:getHeight(), self:currentPage() or "?", self:blocked() or "" }
    for _, v in ipairs(self:views()) do
        parts[#parts + 1] = string.format("%s:%.5f:%.2f:%.2f", v.page, v.tx.sx, v.tx.ox, v.tx.oy)
    end
    return table.concat(parts, "|")
end

function PageSpace:visible()
    local out = {}
    local screen_w, screen_h = self.screen:getWidth(), self.screen:getHeight()
    for _, v in ipairs(self:views()) do
        for _, s in ipairs(self.storage:getStrokes(v.page)) do
            if s.u then
                -- Not what lies completely in a margin cropped away: in scroll
                -- mode it would land on the neighbour page
                local b = Renderer.screenBox(s, v.tx)
                if b[4] >= v.top and b[2] <= v.bottom and b[3] >= 0 and b[1] <= screen_w then
                    out[#out + 1] = { stroke = s, tx = v.tx }
                end
            elseif v.page == self:currentPage() then
                out[#out + 1] = { stroke = s, tx = Renderer.screenTransform(screen_w, screen_h) }
            end
        end
    end
    return out
end

-- Strokes still in screen units on the pages in view, to be converted
function PageSpace:legacy()
    local out = {}
    if self:blocked() then return out end
    for _, s in ipairs(self.storage:getStrokes(self:currentPage())) do
        if not s.u then out[#out + 1] = s end
    end
    return out
end

-- attrs = { w = px, c =, t =, m = }. opts.group: a table shared by strokes
-- that must stay on one page. Returns the stroke and its transform, or nil.
function PageSpace:place(px, attrs, opts)
    local group = opts and opts.group
    local v = group and group.view
    if not v then
        v = self:viewAt(opts and opts.y or px[2])
        if not v then return nil end
        if group then group.view = v end
    end
    local tx, p = v.tx, {}
    for j = 1, #px - 2, 3 do
        p[j] = round((px[j] - tx.ox) / tx.sx, 100)
        p[j + 1] = round((px[j + 1] - tx.oy) / tx.sy, 100)
        p[j + 2] = px[j + 2]
    end
    return {
        w = round(attrs.w / tx.ws, 1000), c = attrs.c, t = attrs.t, m = attrs.m,
        u = 1, p = p, _k = tostring(v.page),
    }, tx
end

-- Items of one page for drawing it elsewhere (thumbnail, export). `transform`
-- = { zoom, ox, oy }: native page units to px of the target.
function PageSpace:pageItems(page, transform)
    local out = {}
    local tx = {
        sx = transform.zoom, sy = transform.zoom, ws = transform.zoom,
        ox = transform.ox or 0, oy = transform.oy or 0,
    }
    for _, s in ipairs(self.storage:getStrokes(page)) do
        if s.u then out[#out + 1] = { stroke = s, tx = tx } end
    end
    return out
end

-- Native size of a page: w, h
function PageSpace:pageSize(page)
    local ok, dim = pcall(self.ui.document.getNativePageDimensions, self.ui.document, page)
    if ok and dim and dim.w and dim.w > 0 then return dim.w, dim.h end
    return nil
end

return PageSpace
