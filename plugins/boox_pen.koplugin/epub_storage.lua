local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local InkFile = require("ink_file")

local EpubStorage = {}
EpubStorage.__index = EpubStorage

-- On-disk format version. v1 was JSON with {x,y,p} point objects; v2 is a
-- Lua table literal with flat point arrays {x,y,p, x,y,p, ...}; v3 is the
-- same layout with doubled strokes repaired (see repairDoubled); v4 adds
-- `anchored`: reflowable-document strokes tied to a text position
-- ({w, c, a = xpointer, fs = font size at capture, p = {dx,dy,p,...}} with
-- offsets in px from the anchor at that font size); v5 gives every stroke a
-- unique `id` so the journal can refer to strokes; v6 adds stroke kinds (`t`),
-- page strokes in native page units (`u = 1`), time (`m`), ids unique across
-- devices and `gone` (ids of removed strokes), so two copies can be merged.
-- A v6 snapshot returns a function, which older plugins refuse to load.
--
-- Changes are not written by re-serializing the whole book: each one is
-- appended as one line to a journal next to the snapshot (S/A add a page /
-- anchored stroke, U replaces one, R{ids} removes; C(page), which clears a
-- page, only in v5 journals). The snapshot is rewritten (compacted) on close,
-- on load when a journal is left over, and before the first change to a file
-- of an older format; a large one only when the journal has grown, too (see
-- worthCompacting). Replaying is idempotent (strokes are added only if
-- their id is neither present nor gone), so a crash between writing the new
-- snapshot and deleting the journal loses nothing.
--
-- Strokes are held in sections: one per page, and one per up to
-- InkFile.ANCHORED_CHUNK anchored strokes of a bucket (the DocFragment of the
-- xpointer): { kind = "P"/"A", key = page/bucket, count, m = newest time,
-- list = strokes, rev = anchored_rev of its last change }. One that is in the
-- snapshot, where `from` says, is read when its strokes are first asked for
-- (list == nil until then), and dropped again while unchanged and not used
-- lately. Stroke tables keep their identity through that as long as anybody
-- holds them (see `shadow`).
EpubStorage.VERSION = 6

local NAME = "boox_stylus_annotations"
-- id = device number * ID_BASE + counter; ids from v5 have device number 0
local ID_BASE = InkFile.ID_BASE

-- Normalized gap above which one point list is split into segments.
-- Must match the capture-time splitter in main.lua (STROKE_SPLIT_GAP).
EpubStorage.SPLIT_GAP = 0.05

-- A smaller snapshot is read at once, stays in memory, and is rewritten
-- after every change; a larger one only when its journal has grown
EpubStorage.LARGE_FILE = 2 * 1024 * 1024
EpubStorage.LARGE_JOURNAL = 1024 * 1024
-- Unchanged sections kept in memory after use
EpubStorage.KEEP_PAGES = 8
EpubStorage.KEEP_ANCHORED = 16

local EMPTY = {}

local function floor_div3(n)
    return math.floor(n / 3)
end

local function round(v, scale)
    return math.floor(v * scale + 0.5) / scale
end
EpubStorage.round = round

