--[[
Lasting checks of toolbar.lua, notes_list.lua and export.lua. Runs inside
KOReader (see ui_e2e.sh and uitest.koplugin): gestures go in through
UIManager, ink through the bench backend, results are read from Screen.bb and
from the files written.
]]
local scenario, name = os.getenv("UITEST"), os.getenv("UITEST_NAME")
local out_dir = os.getenv("UITEST_OUT")

local Blitbuffer = require("ffi/blitbuffer")
local Event = require("ui/event")
local Geom = require("ui/geometry")
local Screen = require("device").screen
local UIManager = require("ui/uimanager")
local lfs = require("libs/libkoreader-lfs")
local time = require("ui/time")
local util = require("util")

local log = io.open(out_dir .. "/result.txt", "a")
local running, ui, plug, bar, Bench
local checks, failures = 0, 0

local function say(fmt, ...)
    log:write(fmt:format(...), "\n")
    log:flush()
end
local function check(ok, what, ...)
    checks = checks + 1
    if not ok then failures = failures + 1 end
    local extra = {}
    for i = 1, select("#", ...) do extra[i] = tostring((select(i, ...))) end
    say("%s %s: %s %s", ok and "ok    " or "FAILED", scenario, what, table.concat(extra, " "))
    return ok
end
local function resume()
    local ok, err = coroutine.resume(running)
    if not ok then
        check(false, "crashed", debug.traceback(running, tostring(err)))
        say("%s: %d checks, %d failed", scenario, checks, failures)
        os.exit(1)
    end
end
local function wait(s)
    UIManager:scheduleIn(s, resume)
    coroutine.yield()
end
local function waitFor(f, limit)
    for _i = 1, (limit or 30) * 10 do
        if f() then return true end
        wait(0.1)
    end
    return false
end
local function event(...)
    ui:handleEvent(Event:new(...))
    wait(0.3)
end

-- Windows ---------------------------------------------------------------------

local function top()
    local stack = UIManager._window_stack
    for i = #stack, 1, -1 do
        if not stack[i].widget.toast then return stack[i].widget end
    end
end
local function closeAll()
    for i = #UIManager._window_stack, 1, -1 do
        local w = UIManager._window_stack[i] and UIManager._window_stack[i].widget
        if w and w ~= ui then UIManager:close(w) end
    end
    wait(0.2)
end
local function gesture(ges, x, y, more)
    local ev = { ges = ges, pos = Geom:new{ x = math.floor(x), y = math.floor(y), w = 0, h = 0 }, time = time.now() }
    for k, v in pairs(more or {}) do ev[k] = v end
    UIManager:sendEvent(Event:new("Gesture", ev))
end
local function tapAt(r)
    gesture("tap", r.x + r.w / 2, r.y + r.h / 2)
    wait(0.35)
end
local function cell(id)
    for _i, c in ipairs(bar:layout().cells) do if c.id == id then return c.box end end
end
local function press(id) tapAt(cell(id)) end

-- All texts of a widget tree -> { text = widget }
local function texts(w, found, seen)
    found, seen = found or {}, seen or {}
    if type(w) ~= "table" or seen[w] then return found end
    seen[w] = true
    if type(w.text) == "string" and (w.callback or w.dimen) and not found[w.text] then found[w.text] = w end
    for _i, child in ipairs(w) do texts(child, found, seen) end
    return found
end
local function tapText(text)
    for t, w in pairs(texts(top())) do
        if t:find(text, 1, true) and w.dimen then
            tapAt(w.dimen)
            return true
        end
    end
    check(false, "button missing", text)
end

-- Pixels ----------------------------------------------------------------------

local function repaint()
    UIManager:setDirty(ui, "ui")
    UIManager:forceRePaint()
end
local function shot(what)
    UIManager:forceRePaint()
    Screen.bb:writePNG(("%s/shots/%s_%s_%s.png"):format(out_dir, scenario, name, what))
end
local function gray(bb, x, y) return bb:getPixel(x, y):getColor8().a end
-- Pixels of a that differ from b, in rect r
local function differ(a, b, r)
    local n = 0
    for y = r.y, r.y + r.h - 1 do
        for x = r.x, r.x + r.w - 1 do
            if gray(a, x, y) ~= gray(b, x, y) then n = n + 1 end
        end
    end
    return n
