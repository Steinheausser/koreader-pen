--[[
The v6 snapshot as a file: writing it, and reading single parts of it.

It is one Lua chunk that any v6 loader can run as a whole. The strokes lie in
blocks of whole calls, one block per page and one per up to ANCHORED_CHUNK
strokes of an anchor bucket, so a block can be read, run or copied alone.
Where they are is in an index of comment lines just before the final
"return ink" (see PEN_DESIGN.md):

    --A <strokes> <newest m> <xpointer>                 anchors of one block
    --S P <page> <offset> <length> <strokes> <m> <ids>  a block
    --S A <bucket> ... <ids> <first> <last> <offset> <length>   (of its --A)
    --G <offset> <length>                               the line with d.gone
    --E <offset> <length> <hash> <file size>            the --S and --G lines

The index is trusted only when everything adds up. A block is checked again
whenever it is read or copied.
]]

local bit = require("bit")
local ffi = require("ffi")

local C = ffi.C
local loadstring = loadstring or load -- luacheck: ignore

local InkFile = {}
InkFile.__index = InkFile

-- id = device number * ID_BASE + counter; ids from v5 have device number 0
local ID_BASE = 2 ^ 32
InkFile.ID_BASE = ID_BASE
-- Strokes per generated function: keeps every chunk's constant table small
local CHUNK = 400
-- Anchored strokes per block
InkFile.ANCHORED_CHUNK = 200
-- Bytes copied at a time
local COPY = 256 * 1024
-- Pieces of a block's id set in the index; more are joined (a superset)
local MAX_RANGES = 64

local HEADER = "local ink = function()\nlocal P={}\nlocal d={version=6,pages=P}\n"
    .. "local function addp(k,t) local l=P[k] if not l then l={} P[k]=l end "
    .. "for i=1,#t do l[#l+1]=t[i] end end\n"
local MIDDLE = "local A={} d.anchored=A\n"
    .. "local function add(t) for i=1,#t do A[#A+1]=t[i] end end\n"
local BLOCK_END = "} end)())\n"
local INDEX_HEAD = "return d\nend\n--BOOXPEN INDEX 1\n"
local FINAL = "return ink\n"

local function blockHead(sec)
    if sec.kind == "P" then return string.format("addp(%q,(function() return {\n", sec.key) end
    return "add((function() return {\n"
end

-- Reading ----------------------------------------------------------------------

-- pread() leaves the file position alone, which forked children (thumbnails,
-- export) share with us
local has_pread = pcall(require, "ffi/posix_h")
    and pcall(ffi.cdef, "ssize_t pread(int, void *, size_t, off_t);")
    and pcall(function() return C.pread, C.fileno end)

-- `len` bytes at `off`, or nil
local function readAt(f, off, len)
    if len <= 0 then return len == 0 and "" or nil end
    if not has_pread then
        if not f:seek("set", off) then return nil end
        local s = f:read(len)
        return s and #s == len and s or nil
    end
    local buf, got = ffi.new("char[?]", len), 0
    local fd, retries = C.fileno(f), 0
    while got < len do
        local n = tonumber(C.pread(fd, buf + got, len - got, off + got))
        if n > 0 then
            got = got + n
        else
            -- 0: the file is shorter. Else perhaps only interrupted.
            retries = retries + 1
            if n == 0 or retries > 5 then return nil end
        end
    end
    return ffi.string(buf, len)
end

-- Loads `src` as a chunk running in `env` (LuaJIT: setfenv; Lua 5.2+: load).
function InkFile.chunk(src, name, env)
    if setfenv then -- luacheck: ignore
        local chunk = loadstring(src, name)
        if not chunk then return nil end
        setfenv(chunk, env) -- luacheck: ignore
        return chunk
    end
    return load(src, name, "t", env)
end

local function hash(s)
    local h = #s
    for i = 1, #s do h = bit.band(h * 33 + s:byte(i), 0x7fffffff) end
    return h
