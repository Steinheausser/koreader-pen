--[[
Tests of anchor.lua with a made-up document and a made-up clock: every lookup
in it costs 2 ms, as crengine does on a slow device. What a view shows is
compared with the previous code, which looked up all anchors of the book.

Run in KOReader's folder:  ./luajit <path>/anchor_spec.lua <plugin folder> <tests folder> <scratch folder>
]]
local plugin, tests, tmp = arg[1], arg[2], arg[3]
require("setupkoenv")
package.path = plugin .. "/?.lua;" .. package.path

local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
logger.info, logger.warn, logger.err = function() end, function() end, function() end

local Anchor = require("anchor")
local Storage = require("epub_storage")
local OldAnchor = dofile(tests .. "/fixtures/anchor_full.lua")

local checks, failures, section = 0, 0, ""
local function check(ok, what, ...)
    checks = checks + 1
    if not ok then
        failures = failures + 1
        if failures < 30 then print("FAILED", section, what, ...) end
    end
    return ok
end

local W, H = 1000, 1500
local screen = { getWidth = function() return W end, getHeight = function() return H end }
local clock = 0

-- Document: fragments of paragraphs, in lines of `line` px. o.fragments = nil: one body.
local function newDoc(o)
    local doc = { line = 40, lookups = 0, pos = 0, page = 1, fs = 30, shown = 1, mode = "page" }
    local per = o.paragraphs
    local n = (o.fragments or 1) * per
    function doc:height() return n * 2 * self.line + 60 end
    -- y, x of an xpointer. Two of three paragraphs in ten stand side by side,
    -- as in a table: y does not always grow along the document.
    function doc:where(xp)
        local f = o.fragments and tonumber(xp:match("DocFragment%[(%d+)%]")) or not o.fragments and 1
        local p = tonumber(xp:match("/p%[(%d+)%]"))
        if not f or f > (o.fragments or 1) or p and p > per then return 0, 0 end
        if o.fragments and not p then return (f - 1) * per * 2 * self.line + 60, 0 end
        if not p then return 0, 0 end
        local at = tonumber(xp:match("%.(%d+)$")) or 0
        local i = (f - 1) * per + p - 1
        if p % 10 == 5 then i = i - 1 end
        return i * 2 * self.line + 60 + math.floor(at / 50) * self.line, at % 50 * 10
    end
    function doc:getPosFromXPointer(xp)
        self.lookups = self.lookups + 1
        clock = clock + 2
        return self:where(xp)
    end
    function doc:pages() return math.ceil(self:height() / H) end
    function doc:getPageCount(internal)
        return internal and self:pages() or math.ceil(self:pages() / self.shown)
    end
    function doc:getPageFromXPointer(xp)
        clock = clock + 2
        return math.ceil((math.min(self:pages(), math.floor(self:where(xp) / H) + 1)) / self.shown)
    end
    function doc:getCurrentPage(internal)
        if internal then return (self.page - 1) * self.shown + 1 end
        return self.page
    end
    function doc:getVisiblePageCount() return self.shown end
    function doc:getVisiblePageNumberCount() return 1 end
    function doc:getCurrentPos() return self.mode == "page" and (self:getCurrentPage(true) - 1) * H or self.pos end
    function doc:getScreenPositionFromXPointer(xp)
        local y, x = self:where(xp)
        return y - self:getCurrentPos(), x
    end
    function doc:getXPointer()
        local top = self:getCurrentPos()
        local i = math.max(0, math.min(n - 1, math.floor((top - 60) / (2 * self.line))))
        return self:xp(math.floor(i / per) + 1, i % per + 1)
    end
    function doc:xp(f, p, at) -- luacheck: ignore
        return (o.fragments and "/body/DocFragment[" .. f .. "]/body" or "/FictionBook/body")
            .. "/p[" .. p .. "]/text()." .. (at or 0)
    end
    function doc:getDocumentRenderingHash() return self.line .. "/" .. self.shown end
    function doc:getFontSize() return self.fs end
    function doc:getPageMargins() return { top = 0, left = 0 } end -- luacheck: ignore
    function doc:getHeaderHeight() return 0 end -- luacheck: ignore
    function doc:getWordFromPosition(at) -- luacheck: ignore
        local i = math.max(0, math.floor((at.y + self:getCurrentPos() - 60) / (2 * self.line)))
        return { pos0 = self:xp(math.floor(i / per) + 1, i % per + 1, 7) }
    end
    if not o.no_page_starts then
        doc._document = {
            getPageStartY = function(_, p) return (p - 1) * H end,
            getPageHeight = function(_, p) return p < doc:pages() and H or doc:height() - (p - 1) * H end,
        }
    end
    return doc
end

local book_n = 0
local function newStorage(strokes, lazy)
    book_n = book_n + 1
    local dir = tmp .. "/a" .. book_n
    lfs.mkdir(dir) lfs.mkdir(dir .. "/book.sdr")
    Storage.device = 7
    Storage.LARGE_FILE = lazy and 1000 or 2 ^ 21
    local st = Storage:new(dir .. "/book.epub")
    st:edit(nil, strokes)
    st:close()
    return Storage:new(dir .. "/book.epub")