end
local function full() return { x = 0, y = 0, w = Screen:getWidth(), h = Screen:getHeight() } end
-- What is on screen must be what a full repaint gives
local function stale()
    UIManager:forceRePaint()
    local a = Screen.bb:copy()
    repaint()
    local n = differ(a, Screen.bb, full())
    a:free()
    return n
end
local function selected(id)
    local b = cell(id)
    return gray(Screen.bb, b.x + math.floor(b.w * 0.12), b.y + math.floor(b.h * 0.12)) < 30
end

-- Ink -------------------------------------------------------------------------

local function line(x0, y0, x1, y1, pr0, pr1)
    local p = {}
    for i = 0, 20 do
        local k, j = i / 20, #p
        p[j + 1], p[j + 2], p[j + 3] = x0 + (x1 - x0) * k, y0 + (y1 - y0) * k, (pr0 or 0.4) + ((pr1 or 0.4) - (pr0 or 0.4)) * k
    end
    return p
end
local function write(pts)
    Bench.state = "down"
    Bench.push({ w = 5, p = pts })
    wait(0.3)
    Bench.state = "away"
    wait(0.9)
end
local function strokes()
    local n = 0
    for _i, e in ipairs(plug:getInkPages()) do n = n + e.count end
    return n
end

local S = {}

-- Toolbar ---------------------------------------------------------------------

local function inside(r)
    return r.x >= 0 and r.y >= 0 and r.x + r.w <= Screen:getWidth() and r.y + r.h <= Screen:getHeight()
end
local function excluded(r)
    for _i, e in ipairs(Bench.exclude or {}) do
        if e.x == r.x and e.y == r.y and e.w == r.w and e.h == r.h then return true end
    end
    return false
end

local function everyEdge(orientation)
    for _i, edge in ipairs({ "left", "right", "top", "bottom" }) do
        bar:change({ edge = edge, open = false })
        wait(0.3)
        check(inside(bar:rect()) and excluded(bar:rect()), orientation .. " " .. edge .. ": handle on screen, no ink there")
        shot(orientation .. "_" .. edge .. "_closed")
        tapAt(bar:rect())
        check(bar.cfg.open and inside(bar:rect()) and excluded(bar:rect()), orientation .. " " .. edge .. ": tap opens the bar")
        check(stale() == 0, orientation .. " " .. edge .. ": painted right")
        shot(orientation .. "_" .. edge .. "_open")
        press("pen")
        if top() == ui then press("pen") end
        check(top() ~= ui and inside(top().movable.dimen), orientation .. " " .. edge .. ": options fit on screen")
        shot(orientation .. "_" .. edge .. "_options")
        closeAll()
        press("fold")
        check(not bar.cfg.open, orientation .. " " .. edge .. ": bar closes")
    end
end

