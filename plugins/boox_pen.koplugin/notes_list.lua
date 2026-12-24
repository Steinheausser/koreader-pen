--[[
List of the pages with handwriting: thumbnail, page, chapter, date, number of
strokes. Tap goes there, hold offers more.

A Menu with rows of its own. Only the rows on screen are made. Each shows its
ink alone at first (renderInkTo, a few ms); the thumbnails of the whole pages
come from KOReader's thumbnail service (as in its page browser), which draws
them in a subprocess, through the reader's own painting, so with the ink. They
are put in together, for one refresh instead of one per row.
]]

local Blitbuffer = require("ffi/blitbuffer")
local Device = require("device")
local Font = require("ui/font")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local InputContainer = require("ui/widget/container/inputcontainer")
local LeftContainer = require("ui/widget/container/leftcontainer")
local LineWidget = require("ui/widget/linewidget")
local Menu = require("ui/widget/menu")
local Size = require("ui/size")
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")
local Widget = require("ui/widget/widget")
local datetime = require("datetime")
local logger = require("logger")
local _ = require("gettext")
local N_ = _.ngettext
local T = require("ffi/util").template

local Screen = Device.screen

local BATCH = "boox_pen_notes"

-- Picture in a thin frame ------------------------------------------------------

local Thumb = Widget:extend{ w = 0, h = 0, bb = nil }

function Thumb:getSize() return Geom:new{ w = self.w, h = self.h } end

function Thumb:paintTo(bb, x, y)
    local b = self.bb
    local w, h = self.w, self.h
    if b then
        w, h = math.min(w, b:getWidth()), math.min(h, b:getHeight())
        x, y = x + math.floor((self.w - w) / 2), y + math.floor((self.h - h) / 2)
        bb:blitFrom(b, x, y, 0, 0, w, h)
    end
    bb:paintBorder(x, y, w, h, Size.border.thin, Blitbuffer.COLOR_DARK_GRAY)
end

function Thumb:free()
    if self.bb then self.bb:free() end
    self.bb = nil
end

-- Row --------------------------------------------------------------------------

local Row = InputContainer:extend{ entry = nil, menu = nil, dimen = nil }

function Row:init()
    local e, d = self.entry, self.dimen
    local pad = Size.padding.large
    self.thumb = Thumb:new{ w = self.menu.thumb_w, h = self.menu.thumb_h }
    local text_w = d.w - self.thumb.w - 2 * Size.padding.fullscreen - 2 * pad
    local function line(text, face, size, bold, color)
        return TextWidget:new{
            text = text, face = Font:getFace(face, size), bold = bold, max_width = text_w, fgcolor = color,
        }
    end
    local strokes = T(N_("1 stroke", "%1 strokes", e.count), e.count)
    local date = e.last_modified and datetime.secondsToDateTime(e.last_modified, nil, true)
    local texts = VerticalGroup:new{
        align = "left",
        line(e.here and T(_("Page %1, open now"), e.page) or T(_("Page %1"), e.page), "smallinfofontbold", 22),
    }
    if e.chapter and e.chapter ~= "" then
        table.insert(texts, VerticalSpan:new{ width = Size.span.vertical_default })
        table.insert(texts, line(e.chapter, "smallinfofont", 20))
    end
    table.insert(texts, VerticalSpan:new{ width = Size.span.vertical_default })
    table.insert(texts, line(date and date .. "  ·  " .. strokes or strokes, "smallinfofont", 17, false, Blitbuffer.COLOR_BLACK))
    self[1] = FrameContainer:new{
        bordersize = 0, margin = 0, padding = 0,
        background = Blitbuffer.COLOR_WHITE,
        VerticalGroup:new{
            LeftContainer:new{
                dimen = Geom:new{ w = d.w, h = d.h - Size.line.medium },
                HorizontalGroup:new{
                    HorizontalSpan:new{ width = Size.padding.fullscreen },
                    self.thumb,
                    HorizontalSpan:new{ width = 2 * pad },
                    texts,
                },
            },
            LineWidget:new{
                background = Blitbuffer.COLOR_DARK_GRAY,
                dimen = Geom:new{ w = d.w, h = Size.line.medium },
            },
        },
    }
    self.ges_events = {
        TapSelect = { GestureRange:new{ ges = "tap", range = self.dimen } },
        HoldSelect = { GestureRange:new{ ges = "hold", range = self.dimen } },
    }
