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

local InkFile = require("ink_file")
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

-- Milliseconds, for "at most so long"
local function clock()
    local ok, time = pcall(require, "ui/time")
    if ok and type(time) == "table" and time.monotonic then
        return function() return time.to_ms(time.monotonic()) end
    end
    return function() return os.clock() * 1000 end
end

function Anchor.newSpace(ui, storage, screen)
    local has_ui, UIManager = pcall(require, "ui/uimanager")
    return setmetatable({
        ui = ui, view = ui.view, storage = storage, screen = screen, now = clock(),
        schedule = function(delay, f) if has_ui then UIManager:scheduleIn(delay, f) end end,
        unschedule = function(f) if has_ui then UIManager:unschedule(f) end end,
        -- Set by the owner: on_found() when more ink of the view turned up,
        -- busy() true while nothing else should run
        on_found = nil, busy = nil,
    }, AnchorSpace)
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

-- Finding the ink of a view ----------------------------------------------------
--
-- crengine takes 1 ms and more to look up one anchor on a slow device, and a
-- book can have thousands. So only the buckets (DocFragments, see
-- epub_storage.lua) that reach into the view are looked at, those anchors
-- first that are near its top in document order, and at most PAINT_MS at a
-- time. The rest follows in slices of SLICE_MS between other work;
-- on_found(anchors) is called when they bring up more ink for the view.

local PAINT_MS = 80
local SLICE_MS = 40
-- Seconds between two slices, and until the next try when something else is on
local SLICE_GAP = 0.05
local BUSY_GAP = 0.5
-- Sections whose anchors are sorted together
local BATCH = 10

-- What was looked up, kept until the layout changes:
-- pos[a] = { ay =, ax =, page = }, done[section] = { rev, first y, last y }
function AnchorSpace:lookups()
    local key = Anchor.layoutKey(self.ui.document)
    local cache = self.cache
    if not cache or cache.key ~= key then
        cache = { key = key, pos = {}, done = setmetatable({}, { __mode = "k" }), starts = {} }
        self.cache = cache
    end
    return cache
end

local function find(self, cache, a)
    local e = cache.pos[a]
    if not e then
        local ok, ay, ax = pcall(self.ui.document.getPosFromXPointer, self.ui.document, a)
        e = { ay = ok and ay or nil, ax = ok and ax or nil }
        cache.pos[a] = e
    end
    return e
end

