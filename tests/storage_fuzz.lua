--[[
Random operations on the ink storage, compared with a plain table after every
reopen, and with what the previous (not lazy) loader reads from the same files.

Run in KOReader's folder:
  ./luajit <path>/storage_fuzz.lua <plugin folder> <tests folder> <scratch folder> [operations per round]
]]
local plugin, tests, tmp, OPS = arg[1], arg[2], arg[3], tonumber(arg[4] or 1500)
require("setupkoenv")
package.path = plugin .. "/?.lua;" .. package.path

local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
logger.info, logger.warn, logger.err = function() end, function() end, function() end

local InkFile = require("ink_file")
local Storage = require("epub_storage")
local Old = dofile(tests .. "/fixtures/epub_storage_v6_full.lua")
local NAME = "boox_stylus_annotations"
local ID = 2 ^ 32

local checks, failures, where = 0, 0, ""
local function check(ok, what, ...)
    checks = checks + 1
    if not ok then
        failures = failures + 1
        if failures < 20 then print("FAILED", where, what, ...) end
    end
    return ok
end

local function read(path)
    local f = io.open(path, "rb")
    local s = f and f:read("*a")
    if f then f:close() end
    return s
end
local function write(path, s)
    if not s then os.remove(path) return end
    local f = assert(io.open(path, "wb"))
    f:write(s)
    f:close()