end

function Row:onTapSelect()
    self.menu:onMenuSelect(self.entry)
    return true
end

function Row:onHoldSelect()
    self.menu:onMenuHold(self.entry)
    return true
end

-- For devices with keys
function Row:onFocus()
    self[1].invert = true
    return true
end
function Row:onUnfocus()
    self[1].invert = false
    return true
end

-- List -------------------------------------------------------------------------

local List = Menu:extend{
    name = "boox_pen_notes",
    is_borderless = true,
    is_popout = false,
    covers_fullscreen = true,
    title_bar_left_icon = "appbar.menu",
    is_enable_shortcut = false,
    plugin = nil,
}

function List:init()
    self.items_per_page = math.max(2, math.floor(Screen:getHeight() / Screen:scaleBySize(125)))
    Menu.init(self)
end

-- Page shape: the screen's for reflowable books, else that of the page
function List:setThumbSize()
    local h = self.item_dimen.h - 2 * Size.padding.default - Size.line.medium
    self.thumb_h = h
    self.thumb_w = math.floor(h * math.min(1, Screen:getWidth() / Screen:getHeight()))
    if Screen:getWidth() > Screen:getHeight() then
        self.thumb_w = math.floor(h * (self.plugin.anchored_mode and Screen:getWidth() / Screen:getHeight() or 0.75))
    end
end

-- The ink alone, right now
local function inkOnly(plugin, page, w, h)
    local bb = Blitbuffer.new(w, h, Blitbuffer.TYPE_BB8)
    bb:fill(Blitbuffer.COLOR_WHITE)
    local ok, err = pcall(plugin.renderInkTo, plugin, bb, page)
    if not ok then logger.warn("BooxPen: thumbnail:", err) end
    return bb
end