-- Splits a v1 point list ({x,y,p} tables) on teleport jumps (pen
-- micro-lifts / stray contacts). Returns a list of segments.
function EpubStorage.splitSegments(points, gap)
    gap = gap or EpubStorage.SPLIT_GAP
    local segments = { {} }
    for i, pt in ipairs(points) do
        local cur = segments[#segments]
        if i > 1 then
            local prev = points[i - 1]
            local dx = (pt.x or 0) - (prev.x or 0)
            local dy = (pt.y or 0) - (prev.y or 0)
            if (dx * dx + dy * dy) > (gap * gap) then
                cur = {}
                table.insert(segments, cur)
            end
        end
        table.insert(cur, pt)
    end
    return segments
end

-- Same as splitSegments, for flat {x,y,p, ...} arrays.
function EpubStorage.splitFlat(flat, gap)
    gap = gap or EpubStorage.SPLIT_GAP
    local gap2 = gap * gap
    local segments = { {} }
    local cur = segments[1]
    for i = 1, #flat - 2, 3 do
        if i > 1 then
            local dx = flat[i] - flat[i - 3]
            local dy = flat[i + 1] - flat[i - 2]
            if (dx * dx + dy * dy) > gap2 then
                cur = {}
                table.insert(segments, cur)
            end
        end
        local n = #cur
        cur[n + 1] = flat[i]
        cur[n + 2] = flat[i + 1]
        cur[n + 3] = flat[i + 2]
    end
    return segments
end

-- Earlier builds appended the SDK's end-of-stroke point list to the points
-- already gathered while moving, so a stroke holds its own points twice,
-- with a straight connector from the end back to the start. Returns the
-- single copy, or the input when it is not doubled.
function EpubStorage.undouble(flat)
    local n = floor_div3(#flat)
    if n < 4 then return flat end
    local x1, y1 = flat[1], flat[2]
    for h = math.ceil(n / 2), n - 1 do
        local j = h * 3 + 1 -- point h+1
        if flat[j] == x1 and flat[j + 1] == y1 then
            local m = n - h -- length of the second copy
            if m >= h - 1 then
                local match = true
                for k = 1, math.min(h, m) * 3 do
                    if flat[k] ~= flat[h * 3 + k] then match = false break end
                end
                if match then
                    -- keep the longer copy (the second may carry the end point)
                    local keep_from, keep_n = 1, h
                    if m > h then keep_from, keep_n = h + 1, m end
                    local out = {}
                    local base = (keep_from - 1) * 3
                    for k = 1, keep_n * 3 do out[k] = flat[base + k] end
                    return out
                end
            end
        end
    end
    return flat
end

local function sameStroke(a, b)
    if a.w ~= b.w or #a.p ~= #b.p then return false end
    for k = 1, #a.p do
        if a.p[k] ~= b.p[k] then return false end
    end
    return true
end

-- One-time v2 -> v3 repair: undouble strokes and drop back-to-back
-- identical strokes (the doubled copy split off by the teleport splitter).
function EpubStorage.repairDoubled(pages)
    local fixed_strokes, dropped = 0, 0
    for key, list in pairs(pages) do
        local out = {}
        for _, s in ipairs(list) do
            local p = EpubStorage.undouble(s.p)
            if p ~= s.p then
                s.p = p
                fixed_strokes = fixed_strokes + 1
            end
            if #out > 0 and sameStroke(out[#out], s) then
                dropped = dropped + 1
            else
                table.insert(out, s)
            end
        end
        pages[key] = out
    end
    return fixed_strokes, dropped
end

local loadWithEnv = InkFile.chunk

-- Number of this installation, 1..2^20, the high part of its stroke ids
local function deviceNumber()
    if EpubStorage.device then return EpubStorage.device end
    local settings = rawget(_G, "G_reader_settings")
    local n = settings and tonumber(settings:readSetting("boox_pen_device_id"))
    if not n or n < 1 or n > 2 ^ 20 then
        -- Address bits and the clock: math.random may be seeded alike everywhere
        local h = os.time() % 2 ^ 20
        for d in (tostring({}) .. tostring(os.clock())):gmatch("%w") do
            h = (h * 31 + d:byte()) % 2 ^ 20
        end
        n = h + 1
        if settings then settings:saveSetting("boox_pen_device_id", n) end
    end
    EpubStorage.device = n
    return n
end

-- Forgets all strokes
local function reset(self)
    self.pages = {} -- [page] = section
    self.buckets = {} -- [bucket] = { key =, num = n of DocFragment[n], secs = sections in order }
    self.bucket_list = nil -- the same, sorted; built when needed
    self.data = { gone = {} } -- ids of removed strokes
    self.by_id = {} -- strokes in memory
    -- Strokes of dropped sections, as long as somebody else holds them
    self.shadow = setmetatable({}, { __mode = "v" })
    self.stored = {} -- sections of the snapshot
    self.top_stored = {} -- [device] = highest counter in them
    self.clean = { P = {}, A = {} } -- unchanged sections in memory
    self.tick = 0
end

function EpubStorage:new(doc_path)
    local o = setmetatable({}, EpubStorage)
    o.doc_path = doc_path
    o.sidecar_dir = o:getSidecarDir(doc_path)
    local base = o.sidecar_dir .. "/" .. NAME
    o.file_path = base .. ".lua"
    o.journal_path = base .. ".journal"
    o.device = deviceNumber()
    -- True while the snapshot is behind (changes only in the journal)
    o.dirty = false
    -- Bumped on every change to anchored strokes / to anything
    o.anchored_rev = 0
    o.rev = 0
    o:load()
    return o
end

function EpubStorage:getSidecarDir(path)
    -- In KOReader, the sidecar folder is typically <filename>.sdr alongside the book file
    -- e.g. /path/to/book.epub -> /path/to/book.sdr
    local dir = path:gsub("%.[^./\\]+$", ".sdr")
    if dir == path then
        dir = path .. ".sdr"
    end
    return dir
end

function EpubStorage:ensureDir()
    local mode = lfs.attributes(self.sidecar_dir, "mode")
    if not mode then
        lfs.mkdir(self.sidecar_dir)
    end
end

-- Converts v1 data (JSON-decoded) to v2: flat points, normalized pressure,
-- width on the hardware scale, string page keys, teleports split.
function EpubStorage.migrateV1(old)
    local pages = {}
    if type(old) ~= "table" or type(old.pages) ~= "table" then
        return { version = 1, pages = pages }
    end
    -- v1 kept numeric and string keys pointing at the same list
    local seen_lists = {}
    for k, list in pairs(old.pages) do
        local key = tostring(k)
        if type(list) == "table" and not seen_lists[list] and not pages[key] then
            seen_lists[list] = true
            local out = {}
            for _, stroke in ipairs(list) do
                if type(stroke) == "table" and type(stroke.points) == "table" and #stroke.points > 0 then
                    -- v1 width was the vector pen width (1/3/5/8) while live
                    -- ink was always 5: shift onto the v2 presets (3/5/7/10).
                    local width = (tonumber(stroke.width) or 3) + 2
                    local color = tonumber(stroke.color) or 0
                    if color < 0 or color > 255 then color = 0 end
                    for _, seg in ipairs(EpubStorage.splitSegments(stroke.points)) do
                        local flat = {}
                        for _, pt in ipairs(seg) do
                            local n = #flat
                            flat[n + 1] = round(tonumber(pt.x) or 0, 10000)
                            flat[n + 2] = round(tonumber(pt.y) or 0, 10000)
                            -- v1 pressure was raw/2048 clamped to 0.3..1.8
                            local p = (tonumber(pt.p) or 1.0) / 2
                            flat[n + 3] = round(math.max(0, math.min(1, p)), 100)
                        end
                        if #flat == 3 then
                            flat[4], flat[5], flat[6] = flat[1], flat[2], flat[3]
                        end
                        table.insert(out, { w = width, c = color, p = flat })
                    end
                end
            end
            if #out > 0 then
                pages[key] = out
            end
        end
    end
    return { version = 1, pages = pages }
end

local function readFile(path)
    local f = io.open(path, "rb")
    if not f then return nil end
    local content = f:read("*all")
    f:close()
    return content
end

-- Flushes, syncs and closes a file. `ok`, `err`: how writing it went.
local function closeSynced(f, ok, err)
    -- A full disk often shows only here; a later close() reports success
    if ok then ok, err = f:flush() end
    if ok then
        -- On disk before the caller deletes what it replaces
        local has_util, ffiutil = pcall(require, "ffi/util")
        if has_util and type(ffiutil) == "table" and ffiutil.fsyncOpenedFile then
            local called, synced, serr = pcall(ffiutil.fsyncOpenedFile, f)
            if called and synced == false then ok, err = false, serr end
        end
    end
    local closed, cerr = f:close()
    if not ok then return false, err end
    if not closed then return false, cerr end
    return true
end

local function writeFile(path, content)
    local f, err = io.open(path, "wb")
    if not f then return false, err end
    return closeSynced(f, f:write(content))
end

local function exists(path)
    return lfs.attributes(path, "mode") ~= nil
end

-- Tells whether somebody else (Syncthing, another copy) replaced a file
local function fileStamp(path)
    local attr = lfs.attributes(path)
    return attr and (tostring(attr.modification) .. ":" .. tostring(attr.size)) or nil
end

-- Names in the sidecar folder that match `pattern`, sorted
local function listDir(dir, pattern)
    local names = {}
    if lfs.attributes(dir, "mode") == "directory" then
        for name in lfs.dir(dir) do
            if name:match(pattern) then names[#names + 1] = name end
        end
        table.sort(names)
    end
    return names
end

-- Snapshot, then journal, then the copies Syncthing set aside; compacts when
-- anything was replayed or merged. A file of an older format that is only
-- read stays as it is until the first change.
function EpubStorage:load()
    reset(self)
    local d = self:loadSnapshot()
    if self.unreadable then return end
    if d then self:adopt(d) end
    if self.read_only then return end
    if self:replayJournal(self.journal_path) > 0 then
        logger.info("BooxPen: replayed annotation journal for " .. self.file_path)
        self.dirty = true
    end
    self.journal_stamp = fileStamp(self.journal_path)
    local merged = self:mergeConflicts()
    if self.dirty and self:worthCompacting() and self:compact() then
        for _, path in ipairs(merged) do os.rename(path, path .. ".merged") end
    end
end

-- Merges the conflict copies in the sidecar folder; returns the paths done.
function EpubStorage:mergeConflicts()
    local merged = {}
    for _, name in ipairs(listDir(self.sidecar_dir, "^" .. NAME .. ".*sync%-conflict.*%.lua$")) do
        local path = self.sidecar_dir .. "/" .. name
        if self:merge(path) then merged[#merged + 1] = path end
    end
    for _, name in ipairs(listDir(self.sidecar_dir, "^" .. NAME .. ".*sync%-conflict.*%.journal$")) do
        local path = self.sidecar_dir .. "/" .. name
        self:replayJournal(path, true)
        merged[#merged + 1] = path
    end
    if #merged > 0 then
        self.dirty = true
        self.must_compact = true
    end
    return merged
end

-- A v2+ file (a Lua chunk, parsed by LuaJIT far faster than by any JSON
-- decoder) as a table, or nil
local function parseSnapshot(content)
    local head = content:sub(1, 6)
    if head ~= "return" and head ~= "local " then return nil end
    local chunk = loadWithEnv(content, NAME, {})
    if not chunk then return nil end
    local ok, res = pcall(chunk)
    if ok and type(res) == "function" then
        setfenv(res, {}) -- luacheck: ignore
        ok, res = pcall(res)
    end
    local version = ok and type(res) == "table" and tonumber(res.version) or 0
    if version < 2 or type(res.pages) ~= "table" then return nil end
    res.anchored = type(res.anchored) == "table" and res.anchored or {}
    local function good(list)
        if type(list) ~= "table" then return false end
        for _, s in ipairs(list) do
            if not InkFile.isStroke(s) then return false end
        end
        return true
    end
    for _, list in pairs(res.pages) do
        if not good(list) then return nil end
    end
    if not good(res.anchored) then return nil end
    res.gone = EpubStorage.decodeGone(res.gone)
    return res, version
end

-- Reads self.file_path: by its index (returns nil, the strokes are read when
-- needed), or with `whole` or without a valid index as a whole (returns a
-- table for adopt). Sets old_format (1..5, or 0 without a file) when the
-- file on disk is not a v6 one yet, read_only for a newer version, and
-- unreadable + read_only for anything not understood.
function EpubStorage:loadSnapshot(whole)
    self.stamp = fileStamp(self.file_path)
    self.old_format = nil
    local file = not whole and InkFile.open(self.file_path)
    if file then
        self:useFile(file)
        for _, sec in ipairs(file.sections) do
            local s = { kind = sec.kind, key = sec.key, count = sec.count, m = sec.m, from = sec }
            self.stored[#self.stored + 1] = s
            for dev, ranges in pairs(sec.ids) do
                self.top_stored[dev] = math.max(self.top_stored[dev] or 0, ranges[#ranges])
            end
            if sec.kind == "P" then
                self.pages[sec.key] = s
            else
                table.insert(self:bucketFor(sec.key).secs, s)
            end
        end
        self.data.gone = EpubStorage.decodeGone(file.gone)
        self:setNextCount(self.top_stored[self.device])
        logger.info("BooxPen: opened annotations " .. self.file_path)
        self.small = file.size <= EpubStorage.LARGE_FILE
        if self.small then self:loadAll() end
        return nil
    end

    local content = readFile(self.file_path)
    if (not content or content == "") and exists(self.file_path .. ".tmp") then
        -- Killed between removing the old snapshot and renaming the new one
        local tmp = readFile(self.file_path .. ".tmp")
        if tmp and tmp:find("return ink%s*$") then
            content = tmp
            self.dirty = true
        end
    end
    local empty = { pages = {}, anchored = {}, gone = {} }
    if not content or content == "" then
        self.old_format = 0
        return empty
    end

    local d, version = parseSnapshot(content)
    if d then
        logger.info("BooxPen: loaded annotations from " .. self.file_path)
        if version < 3 then
            local fixed, dropped = EpubStorage.repairDoubled(d.pages)
            logger.info("BooxPen: repaired doubled strokes:", fixed, "undoubled,", dropped, "duplicates dropped")
        end
        if version > EpubStorage.VERSION then
            logger.warn("BooxPen: annotations written by a newer plugin (format " .. version .. "), read-only")
            self.read_only = true
            self.newer = true
        elseif version < EpubStorage.VERSION then
            self.old_format = version
        end
        return d
    end
    if content:find("^return") or content:find("^local ") then
        logger.warn("BooxPen: could not parse " .. self.file_path .. ", trying legacy formats")
    end

    -- v1: JSON (or an old Lua-literal variant of the same structure)
    local old
    local JSON = require("json")
    local ok, res = pcall(JSON.decode, content)
    if ok and type(res) == "table" then
        old = res
    else
        local chunk = loadWithEnv(content, NAME, {})
        if chunk then
            local ok2, res2 = pcall(chunk)
            if ok2 and type(res2) == "table" then old = res2 end
        end
    end
    if not old then
        -- Never overwrite a file we failed to understand
        logger.err("BooxPen: unreadable annotations file, leaving it untouched: " .. self.file_path)
        self.unreadable = true
        self.read_only = true
        return nil
    end

    d = EpubStorage.migrateV1(old)
    d.anchored = {}
    d.gone = {}
    EpubStorage.repairDoubled(d.pages)
    self.old_format = 1
    return d
end

-- Copies the files of an older format before the first v6 write.
function EpubStorage:backupOldFormat()
    local base = self.sidecar_dir .. "/" .. NAME
    local function copy(from, to)
        if exists(to) then return true end
        local content = readFile(from)
        if not content or content == "" then return true end
        -- A backup under its final name is complete
        local tmp = to .. ".tmp"
        local ok, err = writeFile(tmp, content)
        if ok then ok, err = os.rename(tmp, to) end
        if not ok then
            os.remove(tmp)
            logger.err("BooxPen: failed to back up " .. from .. ": " .. tostring(err))
        end
        return ok
    end
    return copy(self.file_path, base .. (self.old_format == 1 and ".v1.json.bak" or ".v5.bak"))
        and copy(self.journal_path, base .. ".v5.journal.bak")
end

local function sortedPageKeys(pages)
    local keys = {}
    for k in pairs(pages) do table.insert(keys, k) end
    table.sort(keys, function(a, b)
        local na, nb = tonumber(a), tonumber(b)
        if na and nb and na ~= nb then return na < nb end
        return tostring(a) < tostring(b)
    end)
    return keys
end

-- `gone` on disk: { ["device"] = "1-40,57,60-61" }, counters as ranges, since
-- a list of every stroke ever erased would dwarf the ink itself.
function EpubStorage.encodeGone(gone)
    local by_dev = {}
    for id in pairs(gone) do
        local dev = math.floor(id / ID_BASE)
        by_dev[dev] = by_dev[dev] or {}
        table.insert(by_dev[dev], id - dev * ID_BASE)
    end
    local devs = {}
    for dev in pairs(by_dev) do devs[#devs + 1] = dev end
    table.sort(devs)
    local out = {}
    for _, dev in ipairs(devs) do
        local list = by_dev[dev]
        table.sort(list)
        local ranges, i = {}, 1
        while i <= #list do
            local j = i
            while list[j + 1] == list[j] + 1 do j = j + 1 end
            ranges[#ranges + 1] = j > i and string.format("%.0f-%.0f", list[i], list[j])
                or string.format("%.0f", list[i])
            i = j + 1
        end
        out[#out + 1] = string.format('["%.0f"]="%s"', dev, table.concat(ranges, ","))
    end
    return "{" .. table.concat(out, ",") .. "}"
end

function EpubStorage.decodeGone(t)
    local gone = {}
    if type(t) ~= "table" then return gone end
    for dev, ranges in pairs(t) do
        local base = tonumber(dev)
        if base and type(ranges) == "string" then
            for a, b in ranges:gmatch("(%d+)%-?(%d*)") do
                a = tonumber(a)
                for n = a, tonumber(b) or a do gone[base * ID_BASE + n] = true end
            end
        end
    end
    return gone
end

-- Takes in a file read as a whole ({ pages, anchored, gone, next_id }),
-- giving id-less (pre-v5) or duplicate strokes new ids. Assignment order is
-- deterministic (sorted pages, then anchored), so even if the upgraded
-- snapshot cannot be written, the next load hands out the same ids again and
-- the journal still refers to the right strokes.
function EpubStorage:adopt(d)
    self.data.gone = d.gone
    local max_old, max_own = 0, 0 -- ids without device number; own counter
    local own = self.device * ID_BASE
    local function scan(id)
        if type(id) ~= "number" then return end
        if id < ID_BASE then
            if id > max_old then max_old = id end
        elseif id > own and id < own + ID_BASE and id - own > max_own then
            max_own = id - own
        end
    end
    for _, list in pairs(d.pages) do for _, s in ipairs(list) do scan(s.id) end end
    for _, s in ipairs(d.anchored) do scan(s.id) end
    for id in pairs(d.gone) do scan(id) end
    local next_old = math.max(tonumber(d.next_id) or 1, max_old + 1)
    local by_id = self.by_id
    local function take(s, key)
        if type(s.id) ~= "number" or by_id[s.id] then
            s.id = next_old
            next_old = next_old + 1
        end
        by_id[s.id] = s
        self:insertStroke(key, s)
    end
    for _, key in ipairs(sortedPageKeys(d.pages)) do
        for _, s in ipairs(d.pages[key]) do take(s, tostring(key)) end
    end
    for _, s in ipairs(d.anchored) do take(s, nil) end
    self.rev, self.anchored_rev = 0, 0
    for _, b in pairs(self.buckets) do
        for _, sec in ipairs(b.secs) do sec.rev = nil end
    end
    self:setNextCount(max_own)
end

-- `top`: highest counter of our own in use, apart from removed strokes
function EpubStorage:setNextCount(top)
    top = top or 0
    local own = self.device * ID_BASE
    for id in pairs(self.data.gone) do
        if id > own and id < own + ID_BASE and id - own > top then top = id - own end
    end
    self.next_count = top + 1
end

function EpubStorage:newId()
    local id = self.device * ID_BASE + self.next_count
    self.next_count = self.next_count + 1
    return id
end

-- isSince(stroke, mark()): the stroke was written here after that mark()
function EpubStorage:mark()
    return { device = self.device, count = self.next_count }
end

function EpubStorage:isSince(stroke, mark)
    local count = stroke.id - mark.device * ID_BASE
    return count >= mark.count and count < ID_BASE
end

-- Sections -------------------------------------------------------------------

-- Bucket of an xpointer: "/body/DocFragment[12]", or "" for documents without
function EpubStorage.bucketOf(a)
    return type(a) == "string" and a:match("^.-DocFragment%[%d+%]") or ""
end

function EpubStorage:bucketFor(key)
    local b = self.buckets[key]
    if not b then
        b = { key = key, num = tonumber(key:match("%[(%d+)%]$")) or 0, secs = {} }
        self.buckets[key] = b
        self.bucket_list = nil
    end
    return b
end

-- All buckets, in document order
function EpubStorage:bucketList()
    if not self.bucket_list then
        local list = {}
        for _, b in pairs(self.buckets) do list[#list + 1] = b end
        table.sort(list, function(a, b)
            if a.num ~= b.num then return a.num < b.num end
            return a.key < b.key
        end)
        self.bucket_list = list
    end
    return self.bucket_list
end

-- Sections where a stroke of page `key`, or with the anchor `a`, may be
function EpubStorage:sectionsFor(key, a)
    if key then return { self.pages[key] } end
    local out = {}
    local bucket = self.buckets[EpubStorage.bucketOf(a)]
    for _, sec in ipairs(bucket and bucket.secs or EMPTY) do
        if self:sectionAnchors(sec)[a or ""] then out[#out + 1] = sec end
    end
    return out
end

function EpubStorage:useFile(file)
    if self.file then self.file:close() end
    self.file = file
    self.file_stamp = file and fileStamp(self.file_path) or nil
end

-- The open snapshot, also after close() as long as it is still the same file
function EpubStorage:snapshotFile()
    if not self.file.f and self.file_stamp == fileStamp(self.file_path) then
        self.file.f = io.open(self.file_path, "rb")
    end
    return self.file
end

-- Reads the strokes of a section
local function fetch(self, sec)
    local list = self:snapshotFile():readBlock(sec.from)
    if not list then
        self:recover()
        return
    end
    local key = sec.kind == "P" and sec.key or nil
    for i, s in ipairs(list) do
        local old = self.shadow[s.id]
        if old then
            self.shadow[s.id] = nil
            list[i], s = old, old
        end
        s._k, s._s = key, sec
        self.by_id[s.id] = s
    end
    for _, s in ipairs(sec.extra or EMPTY) do list[#list + 1] = s end
    sec.list, sec.extra = list, nil
    if not sec.changed then
        table.insert(self.clean[sec.kind], sec)
        self:evict()
    end
end

-- The strokes of a section, in order; read from the snapshot if need be
function EpubStorage:strokesOf(sec)
    self.tick = self.tick + 1
    sec.used = self.tick
    if not sec.list then fetch(self, sec) end
    return sec.list or sec.extra or EMPTY
end

-- Drops the sections that were not used lately and are in the snapshot as
-- they are in memory
function EpubStorage:evict()
    if self.keep_all then return end
    for kind, keep in pairs({ P = self.KEEP_PAGES, A = math.max(self.KEEP_ANCHORED, self.keep_anchored or 0) }) do
        local clean = self.clean[kind]
        if #clean > keep then
            local left = {}
            for _, sec in ipairs(clean) do
                if sec.list and not sec.changed then left[#left + 1] = sec end
            end
            table.sort(left, function(a, b) return (a.used or 0) > (b.used or 0) end)
            for i = #left, keep + 1, -1 do
                local sec = left[i]
                for _, s in ipairs(sec.list) do
                    self.by_id[s.id] = nil
                    self.shadow[s.id] = s
                end
                sec.list = nil
                left[i] = nil
            end
            self.clean[kind] = left
        end
    end
end

-- Lets a view that shows many anchored sections keep them
function EpubStorage:reserveAnchored(n)
    self.keep_anchored = n * 2
end

function EpubStorage:keepAll(on)
    self.keep_all = on or self.small
    if not on then self:evict() end
end

-- Reads everything there is; keepAll(false) lets go of it again. Returns
-- false when something cannot be read.
function EpubStorage:loadAll()
    if self.damaged or self.unreadable then return false end
    self:keepAll(true)
    for _, sec in ipairs(self.stored) do
        if sec.from and not sec.list then self:strokesOf(sec) end
    end
    return not self.damaged
end

-- A block of the snapshot is not what the index says. Reads the file as a
-- whole instead, as without an index. Without success nothing may be written
-- any more: the new snapshot would lack that ink.
function EpubStorage:recover()
    if self.damaged then return end
    logger.warn("BooxPen: damaged index or block in " .. self.file_path)
    local content = self:snapshotFile():readAll()
    local d = content and parseSnapshot(content)
    local extras = {}
    for _, sec in ipairs(self.stored) do
        if sec.from and not sec.list then
            -- Refilled below; empty ones are left out when writing
            for _, s in ipairs(sec.extra or EMPTY) do extras[#extras + 1] = s end
            sec.list, sec.extra, sec.anchors = {}, nil, nil
            sec.count, sec.m = 0, 0
        end
        sec.from, sec.changed = nil, true
    end
    self.stored, self.clean = {}, { P = {}, A = {} }
    if d then
        self.dirty, self.must_compact = true, true
        local lists = {}
        for _, key in ipairs(sortedPageKeys(d.pages)) do lists[#lists + 1] = { tostring(key), d.pages[key] } end
        lists[#lists + 1] = { nil, d.anchored }
        local times = {} -- ids damaged into those of other strokes
        for _, l in pairs(lists) do
            for _, s in ipairs(l[2]) do
                if type(s.id) ~= "number" then s.id = self:newId() end
                times[s.id] = (times[s.id] or 0) + 1
            end
        end
        for _, l in pairs(lists) do
            for _, s in ipairs(l[2]) do
                local id = s.id
                local here = self.by_id[id]
                if here and times[id] > 1 and InkFile.serializeStroke(here) ~= InkFile.serializeStroke(s) then
                    s.id, here = self:newId(), nil
                end
                -- Not those we have or have removed
                if not here and (d.gone[s.id] or not self.data.gone[s.id]) then
                    local old = times[id] == 1 and self.shadow[id]
                    if old then s = old end
                    self.shadow[id] = nil
                    self.by_id[s.id] = s
                    self:insertStroke(l[1], s)
                end
            end
        end
    else
        logger.err("BooxPen: unreadable annotations file, leaving it untouched: " .. self.file_path)
        self.damaged, self.unreadable, self.read_only = true, true, true
    end
    for _, s in ipairs(extras) do self:insertStroke(s._k, s) end
    for key, sec in pairs(self.pages) do
        if sec.count == 0 then self.pages[key] = nil end
    end
    for _, bucket in pairs(self.buckets) do
        for i = #bucket.secs, 1, -1 do
            if bucket.secs[i].count == 0 then table.remove(bucket.secs, i) end
        end
        if #bucket.secs == 0 then self.buckets[bucket.key] = nil end
    end
    self.bucket_list = nil
    if self.damaged then
        -- What the journal lacks goes into a file of its own
        if self.dirty and (self.write_failed or self.must_compact or self.old_format) then self:putAside(true) end
        if self.on_damage then self.on_damage() end
    end
end

-- The stroke with this id, reading the section it may be in
function EpubStorage:find(id)
    local s = self.by_id[id]
    if s or type(id) ~= "number" then return s end
    local dev = math.floor(id / ID_BASE)
    if id - dev * ID_BASE > (self.top_stored[dev] or -1) then return nil end
    local stored = self.stored
    for _, sec in ipairs(stored) do
        if sec.from and not sec.list and InkFile.covers(sec.from.ids, id) then
            self:strokesOf(sec)
            s = self.by_id[id]
            if s or self.stored ~= stored then return s end
        end
    end
    return nil
end

-- { [xpointer] = { count, last_modified } } of an anchored section. `once`:
-- do not keep it.
function EpubStorage:sectionAnchors(sec, once)
    if sec.anchors then return sec.anchors end
    local map
    if sec.from and not sec.list then
        map = self:snapshotFile():readAnchors(sec.from)
        for _, s in ipairs(map and sec.extra or EMPTY) do
            local e = map[s.a or ""] or { count = 0, last_modified = 0 }
            map[s.a or ""] = e
            e.count, e.last_modified = e.count + 1, math.max(e.last_modified, s.m or 0)
        end
    end
    map = map or (InkFile.countAnchors(self:strokesOf(sec)))
    if not once then sec.anchors = map end
    return map
end

-- Range of a section in document order (see InkFile.pathKey), at least
function EpubStorage:sectionRange(sec)
    if not sec.lo then
        sec.lo, sec.hi = math.huge, 0
        if sec.from then sec.lo, sec.hi = sec.from.lo, sec.from.hi end
        for _, s in ipairs(sec.changed and (sec.extra or sec.list) or EMPTY) do
            local k = InkFile.pathKey(s.a or "")
            sec.lo, sec.hi = math.min(sec.lo, k), math.max(sec.hi, k)
        end
    end
    return sec.lo, sec.hi
end

function EpubStorage:insertStroke(key, s)
    self.rev = self.rev + 1
    local sec
    if key then
        sec = self.pages[key]
        if not sec then
            sec = { kind = "P", key = key, count = 0, m = 0, list = {}, changed = true }
            self.pages[key] = sec
        end
    else
        local bucket = self:bucketFor(EpubStorage.bucketOf(s.a))
        sec = bucket.secs[#bucket.secs]
        if not sec or sec.count >= InkFile.ANCHORED_CHUNK then
            sec = { kind = "A", key = bucket.key, count = 0, m = 0, list = {}, changed = true }
            table.insert(bucket.secs, sec)
        end
        self.anchored_rev = self.anchored_rev + 1
        sec.rev = self.anchored_rev
        local a, e = s.a or "", nil
        if sec.anchors then
            e = sec.anchors[a] or { count = 0, last_modified = 0 }
            sec.anchors[a] = e
            e.count, e.last_modified = e.count + 1, math.max(e.last_modified, s.m or 0)
        end
        if sec.lo then
            local k = InkFile.pathKey(a)
            sec.lo, sec.hi = math.min(sec.lo, k), math.max(sec.hi, k)
        end
    end
    s._k, s._s = key, sec
    -- Behind those still in the file
    if not sec.list and not sec.extra then sec.extra = {} end
    local list = sec.list or sec.extra
    list[#list + 1] = s
    sec.count, sec.m = sec.count + 1, math.max(sec.m, s.m or 0)
    sec.changed = true
end

-- newId() must not hand out an id that is present or gone
local function noteId(self, id)
    local count = id - self.device * ID_BASE
    if count >= self.next_count and count < ID_BASE then self.next_count = count + 1 end
end

-- Applies a stroke add: page stroke when `key` is given, anchored otherwise.
-- Ignored when the id is present or was removed (journal replay is idempotent).
-- Returns true when the stroke was added.
function EpubStorage:applyAdd(key, s)
    if type(s) ~= "table" or type(s.id) ~= "number" or not InkFile.isStroke(s) then return false end
    if self.data.gone[s.id] or self:find(s.id) then return false end
    self.by_id[s.id] = s
    noteId(self, s.id)
    self:insertStroke(key, s)
    return true
end

-- Takes strokes ({[stroke] = true}) out of their sections
local function detach(self, set)
    local hit = {}
    -- First: reading may move strokes to another section (see recover)
    for s in pairs(set) do
        if not s._s.list then self:strokesOf(s._s) end
    end
    for s in pairs(set) do hit[s._s] = true end
    for sec in pairs(hit) do
        local kept, m = {}, 0
        for _, s in ipairs(self:strokesOf(sec)) do
            if not set[s] then
                kept[#kept + 1] = s
                if s.m and s.m > m then m = s.m end
            end
        end
        sec.list, sec.count, sec.m, sec.changed, sec.anchors = kept, #kept, m, true, nil
        if sec.kind == "A" then
            self.anchored_rev = self.anchored_rev + 1
            sec.rev = self.anchored_rev
        end
        if #kept == 0 then
            if sec.kind == "P" then
                self.pages[sec.key] = nil
            else
                local bucket, secs = self.buckets[sec.key], {}
                for _, other in ipairs(bucket.secs) do
                    if other ~= sec then secs[#secs + 1] = other end
                end
                bucket.secs = secs
                if #secs == 0 then
                    self.buckets[sec.key] = nil
                    self.bucket_list = nil
                end
            end
        end
    end
    self.rev = self.rev + 1
end

-- Removes the strokes with the given ids. Unknown ids are remembered too: the
-- stroke may still turn up in another copy of the file.
function EpubStorage:applyRemove(ids)
    local set = {}
    for _, id in ipairs(ids) do
        local s = self:find(id)
        if s then set[s] = true end
    end
    if next(set) then detach(self, set) end
    for s in pairs(set) do self.by_id[s.id] = nil end
    for _, id in ipairs(ids) do
        if type(id) == "number" then
            self.data.gone[id] = true
            noteId(self, id)
        end
    end
end

-- Gives the stroke with s.id new contents (another coordinate system).
function EpubStorage:applyReplace(key, s)
    if type(s) ~= "table" or type(s.id) ~= "number" or not InkFile.isStroke(s) then return end
    local cur = self:find(s.id)
    if not cur then return self:applyAdd(key, s) end
    detach(self, { [cur] = true })
    -- In place: the undo history refers to stroke tables
    for k in pairs(cur) do cur[k] = nil end
    for k, v in pairs(s) do cur[k] = v end
    cur._b = nil
    self:insertStroke(key, cur)
end

-- Journal lines (ops) per replayed chunk
local JOURNAL_BATCH = 100

-- Runs the lines of a journal with the functions of `env`. Batches of lines
-- keep each chunk well inside LuaJIT's per-function constant limits. A line
-- torn by a crash mid-append breaks its batch: that batch is redone line by
-- line, skipping what does not parse (ops are idempotent, so anything the
-- failed pass applied is harmless). Returns true when there was such a line.
local function runJournal(content, env)
    local function run(src)
        local chunk = loadWithEnv(src, "boox_stylus_journal", env)
        return chunk ~= nil and pcall(chunk)
    end
    local lines = {}
    for line in content:gmatch("[^\n]+") do lines[#lines + 1] = line end
    local damaged = false
    for i = 1, #lines, JOURNAL_BATCH do
        local batch = table.concat(lines, "\n", i, math.min(i + JOURNAL_BATCH - 1, #lines))
        if not run(batch) then
            damaged = true
            for j = i, math.min(i + JOURNAL_BATCH - 1, #lines) do run(lines[j]) end
        end
    end
    return damaged
end

-- Replays a journal onto the loaded snapshot. Returns the number of ops.
-- `foreign`: not known to be ours, so equal ids may mean different strokes.
function EpubStorage:replayJournal(path, foreign)
    local content = readFile(path)
    if not content or content == "" then return 0 end
    local ops = 0
    -- Strokes taken away by a C of this journal may be added again by a line
    -- after it, when the snapshot already holds the final state
    local cleared = {}
    local function add(key, s)
        if type(s) == "table" and s.id and cleared[s.id] then
            cleared[s.id] = nil
            self.data.gone[s.id] = nil
        end
        if foreign then self:takeStroke(key, s, foreign) else self:applyAdd(key, s) end
    end
    if foreign then foreign = { new_ids = {} } end
    local env = {
        S = function(key, s) ops = ops + 1; add(tostring(key), s) end,
        A = function(s) ops = ops + 1; add(nil, s) end,
        U = function(key, s)
            ops = ops + 1
            if foreign and type(s) == "table" and s.id then s.id = foreign.new_ids[s.id] or s.id end
            self:applyReplace(key and tostring(key) or nil, s)
        end,
        R = function(ids)
            ops = ops + 1
            if type(ids) ~= "table" then return end
            for i, id in ipairs(ids) do ids[i] = foreign and foreign.new_ids[id] or id end
            self:applyRemove(ids)
        end,
        C = function(key)
            ops = ops + 1
            local ids = {}
            for _, s in ipairs(self:getStrokes(key)) do
                -- Only format 5 wrote this, and knew no other ids
                if s.id < ID_BASE then
                    ids[#ids + 1] = s.id
                    cleared[s.id] = true
                end
            end
            self:applyRemove(ids)
        end,
    }
    if runJournal(content, env) then
        logger.warn("BooxPen: skipped damaged lines in annotation journal " .. path)
    end
    return ops
end

-- Writing --------------------------------------------------------------------

-- Sections in the order they have in the file, for InkFile.write
local function fileOrder(self)
    local out = {}
    local function add(sec)
        if sec.count > 0 then out[#out + 1] = sec end
    end
    for _, key in ipairs(sortedPageKeys(self.pages)) do add(self.pages[key]) end
    for _, bucket in ipairs(self:bucketList()) do
        for _, sec in ipairs(bucket.secs) do add(sec) end
    end
    return out
end

-- { pages = { [key] = strokes }, anchored = strokes, gone = } as a v6 snapshot
function EpubStorage.serialize(data)
    local o = setmetatable({ device = 0, rev = 0, anchored_rev = 0, keep_all = true }, EpubStorage)
    reset(o)
    for _, key in ipairs(sortedPageKeys(data.pages)) do
        for _, s in ipairs(data.pages[key]) do o:insertStroke(tostring(key), s) end
    end
    for _, s in ipairs(data.anchored or EMPTY) do o:insertStroke(nil, s) end
    local out = {}
    InkFile.write(function(s) out[#out + 1] = s return true end, fileOrder(o), EpubStorage.encodeGone(data.gone or EMPTY))
    return table.concat(out)
end

-- Writes everything to `path` (flushed and synced). Blocks that did not
-- change are copied from the old snapshot, a chunk at a time. `partial`:
-- leave out what cannot be read. Returns true, the sections written and what
-- the file now has of them; or false, error.
function EpubStorage:writeSnapshot(path, partial)
    for _attempt = 1, 2 do
        local secs = fileOrder(self)
        local recovered = self.stored
        local anew = {}
        for _, sec in ipairs(secs) do
            if sec.kind == "A" and not sec.changed and not self:snapshotFile():readAnchors(sec.from) then
                anew[sec] = self:strokesOf(sec)
            elseif sec.extra then
                -- Strokes added to a section that was not read
                self:strokesOf(sec)
            end
        end
        if self.damaged and not partial then return false, "damaged snapshot" end
        -- (Reading may have found the file damaged and rearranged everything)
        if self.stored == recovered then
            local f, err = io.open(path, "wb")
            if not f then return false, err end
            local source = self.file and self:snapshotFile()
            if source and not source.f then source = nil end
            local list = {}
            for i, sec in ipairs(secs) do
                list[i] = { kind = sec.kind, key = sec.key }
                list[i].list = anew[sec]
                if sec.changed or not source then list[i].list = sec.list end
                if not list[i].list then list[i].from = sec.from end
            end
            local new, size, damaged = InkFile.write(function(s) return f:write(s) end, list,
                EpubStorage.encodeGone(self.data.gone), source)
            local ok, werr = closeSynced(f, new ~= nil, size)
            if ok then return true, secs, new, size end
            if not damaged then return false, werr end
            self:recover()
        end
    end
    return false, "damaged snapshot"
end

-- Writes the full snapshot (atomic: tmp file + rename).
function EpubStorage:save()
    if self.read_only then return false end
    self:ensureDir()
    local tmp = self.file_path .. ".tmp"
    local ok, secs, new, size = self:writeSnapshot(tmp)
    -- Read back before it replaces the old one. It stays open: whatever
    -- becomes of the name, these are the blocks we know.
    local file = ok and InkFile.open(tmp)
    if not file or file.size ~= size or #file.sections ~= #new then
        logger.err("BooxPen: failed to save annotations to " .. tmp .. ": " .. tostring(ok and "not as written" or secs))
        if file then file:close() end
        os.remove(tmp)
        return false
    end
    local rok, rerr = os.rename(tmp, self.file_path)
    if not rok then
        -- Some filesystems refuse to rename over an existing file
        os.remove(self.file_path)
        rok, rerr = os.rename(tmp, self.file_path)
    end
    if not rok then
        file:close()
        logger.err("BooxPen: failed to replace " .. self.file_path .. ": " .. tostring(rerr))
        return false
    end
    self.dirty = false
    self.must_compact = nil
    self.old_format = nil
    self.stamp = fileStamp(self.file_path)
    self:useFile(file)
    self.small = size <= EpubStorage.LARGE_FILE
    if self.small then self.keep_all = true end
    self.stored, self.top_stored, self.clean = secs, {}, { P = {}, A = {} }
    for i, sec in ipairs(secs) do
        sec.from, sec.changed = new[i], nil
        for dev, ranges in pairs(new[i].ids) do
            self.top_stored[dev] = math.max(self.top_stored[dev] or 0, ranges[#ranges])
        end
        if sec.list then table.insert(self.clean[sec.kind], sec) end
    end
    self:evict()
    return true
end

-- Folds the journal into a new snapshot, then deletes the journal.
function EpubStorage:compact()
    if self.read_only then return false end
    self:mergeExternal()
    if self.read_only then return false end
    if self.old_format and not self:backupOldFormat() then
        self.write_failed = true
        return false
    end
    if self.journal then
        self.journal:close()
        self.journal = nil
    end
    self.write_failed = not self:save()
    if self.write_failed then return false end
    os.remove(self.journal_path)
    self.journal_stamp = nil
    return true
end

-- Another copy of the ink, read as a whole
local function openCopy(self, path)
    local o = setmetatable({
        file_path = path, sidecar_dir = self.sidecar_dir, device = self.device,
        anchored_rev = 0, rev = 0, keep_all = true,
    }, EpubStorage)
    reset(o)
    local d = o:loadSnapshot(true)
    if d then o:adopt(d) end
    return o
end

-- Same shape and pressures, whatever units the two are in
local function sameShape(a, b)
    if #a ~= #b then return false end
    local limits = {}
    for i, p in ipairs({ a, b }) do
        local x0, y0, x1, y1 = math.huge, math.huge, -math.huge, -math.huge
        for k = 1, #p - 2, 3 do
            x0, x1 = math.min(x0, p[k]), math.max(x1, p[k])
            y0, y1 = math.min(y0, p[k + 1]), math.max(y1, p[k + 1])
        end
        limits[i] = { x0, y0, x1 - x0, y1 - y0 }
    end
    local la, lb = limits[1], limits[2]
    local function differs(va, vb, axis)
        local sa, sb = la[axis + 2], lb[axis + 2]
        -- A straight line has no extent on one axis
        if sa <= 0 or sb <= 0 then return false end
        return math.abs((va - la[axis]) / sa - (vb - lb[axis]) / sb) > 0.1
    end
    for k = 1, #a - 2, 3 do
        if a[k + 2] ~= b[k + 2] or differs(a[k], b[k], 1) or differs(a[k + 1], b[k + 1], 2) then
            return false
        end
    end
    return true
end

-- 0 = page stroke in screen units, 1 = native page units, 2 = anchored
local function coordKind(s)
    return s.a and 2 or s.u and 1 or 0
end

-- Within a small distance of each other, for strokes in the same units
local function samePlace(a, b)
    return coordKind(a) == coordKind(b) and a.a == b.a
        and math.abs(a.p[1] - b.p[1]) <= (coordKind(a) == 0 and 0.001 or 1)
        and math.abs(a.p[2] - b.p[2]) <= (coordKind(a) == 0 and 0.001 or 1)
end

-- Strokes that never were in screen units are not rewritten: a copy is exact
local function isCopy(a, b)
    if a.id < ID_BASE or b.id < ID_BASE then return samePlace(a, b) and sameShape(a.p, b.p) end
    if coordKind(a) ~= coordKind(b) or a.a ~= b.a or #a.p ~= #b.p then return false end
    for k = 1, #a.p do
        if math.abs(a.p[k] - b.p[k]) > 0.001 then return false end
    end
    return true
end

-- True when two strokes with one id are one stroke. Ids from v5 were only
-- unique per device; two devices may each have converted theirs since. Newer
-- ids clash when a device number was copied along with the settings.
local function isSameStroke(a, b, key)
    if a.id < ID_BASE then return sameShape(a.p, b.p) end
    -- One of them converted since: a snapshot can be older than the journal
    -- next to it. Not for dots, which all have the same shape.
    if (coordKind(a) == 0) ~= (coordKind(b) == 0) and #a.p >= 12 then return sameShape(a.p, b.p) end
    return a._k == key and isCopy(a, b)
end

-- Adds a stroke of another copy. When its id stands for another stroke here,
-- it gets a new one. `state` lasts for one copy: `clash` is set once that
-- happened (strokes may then be here under another id), `new_ids` has them.
function EpubStorage:takeStroke(key, s, state)
    if type(s) ~= "table" or type(s.id) ~= "number" or not InkFile.isStroke(s) then return end
    local mine = self:find(s.id)
    if mine and isSameStroke(mine, s, key) then
        if coordKind(mine) == 0 and coordKind(s) > 0 then self:applyReplace(key, s) end
        return
    end
    if mine then state.clash = true end
    if state.clash then
        for _, sec in ipairs(self:sectionsFor(key, s.a)) do
            for _, o in ipairs(self:strokesOf(sec)) do
                if isCopy(o, s) then
                    state.new_ids[s.id] = o.id
                    return
                end
            end
        end
    end
    if mine then
        local id = s.id
        if math.floor(id / ID_BASE) == self.device then
            -- Another device has our number: take a new one from here on
            local settings = rawget(_G, "G_reader_settings")
            if settings then settings:delSetting("boox_pen_device_id") end
            EpubStorage.device = nil
            self.device, self.next_count = deviceNumber(), 1
        end
        s.id = self:newId()
        state.new_ids[id] = s.id
    end
    self:applyAdd(key, s)
end

-- Joins another copy into this one: the strokes of both, minus the removed
-- ones of both. False, with nothing done, when either cannot be read in full.
function EpubStorage:mergeStorage(other)
    if not (other:loadAll() and self:loadAll()) then return false end
    local ids = {}
    for id in pairs(other.data.gone) do ids[#ids + 1] = id end
    self:applyRemove(ids)
    local state = { new_ids = {} }
    other:each(function(key, s)
        local mine = self:find(s.id)
        if mine and not isSameStroke(mine, s, key) then state.clash = true end
    end)
    other:each(function(key, s) self:takeStroke(key, s, state) end)
    self.dirty = true
    self.must_compact = true
    self:keepAll(false)
    return true
end

-- Joins the snapshot at `path`. False when it cannot be read or is newer.
function EpubStorage:merge(path)
    if self.read_only then return false end
    local other = openCopy(self, path)
    if other.unreadable or other.newer or other.old_format == 0 then return false end
    if not self:mergeStorage(other) then return false end
    logger.info("BooxPen: merged annotations from " .. path)
    return true
end

-- Our ink as a conflict copy, for a plugin that can merge it into the newer
-- file now in our place. `partial`: only what can be read.
function EpubStorage:putAside(partial)
    local path = string.format("%s/%s.sync-conflict-%s-%.0f.lua", self.sidecar_dir, NAME,
        os.date("%Y%m%d-%H%M%S"), self.device)
    local ok, err = self:writeSnapshot(path, partial)
    if not ok then
        os.remove(path)
        logger.err("BooxPen: failed to save annotations to " .. path .. ": " .. tostring(err))
        self.write_failed = true
    end
end

-- True when the journal on disk is not as we left it: written, replaced or
-- deleted by somebody else
local function journalChanged(self)
    return fileStamp(self.journal_path) ~= self.journal_stamp
end

-- Takes in a snapshot or journal that somebody else (Syncthing) put in place
-- of ours since we last read or wrote it. Returns true when there was one.
-- The journal stays "changed" until the next compact(), which must not be
-- replaced by appending to it.
function EpubStorage:mergeExternal()
    if self.read_only then return false end
    local merged = self:mergeSnapshot()
    if not self.read_only and journalChanged(self) and self:replayJournal(self.journal_path, true) > 0 then
        logger.info("BooxPen: merged annotation journal replaced on disk: " .. self.journal_path)
        self.dirty = true
        self.must_compact = true
        merged = true
    end
    return merged
end

function EpubStorage:mergeSnapshot()
    local stamp = fileStamp(self.file_path)
    if not stamp or stamp == self.stamp then return false end
    local other = openCopy(self, self.file_path)
    if other.newer then
        self.read_only, self.newer = true, true
        if self.dirty then self:putAside() end
        return false
    end
    self.stamp = stamp
    -- Whatever it is, ours is no longer on disk (but still open, see
    -- InkFile: what was not read yet can be)
    self.dirty = true
    self.must_compact = true
    if other.unreadable then
        os.rename(self.file_path, self.sidecar_dir .. "/" .. NAME .. ".unreadable." .. os.time() .. ".bak")
        return false
    end
    if other.old_format == 0 then return false end
    self.old_format = other.old_format
    if not self:mergeStorage(other) then return false end
    logger.info("BooxPen: merged annotations replaced on disk: " .. self.file_path)
    return true
end

-- True when a file does not end with a line break
local function tornEnd(path)
    local f = io.open(path, "rb")
    if not f then return false end
    local torn = f:seek("end", -1) ~= nil and f:read(1) ~= "\n"
    f:close()
    return torn
end

-- Appends ops to the journal: O(size of the change), not of the book.
function EpubStorage:append(lines)
    if self.read_only then return end
    self.dirty = true
    if self.old_format or journalChanged(self) then
        -- Older plugins must not see these ops: upgrade the snapshot first
        -- (it holds the change already). Nor may a journal of somebody else
        -- be written to, or ours be missing earlier lines.
        if not self.write_failed then self:compact() end
        return
    end
    if not self.journal then
        self:ensureDir()
        local torn = tornEnd(self.journal_path)
        local f, err = io.open(self.journal_path, "ab")
        if not f then
            logger.err("BooxPen: cannot open annotation journal " .. self.journal_path .. ": " .. tostring(err))
            self.write_failed = true
            return
        end
        -- Do not continue a line torn by a crash
        if torn then f:write("\n") end
        self.journal = f
    end
    -- Do not continue a line that was only written in part
    if self.write_failed then lines = "\n" .. lines end
    if not (self.journal:write(lines) and self.journal:flush()) then
        self.write_failed = true
    end
    self.journal_stamp = fileStamp(self.journal_path)
end

-- Every op is already on disk once append returns, unless writing failed or
-- somebody else changed the files. For suspend / settings flush.
function EpubStorage:flush()
    if self.dirty and (self.old_format or self.write_failed or journalChanged(self)) then self:compact() end
end

-- Whether to fold the journal in now. Rewriting a large snapshot for a few
-- strokes takes long; its journal is replayed the next time instead.
function EpubStorage:worthCompacting()
    if self.old_format or self.write_failed or self.must_compact or not self.file or journalChanged(self)
            or fileStamp(self.file_path) ~= self.stamp then
        return true
    end
    if self.file.size <= EpubStorage.LARGE_FILE then return true end
    local journal = lfs.attributes(self.journal_path, "size") or 0
    return journal >= math.max(EpubStorage.LARGE_JOURNAL, self.file.size / 4)
end

function EpubStorage:close()
    if self.dirty and self:worthCompacting() then
        self:compact()
    elseif not self.dirty and not self.file and not self.read_only and not self.old_format
            and (lfs.attributes(self.file_path, "size") or 0) > EpubStorage.LARGE_FILE then
        -- Without an index: the next time it opens at once
        if not self:compact() then self.write_failed = false end
    end
    self:release()
end

-- Closes the files. What was not read yet still can be, while the snapshot
-- stays the same.
function EpubStorage:release()
    if self.journal then
        self.journal:close()
        self.journal = nil
    end
    if self.file then self.file:close() end
end

function EpubStorage:getStrokes(page_num)
    local sec = page_num and self.pages[tostring(page_num)]
    return sec and self:strokesOf(sec) or EMPTY
end

function EpubStorage:hasStrokes(page_num)
    local sec = page_num and self.pages[tostring(page_num)]
    return sec ~= nil and sec.count > 0
end

function EpubStorage:hasPageInk()
    return next(self.pages) ~= nil
end

function EpubStorage:hasAnchored()
    return next(self.buckets) ~= nil
end

-- All anchored strokes, by bucket. Reads all of them.
function EpubStorage:getAnchored()
    local out = {}
    for _, bucket in ipairs(self:bucketList()) do
        for _, sec in ipairs(bucket.secs) do
            for _, s in ipairs(self:strokesOf(sec)) do out[#out + 1] = s end
        end
    end
    return out
end

-- Calls f(page or nil, stroke) for all ink, in the order of the file
function EpubStorage:each(f)
    for _, key in ipairs(sortedPageKeys(self.pages)) do
        for _, s in ipairs(self:getStrokes(key)) do f(key, s) end
    end
    for _, s in ipairs(self:getAnchored()) do f(nil, s) end
end

-- True while the stroke table is part of the document's ink
function EpubStorage:has(stroke)
    local id = stroke.id
    return id ~= nil and (self.by_id[id] == stroke or self.shadow[id] == stroke)
end

-- One change: `added` strokes get a new id and go to the page in their `_k`
-- (anchored when nil), then the `removed` ones go. In this order, a crash in
-- between leaves a stroke twice instead of losing it. Strokes already in
-- (added) or not in (removed) are skipped. Returns true when anything changed.
function EpubStorage:edit(removed, added)
    if self.read_only then return false end
    local lines, ids = {}, {}
    for _, s in ipairs(added or EMPTY) do
        if not self:has(s) then
            s.id = self:newId()
            s.m = s.m or os.time()
            if self:applyAdd(s._k, s) then
                lines[#lines + 1] = s._k and string.format("S(%q,%s)\n", s._k, InkFile.serializeStroke(s))
                    or "A(" .. InkFile.serializeStroke(s) .. ")\n"
            end
        end
    end
    for _, s in ipairs(removed or EMPTY) do
        if self:has(s) then ids[#ids + 1] = s.id end
    end
    if #ids > 0 then
        self:applyRemove(ids)
        local out = {}
        for i, id in ipairs(ids) do out[i] = string.format("%.0f", id) end
        lines[#lines + 1] = "R{" .. table.concat(out, ",") .. "}\n"
    end
    if #lines == 0 then return false end
    self:append(table.concat(lines))
    return true
end

function EpubStorage:addStroke(page_num, stroke)
    if not page_num or not stroke then return end
    stroke._k = tostring(page_num)
    self:edit(nil, { stroke })
end

function EpubStorage:addAnchored(stroke)
    stroke._k = nil
    self:edit(nil, { stroke })
end

-- Rewrites strokes in place with other coordinates, keeping their ids, so
-- that two devices converting the same old ink do not double it.
-- list: { { stroke, key or nil, new contents }, ... }
function EpubStorage:convert(list)
    if self.read_only then return end
    local lines = {}
    for _, e in ipairs(list) do
        local s, key, new = e[1], e[2], e[3]
        if self:has(s) then
            new.id, new.m = s.id, s.m
            self:applyReplace(key, new)
            lines[#lines + 1] = string.format("U(%s,%s)\n", key and string.format("%q", key) or "nil", InkFile.serializeStroke(s))
        end
    end
    if #lines > 0 then self:append(table.concat(lines)) end
end

-- Ink per place for an overview: pages { [key] = {count, last_modified} } and
-- anchors { [xpointer] = {count, last_modified} }. Reads no strokes.
function EpubStorage:summary()
    local pages, anchors = {}, {}
    for key, sec in pairs(self.pages) do
        pages[key] = { count = sec.count, last_modified = sec.m }
    end
    for _, bucket in ipairs(self:bucketList()) do
        for _, sec in ipairs(bucket.secs) do
            for a, e in pairs(self:sectionAnchors(sec, true)) do
                local sum = anchors[a]
                if a == "" then -- luacheck: ignore
                elseif sum then
                    sum.count = sum.count + e.count
                    sum.last_modified = math.max(sum.last_modified, e.last_modified)
                else
                    anchors[a] = { count = e.count, last_modified = e.last_modified }
                end
            end
        end
    end
    return pages, anchors
end

-- "book.epub" and "book.pdf" have one sidecar folder, as in KOReader
local function hasSibling(doc_path)
    local dir, name = doc_path:match("^(.*)/([^/]+)$")
    if not dir or lfs.attributes(dir, "mode") ~= "directory" then return false end
    local stem = name:gsub("%.[^.]+$", "")
    for other in lfs.dir(dir) do
        if other ~= name and other:gsub("%.[^.]+$", "") == stem
                and lfs.attributes(dir .. "/" .. other, "mode") == "file" then
            return true
        end
    end
    return false
end

-- Follows a book that KOReader moved, copied or deleted (new_path nil).
-- KOReader's file manager only takes its own metadata files along.
function EpubStorage.relocate(doc_path, new_path, copy)
    local from = EpubStorage:getSidecarDir(doc_path)
    local names = listDir(from, "^" .. NAME .. "%.")
    if #names == 0 or doc_path == new_path then return end
    local to = new_path and EpubStorage:getSidecarDir(new_path)
    if to == from then return end
    local function removeAll()
        if hasSibling(doc_path) then return end
        for _, name in ipairs(listDir(from, "^" .. NAME .. "%.")) do os.remove(from .. "/" .. name) end
    end
    local function copyFile(name, new_name)
        local content = readFile(from .. "/" .. name)
        if content and writeFile(to .. "/" .. new_name, content) then return true end
        logger.err("BooxPen: could not copy annotations to " .. to)
        return false
    end
    if not to then
        -- Only for a book that is really gone
        if not exists(doc_path) then removeAll() end
        return
    end
    if not exists(to) then lfs.mkdir(to) end
    if #listDir(to, "^" .. NAME .. "%.") > 0 then
        -- The target already has ink (a copy of the book): keep both
        local src, dst = EpubStorage:new(doc_path), EpubStorage:new(new_path)
        local merged = not (src.unreadable or src.newer or dst.read_only) and dst:mergeStorage(src) and dst:compact()
        src:release()
        dst:release()
        if not merged then return end
        -- Backups of both, too
        for _, name in ipairs(listDir(from, "^" .. NAME .. "%..*%.bak$")) do
            local new_name, n = name, 1
            while exists(to .. "/" .. new_name) do
                n = n + 1
                new_name = NAME .. "." .. n .. name:sub(#NAME + 1)
            end
            if not copyFile(name, new_name) then return end
        end
    else
        for _, name in ipairs(names) do
            if not copyFile(name, name) then return end
        end
    end
    if not copy then removeAll() end
end

return EpubStorage
