--[[
Unit tests: storage, coordinates, erasers, history, lasso, tools.

Run in KOReader's folder:  ./luajit <path>/unit_spec.lua <plugin folder> <tests folder> <scratch folder>
]]
local plugin, tests, tmp = arg[1], arg[2], arg[3]
require("setupkoenv")
package.path = plugin .. "/?.lua;" .. package.path

local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
logger:setLevel(logger.levels.err)

local checks, failures = 0, 0
local section = ""
local function check(ok, what, ...)
    checks = checks + 1
    if not ok then
        failures = failures + 1
        local extra = {}
        for i = 1, select("#", ...) do extra[i] = tostring((select(i, ...))) end
        print("FAILED " .. section .. ": " .. what .. " " .. table.concat(extra, " "))
    end
    return ok
end
local function eq(got, want, what) return check(got == want, what, "got", got, "want", want) end
local function near(got, want, tol, what)
    return check(got and math.abs(got - want) <= tol, what, "got", got, "want", want)
end

local function read(path)
    local f = io.open(path, "rb")
    if not f then return nil end
    local s = f:read("*a")
    f:close()
    return s
end
local function write(path, s, mode)
    local f = assert(io.open(path, mode or "wb"))
    f:write(s)
    f:close()
end
local function size(t) local n = 0 for _ in pairs(t) do n = n + 1 end return n end

local Storage = require("epub_storage")
local ID = 2 ^ 32
local NAME = "boox_stylus_annotations"
local book_n = 0
-- A fresh book; returns its path and the base name of its ink files
local function newBook()
    book_n = book_n + 1
    local dir = tmp .. "/b" .. book_n
    lfs.mkdir(dir)
    write(dir .. "/book.epub", "x")
    lfs.mkdir(dir .. "/book.sdr")
    return dir .. "/book.epub", dir .. "/book.sdr/" .. NAME
end
local function open(doc, device)
    Storage.device = device or 7
    return Storage:new(doc)
end
-- As if KOReader was killed: no close(), only the file handle goes
local function kill(st) if st.journal then st.journal:close() st.journal = nil end end
local function stroke(x, attrs)
    local s = { w = 5, c = 0, p = { x, 1, 0.5, x + 10, 2, 0.6, x + 20, 7, 0.7 } }
    for k, v in pairs(attrs or {}) do s[k] = v end
    return s