end

local function setup(o)
    local doc = newDoc(o)
    local strokes = {}
    math.randomseed(o.seed or 1)
    local frags = (o.fragments or 1) + (o.orphans and 2 or 0)
    for i = 1, o.strokes do
        -- Bursts of writing, somewhere
        local f = math.random(frags)
        local p = math.random(o.paragraphs + (o.orphans or 0))
        strokes[i] = { w = 5, c = 0, a = doc:xp(f, p, math.random(0, 99)), fs = 30, m = 1.7e9 + i,
            p = { 1, 2, 0.5, i % 100, 9, 0.6 } }
    end
    local st = newStorage(strokes, o.lazy)
    local view = { view_mode = "page", state = nil }
    local ui = { document = doc, view = view }
    local t = { doc = doc, st = st, view = view, queue = {}, found = 0, longest = 0 }
    t.space = Anchor.newSpace(ui, st, screen)
    t.space.now = function() return clock end
    t.space.schedule = function(_delay, f) t.queue[#t.queue + 1] = f end
    t.space.unschedule = function(f)
        for i = #t.queue, 1, -1 do if t.queue[i] == f then table.remove(t.queue, i) end end
    end
    t.space.on_found = function(anchors)
        t.found = t.found + 1
        check(next(anchors), "on_found names the anchors")
    end
    -- The previous code, on a plain list of the same strokes
    local all = {}
    function t.reference()
        for i = #all, 1, -1 do all[i] = nil end
        for _, s in ipairs(st:getAnchored()) do all[#all + 1] = s end
        table.sort(all, function(a, b) return a.id < b.id end)
        t.rev = (t.rev or 0) + 1
        return OldAnchor.newSpace(ui, {
            anchored_rev = t.rev, getAnchored = function()
                local copy = {}
                for i, s in ipairs(all) do copy[i] = s end
                return copy
            end,
            getStrokes = function() return {} end,
        }, screen)
    end
    -- Lets scheduled work run, up to n steps
    function t.run(n)
        local steps = 0
        while #t.queue > 0 and steps < (n or 1e6) do
            local f = table.remove(t.queue, 1)
            local t0 = clock
            f()
            t.longest = math.max(t.longest, clock - t0)
            steps = steps + 1
        end
        return steps
    end
    return t
end

local function show(items)
    local out = {}
    for i, it in ipairs(items) do
        out[i] = string.format("%.0f@%.1f,%.1f*%.3f", it.stroke.id, it.tx.ox, it.tx.oy, it.tx.sx)
    end
    return out
end
-- Same strokes at the same places; the order matters where they overlap
local function same(got, want, what)
    local a, b = show(got), show(want)
    local ordered = table.concat(a, " ") == table.concat(b, " ")
    return check(ordered, what, #a, "strokes, want", #b)
end
local function ids(items)
    local t = {}
    for _, it in ipairs(items) do t[it.stroke.id] = true end
    return t
end

local function timed(f, ...)
    local t0 = clock
    local r = f(...)
    return clock - t0, r
end

-- Every kind of view shows what the previous code shows
for _, o in ipairs({
    { name = "fragments", fragments = 20, paragraphs = 60, strokes = 1500, lazy = true, orphans = 3 },
    { name = "one body", paragraphs = 900, strokes = 1500, lazy = true, orphans = 5 },
    { name = "small book", fragments = 5, paragraphs = 30, strokes = 90 },
    { name = "no page starts", fragments = 8, paragraphs = 40, strokes = 300, no_page_starts = true },
}) do
    section = o.name
    local t = setup(o)
    local old = t.reference()
    local all_pages = {}
    for shown = 1, 2 do
        t.doc.shown = shown
        for page = 1, t.doc:getPageCount() do
            t.doc.page = page
            t.space:visible()
            t.run()
            check(not t.space:pending(), "done")
            same(t.space:visible(), old:visible(), shown .. " per screen, page " .. page)
            all_pages[page] = true
        end
        if shown == 1 then
            for page = 1, t.doc:getPageCount(), 3 do
                t.doc.page = math.random(t.doc:getPageCount())
                local tr = { zoom = 0.5, ox = 3, oy = 4 }
                if not o.no_page_starts then
                    same(t.space:pageItems(page, tr), old:pageItems(page, tr), "pageItems " .. page)
                end
            end
        end
        local _, anchors = t.st:summary()
        local wrong = 0
        for a in pairs(anchors) do
            if t.space:lookup(a).page ~= old:lookup(a).page then wrong = wrong + 1 end
        end
        check(wrong == 0, "page numbers", wrong)
    end
    t.doc.shown = 1
    t.doc.mode, t.view.view_mode = "scroll", "scroll"
    for pos = 0, t.doc:height(), 1111 do
        t.doc.pos = pos
        t.space:visible()
        t.run()
        same(t.space:visible(), old:visible(), "scrolled to " .. pos)
    end
    -- All at once, as in a forked child
    local fresh = Anchor.newSpace({ document = t.doc, view = t.view }, t.st, screen)
    t.doc.pos = 7000
    same(fresh:visible(true), old:visible(), "without later work")
end

section = "only what may be in view"
do
    local t = setup({ fragments = 100, paragraphs = 60, strokes = 12000, lazy = true })
    t.doc.page = 200
    local ms = timed(t.space.visible, t.space)
    check(ms <= 104, "first paint waits", ms)
    t.run()
    check(t.doc.lookups < 500, "lookups", t.doc.lookups)
    same(t.space:visible(), t.reference():visible(), "complete")
    t.doc.lookups = 0
    t.doc.page = 201
    ms = timed(t.space.visible, t.space)
    check(ms < 30, "next page", ms)
end

section = "huge single fragment"
do
    local t = setup({ paragraphs = 20000, strokes = 30000, lazy = true })
    t.doc.page = 500
    local ms, items = timed(t.space.visible, t.space)
    check(ms <= 84, "first paint waits", ms)
    local want = t.reference():visible()
    check(#want > 10, "ink on the page", #want)
    local lookups = t.doc.lookups
    ms = timed(t.space.visible, t.space)
    check(ms == 0 and t.doc.lookups == lookups, "not again for the same view", ms)
    local got, extra = ids(items), 0
    for id in pairs(got) do if not ids(want)[id] then extra = extra + 1 end end
    check(extra == 0 and #items > 0, "nothing wrong shown, the nearest first", #items, "of", #want)
    -- Page turn while looking
    t.run(5)
    t.doc.page = 900
    ms = timed(t.space.visible, t.space)
    check(ms <= 84, "page turned meanwhile", ms)
    check(t.space:pending(), "still looking")
    -- Writing, erasing and undo while looking
    local s = t.space:place({ 100, 100, 0.5, 150, 160, 0.5, 200, 100, 0.5 }, { w = 5, c = 0 })
    t.st:edit(nil, { s })
    ms = timed(t.space.visible, t.space)
    check(ms == 0 and ids(t.space:visible())[s.id], "new stroke at once", ms)
    local victim
    for _, it in ipairs(t.space:visible()) do if it.stroke ~= s then victim = it.stroke end end
    if check(victim, "ink to erase") then
        t.st:edit({ victim }, {})
        local before = ids(t.space:visible())
        check(not before[victim.id] and before[s.id], "erased, the rest stays")
        t.st:edit(nil, { victim })
        check(ids(t.space:visible())[victim.id], "undone")
    end
    -- An old stroke whose anchor nobody has looked up
    local late = { w = 5, c = 0, a = t.doc:xp(1, 16880, 3), fs = 30, p = { 1, 1, 0.5, 2, 2, 0.5 } }
    t.st:edit(nil, { late })
    local called = 0
    t.space:whenComplete(function() called = called + 1 end)
    check(called == 0, "waits for all ink")
    local found, steps = t.found, 0
    t.space.busy = function() steps = steps + 1 return steps < 5 end
    t.run(4)
    check(t.found == found and called == 0, "not while the pen writes")
    t.longest = 0
    t.run()
    check(called == 1, "told when complete", called)
    check(t.longest <= 42, "longest step", t.longest)
    same(t.space:visible(), t.reference():visible(), "complete")
    -- Layout change while looking
    t.doc.line, t.doc.fs = 50, 38
    t.doc.page = 700
    t.space:visible()
    t.run(3)
    check(t.space:pending(), "looking again after a change of the layout")
    t.doc.line, t.doc.fs = 44, 33
    called = 0
    t.space:whenComplete(function() called = called + 1 end)
    t.run(1)
    ms = timed(t.space.visible, t.space)
    check(ms <= 84, "layout changed meanwhile", ms)
    t.run()
    same(t.space:visible(), t.reference():visible(), "complete in the new layout")
    -- The list of pages, in steps
    t.doc.line = 45
    local steps_all, longest = 0, 0
    repeat
        local step, done = timed(t.space.resolveAll, t.space, 100)
        longest = math.max(longest, step)
        steps_all = steps_all + 1
    until done
    check(steps_all > 100 and longest <= 102, "all anchors in steps", steps_all, longest)
    lookups = t.doc.lookups
    local _, anchors = t.st:summary()
    for a in pairs(anchors) do t.space:lookup(a) end
    check(t.doc.lookups == lookups, "nothing left to look up")
    -- Closed while looking
    t.doc.line = 46
    t.space:visible()
    t.space:close()
    check(#t.queue == 0, "nothing runs after closing")
end

section = "ink whose text is gone"
do
    -- Counts as at the start, wherever it was
    local t = setup({ fragments = 40, paragraphs = 50, strokes = 6000, lazy = true, orphans = 4 })
    local ms = timed(t.space.visible, t.space)
    check(ms <= 104, "first page waits", ms)
    t.run()
    check(t.found > 0, "found later")
    same(t.space:visible(), t.reference():visible(), "all of it")
end

print(string.format("anchor: %d checks, %d failed", checks, failures))
os.exit(failures == 0 and 0 or 1)