end

local function escape(s)
    return (s:gsub("[%c %%]", function(c) return string.format("%%%02X", c:byte()) end))
end
local function unescape(s)
    if not s:find("%", 1, true) then return s end
    return (s:gsub("%%(%x%x)", function(h) return string.char(tonumber(h, 16)) end))
end

-- "dev:1-40,57;dev2:3" <-> { [dev] = { 1, 40, 57, 57 } }
local function parseIds(s)
    local out = {}
    for dev, ranges in s:gmatch("(%d+):([^;]*)") do
        local r, n = {}, 0
        for a, b in ranges:gmatch("(%d+)%-?(%d*)") do
            a = tonumber(a)
            r[n + 1], r[n + 2] = a, tonumber(b) or a
            n = n + 2
        end
        out[tonumber(dev)] = r
    end
    return out
end

local function covers(ids, id)
    local dev = math.floor(id / ID_BASE)
    local r = ids[dev]
    if not r then return false end
    local n = id - dev * ID_BASE
    for i = 1, #r, 2 do
        if n >= r[i] and n <= r[i + 1] then return true end
    end
    return false
end
InkFile.covers = covers

local function parseIndex(self, text)
    local secs, pos = {}, #HEADER
    local in_pages = true
    for line in text:gmatch("[^\n]+") do
        local kind, key, off, len, count, m, ids, rest =
            line:match("^%-%-S ([PA]) (%S+) (%d+) (%d+) (%d+) (%d+) ([%d:;,%-]+)(.*)$")
        if kind then
            local sec = {
                kind = kind, key = unescape(key), off = tonumber(off), len = tonumber(len),
                count = tonumber(count), m = tonumber(m), ids = parseIds(ids),
            }
            if kind == "A" then
                if sec.key == "-" then sec.key = "" end
                local lo, hi, aoff, alen = rest:match("^ (%S+) (%S+) (%d+) (%d+)$")
                sec.lo, sec.hi, sec.aoff, sec.alen = tonumber(lo), tonumber(hi), tonumber(aoff), tonumber(alen)
                if not (sec.lo and sec.hi and sec.alen) or sec.aoff + sec.alen > self.size then return nil end
                if in_pages then
                    in_pages = false
                    pos = pos + #MIDDLE
                end
            elseif not in_pages then
                return nil
            end
            -- One after the other without gaps
            if sec.off ~= pos or sec.count < 1 then return nil end
            pos = pos + sec.len
            secs[#secs + 1] = sec
        else
            off, len = line:match("^%-%-G (%d+) (%d+)$")
            if not off then return nil end
            if in_pages then pos = pos + #MIDDLE end
            self.gone_off, self.gone_len = tonumber(off), tonumber(len)
            if self.gone_off ~= pos then return nil end
            self.sections = secs
            return true
        end
    end
    return nil
end

-- Opens the snapshot at `path` by its index. Returns nil when it has none, or
-- one that does not belong to it: the file must be read as a whole then.
-- .sections: { kind = "P"/"A", key = page/bucket, off, len, count, m, ids,
-- lo, hi (see pathKey), aoff, alen }, .gone: the table as on disk
function InkFile.open(path)
    local f = io.open(path, "rb")
    if not f then return nil end
    local self = setmetatable({ f = f, size = f:seek("end") or 0 }, InkFile)
    local tail = self.size > #HEADER + 100 and readAt(f, self.size - 100, 100)
    local off, len, sum, size = (tail or ""):match("\n%-%-E (%d+) (%d+) (%d+) (%d+)\n" .. FINAL .. "$")
    off, len = tonumber(off), tonumber(len)
    if off and tonumber(size) == self.size and off + len < self.size and readAt(f, 0, #HEADER) == HEADER then
        local text = readAt(f, off, len)
        if text and hash(text) == tonumber(sum) and parseIndex(self, text) then
            local line = readAt(f, self.gone_off, self.gone_len + #INDEX_HEAD)
            local gone = line and line:sub(-#INDEX_HEAD) == INDEX_HEAD and line:match("^d%.gone=(%b{})\n")
            local chunk = gone and InkFile.chunk("return " .. gone, "gone", {})
            local ok, t = false, nil
            if chunk then ok, t = pcall(chunk) end
            if ok and type(t) == "table" then
                self.gone = t
                return self
            end
        end
    end
    f:close()
    return nil
end

function InkFile:close()
    if self.f then self.f:close() end
    self.f = nil
end

function InkFile:readAll()
    return self.f and readAt(self.f, 0, self.size)
end

-- Whether a stroke read from a file can be drawn and written again
function InkFile.isStroke(s)
    if type(s) ~= "table" or type(s.p) ~= "table" or type(s.m or 0) ~= "number"
            or type(s.a or "") ~= "string" or type(s.t or "") ~= "string" then
        return false
    end
    local p = s.p
    for i = 1, #p do
        if type(p[i]) ~= "number" then return false end
    end
    return true
end

-- The strokes of a block, or nil when it is not what the index says
function InkFile:readBlock(sec)
    local src = self.f and readAt(self.f, sec.off, sec.len)
    local head = blockHead(sec)
    if not src or src:sub(1, #head) ~= head or src:sub(-#BLOCK_END) ~= BLOCK_END then return nil end
    local list, n, good = {}, 0, true
    local function take(t)
        for i = 1, #t do
            n = n + 1
            local s = t[i]
            list[n] = s
            if not InkFile.isStroke(s) or type(s.id) ~= "number" or not covers(sec.ids, s.id) then
                good = false
            end
        end
    end
    local paged = sec.kind == "P"
    local chunk = InkFile.chunk(src, "ink", {
        addp = function(k, t) if paged and k == sec.key then take(t) else good = false end end,
        add = function(t) if paged then good = false else take(t) end end,
    })
    if not chunk or not pcall(chunk) or not good or n ~= sec.count then return nil end
    return list
end

-- { [xpointer] = { count, last_modified } } of an anchored block, or nil
function InkFile:readAnchors(sec)
    local src = self.f and readAt(self.f, sec.aoff, sec.alen)
    if not src then return nil end
    local out, n, len = {}, 0, 0
    for count, m, a in src:gmatch("%-%-A (%d+) (%d+) (%S*)\n") do
        len = len + #count + #m + #a + 7
        count = tonumber(count)
        n = n + count
        out[unescape(a)] = { count = count, last_modified = tonumber(m) }
    end
    return n == sec.count and len == #src and out or nil
end

-- Writing ----------------------------------------------------------------------

-- Adds the pieces of a stroke to `t`, which has `n` so far; returns how many
-- there are now. In pieces, because thousands of long strings that differ in
-- a few characters only collide in LuaJIT's string table: joining them one
-- stroke at a time once took 50 s instead of 2.
local function addStroke(t, n, s)
    t[n + 1], t[n + 2] = "{id=", string.format("%.0f", s.id)
    t[n + 3], t[n + 4] = ",w=", tostring(s.w or 5)
    t[n + 5], t[n + 6] = ",c=", tostring(s.c or 0)
    n = n + 6
    if s.t then
        t[n + 1], t[n + 2] = ",t=", string.format("%q", s.t)
        n = n + 2
    end
    if s.u then
        n = n + 1
        t[n] = ",u=1"
    end
    if s.m then
        t[n + 1], t[n + 2] = ",m=", string.format("%.0f", s.m)
        n = n + 2
    end
    if s.a then
        if s.a:find('[%c"\\]') then
            t[n + 1], t[n + 2], t[n + 3] = ",a=", string.format("%q", s.a), ""
        else
            t[n + 1], t[n + 2], t[n + 3] = ',a="', s.a, '"'
        end
        t[n + 4], t[n + 5] = ",fs=", tostring(s.fs or 0)
        n = n + 5
    end
    t[n + 1], t[n + 2], t[n + 3] = ",p={", table.concat(s.p, ","), "}}"
    return n + 3
end

function InkFile.serializeStroke(s)
    local t = {}
    addStroke(t, 0, s)
    return table.concat(t)
end

-- Place of an xpointer in document order as a number: nested fractions of the
-- [n] in it. Only good for "which is nearer", steps without a number are
-- left out.
function InkFile.pathKey(xp)
    local lo, width = 0, 1
    local function step(n)
        -- Of [0,1): n = 0 -> 0, 1 -> 1/51, ...
        lo = lo + width * n / (n + 50)
        width = width * 50 / ((n + 50) * (n + 51))
    end
    for part in xp:gmatch("[^/]+") do
        local n = part:match("%[(%d+)%]")
        if n then step(tonumber(n)) end
        n = part:match("%.(%d+)$")
        if n then step(tonumber(n)) end
    end
    return lo
end

-- Id set of a list of strokes, as text and parsed
local function idRanges(list)
    local by_dev, devs = {}, {}
    for _, s in ipairs(list) do
        local dev = math.floor(s.id / ID_BASE)
        if not by_dev[dev] then
            by_dev[dev] = {}
            devs[#devs + 1] = dev
        end
        table.insert(by_dev[dev], s.id - dev * ID_BASE)
    end
    table.sort(devs)
    local text, ids = {}, {}
    for d, dev in ipairs(devs) do
        local nums = by_dev[dev]
        table.sort(nums)
        local r, gap = nil, 1
        repeat
            r = { nums[1], nums[1] }
            for i = 2, #nums do
                if nums[i] - r[#r] > gap then r[#r + 1] = nums[i] r[#r + 1] = nums[i] else r[#r] = nums[i] end
            end
            gap = gap * 4
        until #r <= 2 * MAX_RANGES
        ids[dev] = r
        local parts = {}
        for i = 1, #r, 2 do
            parts[#parts + 1] = r[i] == r[i + 1] and string.format("%.0f", r[i]) or string.format("%.0f-%.0f", r[i], r[i + 1])
        end
        text[d] = string.format("%.0f:%s", dev, table.concat(parts, ","))
    end
    return table.concat(text, ";"), ids
end

local function idsText(ids)
    local devs, text = {}, {}
    for dev in pairs(ids) do devs[#devs + 1] = dev end
    table.sort(devs)
    for d, dev in ipairs(devs) do
        local r, parts = ids[dev], {}
        for i = 1, #r, 2 do
            parts[#parts + 1] = r[i] == r[i + 1] and string.format("%.0f", r[i]) or string.format("%.0f-%.0f", r[i], r[i + 1])
        end
        text[d] = string.format("%.0f:%s", dev, table.concat(parts, ","))
    end
    return table.concat(text, ";")
end

-- Counts strokes per anchor: map (see readAnchors) and the xpointers in order
function InkFile.countAnchors(list)
    local map, order = {}, {}
    for _, s in ipairs(list) do
        local a = s.a or ""
        local e = map[a]
        if not e then
            e = { count = 0, last_modified = 0 }
            map[a] = e
            order[#order + 1] = a
        end
        e.count = e.count + 1
        if s.m and s.m > e.last_modified then e.last_modified = s.m end
    end
    return map, order
end

-- Writes a snapshot through put(string), which returns false (, error) when
-- that failed. `secs`: in file order, { kind, key, list = strokes } or { from =
-- a section of `source`, an InkFile } to copy as it is (with its anchors, which
-- the caller has checked by readAnchors). `gone`: as text.
-- Returns the new sections, or nil, error (, true when `source` is damaged).
function InkFile.write(put, secs, gone, source)
    local pos, problem = 0, nil
    local function out(s)
        if problem then return end
        local ok, err = put(s)
        if not ok then problem = err or "write error" end
        pos = pos + #s
    end
    local function copy(off, len)
        while len > 0 and not problem do
            local s = readAt(source.f, off, math.min(len, COPY))
            if not s then return false end
            out(s)
            off, len = off + #s, len - #s
        end
        return true
    end
    -- An unchanged block must still be the one of the index
    local function intact(from)
        if not source then return false end
        local head = blockHead(from)
        return from.len >= #head + #BLOCK_END and readAt(source.f, from.off, #head) == head
            and readAt(source.f, from.off + from.len - #BLOCK_END, #BLOCK_END) == BLOCK_END
    end
    local new, anchors = {}, {}
    out(HEADER)
    local in_pages = true
    for i, sec in ipairs(secs) do
        if in_pages and sec.kind == "A" then
            in_pages = false
            out(MIDDLE)
        end
        local n = { kind = sec.kind, key = sec.key, off = pos }
        local from, list = sec.from, sec.list
        if from then
            if not intact(from) or not copy(from.off, from.len) then return nil, "damaged block", true end
            n.count, n.m, n.ids, n.lo, n.hi = from.count, from.m, from.ids, from.lo, from.hi
            n.ids_text = idsText(from.ids)
        else
            local head, m = blockHead(sec), 0
            for j = 1, #list, CHUNK do
                local t, c = { head }, 1
                for k = j, math.min(j + CHUNK - 1, #list) do
                    c = addStroke(t, c, list[k]) + 1
                    t[c] = ",\n"
                    if list[k].m and list[k].m > m then m = list[k].m end
                end
                t[c + 1] = BLOCK_END
                out(table.concat(t))
            end
            n.count, n.m = #list, m
            n.ids_text, n.ids = idRanges(list)
            if sec.kind == "A" then
                local map, order = InkFile.countAnchors(list)
                local lines = {}
                n.lo, n.hi = math.huge, 0
                for j, a in ipairs(order) do
                    local k = InkFile.pathKey(a)
                    n.lo, n.hi = math.min(n.lo, k), math.max(n.hi, k)
                    local l = 4 * j -- in pieces, see addStroke
                    lines[l - 3] = string.format("--A %d ", map[a].count)
                    lines[l - 2] = string.format("%.0f ", map[a].last_modified)
                    lines[l - 1], lines[l] = escape(a), "\n"
                end
                anchors[i] = table.concat(lines)
            end
        end
        n.len = pos - n.off
        new[i] = n
        if problem then return nil, problem end
    end
    if in_pages then out(MIDDLE) end
    local gone_off = pos
    out("d.gone=" .. gone .. "\n")
    local gone_len = pos - gone_off
    out(INDEX_HEAD)
    for i, n in ipairs(new) do
        if n.kind == "A" then
            n.aoff = pos
            local from = secs[i].from
            if not from then
                out(anchors[i])
            elseif not copy(from.aoff, from.alen) then
                return nil, "damaged index", true
            end
            n.alen = pos - n.aoff
        end
    end
    local lines = {}
    for i, n in ipairs(new) do
        lines[i] = string.format("--S %s %s %d %d %d %.0f %s", n.kind, n.key == "" and "-" or escape(n.key),
            n.off, n.len, n.count, n.m, n.ids_text)
        if n.kind == "A" then
            lines[i] = lines[i] .. string.format(" %.17g %.17g %d %d", n.lo, n.hi, n.aoff, n.alen)
        end
        n.ids_text = nil
    end
    lines[#lines + 1] = string.format("--G %d %d\n", gone_off, gone_len)
    local text = table.concat(lines, "\n")
    local index_off = pos
    out(text)
    -- The size of the file is part of its last lines
    local tail = string.format("--E %d %d %d ", index_off, #text, hash(text))
    local rest = pos + #tail + 1 + #FINAL
    local size = rest + #string.format("%d", rest)
    size = rest + #string.format("%d", size)
    out(string.format("%s%d\n%s", tail, size, FINAL))
    if problem then return nil, problem end
    return new, size
end

return InkFile