end
local function listDir(dir)
    local t = {}
    for n in lfs.dir(dir) do if n:find("^" .. NAME) then t[#t + 1] = n end end
    return t
end
-- A copy of a book's ink files under another name; returns the book
local copies = 0
local function copyBook(dir)
    copies = copies + 1
    local to = tmp .. "/copy" .. copies % 4
    lfs.mkdir(to) lfs.mkdir(to .. "/book.sdr")
    for _, n in ipairs(listDir(to .. "/book.sdr")) do os.remove(to .. "/book.sdr/" .. n) end
    for _, n in ipairs(listDir(dir .. "/book.sdr")) do write(to .. "/book.sdr/" .. n, read(dir .. "/book.sdr/" .. n)) end
    return to .. "/book.epub"
end

-- Model ------------------------------------------------------------------------

-- { [id] = "page or anchor stroke text" }, and the order of ids per place
local Model = {}
Model.__index = Model
local function newModel() return setmetatable({ ink = {}, order = {}, gone = {} }, Model) end
local function placeOf(key, s) return key and "P" .. key or "A" .. Storage.bucketOf(s.a) end
function Model:add(key, s)
    local id = s.id
    self.ink[id] = tostring(key) .. "|" .. InkFile.serializeStroke(s)
    local place = placeOf(key, s)
    self.order[place] = self.order[place] or {}
    table.insert(self.order[place], id)
end
function Model:remove(id, keep)
    self.ink[id] = nil
    if not keep then self.gone[id] = true end
    for place, ids in pairs(self.order) do
        for i = #ids, 1, -1 do if ids[i] == id then table.remove(ids, i) end end
        if #ids == 0 then self.order[place] = nil end
    end
end
function Model:copy()
    local m = newModel()
    for id, t in pairs(self.ink) do m.ink[id] = t end
    for id in pairs(self.gone) do m.gone[id] = true end
    for p, ids in pairs(self.order) do m.order[p] = { unpack(ids) } end
    return m
end
function Model:merge(other)
    for id in pairs(other.gone) do self.gone[id] = true self.ink[id] = nil end
    for id, t in pairs(other.ink) do
        -- Converted here since: stays so
        if not self.gone[id] and not self.ink[id] then self.ink[id] = t end
    end
    self.order = nil -- depends on who merges
end

local function each(st, f)
    if st.each then return st:each(f) end
    for key, list in pairs(st.data.pages) do for _, s in ipairs(list) do f(key, s) end end
    for _, s in ipairs(st.data.anchored) do f(nil, s) end
end
local function modelOf(st)
    local m = newModel()
    each(st, function(key, s)
        check(not m.ink[s.id], "an id once", s.id)
        m:add(key, s)
    end)
    for id in pairs(st.data.gone) do m.gone[id] = true end
    return m
end
local function sameSet(a, b)
    for k, v in pairs(a) do if b[k] ~= v then return false, k, v, b[k] end end
    for k, v in pairs(b) do if a[k] ~= v then return false, k, a[k], v end end
    return true
end
local function compare(st, m, what)
    local got = modelOf(st)
    local ok = check(sameSet(got.ink, m.ink), what, sameSet(got.ink, m.ink))
    check(sameSet(got.gone, m.gone), what, "gone")
    if m.order and not m.loose then
        for place, ids in pairs(m.order) do
            check(table.concat(ids, " ") == table.concat(got.order[place] or {}, " "), what, "order of", place)
        end
    else
        m.order, m.loose = got.order, nil
    end
    local pages, anchors = st:summary()
    local n, sum = 0, 0
    for _ in pairs(m.ink) do n = n + 1 end
    for _, e in pairs(pages) do sum = sum + e.count end
    for _, e in pairs(anchors) do sum = sum + e.count end
    check(n == sum, what, "summary", n, sum)
    return ok
end

-- Operations -------------------------------------------------------------------

local random = math.random
local PAGES, FRAGMENTS = 25, 12
local function newStroke()
    local p = {}
    for i = 1, 3 * random(4, 9) do p[i] = i % 3 == 0 and random(100) / 100 or random(0, 20000) / 10 end
    local s = { w = random(2, 12), c = random(0, 255), p = p, m = random() < 0.9 and 1.7e9 + random(1e6) or nil }
    if random() < 0.2 then s.t = "h" end
    if random() < 0.5 then
        s.u, s._k = 1, tostring(random(PAGES))
        if random() < 0.3 then
            -- Screen units, to be converted some time
            s.u = nil
            for i = 1, #p do if i % 3 > 0 then p[i] = p[i] / 2000 end end
        end
    else
        s.a = string.format("/body/DocFragment[%d]/body/p[%d]/text().%d", random(FRAGMENTS), random(30), random(0, 9))
        if random() < 0.1 then s.a = "/FictionBook/body/p[" .. random(9) .. "]/a b%]]--\"" end
        s.fs = random(20, 60)
    end
    return s
end

local function anyStroke(st)
    if random() < 0.5 then
        local list = st:getStrokes(random(PAGES))
        return list[random(math.max(1, #list))]
    end
    local buckets = st:bucketList()
    local b = buckets[random(math.max(1, #buckets))]
    if not b then return nil end
    local list = st:strokesOf(b.secs[random(#b.secs)])
    return list[random(#list)]
end

local function edit(st, m, removed, added)
    local before = {}
    for _, s in ipairs(removed) do if st:has(s) then before[#before + 1] = s.id end end
    st:edit(removed, added)
    for _, s in ipairs(added) do
        check(st:has(s) and not m.gone[s.id] and not m.ink[s.id], "new id", s.id)
        m:add(s._k, s)
    end
    for _, id in ipairs(before) do m:remove(id) end
end

-- As main.lua converts old ink: same shape, tied to the page or the text
local function converted(s)
    local new = newStroke()
    new.w, new.c, new.t, new.p = s.w, s.c, s.t, {}
    if not new.a then new.u = 1 end
    for i, v in ipairs(s.p) do new.p[i] = i % 3 == 0 and v or math.floor(v * 20000 + 0.5) / 10 + 50 end
    return new
end

-- One change; `held`: strokes taken out or put in earlier, as in the undo
-- history. `wild`: convert strokes into anything.
local function change(st, m, held, wild, no_convert)
    local r = random()
    if r < 0.5 then
        local list = {}
        for i = 1, random(3) do list[i] = newStroke() end
        edit(st, m, {}, list)
        held[random(40)] = { {}, list }
    elseif r < 0.7 then
        local s = anyStroke(st)
        if s then
            check(st:has(s), "a stroke read is there")
            local pieces = {}
            if random() < 0.4 then
                pieces[1] = { w = s.w, c = s.c, t = s.t, a = s.a, fs = s.fs, u = s.u, _k = s._k, p = { 1, 2, 0.5, 3, 4, 0.5, 2, 5, 0.6, 9, 3, 0.7 } }
            end
            edit(st, m, { s }, pieces)
            held[random(40)] = { { s }, pieces }
        end
    elseif r < 0.85 then
        -- Undo or redo: the same tables go in and out again
        local i = random(40)
        local h = held[i]
        if h then
            local add, all = {}, true
            for _, s in ipairs(h[1]) do if st:has(s) then all = false end add[#add + 1] = s end
            for _, s in ipairs(h[2]) do if not st:has(s) then all = false end end
            if all then
                edit(st, m, h[2], add)
                for _, s in ipairs(h[2]) do check(not st:has(s), "gone after undo") end
                held[i] = { h[2], h[1] }
            else
                held[i] = nil
            end
        end
    elseif r < 0.95 then
        local s = anyStroke(st)
        if s and not no_convert and (wild or not s.a and not s.u) then
            local new = wild and newStroke() or converted(s)
            local key = new._k
            new._k = nil
            m:remove(s.id, true)
            st:convert({ { s, key, new } })
            m:add(key, s)
            check(st:has(s), "converted in place")
        end
    else
        local page = random(PAGES)
        local list = { unpack(st:getStrokes(page)) }
        edit(st, m, list, {})
        check(not st:hasStrokes(page) and #st:getStrokes(page) == 0, "page cleared")
    end
end

local function kill(st)
    -- As if the process died: nothing is written, only the handles go
    if st.journal then st.journal:close() st.journal = nil end
    if st.file then st.file:close() end
end

local stats = {}
local function count(what) stats[what] = (stats[what] or 0) + 1 end

local function round(seed, config)
    where = "seed " .. seed .. " " .. config.name
    math.randomseed(seed)
    for k, v in pairs(config.set) do Storage[k] = v end
    InkFile.ANCHORED_CHUNK = config.chunk
    local dir = tmp .. "/r" .. seed .. config.name
    lfs.mkdir(dir) lfs.mkdir(dir .. "/book.sdr")
    local doc, base = dir .. "/book.epub", dir .. "/book.sdr/" .. NAME
    local function open(device, path)
        Storage.device = device or 7
        return Storage:new(path or doc)
    end
    local m, held = newModel(), {}
    local st = open()

    local function reopened(what)
        st = open()
        count(what)
        held = {}
        if not m.order or m.loose or random() < 0.7 then return compare(st, m, what) end
        return true
    end
    local function oldReads()
        -- With its own copy: it folds the journal in
        Old.device = 7
        local old = Old:new(copyBook(dir))
        check(not old.read_only, "old loader reads it")
        local got = modelOf(old)
        check(sameSet(got.ink, m.ink), "old loader: same ink")
        check(sameSet(got.gone, m.gone), "old loader: same removed ids")
        count("old loader")
    end

    for i = 1, OPS do
        local r = random()
        if r < 0.93 then
            change(st, m, held, config.wild)
            if random() < 0.05 then
                for _ = 1, 15 do st:getStrokes(random(PAGES)) end
                collectgarbage()
            end
        elseif r < 0.95 then
            st:close()
            check(not st.write_failed, "closed")
            if random() < 0.3 then oldReads() end
            if not reopened("close") then return end
        elseif r < 0.965 then
            kill(st)
            local j = read(base .. ".journal")
            if j and random() < 0.6 then
                -- The next line got only so far
                write(base .. ".journal", j .. ('S("3",{id=%.0f,w=5,c=0,p={1,2'):format(7 * ID + 2 ^ 31):sub(1, random(2, 30)))
                count("torn line")
            end
            if random() < 0.5 then write(base .. ".lua.tmp", "local ink = function()\nlocal P={}\nlo") count("left tmp") end
            if random() < 0.3 and j then
                -- As with a last line torn: old loader and new agree
                oldReads()
            end
            if not reopened("crash") then return end
        elseif r < 0.975 then
            -- Killed between writing the snapshot and deleting the journal
            local j = read(base .. ".journal")
            st:compact()
            kill(st)
            if j then write(base .. ".journal", j) end
            m.loose = true -- strokes converted in the journal go to the end again
            if not reopened("crash in compact") then return end
        elseif r < 0.98 then
            -- Killed between removing the old snapshot and renaming the new
            st:compact()
            kill(st)
            if read(base .. ".lua") then os.rename(base .. ".lua", base .. ".lua.tmp") end
            if not reopened("only tmp") then return end
        elseif r < 0.99 and not config.wild then
            -- Another device changes a copy, Syncthing brings it
            local copy = copyBook(dir)
            local theirs, tm = open(9, copy), m:copy()
            for _ = 1, random(6) do change(theirs, tm, {}, false, true) end
            theirs:close()
            local mine = random() < 0.5
            if mine then for _ = 1, random(4) do change(st, m, held) end end
            local file = copy:gsub("%.epub$", ".sdr/") .. NAME
            Storage.device = 7
            if random() < 0.5 then
                -- In place of ours, while the book is open
                local jr = read(file .. ".journal")
                if jr and mine then
                    -- Two journals: as conflict copies
                    write(base .. ".sync-conflict-20260101-1.journal", jr)
                end
                write(base .. ".sync", read(file .. ".lua"))
                os.rename(base .. ".sync", base .. ".lua")
                lfs.touch(base .. ".lua", 1e9 + i)
                if jr and not mine then
                    write(base .. ".sync", jr)
                    os.rename(base .. ".sync", base .. ".journal")
                    if st.journal then st.journal:close() st.journal = nil end
                    lfs.touch(base .. ".journal", 1e9 + i)
                end
                if random() < 0.7 then
                    check(st:mergeExternal(), "sees the other file")
                    if not (jr and mine) then
                        m:merge(tm)
                        compare(st, m, "merged while open")
                        m.loose = true
                        tm = nil
                    end
                    for _ = 1, 3 do change(st, m, held) end
                end
                if tm then m:merge(tm) end
                st:close()
                if not reopened("replaced while open") then return end
            else
                st:close()
                write(base .. ".sync-conflict-20260101-120000-ABCDEFG.lua", read(file .. ".lua"))
                write(base .. ".sync-conflict-20260101-120000-ABCDEFG.journal", read(file .. ".journal"))
                m:merge(tm)
                if not reopened("conflict files") then return end
                check(not read(base .. ".sync-conflict-20260101-120000-ABCDEFG.lua"), "conflict file merged")
            end
            for _, n in ipairs(listDir(dir .. "/book.sdr")) do
                if n:find("%.merged$") or n:find("conflict") then os.remove(dir .. "/book.sdr/" .. n) end
            end
        else
            -- One damaged byte or a cut: as the old loader sees it, or nothing at all
            if st.dirty then st:compact() end
            st:close()
            local s = read(base .. ".lua")
            if s then
                local copy = copyBook(dir)
                local file = copy:gsub("%.epub$", ".sdr/") .. NAME .. ".lua"
                local at = random(#s)
                local bad = random() < 0.2 and s:sub(1, at) or s:sub(1, at - 1) .. string.char(random(32, 122)) .. s:sub(at + 1)
                write(file, bad)
                write(copy:gsub("%.epub$", ".sdr/") .. NAME .. ".journal", nil)
                Old.device = 7
                local old = Old:new(copy)
                local new = open(7, copy)
                local all = new:loadAll()
                local whole = pcall(each, old, function(_, stroke) assert(InkFile.isStroke(stroke)) end)
                if all and (old.read_only or not whole) then
                    -- Damaged outside of the strokes
                    local n, want = 0, 0
                    each(new, function() n = n + 1 end)
                    for _ in pairs(m.ink) do want = want + 1 end
                    check(n == want, "all ink from the blocks", n, want)
                    new:edit(nil, { newStroke() })
                    new:compact()
                    new:close()
                    check(not Old:new(copy).read_only, "good file afterwards", ("%q -> %q"):format(s:sub(at - 60, at + 20), bad:sub(at, at)))
                    count("damaged, blocks good")
                elseif old.read_only or not whole then
                    check(new.read_only, "damaged file is not written")
                    new:edit(nil, { newStroke() })
                    new:close()
                    check(read(file) == bad, "damaged file left alone")
                    count("unreadable")
                else
                    -- Ids that became double are given anew
                    local function texts(x)
                        local t = {}
                        each(x, function(key, stroke)
                            t[#t + 1] = tostring(key) .. InkFile.serializeStroke(stroke):gsub("^{id=[%d%.%-einf]+", "")
                        end)
                        table.sort(t)
                        return table.concat(t, "\n")
                    end
                    check(texts(old) == texts(new), "damaged byte at " .. at)
                    new:close()
                    old = Old:new(copy)
                    check(texts(old) == texts(new), "written after recovery")
                    count("damaged, readable")
                end
            end
            st = open()
        end
        if checks % 7 == 0 and st.file then
            count(st.file.size > Storage.LARGE_FILE and "large" or "small")
        end
        if failures > 20 then return end
    end
    compare(st, m, "at the end")
    local n, loaded = 0, 0
    for _, sec in ipairs(st.stored) do
        n = n + 1
        if sec.list then loaded = loaded + 1 end
    end
    st:close()
    oldReads()
    return n, loaded
end

local LAZY = { LARGE_FILE = 3000, LARGE_JOURNAL = 4000, KEEP_PAGES = 3, KEEP_ANCHORED = 3 }
local SMALL = { LARGE_FILE = 2 ^ 21, LARGE_JOURNAL = 2 ^ 20, KEEP_PAGES = 8, KEEP_ANCHORED = 16 }
for seed = 1, 12 do
    round(seed, { name = "lazy", set = LAZY, chunk = 5 })
end
for seed = 51, 54 do
    round(seed, { name = "wild", set = LAZY, chunk = 5, wild = true })
end
for seed = 101, 104 do
    round(seed, { name = "small", set = SMALL, chunk = 200 })
end
local names = {}
for k in pairs(stats) do names[#names + 1] = k end
table.sort(names)
for i, k in ipairs(names) do names[i] = k .. " " .. stats[k] end
print("       " .. table.concat(names, ", "))
print(string.format("fuzz: %d checks, %d failed", checks, failures))
os.exit(failures == 0 and 0 or 1)