end
-- The ink as text, without ids
local function dump(st)
    local out = {}
    st:each(function(k, s)
        if k then
            out[#out + 1] = k .. ":" .. tostring(s.t) .. ":" .. tostring(s.u) .. ":" .. s.w .. ":" .. s.c .. ":" .. table.concat(s.p, ",")
        else
            out[#out + 1] = s.a .. ":" .. s.fs .. ":" .. tostring(s.t) .. ":" .. s.w .. ":" .. table.concat(s.p, ",")
        end
    end)
    table.sort(out)
    return table.concat(out, "\n")
end

section = "storage v6"
do
    local doc, base = newBook()
    local st = open(doc)
    local a, b, c = stroke(1, { u = 1, _k = "3", t = "h", c = 200 }), stroke(50, { u = 1, _k = "3" }),
        stroke(9, { a = "/body/p[1]/text()[1].0", fs = 32, t = "b" })
    check(st:edit(nil, { a, b, c }), "edit reports a change")
    check(a.id > 7 * ID and a.id < 8 * ID, "id carries the device number", a.id)
    check(a.m and a.m > 1e9, "time of writing")
    check(read(base .. ".lua") and not read(base .. ".journal"), "first change writes a v6 snapshot")
    local d = stroke(70, { u = 1, _k = "4" })
    st:edit({ b }, { d })
    check(read(base .. ".journal"):find("R{30064771074}", 1, true), "journal has plain integer ids")
    local want = dump(st)
    kill(st)
    local snap, journal = read(base .. ".lua"), read(base .. ".journal")
    st = open(doc)
    eq(dump(st), want, "snapshot + journal")
    check(not read(base .. ".journal"), "journal folded in on load")
    st:close()
    -- Crash after the snapshot, before the journal went: replay on top of itself
    write(base .. ".journal", journal)
    st = open(doc)
    eq(dump(st), want, "replay is idempotent")
    eq(size(st.data.gone), 1, "removed id remembered")
    local e = stroke(80, { u = 1, _k = "4" })
    st:edit(nil, { e })
    check(e.id > d.id, "ids are not used twice")
    st:close()

    -- Torn last line, at every length
    local all = true
    for cut = 1, #journal - 1 do
        write(base .. ".lua", snap)
        write(base .. ".journal", journal:sub(1, cut))
        local ok, s2 = pcall(open, doc)
        if not ok or #s2:getStrokes(3) < 1 or #s2:getAnchored() ~= 1 or #s2:getStrokes(4) > 1 then all = false end
        if ok then kill(s2) end
    end
    check(all, "journal torn at any byte loads")
    -- Writing on after a torn line
    write(base .. ".lua", snap)
    write(base .. ".journal", 'S("9",{id=1,w=5,c=0,p={1,2')
    st = open(doc)
    kill(st)
    write(base .. ".journal", 'S("9",{id=1,w=5,c=0,p={1,2')
    st:edit(nil, { stroke(5, { u = 1, _k = "9" }) })
    kill(st)
    st = open(doc)
    eq(#st:getStrokes(9), 1, "line after a torn one survives")
    st:close()
end

section = "gone"
do
    local gone = {}
    for i = 1, 40 do gone[i] = true end
    gone[57], gone[7 * ID + 3], gone[7 * ID + 4], gone[2 ^ 20 * ID + 1] = true, true, true, true
    local text = Storage.encodeGone(gone)
    eq(text, '{["0"]="1-40,57",["7"]="3-4",["1048576"]="1"}', "ranges")
    local back = Storage.decodeGone(loadstring("return " .. text)())
    eq(size(back), size(gone), "count")
    check(back[2 ^ 20 * ID + 1] and back[23] and back[57], "same ids")
end

section = "old formats"
do
    local V5 = dofile(tests .. "/fixtures/epub_storage_v5.lua")
    -- v1: JSON
    local doc, base = newBook()
    local v1 = '{"pages":{"2":[{"width":3,"color":0,"points":[{"x":0.1,"y":0.1,"p":1},{"x":0.11,"y":0.12,"p":1.2},{"x":0.9,"y":0.9,"p":1}]}]}}'
    write(base .. ".lua", v1)
    local st = open(doc)
    eq(#st:getStrokes(2), 2, "v1 split on the jump")
    eq(st:getStrokes(2)[1].w, 5, "v1 width")
    st:close()
    eq(read(base .. ".lua"), v1, "reading alone does not rewrite an old file")
    st = open(doc)
    st:edit(nil, { stroke(1, { u = 1, _k = "2" }) })
    st:close()
    eq(read(base .. ".v1.json.bak"), v1, "v1 backup")
    st = open(doc)
    eq(#st:getStrokes(2), 3, "v1 + new stroke")
    st:close()

    -- v2: doubled strokes
    doc, base = newBook()
    write(base .. ".lua", 'return {version=2,pages={["1"]={{w=5,c=0,p={0.1,0.1,1,0.2,0.2,1,0.3,0.1,1,0.1,0.1,1,0.2,0.2,1,0.3,0.1,1}}}}}')
    st = open(doc)
    eq(#st:getStrokes(1)[1].p, 9, "v2 doubled stroke repaired")
    st:close()

    -- v3, v4: no ids
    for _, version in ipairs({ 3, 4 }) do
        doc, base = newBook()
        write(base .. ".lua", 'return {version=' .. version .. ',pages={["1"]={{w=5,c=0,p={0.1,0.1,1,0.2,0.2,1}}}},'
            .. 'anchored={{w=5,c=0,a="/x.0",fs=22,p={1,2,0.5,3,4,0.5}}}}')
        st = open(doc)
        eq(#st:getStrokes(1), 1, "v" .. version .. " page stroke")
        eq(#st:getAnchored(), 1, "v" .. version .. " anchored stroke")
        check(st:getStrokes(1)[1].id == 1 and st:getAnchored()[1].id == 2, "ids given in order")
        st:close()
    end

    -- v5, written by the old code, with a journal left over
    doc, base = newBook()
    local old = V5:new(doc)
    for i = 1, 6 do old:addStroke(1, { w = 5, c = 0, p = { 0.1 * i, 0.1, 0.5, 0.1 * i, 0.2, 0.5 } }) end
    old:addStroke(2, { w = 7, c = 0, p = { 0.5, 0.1, 0.5, 0.5, 0.2, 0.5 } })
    old:addAnchored({ w = 5, c = 0, a = "/y.3", fs = 30, p = { 1, 1, 0.5, 2, 2, 0.5 } })
    old:close()
    old = V5:new(doc)
    old:addStroke(2, { w = 9, c = 0, p = { 0.6, 0.1, 0.5, 0.6, 0.2, 0.5 } })
    old:clearPage(1)
    old:addStroke(1, { w = 3, c = 0, p = { 0.7, 0.1, 0.5, 0.7, 0.2, 0.5 } })
    if old.journal then old.journal:close() end
    local v5_snap, v5_journal = read(base .. ".lua"), read(base .. ".journal")
    check(v5_journal and v5_journal:find("C(", 1, true), "v5 journal has a page clear")
    st = open(doc)
    eq(#st:getStrokes(1), 1, "v5 page 1 after the journal")
    eq(st:getStrokes(1)[1] and st:getStrokes(1)[1].w, 3, "v5 stroke after the clear")
    eq(#st:getStrokes(2), 2, "v5 page 2")
    eq(#st:getAnchored(), 1, "v5 anchored")
    local want = dump(st)
    st:edit(nil, { stroke(1, { u = 1, _k = "8" }) })
    st:close()
    check(read(base .. ".v5.bak") == v5_snap or read(base .. ".v5.journal.bak") == v5_journal, "v5 backup")
    -- Killed right after the upgrade, with the v5 journal still there
    write(base .. ".journal", v5_journal)
    st = open(doc)
    st:edit(st:getStrokes(8), {})
    eq(dump(st), want, "v5 journal replayed over its own snapshot")
    st:close()

    -- Forward guard: the v5 plugin must refuse a v6 file and leave it alone
    local before = read(base .. ".lua")
    check(before:sub(1, 22) == "local ink = function()" and before:find("return ink\n$"), "v6 envelope")
    old = V5:new(doc)
    check(old.read_only, "v5 code opens a v6 file read-only")
    old:addStroke(1, { w = 5, c = 0, p = { 0.1, 0.1, 0.5, 0.1, 0.2, 0.5 } })
    old:flush()
    old:close()
    eq(read(base .. ".lua"), before, "v5 code did not touch the snapshot")
    check(not read(base .. ".journal"), "v5 code wrote no journal")

    -- Newer than us
    doc, base = newBook()
    local newer = 'local ink = function() return {version=7,pages={["1"]={{id=1,w=5,c=0,u=1,p={1,1,1,2,2,1}}}},anchored={},gone={}} end\nreturn ink\n'
    write(base .. ".lua", newer)
    st = open(doc)
    check(st.read_only and st.newer, "newer version is read-only")
    eq(#st:getStrokes(1), 1, "but shown")
    check(not st:edit(nil, { stroke(1, { u = 1, _k = "1" }) }), "edit refused")
    st:close()
    eq(read(base .. ".lua"), newer, "newer file untouched")
    -- Garbage
    doc, base = newBook()
    write(base .. ".lua", "local x = = 3")
    st = open(doc)
    check(st.read_only and st.unreadable, "garbage is read-only")
    st:edit(nil, { stroke(1, { u = 1, _k = "1" }) })
    st:close()
    eq(read(base .. ".lua"), "local x = = 3", "garbage untouched")
    -- Code in the file has no access to anything
    doc, base = newBook()
    write(base .. ".lua", 'local ink = function() os.remove("x") return {version=6,pages={}} end\nreturn ink\n')
    check(open(doc).unreadable, "sandboxed")
    -- Killed between removing the old snapshot and renaming the new one
    doc, base = newBook()
    st = open(doc)
    st:edit(nil, { stroke(1, { u = 1, _k = "1" }) })
    st:close()
    os.rename(base .. ".lua", base .. ".lua.tmp")
    st = open(doc)
    eq(#st:getStrokes(1), 1, "taken from the .tmp file")
    st:close()
end

section = "merge"
do
    local doc, base = newBook()
    local st = open(doc, 1)
    local shared1, shared2 = stroke(1, { u = 1, _k = "1" }), stroke(2, { u = 1, _k = "1" })
    st:edit(nil, { shared1, shared2 })
    st:close()
    local common = read(base .. ".lua")
    -- Device 2 removes one and writes one
    local conflict = base .. ".sync-conflict-20260101-120000-ABCDEFG.lua"
    st = open(doc, 2)
    st:edit({ st:getStrokes(1)[1] }, { stroke(100, { u = 1, _k = "1" }) })
    st:close()
    write(conflict, read(base .. ".lua"))
    -- Device 1 removes the other and writes one
    write(base .. ".lua", common)
    st = open(doc, 1) -- merges at once
    st:close()
    check(read(conflict .. ".merged") and not read(conflict), "conflict file renamed")
    st = open(doc, 1)
    eq(#st:getStrokes(1), 2, "union minus removed")
    eq(st:getStrokes(1)[1].p[1] + st:getStrokes(1)[2].p[1], 102, "the right two")
    -- The merged file coming back changes nothing
    local want = dump(st)
    write(conflict, common)
    st:close()
    st = open(doc, 1)
    eq(dump(st), want, "removed ink does not come back with an old copy")

    -- Replaced on disk while open
    local all = { pages = {}, anchored = {}, gone = st.data.gone }
    st:each(function(k, s)
        if k then all.pages[k] = all.pages[k] or {} end
        table.insert(k and all.pages[k] or all.anchored, s)
    end)
    local other = Storage.serialize(all)
    st:edit(nil, { stroke(300, { u = 1, _k = "2" }) })
    write(base .. ".lua", (other:gsub("d.gone=", 'addp("5",{{id=12884901889,w=5,c=0,u=1,p={1,1,1,2,2,1}}})\nd.gone=')))
    check(st:mergeExternal(), "external change seen")
    eq(#st:getStrokes(5), 1, "external stroke in")
    eq(#st:getStrokes(2), 1, "own stroke still there")
    check(not st:mergeExternal(), "only once")
    st:close()
    st = open(doc, 1)
    check(#st:getStrokes(5) == 1 and #st:getStrokes(2) == 1, "both saved")
    st:close()

    -- One v5 book, converted on two devices with different layouts
    doc, base = newBook()
    local v5 = 'return {version=5,next_id=3,pages={["1"]={{id=1,w=5,c=0,p={0.1,0.1,0.4,0.2,0.3,0.5}},{id=2,w=5,c=0,p={0.5,0.5,0.4,0.6,0.7,0.6}}}},anchored={}}'
    local function convertOn(device, scale)
        write(base .. ".lua", v5)
        os.remove(base .. ".journal")
        local s = open(doc, device)
        local list = {}
        for i, old in ipairs(s:getStrokes(1)) do
            local p = {}
            for k = 1, #old.p, 3 do
                p[k], p[k + 1], p[k + 2] = old.p[k] * scale, old.p[k + 1] * scale * 1.3, old.p[k + 2]
            end
            list[i] = { old, "1", { w = 5, c = 0, u = 1, p = p } }
        end
        local first = s:getStrokes(1)[1]
        s:convert(list)
        check(first.u == 1 and s:has(first), "converted in place")
        s:close()
        return read(base .. ".lua")
    end
    local two = convertOn(2, 700)
    convertOn(1, 650)
    write(conflict:gsub("/b%d+/", "/b" .. book_n .. "/"), two)
    st = open(doc, 1)
    eq(#st:getStrokes(1), 2, "converted twice, kept once")
    st:close()

    -- Same v5 id, different ink
    doc, base = newBook()
    write(base .. ".lua", 'return {version=5,pages={["1"]={{id=1,w=5,c=0,p={0.1,0.1,0.4,0.2,0.3,0.5}}}},anchored={}}')
    st = open(doc, 1)
    write(base .. ".x", 'return {version=5,pages={["1"]={{id=1,w=5,c=0,p={0.6,0.1,0.9,0.5,0.4,0.5,0.5,0.6,0.1}}}},anchored={}}')
    check(st:merge(base .. ".x"), "merge()")
    eq(#st:getStrokes(1), 2, "id collision keeps both")
    check(not st:merge(base .. ".nothing"), "no such file")
    st:close()
end

section = "moving books"
do
    local doc, base = newBook()
    local st = open(doc)
    st:edit(nil, { stroke(1, { u = 1, _k = "1" }) })
    st:close()
    local dir = doc:match("(.*)/")
    lfs.mkdir(dir .. "/sub")
    local new = dir .. "/sub/renamed.epub"
    write(new, "x")
    Storage.relocate(doc, new, true)
    check(read(base .. ".lua"), "copy leaves the original")
    eq(#open(new):getStrokes(1), 1, "copy has the ink")
    local third = dir .. "/third.epub"
    os.rename(new, third)
    Storage.relocate(new, third, false)
    check(not read(dir .. "/sub/renamed.sdr/" .. NAME .. ".lua"), "move takes the ink away")
    eq(#open(third):getStrokes(1), 1, "moved")
    -- Onto a book with ink of its own
    st = open(third, 9)
    st:edit(nil, { stroke(44, { u = 1, _k = "1" }) })
    st:close()
    Storage.relocate(doc, third, false)
    eq(#open(third):getStrokes(1), 2, "both kept")
    Storage.relocate(third, nil)
    eq(#open(third):getStrokes(1), 2, "kept while the book exists")
    os.remove(third)
    Storage.relocate(third, nil)
    check(not read(dir .. "/third.sdr/" .. NAME .. ".lua"), "deleted with the book")
    -- Two books of one name in one folder share the ink file
    doc, base = newBook()
    dir = doc:match("(.*)/")
    st = open(doc)
    st:edit(nil, { stroke(1, { u = 1, _k = "1" }) })
    st:close()
    write(dir .. "/book.pdf", "x")
    os.rename(doc, dir .. "/other.epub")
    Storage.relocate(doc, dir .. "/other.epub", false)
    check(read(base .. ".lua") and read(dir .. "/other.sdr/" .. NAME .. ".lua"), "ink stays for a book of the same name")
    Storage.relocate(dir .. "/none.epub", dir .. "/none2.epub", false)
    check(not lfs.attributes(dir .. "/none2.sdr"), "no folder for books without ink")
end

section = "write failure"
do
    local doc = tmp .. "/missing/dir/book.epub"
    local st = open(doc)
    local ok = pcall(st.edit, st, nil, { stroke(1, { u = 1, _k = "1" }) })
    check(ok and st.write_failed, "reported, not thrown")
    eq(#st:getStrokes(1), 1, "ink still in memory")
end

-- Strokes on page 1, told apart by their first x
local function pstroke(x) return stroke(x, { u = 1, _k = "1" }) end
local function xs(st)
    local t = {}
    for _, s in ipairs(st:getStrokes(1)) do t[#t + 1] = s.p[1] end
    table.sort(t)
    return table.concat(t, " ")
end
local CONFLICT = ".sync-conflict-20260101-120000-ABCDEFG"

section = "full disk"
do
    -- Everything written to /dev/full fails, but only when it is flushed
    local doc, base = newBook()
    local st = open(doc)
    st:edit(nil, { pstroke(1) })
    st:close()
    st = open(doc)
    st:edit(nil, { pstroke(2) })
    lfs.link("/dev/full", base .. ".lua.tmp", true)
    st:close()
    check(st.write_failed, "failed save is noticed")
    if check(lfs.symlinkattributes(base .. ".lua", "mode") == "file", "good snapshot not replaced") then
        check(read(base .. ".journal"), "journal kept")
        eq(xs(open(doc)), "1 2", "nothing lost")
    end

    -- The journal cannot be written for a while
    doc, base = newBook()
    st = open(doc)
    st:edit(nil, { pstroke(1) })
    st:edit(nil, { pstroke(2) })
    local good = st.journal
    st.journal = { -- the line gets only so far
        write = function(_f, lines) good:write(lines:sub(1, 30)) return good:flush() end,
        flush = function() return nil, "No space left on device" end,
    }
    st:edit(nil, { pstroke(3) })
    check(st.write_failed, "failed journal line is noticed")
    st.journal = good
    st:edit(nil, { pstroke(4) })
    kill(st)
    local copy_doc, copy = newBook()
    write(copy .. ".lua", read(base .. ".lua"))
    write(copy .. ".journal", read(base .. ".journal"))
    eq(xs(open(copy_doc)), "1 2 4", "line after a failed one is whole")
    st:flush()
    check(not st.write_failed, "saved again")
    kill(st)
    eq(xs(open(doc)), "1 2 3 4", "flush saves what had failed")

    -- Backup of an old format
    doc, base = newBook()
    local v5 = 'return {version=5,pages={["1"]={{id=1,w=5,c=0,p={0.1,0.1,0.4,0.2,0.3,0.5}}}},anchored={}}'
    write(base .. ".lua", v5)
    lfs.link("/dev/full", base .. ".v5.bak.tmp", true)
    st = open(doc)
    st:edit(nil, { pstroke(5) })
    check(st.write_failed and not lfs.symlinkattributes(base .. ".v5.bak"), "cut-off backup does not count")
    eq(read(base .. ".lua"), v5, "old file stays without a backup")
    os.remove(base .. ".v5.bak.tmp")
    st:flush()
    eq(read(base .. ".v5.bak"), v5, "backup complete")
    st:close()
    eq(#open(doc):getStrokes(1), 2, "then upgraded")
end

section = "erased ids"
do
    local doc, base = newBook()
    local st = open(doc, 1)
    st:edit(nil, { pstroke(1) })
    st:close()
    local common = read(base .. ".lua")
    st = open(doc, 1)
    local a, b = pstroke(3), pstroke(4)
    st:edit(nil, { a, b })
    st:edit({ a, b })
    st:close()
    local mine = read(base .. ".lua")
    -- The file of device 2 won, ours became the conflict copy
    write(base .. ".lua", common)
    write(base .. CONFLICT .. ".lua", mine)
    st = open(doc, 1)
    local c, d = pstroke(101), pstroke(102)
    check(st:edit(nil, { c }) and st:edit(nil, { d }) and st:has(c) and st:has(d), "new strokes after merging erased ones")
    st:close()
    eq(xs(open(doc, 1)), "1 101 102", "and they are saved")
    local ok, changed = pcall(st.edit, st, nil, { { w = 5, c = 0 } })
    check(ok and not changed, "a stroke that is not taken is not a change")
end

section = "journal of another device"
do
    local doc, base = newBook()
    local st = open(doc, 1)
    st:edit(nil, { pstroke(1) })
    st:close()
    local common = read(base .. ".lua")
    local b = open(doc, 2)
    b:edit(nil, { pstroke(50), pstroke(51) })
    b:edit({ b:getStrokes(1)[1] }, { pstroke(52) })
    kill(b)
    local theirs = read(base .. ".journal")
    local function fresh()
        os.remove(base .. ".journal")
        write(base .. ".lua", common)
        return open(doc, 1)
    end
    local function deliver()
        write(base .. ".sync", theirs)
        os.rename(base .. ".sync", base .. ".journal")
    end
    -- Arrives while the book is open, before anything is written
    st = fresh()
    deliver()
    st:edit(nil, { pstroke(2) })
    st:close()
    eq(xs(open(doc, 1)), "2 50 51 52" , "taken in by the first stroke")
    -- After the last one
    st = fresh()
    st:edit(nil, { pstroke(2) })
    deliver()
    st:close()
    eq(xs(open(doc, 1)), "2 50 51 52", "taken in on close")
    -- In place of the open journal, then killed
    st = fresh()
    st:edit(nil, { pstroke(2) })
    deliver()
    st:edit(nil, { pstroke(3) })
    kill(st)
    eq(xs(open(doc, 1)), "2 3 50 51 52", "replaced journal, killed")
    -- Seen on resume, then killed after the flush
    st = fresh()
    st:edit(nil, { pstroke(2) })
    deliver()
    check(st:mergeExternal(), "resume sees it")
    eq(xs(st), "2 50 51 52", "and shows it")
    st:flush()
    kill(st)
    eq(xs(open(doc, 1)), "2 50 51 52", "saved by flush")
    -- Only read: the file stays for the next time
    st = fresh()
    deliver()
    st:close()
    eq(read(base .. ".journal"), theirs, "not touched without a change")
    -- Our journal taken away
    st = fresh()
    st:edit(nil, { pstroke(2) })
    os.remove(base .. ".journal")
    st:edit(nil, { pstroke(3) })
    kill(st)
    eq(xs(open(doc, 1)), "1 2 3", "journal deleted by somebody")
    -- Own journal: appended to, not folded in at every stroke
    st = fresh()
    st:edit(nil, { pstroke(2) })
    st:edit(nil, { pstroke(3) })
    eq(read(base .. ".lua"), common, "snapshot not rewritten for own strokes")
    st:close()
    -- A page clear of the old plugin knows nothing of new strokes
    st = fresh()
    st:edit(nil, { pstroke(2) })
    write(base .. CONFLICT .. ".journal", 'C("1")\n')
    kill(st)
    eq(xs(open(doc, 1)), "1 2", "old page clear leaves new ink")
end

section = "copied device number"
do
    local doc, base = newBook()
    local st = open(doc, 1)
    st:edit(nil, { pstroke(1) })
    st:close()
    local common = read(base .. ".lua")
    local function writeOn(...)
        write(base .. ".lua", common)
        local s = open(doc, 1)
        s:edit(nil, { ... })
        kill(s)
        local journal = read(base .. ".journal")
        s = open(doc, 1)
        s:close()
        return read(base .. ".lua"), journal
    end
    local dot = { w = 5, c = 0, u = 1, _k = "1", p = { 70, 9, 0.5, 70, 9, 0.5 } }
    local dot2 = { w = 5, c = 0, u = 1, _k = "1", p = { 90, 9, 0.5, 90, 9, 0.5 } }
    local two, two_journal = writeOn(pstroke(20), pstroke(21), dot)
    local one = writeOn(pstroke(300), pstroke(301), dot2)
    write(base .. CONFLICT .. ".lua", two)
    st = open(doc, 1)
    eq(xs(st), "1 20 21 70 90 300 301", "both kept")
    st:close()
    local merged = read(base .. ".lua")
    -- The other device takes in the result, and back again: no doubles
    write(base .. ".lua", two)
    write(base .. CONFLICT .. ".lua", merged)
    st = open(doc, 1)
    eq(xs(st), "1 20 21 70 90 300 301", "both kept on the other device")
    st:close()
    local back = read(base .. ".lua")
    write(base .. ".lua", merged)
    write(base .. CONFLICT .. ".lua", back)
    st = open(doc, 1)
    eq(xs(st), "1 20 21 70 90 300 301", "no doubles")
    st:close()
    -- The same with a journal; its R means its own stroke
    write(base .. ".lua", one)
    write(base .. CONFLICT .. ".journal", two_journal .. "R{" .. string.format("%.0f", ID + 2) .. "}\n")
    st = open(doc, 1)
    eq(xs(st), "1 21 70 90 300 301", "journal: both kept")
    st:close()
end

section = "files replaced while open"
do
    -- By one of a newer plugin
    local doc, base = newBook()
    local st = open(doc, 1)
    st:edit(nil, { pstroke(1) })
    st:edit(nil, { pstroke(2) })
    local newer = 'local ink = function() return {version=7,pages={},anchored={},gone={}} end\nreturn ink\n'
    write(base .. ".lua", newer)
    st:mergeExternal()
    check(st.newer and st.read_only, "newer format noticed")
    st:close()
    eq(read(base .. ".lua"), newer, "and left alone")
    local aside
    for name in lfs.dir(doc:match("(.*)/") .. "/book.sdr") do
        if name:find("sync-conflict", 1, true) then aside = base:match("(.*)/") .. "/" .. name end
    end
    if check(aside, "our ink is put aside") then
        os.remove(base .. ".journal")
        os.remove(base .. ".lua")
        eq(xs(open(doc, 1)), "1 2", "where the next plugin merges it")
    end
    -- By garbage or an empty file, with nothing else to save
    for _, junk in ipairs({ "local x = = 3", "" }) do
        doc, base = newBook()
        st = open(doc, 1)
        st:edit(nil, { pstroke(1) })
        st:close()
        st = open(doc, 1)
        write(base .. ".lua", junk)
        st:mergeExternal()
        st:close()
        eq(xs(open(doc, 1)), "1", "ink written back over junk")
    end
end

section = "moving backups"
do
    local doc, base = newBook()
    local st = open(doc)
    st:edit(nil, { pstroke(1) })
    st:close()
    write(base .. ".v5.bak", "old 1")
    write(base .. ".unreadable.1.bak", "broken")
    local to, to_base = newBook()
    st = open(to)
    st:edit(nil, { pstroke(2) })
    st:close()
    write(to_base .. ".v5.bak", "old 2")
    os.remove(to)
    os.rename(doc, to)
    Storage.relocate(doc, to, false)
    eq(#open(to):getStrokes(1), 2, "ink of both")
    eq(read(to_base .. ".v5.bak"), "old 2", "backup of the target stays")
    eq(read(to_base .. ".2.v5.bak"), "old 1", "backup of the source next to it")
    eq(read(to_base .. ".unreadable.1.bak"), "broken", "other files too")
    check(not read(base .. ".lua") and not read(base .. ".v5.bak"), "nothing left at the old place")
end

section = "page space"
local Renderer = require("renderer")
local PageSpace = require("page_space")
local Geom = require("ui/geometry")
do
    local doc = newBook()
    local st = open(doc)
    local screen = { getWidth = function() return 1000 end, getHeight = function() return 1400 end }
    local view = {
        state = { page = 4, zoom = 2, rotation = 0, offset = Geom:new{ x = 50, y = 0 } },
        visible_area = Geom:new{ x = 100, y = 300, w = 900, h = 1400 },
        page_states = {}, page_gap = { height = 8 },
    }
    local ui = { view = view, document = { configurable = { text_wrap = 0 } } }
    local space = PageSpace.new(ui, st, screen)
    local px = { 200, 400, 0.5, 300, 500, 0.5, 5000, 500, 0.5 }
    local s, tx = space:place(px, { w = 6, c = 0, t = "b" }, {})
    eq(s._k, "4", "page")
    eq(s.p[1], (200 - 50 + 100) / 2, "x in page units")
    eq(s.p[2], (400 + 300) / 2, "y in page units")
    eq(s.w, 3, "width in page units")
    near(tx.ox + s.p[7] * tx.sx, 5000, 0.01, "points outside the view map as well")
    st:edit(nil, { s })
    eq(#space:visible(), 1, "visible")
    local key = space:viewKey()
    view.visible_area.y = 310
    check(space:viewKey() ~= key, "pan changes the key")
    -- Zoomed out
    view.state.zoom, view.visible_area = 1, Geom:new{ x = 0, y = 0, w = 500, h = 700 }
    local it = space:visible()[1]
    eq(it.tx.ox + it.stroke.p[1] * it.tx.sx, 50 + 125, "follows zoom")
    -- Reflow
    ui.document.configurable.text_wrap = 1
    eq(space:blocked(), "reflow", "reflow blocks")
    eq(#space:visible(), 0, "nothing shown")
    check(not space:place(px, { w = 6, c = 0 }, {}), "nothing placed")
    ui.document.configurable.text_wrap = 0
    -- Scroll mode: two pages
    view.page_scroll = true
    view.page_states = {
        { page = 4, zoom = 1.5, rotation = 0, offset = Geom:new{ x = 0, y = 0 }, visible_area = Geom:new{ x = 0, y = 600, w = 900, h = 400 } },
        { page = 5, zoom = 1.5, rotation = 0, offset = Geom:new{ x = 20, y = 0 }, visible_area = Geom:new{ x = 0, y = 0, w = 900, h = 900 } },
    }
    s = space:place({ 100, 390, 0.5, 100, 600, 0.5 }, { w = 3, c = 0 }, {})
    eq(s._k, "4", "stroke belongs to the page under its first point")
    near(s.p[2], 990 / 1.5, 0.01, "page 4 row")
    s = space:place({ 100, 508, 0.5, 100, 600, 0.5 }, { w = 3, c = 0 }, {})
    eq(s._k, "5", "second page")
    near(s.p[1], 80 / 1.5, 0.01, "second page x")
    near(s.p[2], 100 / 1.5, 0.01, "second page y")
    eq(space:viewAt(403).page, 4, "gap goes to the nearest page")
    eq(space:viewAt(1399).page, 5, "below the last page")
    st:close()
end

section = "tools"
local Tools = require("tools")
local function settings(data)
    data = data or {}
    return {
        data = data,
        readSetting = function(_s, k) return data[k] end,
        saveSetting = function(_s, k, v) data[k] = v end,
    }
end
do
    local store = settings({ boox_pen_width = 7, boox_pen_ink_weight = 1.2 })
    local t = Tools.new(store)
    local w, c, kind = t:ink()
    check(w == 7 and c == 0 and kind == nil and t.weight == 1.2, "old settings kept")
    check(t:set("highlighter", { width = 60, color = 0xAA }), "set")
    check(not t:set("brush"), "unknown tool refused")
    w, c, kind = t:ink()
    check(w == 60 and c == 0xAA and kind == "h", "highlighter ink")
    eq(t:pen().weight, 1, "highlighter ignores the weight")
    t:set("pen", { kind = "p" })
    t:set("eraser", { part = true, width = 48 })
    t = Tools.new(store)
    eq(t.data.tool, "pen", "a new session starts with a pen")
    local st = t:state()
    check(st.kind == "p" and st.part and st.eraser_width == 48, "persisted")
    eq(store.data.boox_pen_width, 7, "fountain width still in its old key")
    -- One set of defaults per instance
    t:set("eraser", { hl_only = true })
    check(not Tools.new(settings()):eraser().hl_only, "defaults not shared")
end

section = "eraser"
do
    local tx = { sx = 1, sy = 1, ox = 0, oy = 0, ws = 1 }
    local line = { w = 5, c = 0, u = 1, p = { 0, 100, 0.2, 100, 100, 0.4, 200, 100, 0.6 } }
    local function cut(path, reach, s)
        s = s or line
        local x0, y0, x1, y1 = math.huge, math.huge, -math.huge, -math.huge
        for j = 1, #path, 3 do
            x0, x1 = math.min(x0, path[j]), math.max(x1, path[j])
            y0, y1 = math.min(y0, path[j + 1]), math.max(y1, path[j + 1])
        end
        local box = { x0, y0, x1, y1 }
        return Tools.cutStroke(s, tx, path, box, reach), Tools.strokeHit(s, tx, path, box, reach)
    end
    local pieces, hit = cut({ 150, 50, 0, 150, 150, 0 }, 10)
    check(hit and #pieces == 2, "cut in two")
    eq(table.concat(pieces[1], ","), "0,100,0.2,100,100,0.4,140,100,0.48", "left piece")
    eq(table.concat(pieces[2], ","), "160,100,0.52,200,100,0.6", "right piece")
    pieces, hit = cut({ 150, 50, 0, 150, 80, 0 }, 10)
    check(pieces == nil and not hit, "miss")
    pieces = cut({ -20, 100, 0, 220, 100, 0 }, 10)
    eq(#pieces, 0, "all gone")
    pieces = cut({ 100, 100, 0 }, 10)
    check(#pieces == 2 and pieces[1][4] == 90 and pieces[2][1] == 110, "single point, over a joint")
    pieces, hit = cut({ 60, 0, 0, 60, 300, 0, 170, 300, 0, 170, 0, 0 }, 5)
    eq(#pieces, 3, "two passes")
    local dot = { w = 5, c = 0, u = 1, p = { 10, 10, 0.5, 10, 10, 0.5 } }
    pieces, hit = cut({ 12, 0, 0, 12, 20, 0 }, 5, dot)
    check(hit and #pieces == 0, "dot")
    -- Never closer to the eraser than its reach, nothing else lost
    math.randomseed(5)
    local bad = 0
    for _ = 1, 400 do
        local s, path = { w = 3, u = 1, p = {} }, {}
        for j = 1, 24, 3 do s.p[j], s.p[j + 1], s.p[j + 2] = math.random(0, 300), math.random(0, 300), 0.5 end
        for j = 1, 9, 3 do path[j], path[j + 1], path[j + 2] = math.random(0, 300), math.random(0, 300), 0 end
        local function dist(x, y)
            local best = math.huge
            for j = 1, 6, 3 do
                local ax, ay, bx, by = path[j], path[j + 1], path[j + 3], path[j + 4]
                local vx, vy = bx - ax, by - ay
                local t = math.max(0, math.min(1, ((x - ax) * vx + (y - ay) * vy) / math.max(1e-9, vx * vx + vy * vy)))
                best = math.min(best, math.sqrt((ax + t * vx - x) ^ 2 + (ay + t * vy - y) ^ 2))
            end
            return best
        end
        local function length(p, far)
            local len = 0
            for j = 1, #p - 5, 3 do
                local dx, dy = p[j + 3] - p[j], p[j + 4] - p[j + 1]
                local l = math.sqrt(dx * dx + dy * dy) / 50
                for i = 0, 49 do
                    local d = dist(p[j] + dx * (i + 0.5) / 50, p[j + 1] + dy * (i + 0.5) / 50)
                    if d > 15 then len = len + l elseif far and d < 14.9 then bad = bad + 1 end
                end
            end
            return len
        end
        local out = cut(path, 15, s)
        if out then
            local kept = 0
            for _, p in ipairs(out) do kept = kept + length(p, true) end
            if math.abs(kept - length(s.p)) > 0.03 * length(s.p) + 5 then bad = bad + 1 end
        end
    end
    eq(bad, 0, "random strokes")
end

section = "history"
do
    local History = require("history")
    local h = History.new(3)
    check(h:undo() == nil and not h:canUndo(), "empty")
    for i = 1, 5 do h:add(nil, { "s" .. i }) end
    local n = 0
    while h:canUndo() do
        local removed = h:undo()
        eq(removed[1], "s" .. (5 - n), "order")
        n = n + 1
    end
    eq(n, 3, "bounded")
    eq(select(2, h:redo())[1], "s3", "redo")
    h:add({ "a" }, { "b" })
    check(not h:canRedo(), "a new step drops redo")
    -- One eraser pass, cutting a piece it has just made
    local tag = {}
    h = History.new()
    h:add({ "S" }, { "S1", "S2" }, tag)
    h:add({ "S2", "T" }, { "S3" }, tag)
    local removed, added = h:undo()
    eq(table.concat(removed, " "), "S1 S3", "pass: to remove")
    eq(table.concat(added, " "), "S T", "pass: to put back")
    h:redo()
    h:add({ "U" }, {}, tag)
    eq(table.concat(select(2, h:undo()), " "), "U", "an undone step is closed")
end

section = "history + storage"
do
    local History = require("history")
    local doc = newBook()
    local st, h = open(doc), History.new()
    local a, b = stroke(1, { u = 1, _k = "1" }), stroke(2, { u = 1, _k = "1" })
    st:edit(nil, { a }) h:add(nil, { a })
    st:edit(nil, { b }) h:add(nil, { b })
    st:edit({ a, b }, nil) h:add({ a, b }, nil)
    local r, d = h:undo()
    st:edit(r, d)
    eq(#st:getStrokes(1), 2, "undone erase")
    r, d = h:undo()
    st:edit(r, d)
    check(#st:getStrokes(1) == 1 and st:getStrokes(1)[1] == a, "older step still finds its stroke")
    r, d = h:redo() st:edit(r, d)
    r, d = h:redo() st:edit(r, d)
    eq(#st:getStrokes(1), 0, "redone")
    r, d = h:undo() st:edit(r, d)
    local want = dump(st)
    kill(st)
    st = open(doc)
    eq(dump(st), want, "journal agrees")
    st:close()
end

section = "renderer"
local BB = require("ffi/blitbuffer")
local InkLayer = require("ink_layer")
do
    eq(Renderer.pointWidth(nil, 5, 0.5, 1), 5 * 1.05, "fountain")
    eq(Renderer.pointWidth(nil, 20, 1, 1.5), 24, "fountain limit")
    eq(Renderer.pointWidth("b", 4, 0.1, 1.5), 6, "ballpoint")
    near(Renderer.pointWidth("p", 5, 0.5, 1), 4.25, 1e-9, "pencil")
    eq(Renderer.pointWidth("h", 40, 0.1, 1.5), 40, "highlighter")
    eq(Renderer.pointWidth("h", 40, 0.1, 1, 2), 80, "scaled")
    -- The lightest real strokes peak at 20 of 4096
    for _, kind in ipairs({ "f", "b", "p" }) do
        for _, width in ipairs({ 1, 5 }) do
            local bb = BB.new(60, 40, BB.TYPE_BB8)
            bb:fill(BB.COLOR_WHITE)
            Renderer.renderStroke(bb, { w = width, c = 0, t = kind ~= "f" and kind or nil,
                p = { 5, 5, 0, 30, 17, 0.005, 55, 30, 0 } }, { sx = 1, sy = 1, ox = 0, oy = 0 }, 1)
            local solid = true
            for x = 5, 54 do
                local any = false
                for y = 0, 39 do any = any or bb:getPixel(x, y).a == 0 end
                solid = solid and any
            end
            check(solid, "light stroke without holes", kind, width)
            bb:free()
        end
    end
    -- KOReader's own setting: the C blitter
    BB:setUseCBB(true)
    check(BB:enableCBB(true), "C blitter")
    for _, night in ipairs({ false, true }) do
        for _, kind in ipairs({ BB.TYPE_BB8, BB.TYPE_BBRGB32 }) do
            local name = (night and "night " or "day ") .. kind .. " "
            local bb = BB.new(200, 100, kind)
            if night then bb:invert() end
            bb:fill(BB.COLOR_WHITE)
            bb:paintRect(50, 0, 20, 100, BB.COLOR_BLACK) -- "text"
            local layer = InkLayer.new(200, 100)
            local tx = { sx = 1, sy = 1, ox = 0, oy = 0 }
            local function h(y) return { w = 30, c = 0xCC, t = "h", p = { 10, y, 1, 190, y, 1 } } end
            layer:addStroke({ w = 6, c = 0, t = "b", p = { 100, 0, 1, 100, 99, 1 } }, tx, 1)
            layer:addStroke(h(40), tx, 1)
            layer:addStroke(h(45), tx, 1)
            layer:compose(bb, 0, 0)
            local function at(x, y) return bb:getPixel(x, y):getColor8().a end
            near(at(30, 45), 0xCC, 1, name .. "highlighted paper")
            eq(at(60, 45), 0, name .. "text stays black")
            eq(at(100, 45), 0, name .. "pen over highlighter")
            eq(at(30, 90), 255, name .. "paper")
            bb:free()
            layer:free()
        end
    end
end

section = "lasso"
do
    G_reader_settings = require("luasettings"):open(tmp .. "/settings.lua") -- luacheck: ignore
    G_defaults = require("luadefaults"):open() -- luacheck: ignore
    local Screen = require("device").screen
    require("document/canvascontext"):init(require("device"))
    local W, H = Screen:getWidth(), Screen:getHeight()
    local Selection = require("selection")
    local tx = { sx = 2, sy = 2, ox = 10, oy = 20, ws = 2 }
    local function item(x, y, len) return { stroke = { w = 3, c = 0, u = 1, p = { x, y, 0.5, x + len, y, 0.5 } }, tx = tx } end
    local box = { 0, 0, 0, 200, 0, 0, 200, 200, 0, 0, 200, 0 }
    local items = { item(10, 10, 50), item(60, 10, 100), item(300, 300, 10) }
    local picked = Selection.pick(items, box)
    check(#picked == 1 and picked[1] == items[1], "mostly inside")
    eq(#Selection.pick(items, { 0, 0, 0, 5, 5, 0 }), 0, "a tap selects nothing")
    local ring = { 0, 0, 0, 200, 0, 0, 200, 200, 0, 100, 60, 0, 0, 200, 0 }
    eq(#Selection.pick({ item(20, 60, 40) }, ring), 0, "hollow shape")
    local px = Selection.toPx(items[1])
    check(px.w == 6 and px.p[1] == 30 and px.p[4] == 130, "to px")
    local out = Selection.transform({ px }, 2, 30, 40, 5, 7)[1]
    check(out.w == 12 and out.p[1] == 35 and out.p[4] == 235 and out.p[2] == 47, "scale and move")

    -- The whole path through a document
    local doc = newBook()
    local st = open(doc)
    local view = { state = { page = 1, zoom = 1, offset = Geom:new{ x = 0, y = 0 } }, visible_area = Geom:new{ x = 0, y = 0, w = W, h = H } }
    local ui = { view = view, document = { configurable = {} } }
    local space = PageSpace.new(ui, st, Screen)
    local steps = 0
    local plug = {
        ui = ui, space = space, tools = Tools.new(settings()),
        editInk = function(_s, removed, added) steps = steps + 1 return st:edit(removed, added) end,
    }
    local s = space:place({ 20, 20, 0.5, 60, 20, 0.5 }, { w = 5, c = 0 }, {})
    st:edit(nil, { s })
    local sel = Selection.new(plug, Selection.pick(space:visible(), box))
    check(sel:move(30, 40), "move")
    local now = st:getStrokes(1)[1]
    check(#st:getStrokes(1) == 1 and now.p[1] == 50 and now.p[2] == 60, "moved")
    check(sel:resize(2, 50, 60), "resize")
    now = st:getStrokes(1)[1]
    check(now.p[4] == 130 and now.w == 10, "resized with its width")
    check(sel:restyle({ kind = "h" }), "restyle")
    now = st:getStrokes(1)[1]
    check(now.t == "h" and now.w == 40 and now.c == 0xCC, "highlighter look")
    check(sel:restyle({ kind = "f", color = 0x55 }), "restyle back")
    now = st:getStrokes(1)[1]
    check(now.t == nil and now.w == 5 and now.c == 0x55, "pen look")
    eq(steps, 4, "one step each")
    check(sel:cut() and #st:getStrokes(1) == 0, "cut")
    view.state.page = 2
    local pasted = Selection.paste(plug, W / 2, H / 2)
    check(pasted and #st:getStrokes(2) == 1, "pasted on another page")
    near((st:getStrokes(2)[1].p[1] + st:getStrokes(2)[1].p[4]) / 2, W / 2, 0.02, "centred")
    Selection.paste(plug, 0, 0)
    check(st:getStrokes(2)[2].p[1] >= 0, "kept on the screen")
    st:close()
end

section = "onyx backend"
do
    local JSON = require("json")
    local calls, batch, down = {}, "", false
    local function log(name) return function(...) calls[#calls + 1] = { name, ... } return true end end
    local fake = {
        booxIsSupported = function() return true end,
        booxIsPenDown = function() return down and 1 or 0 end, -- a raw JNI boolean
        booxPollStrokes = function() local b = batch batch = "" return b end,
        booxSetDrawingMode = log("mode"), booxSetPenWidth = log("width"), booxSetPenColor = log("color"),
        einkUpdate = log("eink"),
    }
    local real = package.loaded.android
    package.loaded.android = fake
    local b = require("backends/onyx").detect()
    check(b, "detected")
    b.partial_post = false
    local t = Tools.new(settings({ boox_pen_ink_weight = 1.5 }))
    check(b:start({ pen = t:pen(), exclude = { { x = 0, y = 0.5, w = 9.5, h = 120 } } }), "starts, also without booxSetPenStyle")
    local mode
    for _, c in ipairs(calls) do
        if c[1] == "width" then eq(c[2], 7.5, "live width has the weight") end
        if c[1] == "mode" then mode = c end
    end
    check(mode[2] == true and JSON.decode(mode[3])[1].h == 120, "exclude rects")
    check(not b:isPenActive() and b:penState() == "away", "0 is false")
    down = true
    check(b:isPenActive(), "pen down")
    eq(b:poll(), nil, "no strokes")
    batch = "{{w=7.5,p={1,2,0.5,3,4,0.5}},{e=1,p={1,2,0.5}}}"
    local s = b:poll()
    check(#s == 2 and not s[1].e and s[2].e == 1, "stroke and rubber end")
    t:set("lasso")
    b:setPen(t:pen())
    batch = "{{w=2,p={1,2,0.5,3,4,0.5}}}"
    eq(b:poll()[1].l, 1, "lasso marked")
    calls = {}
    b:screenUpdated(10, 20, 30, 40, false)
    b:screenUpdated(10, 20, 30, 40, true)
    check(#calls == 1 and calls[1][2] == 0x40000000 and calls[1][4] == 10 and calls[1][7] == 40, "refresh forwarded once")
    b:setExclude({})
    check(#calls == 3 and calls[2][2] == false and calls[3][2] == true, "old bridge: new rects restart the session")
    fake.booxSetExcludeRects = log("exclude")
    b:setExclude({})
    eq(calls[4][1], "exclude", "new bridge: rects alone")
    fake.booxPollStrokes = function() error("JNI") end
    eq(b:poll(), nil, "JNI error contained")
    b:stop()
    calls = {}
    b:screenUpdated(1, 1, 1, 1)
    eq(#calls, 0, "silent when stopped")
    fake.booxSetDrawingMode = function() error("JNI") end
    eq(b:start({ pen = t:pen(), exclude = {} }), false, "failed start")
    package.loaded.android = real
end

section = "large files"
do
    local large_file, large_journal = Storage.LARGE_FILE, Storage.LARGE_JOURNAL
    Storage.LARGE_FILE, Storage.LARGE_JOURNAL = 1000, 8000
    local OldStorage = dofile(tests .. "/fixtures/epub_storage_v6_full.lua")
    local serialize = require("ink_file").serializeStroke

    -- 40 pages and 30 chapters with 5 strokes each
    local function bigBook()
        local doc, base = newBook()
        local st, list = open(doc), {}
        for i = 1, 200 do list[i] = stroke(i, { u = 1, _k = tostring((i - 1) % 40 + 1), m = 1.7e9 + i }) end
        for i = 1, 150 do
            list[#list + 1] = stroke(i, { a = "/body/DocFragment[" .. (i - 1) % 30 + 1 .. "]/body/p[" .. i .. "]/text().0",
                fs = 30, m = 1.7e9 + i })
        end
        st:edit(nil, list)
        st:close()
        return doc, base, dump(st)
    end
    local function loaded(st)
        local n = 0
        for _, sec in ipairs(st.stored) do if sec.list then n = n + 1 end end
        return n
    end
    local function sorted(text)
        local lines = {}
        for l in text:gmatch("[^\n]+") do lines[#lines + 1] = l end
        table.sort(lines)
        return table.concat(lines, "\n")
    end
    local function sub(text, from, to, n)
        local out, hits = text:gsub(from, to, n)
        check(hits > 0, "test file: " .. from)
        return out
    end

    local doc, base, want = bigBook()
    local good = read(base .. ".lua")
    check(good:find("\n--BOOXPEN INDEX 1\n", 1, true) and good:sub(-11) == "\nreturn ink\n" or good:sub(-12) == "\nreturn ink\n",
        "has an index and ends as before")
    local st = open(doc)
    eq(loaded(st), 0, "opening reads no strokes")
    eq(#st:getStrokes(7), 5, "a page")
    eq(loaded(st), 1, "only that page")
    local pages, anchors = st:summary()
    eq(size(pages) + size(anchors), 190, "summary")
    eq(pages["3"].last_modified, 1.7e9 + 163, "newest stroke of a page")
    eq(anchors["/body/DocFragment[2]/body/p[32]/text().0"].last_modified, 1.7e9 + 32, "newest stroke of an anchor")
    eq(loaded(st), 1, "without reading strokes")
    eq(dump(st), want, "all strokes")
    check(loaded(st) <= Storage.KEEP_PAGES + Storage.KEEP_ANCHORED, "and most of them dropped again", loaded(st))
    st:close()

    -- The previous plugin reads it
    OldStorage.device = 7
    local old, new = OldStorage:new(doc), open(doc)
    local n, same = 0, not old.unreadable and not old.read_only
    local function compare(theirs, ours)
        same = same and #theirs == #ours
        for i, s in ipairs(theirs) do
            n = n + 1
            same = same and serialize(s) == serialize(ours[i])
        end
    end
    for key, list in pairs(old.data.pages) do compare(list, new:getStrokes(key)) end
    compare(old:getAnchored(), new:getAnchored())
    check(same, "previous version has the same strokes, ids and order")
    eq(n, 350, "all of them")
    old:close()
    new:close()

    -- Few changes stay in the journal
    st = open(doc)
    st:edit({ st:getStrokes(3)[1] }, { stroke(500, { u = 1, _k = "50" }) })
    want = dump(st)
    st:close()
    check(read(base .. ".journal") and read(base .. ".lua") == good, "not written again for two changes")
    st = open(doc)
    eq(dump(st), want, "journal is replayed")
    check(read(base .. ".journal") and not st.write_failed, "and still left")
    st:flush()
    check(read(base .. ".lua") == good, "flush has nothing to do")
    -- Another device replaces the journal: folded in, though the file is large
    write(base .. ".journal", "S(\"2\"," .. serialize(stroke(900, { u = 1, id = 9 * ID + 1, m = 1.7e9 })) .. ")\n")
    st:flush()
    check(not read(base .. ".journal"), "replaced journal is folded in")
    check(st:find(9 * ID + 1) and #st:getStrokes(50) == 1 and #st:getStrokes(3) == 4, "with what either had")
    -- A journal that has grown
    for i = 1, 300 do st:addStroke(60, stroke(i, { u = 1 })) end
    st:close()
    check(not read(base .. ".journal"), "a long journal is folded in")
    st = open(doc)
    eq(#st:getStrokes(60), 300, "with all strokes")
    st:close()

    -- Undo and redo of a stroke whose page was dropped from memory
    doc, base, want = bigBook()
    st = open(doc)
    local s = st:getStrokes(20)[1]
    for page = 21, 40 do st:getStrokes(page) end
    eq(st.pages["20"].list, nil, "page 20 is dropped")
    check(st:has(s), "its stroke is still known")
    check(st:getStrokes(20)[1] == s, "same table when read again")
    for page = 21, 40 do st:getStrokes(page) end
    st:edit({ s }, {})
    check(not st:has(s) and #st:getStrokes(20) == 4, "can be erased")
    st:edit(nil, { s })
    check(st:compact(), "written")
    for page = 21, 40 do st:getStrokes(page) end
    eq(st.pages["20"].list, nil, "dropped after writing")
    check(st:has(s), "still known")
    eq(dump(st), want, "same ink")
    st:close()

    -- No index, or one that does not fit the file
    doc, base, want = bigBook()
    good = read(base .. ".lua")
    local function damaged(content, what, text)
        write(base .. ".lua", content)
        local d = open(doc)
        eq(dump(d), sorted(text or want), what)
        check(not d.read_only and not d.unreadable, what .. ": can be written")
        d:edit(nil, { stroke(1000, { u = 1, _k = "1" }) })
        d.must_compact = true
        local all = dump(d)
        d:close()
        d = open(doc)
        eq(dump(d), all, what .. ": opens again")
        check(d.file, what .. ": has an index again")
        d:close()
    end
    damaged(good:sub(1, good:find("--BOOXPEN INDEX", 1, true) - 1) .. "return ink\n", "no index")
    damaged(sub(good, "(%-%-S P 3 %d+ )%d+", "%199"), "wrong length")
    damaged(sub(good, "(%-%-E %d+ %d+ )%d+", "%112345"), "wrong checksum")
    -- A stroke added by hand: everything has moved
    damaged(sub(good, '(addp%("2",%(function%(%) return {\n)', "%1{id=38654705665,w=5,c=0,u=1,p={1,1,1,2,2,1}},\n"),
        "edited file", want .. "\n2:nil:1:5:0:1,1,1,2,2,1")
    -- Same size and a good index, but it does not say what is in the blocks
    local swapped = sub(sub(sub(good, 'addp%("5",', 'addp("X",'), 'addp%("6",', 'addp("5",'), 'addp%("X",', 'addp("6",')
    damaged(swapped, "swapped pages", (("\n" .. want):gsub("\n5:", "\nX:"):gsub("\n6:", "\n5:"):gsub("\nX:", "\n6:")))
    damaged(sub(good, "%-%-A 1 1700000002 ", "--A 1 17000000x2 "), "damaged list of anchors")

    -- A block that cannot be read at all: nothing may be written any more
    doc, base = bigBook()
    good = read(base .. ".lua")
    local cut = sub(good, '(addp%("5",%(function%(%) return {\n{id=%d+,w=5,c=)0,', "%1((")
    eq(#cut, #good, "test file: same size")
    write(base .. ".lua", cut)
    st = open(doc)
    local told = 0
    st.on_damage = function() told = told + 1 end
    eq(#st:getStrokes(4), 5, "other pages")
    st:edit(nil, { stroke(1, { u = 1, _k = "4" }) })
    eq(told, 0, "not noticed yet")
    st:getStrokes(5)
    check(st.read_only and st.unreadable and told == 1, "told once, read-only", told)
    eq(st:edit(nil, { stroke(1, { u = 1, _k = "4" }) }), false, "no more changes")
    eq(#st:getStrokes(4), 6, "what was read stays")
    check(not st:compact(), "no snapshot")
    st:flush()
    st:close()
    eq(read(base .. ".lua"), cut, "file is untouched")
    check((read(base .. ".journal") or ""):find('S("4",', 1, true), "journal is kept")
    -- Found only when it is about to be copied
    for i, content in ipairs({ sub(good, 'addp%("5",%(function', 'addp("5",(functiom'), good:sub(1, math.floor(#good / 2)) }) do
        doc, base = bigBook()
        st = open(doc)
        st:edit(nil, { stroke(1, { u = 1, _k = "4" }) })
        st.must_compact = true
        -- In place, under our open handle
        write(base .. ".lua", content)
        local journal = read(base .. ".journal")
        st:close()
        local safe = read(base .. ".journal") == journal
        for name in lfs.dir(doc:gsub("%.epub$", ".sdr")) do
            if name:find("sync-conflict", 1, true) then safe = true end
        end
        check(safe, "new ink is kept when the snapshot is damaged " .. i)
        local whole = false
        for name in lfs.dir(doc:gsub("%.epub$", ".sdr")) do
            if read(doc:gsub("%.epub$", ".sdr/" .. name)) == content then whole = true end
        end
        check(whole, "the damaged file is not overwritten " .. i)
    end

    -- Replaced by rename (Syncthing) while most of it was not read yet
    doc, base = bigBook()
    st = open(doc)
    st:getStrokes(1)
    local doc2, base2 = newBook()
    local st2 = open(doc2, 9)
    st2:edit(nil, { stroke(7000, { u = 1, _k = "1" }) })
    st2:close()
    Storage.device = 7
    os.rename(base2 .. ".lua", base .. ".lua")
    eq(#st:getStrokes(30), 5, "read from the file that was replaced")
    st:edit(nil, { stroke(8000, { u = 1, _k = "1" }) })
    st:close()
    st = open(doc)
    local count = 0
    st:each(function() count = count + 1 end)
    eq(count, 352, "ink of both, and the new stroke")
    st:close()

    -- Failed writes leave the old file and the journal
    doc, base = bigBook()
    good = read(base .. ".lua")
    st = open(doc)
    st:edit(nil, { stroke(1, { u = 1, _k = "4" }) })
    want = dump(st)
    st.must_compact = true
    lfs.mkdir(base .. ".lua.tmp")
    st:close()
    check(st.write_failed and read(base .. ".lua") == good and read(base .. ".journal"), "old file and journal stay")
    lfs.rmdir(base .. ".lua.tmp")
    st = open(doc)
    eq(dump(st), want, "nothing lost")
    st:close()
    Storage.LARGE_FILE, Storage.LARGE_JOURNAL = large_file, large_journal
end

print(("unit: %d checks, %d failed"):format(checks, failures))
os.exit(failures == 0 and 0 or 1)