function S.bar()
    check(bar and not bar.cfg.open and bar.cfg.show and bar.cfg.edge == "left", "starts as a handle at the left edge")
    check(waitFor(function() return plug.is_drawing_active end, 5), "inking")
    everyEdge("portrait")

    -- State shown by the bar
    bar:change({ edge = "right", open = true })
    wait(0.3)
    for _i, id in ipairs({ "highlighter", "eraser", "lasso", "pen" }) do
        press(id)
        check(plug:getToolState().tool == id and selected(id), "tap selects " .. id)
        check(stale() == 0, id .. ": screen up to date")
    end
    check(not selected("eraser"), "only one selected")
    local c = bar:rect()
    check(plug:isFreeForTouch(c.x + c.w / 2, c.y + c.h / 2) and not plug:isFreeForTouch(c.x - 200, c.y + c.h / 2),
        "pen taps reach the bar, and only the bar")

    -- Options
    press("pen")
    tapText("Pencil")
    check(plug:getToolState().kind == "p", "pencil chosen")
    check(top() ~= ui, "options stay open")
    tapText("Bold")
    check(plug:getToolState().width == 7, "width chosen", plug:getToolState().width)
    tapText("Dark gray")
    check(plug:getToolState().color == 0x55, "gray chosen")
    shot("options_pen")
    tapText("Fountain")
    closeAll()
    press("highlighter")
    press("highlighter")
    tapText("Wide")
    check(plug:getToolState().width == 60, "highlighter width")
    shot("options_highlighter")
    closeAll()
    press("eraser")
    press("eraser")
    tapText("Only the part")
    tapText("Highlighter only")
    check(plug:getToolState().part == true and plug:getToolState().hl_only == true, "eraser options")
    shot("options_eraser")
    tapText("Whole strokes")
    tapText("All ink")
    closeAll()
    press("pen")

    -- Writing: nothing is refreshed before the pen rests
    local w, h = Screen:getWidth(), Screen:getHeight()
    local n0 = strokes()
    local refreshes, orig = 0, UIManager.setDirty
    Bench.state = "down"
    Bench.push({ w = 5, p = line(w * 0.3, h * 0.4, w * 0.6, h * 0.45) })
    wait(0.3)
    UIManager.setDirty = function(this, ...) refreshes = refreshes + 1 return orig(this, ...) end
    plug.ui:handleEvent(Event:new("BooxPenHistoryChanged"))
    plug.ui:handleEvent(Event:new("BooxPenToolChanged"))
    wait(2.5)
    UIManager.setDirty = orig
    check(refreshes == 0, "no refresh while the pen writes", refreshes)
    Bench.state = "away"
    wait(3)
    check(strokes() == n0 + 1, "stroke stored")
    check(bar.state.can_undo, "undo offered after writing")
    check(stale() == 0, "bar up to date after writing")
    shot("written")
    press("undo")
    check(strokes() == n0 and bar.state.can_redo, "undo")
    press("redo")
    check(strokes() == n0 + 1, "redo")
    -- Ink running under the bar
    local r = bar:rect()
    write(line(r.x - 200, r.y + r.h / 2, r.x + r.w - 3, r.y + r.h / 2))
    check(stale() == 0, "ink stays under the bar")
    shot("ink_under_bar")
    plug:undo()
    wait(0.5)
    closeAll() -- the toast
    check(stale() == 0, "erased under the bar")

    -- Swipe that begins on the bar turns no page, one beside it does
    local page = plug:getCurrentPageNumber()
    gesture("swipe", r.x + 5, r.y + r.h / 2, { direction = "west", distance = 400,
        end_pos = Geom:new{ x = r.x - 400, y = r.y, w = 0, h = 0 } })
    wait(0.5)
    check(plug:getCurrentPageNumber() == page, "bar swallows a swipe")
    gesture("tap", w * 0.8, h * 0.8)
    wait(0.8)
    check(plug:getCurrentPageNumber() == page + 1, "tap beside the bar turns the page")
    check(stale() == 0 and selected("pen"), "bar there after a page turn")
    event("GotoPage", page)

    -- Not in pictures of the page
    local bb = Blitbuffer.new(w, h, Screen.bb:getType())
    ui.view:paintTo(bb, 0, 0)
    check(differ(bb, Screen.bb, r) > 1000, "bar is not in page pictures")
    bb:free()

    -- KOReader's menu lies above it
    event("ShowMenu")
    wait(0.5)
    check(top() ~= ui, "menu open")
    shot("menu_over")
    local before = Screen.bb:copy()
    plug:setTool("eraser")
    wait(1.5)
    check(differ(before, Screen.bb, r) == 0, "bar does not paint over the menu")
    before:free()
    event("CloseReaderMenu") -- or it comes back with the rotation
    closeAll()
    wait(0.5)
    check(selected("eraser") and stale() == 0, "bar follows after the menu closed")
    press("pen")

    -- More
    press("more")
    shot("more")
    tapText("Hide ink")
    check(not plug.show_annotations and not selected("pen"), "ink hidden")
    shot("ink_hidden")
    press("pen")
    check(plug.show_annotations and plug.is_drawing_active and selected("pen"), "tapping the pen shows ink and writes")
    press("more")
    tapText("Pen off")
    check(not plug.is_drawing_active and not selected("pen"), "pen off")
    press("lasso")
    check(plug.is_drawing_active and selected("lasso"), "tool turns the pen on")
    press("pen")
    plug:setDrawingMode(false, true)
    wait(0.5)
    check(not selected("pen"), "bar follows the pen turned off elsewhere")
    plug:setDrawingMode(true, true)
    wait(0.5)
    check(selected("pen"), "and on")
    press("more")
    tapText("Clear this page")
    check(strokes() == n0, "page cleared")
    closeAll()
    press("undo")
    check(strokes() == n0 + 1, "clear undone")
    closeAll()
    press("notes")
    check(top().name == "boox_pen_notes", "notes list opens")
    closeAll()

    -- Position by hold, never show
    local f = cell("fold")
    gesture("hold", f.x + 9, f.y + 9)
    wait(0.3)
    gesture("hold_release", f.x + 9, f.y + 9)
    wait(0.3)
    check(top() ~= ui, "hold on the handle asks for the position")
    shot("position")
    tapText("Left edge")
    check(bar.cfg.edge == "left" and bar:rect().x < 50 and stale() == 0, "moved to the left")
    bar:change({ show = false })
    wait(0.4)
    check(bar:rect() == nil and #Bench.exclude == 2 and stale() == 0, "never shown")
    bar:change({ show = true, edge = "right" })
    wait(0.3)

    -- Rotation
    event("SetRotationMode", 1)
    wait(1)
    check(Screen:getWidth() > Screen:getHeight(), "landscape")
    check(inside(bar:rect()) and excluded(bar:rect()) and stale() == 0, "bar follows the rotation")
    everyEdge("landscape")
    event("SetRotationMode", 0)
    wait(1)
    check(inside(bar:rect()) and excluded(bar:rect()) and stale() == 0, "and back")
    check(G_reader_settings:readSetting("boox_pen_toolbar").edge == "bottom", "position remembered")
end

-- Notes list --------------------------------------------------------------------

function S.list()
    waitFor(function() return plug.is_drawing_active end, 5)
    local NotesList = require("notes_list")
    NotesList:show(plug)
    wait(0.3)
    check(top() ~= ui and top().name ~= "boox_pen_notes", "without ink: a message")
    shot("0")
    closeAll()
    local w, h = Screen:getWidth(), Screen:getHeight()
    event("GotoPage", 3)
    write(line(w * 0.2, h * 0.3, w * 0.7, h * 0.35))
    write(line(w * 0.2, h * 0.5, w * 0.7, h * 0.55, 0.1, 1))
    local list = NotesList:show(plug)
    wait(4)
    check(#list.item_table == 1 and list.item_table[1].count == 2, "one page")
    shot("1")
    closeAll()
    for _i, p in ipairs({ 5, 6, 7 }) do
        event("GotoPage", p)
        write(line(w * 0.2, h * (0.1 * p - 0.2), w * 0.8, h * (0.1 * p - 0.1)))
    end
    list = NotesList:show(plug)
    wait(5)
    check(#list.item_table == 4, "four pages", #list.item_table)
    shot("4")
    -- Hold, tap
    local row = list.item_group[1]
    gesture("hold", row.dimen.x + row.dimen.w / 2, row.dimen.y + row.dimen.h / 2)
    wait(0.3)
    gesture("hold_release", row.dimen.x + row.dimen.w / 2, row.dimen.y + row.dimen.h / 2)
    wait(0.3)
    check(top() ~= list, "hold offers more")
    shot("hold")
    UIManager:close(top())
    wait(0.2)
    tapAt(list.item_group[1].dimen)
    wait(0.5)
    check(top() == ui and plug:getCurrentPageNumber() == 3, "tap goes to the page", plug:getCurrentPageNumber())
    check(stale() == 0, "reader clean after the list")
end

function S.list200()
    waitFor(function() return plug.is_drawing_active end, 5)
    local added = {}
    for p = 1, 200 do
        for k = 1, 20 do
            local s = plug.space:place(line(200, 200 + 60 * k, 300 + 5 * p, 300 + 60 * k), { w = 5 })
            s._k = tostring(p)
            added[#added + 1] = s
        end
    end
    plug.storage:edit(nil, added)
    plug:invalidateInk()
    event("GotoPage", 120)
    local t = time.now()
    local list = require("notes_list"):show(plug)
    UIManager:forceRePaint()
    local ms = time.to_ms(time.now() - t)
    check(#list.item_table == 200, "200 pages")
    check(ms < 1000, "opens fast", ms, "ms")
    shot("ink_only")
    local on_page = false
    for _i, r in ipairs(list.item_group) do on_page = on_page or r.entry.page == 120 end
    check(on_page, "opens at the reader's page")
    wait(5)
    shot("thumbs")
    local n = list.page
    list:onNextPage()
    wait(0.2)
    list:onNextPage()
    wait(3)
    check(list.page == n + 2, "paging")
    shot("next")
    event("SetRotationMode", 1)
    wait(1)
    closeAll()
    list = require("notes_list"):show(plug)
    wait(4)
    shot("landscape")
    closeAll()
    event("SetRotationMode", 0)
    wait(0.5)
end

-- Export ------------------------------------------------------------------------

-- finish() of an export -> waits for it
local function run(f)
    local res
    f(function(...) res = { ... } end)
    check(waitFor(function() return res end, 90), "export ends")
    wait(0.3)
    return unpack(res or {})
end

local function units()
    local Export = require("export")
    -- Pieces of a stroke meet, and cover it
    local p = {}
    for i = 0, 50 do p[#p + 1], p[#p + 2], p[#p + 3] = i * 4, 100, i / 50 end
    local runs = Export.inkRuns({ { w = 2, u = 1, p = p } }, 1)
    local ends, starts, n = {}, {}, 0
    for _i, r in ipairs(runs) do
        for _j, s in ipairs(r.strokes) do
            n = n + 1
            starts[s[1].x], ends[s[#s].x] = true, true
        end
    end
    local joined = starts[0] and ends[200]
    for x in pairs(starts) do joined = joined and (x == 0 or ends[x]) end
    check(#runs > 2 and joined, "stroke cut by width without gaps", #runs, "widths,", n, "pieces")
    local dot = Export.inkRuns({ { w = 2, u = 1, p = { 5, 5, 0.5, 5, 5, 0.5 } } }, 1)
    check(#dot == 1 and #dot[1].strokes[1] == 2, "a dot stays")
    local two = Export.inkRuns({ { w = 2, u = 1, p = { 1, 1, 1, 9, 9, 1 } },
        { w = 9, t = "h", c = 0xCC, u = 1, p = { 1, 1, 1, 9, 9, 1 } } }, 1)
    check(two[1].hl and not two[2].hl, "highlighter below")
    -- Existing copies
    local dir = out_dir .. "/names_" .. name
    util.makePath(dir)
    check(Export.pdfTarget(dir, "a", nil) == dir .. "/a (ink).pdf", "free name")
    util.writeToFile("foreign", dir .. "/a (ink).pdf")
    check(Export.pdfTarget(dir, "a", nil) == dir .. "/a (ink 2).pdf", "foreign file is kept")
    local a = lfs.attributes(dir .. "/a (ink).pdf")
    check(Export.pdfTarget(dir, "a", { name = "a (ink).pdf", size = a.size, mtime = a.modification }) == dir .. "/a (ink).pdf",
        "own copy is replaced")
    check(Export.pdfTarget(dir, "a", { name = "a (ink).pdf", size = a.size + 1, mtime = a.modification }) == dir .. "/a (ink 2).pdf",
        "own copy changed by others is kept")
    -- Folder that cannot be written
    local d = Export.place("/proc/x/Some book.pdf")
    check(d:find("boox_pen_export", 1, true) and lfs.attributes(d, "mode") == "directory", "fallback folder", d)
end

local function partial(dir)
    for f in lfs.dir(dir) do if f:find("%.part$") then return true end end
    return false
end

function S.export()
    waitFor(function() return plug.is_drawing_active end, 5)
    units()
    local Export = require("export")
    local file = ui.document.file
    local size = lfs.attributes(file, "size")
    local dir = file:match("^(.*)/")
    local w, h = Screen:getWidth(), Screen:getHeight()
    event("GotoPage", 3)
    write(line(w * 0.2, h * 0.3, w * 0.7, h * 0.4, 0.05, 1))
    plug:setTool("highlighter")
    write(line(w * 0.2, h * 0.5, w * 0.7, h * 0.5))
    write(line(w * 0.45, h * 0.42, w * 0.45, h * 0.58))
    plug:setTool("pen", { kind = "p" })
    write(line(w * 0.2, h * 0.6, w * 0.7, h * 0.65))
    plug:setTool("pen", { kind = "f" })
    event("GotoPage", 5)
    write(line(w * 0.3, h * 0.2, w * 0.6, h * 0.7))
    event("GotoPage", 3)
    shot("screen_page3")

    local here = Screen.bb:copy()
    local done, folder = run(function(cb) Export:currentPage(plug, cb) end)
    check(done == 1 and lfs.attributes(folder .. "/page 003.png", "size") > 5000, "image of this page", folder)
    shot("message")
    closeAll()
    event("GotoPage", 4)
    done = run(function(cb) Export:allPages(plug, cb) end)
    closeAll()
    check(done == 2 and lfs.attributes(folder .. "/page 005.png"), "images of all pages")
    check(plug:getCurrentPageNumber() == 4 and stale() == 0, "reader stays where it is")
    check(not partial(folder), "no partial files")
    -- The picture is the page as on screen, without the bar
    local img = require("ui/renderimage"):renderImageFile(folder .. "/page 003.png", false)
    check(img ~= nil, "image opens", img and img:getWidth(), img and img:getHeight())
    if img and plug.anchored_mode then
        local r = { x = math.floor(w * 0.15), y = math.floor(h * 0.25), w = math.floor(w * 0.6), h = math.floor(h * 0.45) }
        local n = differ(img, here, r)
        check(n < r.w * r.h * 0.002, "same as the screen", n, "px differ")
    end
    if img then img:free() end
    here:free()

    local ok, path = run(function(cb) Export:textIndex(plug, cb) end)
    closeAll()
    local text = util.readFromFile(path, "rb") or ""
    say("%s", text)
    check(ok and text:find("Page 3", 1, true) and text:find("Page 5", 1, true), "text list", path)
    local _ok, again = run(function(cb) Export:textIndex(plug, cb) end)
    closeAll()
    check(again == path, "own text list is replaced")

    -- Stopped by a tap
    local result
    Export:allPages(plug, function(n) result = n end)
    wait(0.15)
    for _i = 1, 5 do
        if result then break end
        gesture("tap", w / 2, h / 2)
        wait(0.2)
    end
    check(waitFor(function() return result end, 20) and result < 2, "a tap stops it", result)
    wait(1.5)
    closeAll()
    check(not partial(folder), "nothing partial left")

    check(Export.isPdf(plug) == (file:match("pdf$") ~= nil), "PDF copy only for PDFs")
    if Export.isPdf(plug) then
        local pok, copy = run(function(cb) Export:pdfCopy(plug, cb) end)
        shot("pdf_message")
        closeAll()
        check(pok and lfs.attributes(copy, "size") > size, "PDF copy", copy, lfs.attributes(copy or "", "size"), "from", size)
        local _pok, second = run(function(cb) Export:pdfCopy(plug, cb) end)
        closeAll()
        check(second == copy, "replaces its own copy")
        check(not partial(dir), "no partial PDF")
    end
    check(lfs.attributes(file, "size") == size, "book untouched")
    Export:showDialog(plug)
    wait(0.3)
    shot("dialog")
    closeAll()
end

-- Start -------------------------------------------------------------------------

return function(the_ui)
    ui = the_ui
    UIManager:scheduleIn(0.5, function()
        plug, Bench = ui.boox_pen, require("backends/bench")
        bar = plug and plug.toolbar
        running = coroutine.create(function()
            check(plug and plug.storage and bar, "plugin with its parts is running")
            wait(1.5)
            closeAll()
            S[scenario]()
            ui:onClose()
            check(plug.toolbar == nil and rawget(plug, "onPaintPage") == nil, "bar goes with the book")
            say("%s: %d checks, %d failed", scenario, checks, failures)
            wait(0.2)
            UIManager:quit(0)
        end)
        resume()
    end)
end