-- Bottoms of all pages in the current layout, or false when they cannot be
-- used (scroll mode)
local function pageBottoms(self, cache)
    if cache.bottoms ~= nil and cache.bottoms_mode == self.view.view_mode then return cache.bottoms end
    local doc = self.ui.document
    local bottoms
    if self.view.view_mode == "page" then
        local ok, list = pcall(function()
            local t = {}
            for p = 1, doc:getPageCount(true) do
                t[p] = doc._document:getPageStartY(p) + doc._document:getPageHeight(p)
                assert(p == 1 or t[p] > t[p - 1])
            end
            -- Two pages on screen can have one number
            t.per_number = math.ceil(#t / doc:getPageCount())
            return t
        end)
        bottoms = ok and #list > 0 and list
    end
    cache.bottoms, cache.bottoms_mode = bottoms or false, self.view.view_mode
    return cache.bottoms
end

-- Page and document position of an anchor in the current layout: { page =,
-- ay =, ax = }
function AnchorSpace:lookup(a)
    local cache = self:lookups()
    local e = find(self, cache, a)
    if e.page == nil then
        local doc = self.ui.document
        local bottoms = pageBottoms(self, cache)
        if bottoms and e.ay then
            -- As crengine does it, without asking it once more: the first
            -- page that ends below the anchor
            local lo, hi = 1, #bottoms
            while lo < hi do
                local mid = math.floor((lo + hi) / 2)
                if e.ay < bottoms[mid] then hi = mid else lo = mid + 1 end
            end
            e.page = math.ceil(lo / bottoms.per_number)
        end
        if not e.page or not cache.pages_checked then
            local ok, page = pcall(doc.getPageFromXPointer, doc, a)
            page = ok and page or false
            if e.page and page ~= e.page then cache.bottoms = false end
            cache.pages_checked = true
            e.page = page
        end
    end
    return e
end

-- The part of the document on screen: { key =, y0 =, y1 = } (y1 excluded), or
-- { key =, first =, last = } (page numbers) if crengine does not tell where
-- pages end
function AnchorSpace:viewRange()
    local doc = self.ui.document
    local range = {}
    local top
    if self.view.view_mode == "page" then
        -- One page, or two in dual-page view
        top = doc:getCurrentPage()
        local ok, y0, y1 = pcall(function()
            local first, count = doc:getCurrentPage(true), doc:getPageCount(true)
            local last = math.min(count, first + doc:getVisiblePageCount() - 1)
            local function bottom(p) return doc._document:getPageStartY(p) + doc._document:getPageHeight(p) end
            return first > 1 and bottom(first - 1) or -math.huge, last < count and bottom(last) or math.huge
        end)
        if ok and y1 > y0 and y1 > 0 then
            range.y0, range.y1 = y0, y1
        else
            local okn, n = pcall(doc.getVisiblePageNumberCount, doc)
            range.first = top
            range.last = top + ((okn and tonumber(n) or 1) - 1)
        end
    else
        -- Anchors within a screen above/below the current position
        top = doc:getCurrentPos()
        range.y0, range.y1 = top - self.screen:getHeight(), top + self.screen:getHeight()
    end
    range.key = table.concat({ Anchor.layoutKey(doc), tostring(self.view.view_mode), tostring(top),
        tostring(range.y1), self.screen:getWidth(), self.screen:getHeight() }, "|")
    return range
end

local function inRange(self, range, a, e)
    if range.first then
        local page = self:lookup(a).page
        return page and page >= range.first and page <= range.last
    end
    return e.ay and e.ay >= range.y0 and e.ay < range.y1
end

-- Sections with anchors that may be in the range, and `stray`: those of the
-- rest that need a look because ink whose text is gone counts as at the very
-- beginning of the document
function AnchorSpace:candidates(range)
    local list = self.storage:bucketList()
    local cache = self:lookups()
    local from, to = 1, #list
    local n = #list
    -- "/body/DocFragment[7]" is an xpointer, too. nil: not in this document
    local function start(i)
        local b = list[i]
        if b.num <= 1 then return -math.huge end
        local y = cache.starts[b.key]
        if y == nil then
            local ok, ay = pcall(self.ui.document.getPosFromXPointer, self.ui.document, b.key)
            y = ok and ay and ay > 0 and ay or false
            cache.starts[b.key] = y
        end
        return y or nil
    end
    -- Last bucket that starts at or above y; those not in the document are last
    local function lastAbove(y)
        local lo, hi = 0, n
        while lo < hi do
            local mid = math.ceil((lo + hi) / 2)
            local at = start(mid)
            if at and at <= y then lo = mid else hi = mid - 1 end
        end
        return lo
    end
    if range.y0 and n > 1 then
        -- An anchor can stick out of its fragment a little
        local slack = self.screen:getHeight() / 2
        from, to = math.max(1, lastAbove(range.y0 - slack)), lastAbove(range.y1 + slack)
    end
    local near, stray = {}, {}
    local begins = not range.y0 or range.y0 <= 0
    for i, b in ipairs(list) do
        local target = (b.num == 0 or i >= from and i <= to) and near or begins and stray
        if target then
            for _, sec in ipairs(b.secs) do target[#target + 1] = sec end
        end
    end
    return near, stray
end

-- y range of a section all of whose anchors were looked up, or nil
local function doneRange(cache, sec)
    local d = cache.done[sec]
    if d and d.rev == (sec.rev or 0) then return d end
end

-- What is left to look up for a view: sections, nearest to its top first
function AnchorSpace:newJob(range, near, stray)
    local cache = self:lookups()
    local job = { range = range, cache = cache, queue = {}, next = 1, items = {}, item = 1, batch = {} }
    local ok, xp = pcall(self.ui.document.getXPointer, self.ui.document)
    job.top = InkFile.pathKey(ok and type(xp) == "string" and xp or "")
    for i, list in ipairs({ near, stray }) do
        for _, sec in ipairs(list) do
            if not doneRange(cache, sec) then
                local far = i -- of the stray ones it does not matter
                if list == near then
                    local lo, hi = self.storage:sectionRange(sec)
                    far = lo > job.top and lo - job.top or hi < job.top and job.top - hi or 0
                end
                job.queue[#job.queue + 1] = { sec = sec, far = far, n = #job.queue }
            end
        end
    end
    table.sort(job.queue, function(a, b)
        if a.far ~= b.far then return a.far < b.far end
        return a.n < b.n
    end)
    return job
end

-- Looks up anchors for at most `ms` (nil: all). Returns true when everything
-- is done; job.found: { [anchor] = true } of those in the view.
function AnchorSpace:work(job, ms)
    local cache, now = job.cache, self.now
    local deadline = ms and now() + ms
    while true do
        while job.item <= #job.items do
            local a = job.items[job.item].a
            job.item = job.item + 1
            if not cache.pos[a] then
                if inRange(self, job.range, a, find(self, cache, a)) then
                    job.found = job.found or {}
                    job.found[a] = true
                end
                if deadline and now() >= deadline then return false end
            end
        end
        for _, sec in ipairs(job.batch) do
            local y0, y1 = math.huge, -math.huge
            local complete = true
            for a in pairs(self.storage:sectionAnchors(sec)) do
                local e = cache.pos[a]
                -- New since
                if not e then complete = false break end
                if e.ay then y0, y1 = math.min(y0, e.ay), math.max(y1, e.ay) end
            end
            if complete then cache.done[sec] = { rev = sec.rev or 0, y0 = y0, y1 = y1 } end
        end
        if job.next > #job.queue then return true end
        -- The next batch: all sections around the top of the view, then one by one
        job.items, job.item, job.batch = {}, 1, {}
        local first = job.queue[job.next].far
        while job.queue[job.next] and #job.batch < BATCH and (#job.batch == 0 or first == 0)
                and job.queue[job.next].far == first do
            local sec = job.queue[job.next].sec
            job.next = job.next + 1
            job.batch[#job.batch + 1] = sec
            for a in pairs(self.storage:sectionAnchors(sec)) do
                if not cache.pos[a] then
                    local d = InkFile.pathKey(a) - job.top
                    job.items[#job.items + 1] = { a = a, far = d >= 0 and d or -4 * d }
                end
            end
            if deadline and now() >= deadline then break end
        end
        table.sort(job.items, function(a, b) return a.far < b.far end)
        if deadline and now() >= deadline then return false end
    end
end

-- Goes on with the job of the current view between other work
local function keepGoing(self, delay)
    if self.slice then return end
    self.slice = function()
        self.slice = nil
        local job = self.job
        if self.closed or not job then return end
        -- Another page or layout: its paint starts a new job
        if self:viewRange().key ~= job.range.key then
            self.job = nil
            return
        end
        if not job.finished then
            if self.busy and self.busy() then return keepGoing(self, BUSY_GAP) end
            job.found = nil
            job.finished = self:work(job, SLICE_MS)
            if job.found then
                self.found_count = (self.found_count or 0) + 1
                if self.on_found then self.on_found(job.found) end
            end
        end
        if job.finished and job.rev ~= self.storage.anchored_rev and self.job == job then
            -- Strokes added meanwhile, such as by undo
            self.job = self:newJob(job.range, self:candidates(job.range))
            self.job.rev = self.storage.anchored_rev
            keepGoing(self)
        elseif job.finished then
            local waiting = self.waiting
            self.waiting = nil
            if waiting and waiting.key == job.range.key then waiting.callback() end
        else
            keepGoing(self)
        end
    end
    self.schedule(delay or SLICE_GAP, self.slice)
end

-- True while ink of the current view may still turn up
function AnchorSpace:pending()
    local job = self.job
    return job ~= nil and not job.finished and job.range.key == self:viewRange().key
end

-- Tells apart what visible() returned while pending: a picture made of it is
-- good as long as this stays the same
function AnchorSpace:progress()
    return self:pending() and self.job.range.key .. "#" .. (self.found_count or 0) or nil
end

-- Calls callback once all ink of the current view is known, unless the view
-- changes before
function AnchorSpace:whenComplete(callback)
    if not self:pending() then return callback() end
    self.waiting = { key = self.job.range.key, callback = callback }
    keepGoing(self)
end

function AnchorSpace:close()
    self.closed = true
    if self.slice then self.unschedule(self.slice) end
    self.slice, self.job, self.waiting = nil, nil, nil
end

local function scaleOf(s, fs_now)
    return (s.fs and s.fs > 0 and fs_now > 0) and fs_now / s.fs or 1
end

local function anchorTx(s, fs_now, x, y)
    local scale = scaleOf(s, fs_now)
    return { sx = scale, sy = scale, ws = scale, ox = x, oy = y }
end

-- Strokes in `sections` whose anchor was found in the range: a list of
-- { stroke, anchor }. In the order they were written (from the bottom up), as
-- far as known: buckets hold theirs in order, m puts them together.
function AnchorSpace:strokesIn(range, sections)
    local cache, storage = self:lookups(), self.storage
    local by_bucket, lists, used = {}, {}, 0
    for _, sec in ipairs(sections) do
        local d = doneRange(cache, sec)
        if not d or range.first or (d.y1 >= range.y0 and d.y0 < range.y1) then
            local here
            -- Not looked at yet: neither read its list of anchors now, unless
            -- it only changed
            for a in pairs((d or sec.anchors or sec.rev) and storage:sectionAnchors(sec) or EMPTY) do
                local e = cache.pos[a]
                if e and a ~= "" and inRange(self, range, a, e) then
                    here = here or {}
                    here[a] = e
                end
            end
            if here then
                used = used + 1
                local list = by_bucket[sec.key]
                if not list then
                    list = { i = 1 }
                    by_bucket[sec.key] = list
                    lists[#lists + 1] = list
                end
                for _, s in ipairs(storage:strokesOf(sec)) do
                    if s.a and here[s.a] then list[#list + 1] = s end
                end
            end
        end
    end
    storage:reserveAnchored(used)
    if #lists <= 1 then return lists[1] or EMPTY end
    local out = {}
    while true do
        local best, best_m
        for _, list in ipairs(lists) do
            local s = list[list.i]
            if s and (not best or (s.m or 0) < best_m) then best, best_m = list, s.m or 0 end
        end
        if not best then return out end
        out[#out + 1] = best[best.i]
        best.i = best.i + 1
    end
end

-- Anchored strokes in the current view, each at its anchor's screen position.
-- `all`: look up everything needed right now, however long it takes (but no
-- stray ones, see candidates); else there may be more to come (see pending).
function AnchorSpace:visibleAnchored(all)
    local storage = self.storage
    if not storage:hasAnchored() then return EMPTY end
    local range = self:viewRange()
    local job = self.job
    if job and job.range.key ~= range.key then job = nil end

    -- The result only changes with the view and the anchored strokes; an
    -- erase or undo asks for it twice (hit test, then layer repair), a
    -- page turn once for the layer build.
    local function cacheKey()
        return table.concat({ range.key, storage.anchored_rev, self.found_count or 0 }, "|")
    end
    local cached = self.visible_cache
    if cached and cached.key == cacheKey() and job and (job.finished or not all) then return cached.items end

    local started = self.now()
    local near, stray = self:candidates(range)
    -- Once per view the painting waits for a while. After that new strokes
    -- have their anchors looked up already (see place).
    if not job or all and not job.finished
            or job.finished and (job.rev ~= storage.anchored_rev or job.no_stray and not all) then
        job = self:newJob(range, near, all and EMPTY or stray)
        job.no_stray = all and #stray > 0
        job.finished = self:work(job, not all and math.max(SLICE_MS, PAINT_MS - (self.now() - started)) or nil)
        job.rev = storage.anchored_rev
        self.job = job
        if not job.finished then keepGoing(self) end
    end

    local sections = near
    if #stray > 0 then
        sections = {}
        for _, sec in ipairs(near) do sections[#sections + 1] = sec end
        for _, sec in ipairs(stray) do sections[#sections + 1] = sec end
    end
    local doc = self.ui.document
    local fs_now = Anchor.fontSize(doc)
    local screen, out = {}, {}
    local rev = storage.anchored_rev
    local strokes = self:strokesIn(range, sections)
    -- Reading them has rearranged everything (see EpubStorage:recover)
    if storage.anchored_rev ~= rev then return self:visibleAnchored(all) end
    for _, s in ipairs(strokes) do
        local sp = screen[s.a]
        if sp == nil then
            local rx, ry = Anchor.screenPos(doc, s.a)
            sp = rx and { rx, ry } or false
            screen[s.a] = sp
        end
        if sp then out[#out + 1] = { stroke = s, tx = anchorTx(s, fs_now, sp[1], sp[2]) } end
    end
    self.visible_cache = { key = cacheKey(), items = out }
    return out
end

-- Looks up the anchors of the whole book, for at most `ms` (nil: all).
-- Returns true when done; call it again otherwise.
function AnchorSpace:resolveAll(ms)
    local job, cache = self.all_job, self:lookups()
    if not job or job.cache ~= cache or job.rev ~= self.storage.anchored_rev then
        local all = {}
        for _, b in ipairs(self.storage:bucketList()) do
            for _, sec in ipairs(b.secs) do all[#all + 1] = sec end
        end
        job = self:newJob({ y0 = 0, y1 = 0 }, EMPTY, all)
        job.rev = self.storage.anchored_rev
        self.all_job = job
    end
    if not self:work(job, ms) then return false end
    self.all_job = nil
    return true
end

function AnchorSpace:visible(all)
    local anchored = self:visibleAnchored(all)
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
        find(self, self:lookups(), g.xp)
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

-- As viewRange, for the page(s) with one number
function AnchorSpace:pageRange(page)
    local bottoms = pageBottoms(self, self:lookups())
    if not bottoms then return { first = page, last = page } end
    local n = bottoms.per_number
    return {
        y0 = page > 1 and bottoms[(page - 1) * n] or -math.huge,
        y1 = page * n < #bottoms and bottoms[page * n] or math.huge,
    }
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
    local range = self:pageRange(page)
    local near, stray = self:candidates(range)
    self:work(self:newJob(range, near, EMPTY))
    for _, sec in ipairs(stray) do near[#near + 1] = sec end
    local cache = self:lookups()
    for _, s in ipairs(self:strokesIn(range, near)) do
        local e = cache.pos[s.a]
        if e.ay and e.ax then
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