-- Menu:updateItems with our rows
function List:updateItems(select_number, no_recalculate_dimen)
    self:cancelThumbs()
    self.layout = {}
    self.item_group:clear()
    self.page_info:resetLayout()
    self.return_button:resetLayout()
    self.content_group:resetLayout()
    self:_recalculateDimen(no_recalculate_dimen)
    self:setThumbSize()

    local rows = {}
    for i = (self.page - 1) * self.perpage + 1, math.min(self.page * self.perpage, #self.item_table) do
        local item = self.item_table[i]
        item.idx = i
        local row = Row:new{ entry = item, menu = self, dimen = self.item_dimen:copy() }
        rows[#rows + 1] = row
        table.insert(self.item_group, row)
        table.insert(self.layout, { row })
    end
    self:updatePageInfo(select_number)
    self:mergeTitleBarIntoLayout()
    self:fillThumbs(rows)
    UIManager:setDirty(self.show_parent, function() return "ui", self.dimen end)
end

function List:cancelThumbs()
    self.batch = (self.batch or 0) + 1
    local service = self.plugin.ui.thumbnail
    if service and service.thumbnails_requests then service:cancelPageThumbnailRequests(BATCH) end
end

function List:fillThumbs(rows)
    local plugin, batch = self.plugin, self.batch
    local service = plugin.ui.thumbnail
    local missing, fresh, asked = #rows, {}, false

    local function put(row, tile)
        missing = missing - 1
        if batch ~= self.batch then return end
        if tile and tile.bb then
            fresh[row] = tile.bb:copy() -- the service may drop its own
        end
        if missing > 0 or not asked then return end
        for r, bb in pairs(fresh) do
            r.thumb:free()
            r.thumb.bb = bb
        end
        if next(fresh) then UIManager:setDirty(self.show_parent, "ui", self.item_group.dimen or self.dimen) end
        fresh = {}
    end

    local waiting = {}
    -- Hidden ink is not in what the reader paints
    if plugin.show_annotations and service and service.thumbnails_requests and service.getPageThumbnail then
        for _i, row in ipairs(rows) do
            local ok, err = pcall(service.getPageThumbnail, service, row.entry.page, self.thumb_w, self.thumb_h, BATCH,
                function(tile) put(row, tile) end)
            if not ok then
                logger.warn("BooxPen: thumbnails:", err)
                break
            end
        end
    end
    for _i, row in ipairs(rows) do
        if fresh[row] then
            row.thumb.bb = fresh[row]
        else
            waiting[#waiting + 1] = row
            row.thumb.bb = inkOnly(plugin, row.entry.page, self.thumb_w, self.thumb_h)
        end
    end
    fresh, asked = {}, #waiting > 0
end

function List:onMenuSelect(entry)
    UIManager:close(self)
    self.plugin:gotoInkPage(entry)
    return true
end

function List:onMenuHold(entry)
    local ButtonDialog = require("ui/widget/buttondialog")
    local ok, Export = pcall(require, "export")
    local dialog
    local buttons = { {
        { text = _("Go to this page"), callback = function()
            UIManager:close(dialog)
            self:onMenuSelect(entry)
        end },
    } }
    if ok then
        table.insert(buttons, { { text = _("Export this page"), callback = function()
            UIManager:close(dialog)
            Export:pages(self.plugin, { entry })
        end } })
    end
    dialog = ButtonDialog:new{ title = T(_("Page %1"), entry.page), title_align = "center", width_factor = 0.6, buttons = buttons }
    UIManager:show(dialog)
    return true
end

function List:onLeftButtonTap()
    local ok, Export = pcall(require, "export")
    if ok then Export:showDialog(self.plugin) end
    return true
end

function List:onCloseWidget()
    self:cancelThumbs()
    self.item_group:free()
    if Menu.onCloseWidget then Menu.onCloseWidget(self) end
end

function List:onClose()
    UIManager:close(self)
    return true
end
List.onCloseAllMenus = List.onClose

-- Parts interface of main.lua --------------------------------------------------

local NotesList = {}

-- KOReader's thumbnails do not know that the ink changed
local function refreshCache(plugin)
    local service = plugin.ui.thumbnail
    local key = plugin.storage.rev .. "|" .. plugin.tools.weight .. tostring(plugin.show_annotations)
    if service and service.resetCache and plugin.thumbs_key ~= key then
        plugin.thumbs_key = key
        pcall(service.resetCache, service)
    end
end

-- Returns the list, or nil when it can only be shown later
function NotesList:show(plugin)
    if not plugin.storage then return end
    plugin:pollStrokes()
    plugin:flushPenUpRefresh(true)
    if not plugin:prepareInkPages(function() self:show(plugin) end) then return end
    local pages = plugin:getInkPages()
    if #pages == 0 then
        UIManager:show(require("ui/widget/infomessage"):new{ text = _("There is no handwriting in this book yet.") })
        return
    end
    local here = plugin:getCurrentPageNumber()
    local items, best = {}, 1
    for i, p in ipairs(pages) do
        items[i] = {
            text = tostring(p.page), page = p.page, count = p.count, last_modified = p.last_modified,
            xpointer = p.xpointer, chapter = p.chapter, here = p.page == here,
        }
        if p.page <= here then best = i end
    end
    items.current = best
    local list = List:new{
        plugin = plugin,
        title = _("Handwritten notes"),
        subtitle = T(N_("1 page", "%1 pages", #pages), #pages),
        item_table = items,
    }
    UIManager:show(list)
    return list
end

-- KOReader's own page browser shows the ink too, and must not show old ink
function NotesList:attach(plugin)
    local service = plugin.ui.thumbnail
    local orig = service and service.getPageThumbnail
    if not orig then return end
    service.getPageThumbnail = function(...)
        if plugin.storage then refreshCache(plugin) end
        return orig(...)
    end
end

function NotesList:detach(plugin)
    if plugin.ui.thumbnail then plugin.ui.thumbnail.getPageThumbnail = nil end
end

function NotesList:addToMenu(plugin, items)
    table.insert(items, {
        text = _("Handwritten notes"),
        keep_menu_open = false,
        callback = function() self:show(plugin) end,
    })
end

return NotesList
