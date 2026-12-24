local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")

local loadstring = loadstring or load -- luacheck: ignore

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
-- of an older format. Replaying is idempotent (strokes are added only if
-- their id is neither present nor gone), so a crash between writing the new
-- snapshot and deleting the journal loses nothing.
EpubStorage.VERSION = 6

local NAME = "boox_stylus_annotations"
-- id = device number * ID_BASE + counter; ids from v5 have device number 0
local ID_BASE = 2 ^ 32

-- Normalized gap above which one point list is split into segments.
-- Must match the capture-time splitter in main.lua (STROKE_SPLIT_GAP).
EpubStorage.SPLIT_GAP = 0.05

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

-- Loads `src` as a chunk running in `env` (LuaJIT: setfenv; Lua 5.2+: load).
local function loadWithEnv(src, name, env)
    if setfenv then -- luacheck: ignore
        local chunk = loadstring(src, name)
        if not chunk then return nil end
        setfenv(chunk, env) -- luacheck: ignore
        return chunk
    end
    return load(src, name, "t", env)
end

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

local function newData()
    return { version = EpubStorage.VERSION, pages = {}, anchored = {}, gone = {} }
end

function EpubStorage:new(doc_path)
    local o = setmetatable({}, EpubStorage)
    o.doc_path = doc_path
    o.sidecar_dir = o:getSidecarDir(doc_path)
    local base = o.sidecar_dir .. "/" .. NAME
    o.file_path = base .. ".lua"
    o.journal_path = base .. ".journal"
    o.device = deviceNumber()
    o.data = newData()
    o.by_id = {}
    -- True while the snapshot is behind (changes only in the journal)
    o.dirty = false
    -- Bumped on every change to data.anchored / to anything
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

local function writeFile(path, content)
    local f, err = io.open(path, "wb")
    if not f then return false, err end
    local ok, werr = f:write(content)
    -- A full disk often shows only here; a later close() reports success
    if ok then ok, werr = f:flush() end
    if ok then
        -- On disk before the caller deletes what it replaces
        local has_util, ffiutil = pcall(require, "ffi/util")
        if has_util and type(ffiutil) == "table" and ffiutil.fsyncOpenedFile then
            local called, synced, serr = pcall(ffiutil.fsyncOpenedFile, f)
            if called and synced == false then ok, werr = false, serr end
        end
    end
    local closed, cerr = f:close()
    if not ok then return false, werr end
    if not closed then return false, cerr end
    return true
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
    self.data = newData()
    self.by_id = {}
    self:loadSnapshot()
    if self.unreadable then return end
    self:indexIds()
    if self.read_only then return end
    if self:replayJournal(self.journal_path) > 0 then
        logger.info("BooxPen: replayed annotation journal for " .. self.file_path)
        self.dirty = true
    end
    self.journal_stamp = fileStamp(self.journal_path)
    local merged = self:mergeConflicts()
    if self.dirty and self:compact() then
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
    if #merged > 0 then self.dirty = true end
    return merged
end

-- Reads self.file_path into self.data. Sets old_format (1..5, or 0 without a
-- file) when the file on disk is not a v6 one yet, read_only for a newer
-- version, and unreadable + read_only for anything not understood.
function EpubStorage:loadSnapshot()
    local content = readFile(self.file_path)
    if (not content or content == "") and exists(self.file_path .. ".tmp") then
        -- Killed between removing the old snapshot and renaming the new one
        local tmp = readFile(self.file_path .. ".tmp")
        if tmp and tmp:find("return ink%s*$") then
            content = tmp
            self.dirty = true
        end
    end
    self.stamp = fileStamp(self.file_path)
    self.old_format = nil
    if not content or content == "" then
        self.old_format = 0
        return
    end

    -- v2+: a Lua chunk, parsed by LuaJIT far faster than any JSON decoder
    local head = content:sub(1, 6)
    if head == "return" or head == "local " then
        local chunk = loadWithEnv(content, NAME, {})
        local ok, res
        if chunk then
            ok, res = pcall(chunk)
            if ok and type(res) == "function" then
                setfenv(res, {}) -- luacheck: ignore
                ok, res = pcall(res)
            end
        end
        local version = ok and type(res) == "table" and tonumber(res.version) or 0
        if version >= 2 and type(res.pages) == "table" then
            self.data = res
            res.anchored = res.anchored or {}
            res.gone = EpubStorage.decodeGone(res.gone)
            logger.info("BooxPen: loaded annotations from " .. self.file_path)
            if version < 3 then
                local fixed, dropped = EpubStorage.repairDoubled(res.pages)
                logger.info("BooxPen: repaired doubled strokes:", fixed, "undoubled,", dropped, "duplicates dropped")
            end
            if version > EpubStorage.VERSION then
                logger.warn("BooxPen: annotations written by a newer plugin (format " .. version .. "), read-only")
                self.read_only = true
                self.newer = true
            elseif version < EpubStorage.VERSION then
                self.old_format = version
            end
            return
        end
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
        return
    end

    self.data = EpubStorage.migrateV1(old)
    self.data.anchored = {}
    self.data.gone = {}
    EpubStorage.repairDoubled(self.data.pages)
    self.old_format = 1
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
        if na and nb then return na < nb end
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

-- Builds the id index, giving id-less (pre-v5) or duplicate strokes new ids.
-- Assignment order is deterministic (sorted pages, then anchored), so even
-- if the upgraded snapshot cannot be written, the next load hands out the
-- same ids again and the journal still refers to the right strokes.
function EpubStorage:indexIds()
    local d = self.data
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
    local by_id = {}
    local function take(s, key)
        if type(s.id) ~= "number" or by_id[s.id] then
            s.id = next_old
            next_old = next_old + 1
        end
        s._k = key
        by_id[s.id] = s
    end
    for _, key in ipairs(sortedPageKeys(d.pages)) do
        for _, s in ipairs(d.pages[key]) do take(s, key) end
    end
    for _, s in ipairs(d.anchored) do take(s, nil) end
    d.next_id = nil
    self.next_count = max_own + 1
    self.by_id = by_id
end

function EpubStorage:newId()
    local id = self.device * ID_BASE + self.next_count
    self.next_count = self.next_count + 1
    return id
end

local function insertStroke(self, key, s)
    s._k = key
    self.rev = self.rev + 1
    if key then
        local list = self.data.pages[key]
        if not list then
            list = {}
            self.data.pages[key] = list
        end
        list[#list + 1] = s
    else
        local list = self.data.anchored
        list[#list + 1] = s
        self.anchored_rev = self.anchored_rev + 1
    end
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
    if type(s) ~= "table" or type(s.id) ~= "number" or type(s.p) ~= "table" then return false end
    if self.by_id[s.id] or self.data.gone[s.id] then return false end
    self.by_id[s.id] = s
    noteId(self, s.id)
    insertStroke(self, key, s)
    return true
end

-- Takes strokes ({[stroke] = true}) out of the lists
local function detach(self, set)
    local pages_hit, anchored_hit = {}, false
    for s in pairs(set) do
        if s._k then pages_hit[s._k] = true else anchored_hit = true end
    end
    for key in pairs(pages_hit) do
        local kept = {}
        for _, s in ipairs(self.data.pages[key] or EMPTY) do
            if not set[s] then kept[#kept + 1] = s end
        end
        self.data.pages[key] = #kept > 0 and kept or nil
    end
    if anchored_hit then
        local kept = {}
        for _, s in ipairs(self.data.anchored) do
            if not set[s] then kept[#kept + 1] = s end
        end
        self.data.anchored = kept
        self.anchored_rev = self.anchored_rev + 1
    end
    self.rev = self.rev + 1
end

-- Removes the strokes with the given ids. Unknown ids are remembered too: the
-- stroke may still turn up in another copy of the file.
function EpubStorage:applyRemove(ids)
    local set = {}
    for _, id in ipairs(ids) do
        local s = self.by_id[id]
        if s then
            set[s] = true
            self.by_id[id] = nil
        end
        if type(id) == "number" then
            self.data.gone[id] = true
            noteId(self, id)
        end
    end
    if next(set) then detach(self, set) end
end

-- Gives the stroke with s.id new contents (another coordinate system).
function EpubStorage:applyReplace(key, s)
    if type(s) ~= "table" or type(s.id) ~= "number" or type(s.p) ~= "table" then return end
    local cur = self.by_id[s.id]
    if not cur then return self:applyAdd(key, s) end
    detach(self, { [cur] = true })
    -- In place: the undo history refers to stroke tables
    for k in pairs(cur) do cur[k] = nil end
    for k, v in pairs(s) do cur[k] = v end
    cur._b = nil
    insertStroke(self, key, cur)
end

-- Journal lines (ops) per replayed chunk
local JOURNAL_BATCH = 100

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
        U = function(key, s) ops = ops + 1; self:applyReplace(key and tostring(key) or nil, s) end,
        R = function(ids)
            ops = ops + 1
            if type(ids) ~= "table" then return end
            for i, id in ipairs(ids) do ids[i] = foreign and foreign.new_ids[id] or id end
            self:applyRemove(ids)
        end,
        C = function(key)
            ops = ops + 1
            local ids = {}
            for _, s in ipairs(self.data.pages[tostring(key)] or EMPTY) do
                -- Only format 5 wrote this, and knew no other ids
                if s.id < ID_BASE then
                    ids[#ids + 1] = s.id
                    cleared[s.id] = true
                end
            end
            self:applyRemove(ids)
        end,
    }
    local function run(src)
        local chunk = loadWithEnv(src, "boox_stylus_journal", env)
        return chunk ~= nil and pcall(chunk)
    end
    -- Batches of lines keep each chunk well inside LuaJIT's per-function
    -- constant limits. A line torn by a crash mid-append breaks its batch:
    -- that batch is redone line by line, skipping what does not parse (ops
    -- are idempotent, so anything the failed pass applied is harmless).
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
    if damaged then
        logger.warn("BooxPen: skipped damaged lines in annotation journal " .. path)
    end
    return ops
end

local function serializeStroke(s)
    local head = string.format("{id=%.0f,w=%s,c=%s", s.id, tostring(s.w or 5), tostring(s.c or 0))
    if s.t then head = head .. string.format(",t=%q", s.t) end
    if s.u then head = head .. ",u=1" end
    if s.m then head = head .. string.format(",m=%.0f", s.m) end
    if s.a then
        head = head .. string.format(",a=%q,fs=%s", s.a, tostring(s.fs or 0))
    end
    return head .. ",p={" .. table.concat(s.p, ",") .. "}}"
end

-- Strokes per generated function: keeps every chunk's constant table small
local CHUNK = 400

function EpubStorage.serialize(data)
    local out = { "local ink = function()\nlocal P={}\nlocal d={version=", tostring(EpubStorage.VERSION),
        ",pages=P}\n",
        "local function addp(k,t) local l=P[k] if not l then l={} P[k]=l end ",
        "for i=1,#t do l[#l+1]=t[i] end end\n" }
    local n = #out
    for _, k in ipairs(sortedPageKeys(data.pages)) do
        local list = data.pages[k]
        if type(list) == "table" then
            -- At most CHUNK strokes per function, even on heavily inked pages
            for i = 1, #list, CHUNK do
                n = n + 1; out[n] = string.format("addp(%q,(function() return {\n", tostring(k))
                for j = i, math.min(i + CHUNK - 1, #list) do
                    n = n + 1; out[n] = serializeStroke(list[j]) .. ",\n"
                end
                n = n + 1; out[n] = "} end)())\n"
            end
        end
    end
    n = n + 1; out[n] = "local A={} d.anchored=A\n"
        .. "local function add(t) for i=1,#t do A[#A+1]=t[i] end end\n"
    local anchored = data.anchored or EMPTY
    for i = 1, #anchored, CHUNK do
        n = n + 1; out[n] = "add((function() return {\n"
        for j = i, math.min(i + CHUNK - 1, #anchored) do
            n = n + 1; out[n] = serializeStroke(anchored[j]) .. ",\n"
        end
        n = n + 1; out[n] = "} end)())\n"
    end
    n = n + 1; out[n] = "d.gone=" .. EpubStorage.encodeGone(data.gone or EMPTY) .. "\nreturn d\nend\nreturn ink\n"
    return table.concat(out)
end

-- Writes the full snapshot (atomic: tmp file + rename).
function EpubStorage:save()
    if self.read_only then return false end
    self:ensureDir()
    local tmp = self.file_path .. ".tmp"
    local ok, err = writeFile(tmp, EpubStorage.serialize(self.data))
    if not ok then
        logger.err("BooxPen: failed to save annotations to " .. tmp .. ": " .. tostring(err))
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
        logger.err("BooxPen: failed to replace " .. self.file_path .. ": " .. tostring(rerr))
        return false
    end
    self.dirty = false
    self.old_format = nil
    self.stamp = fileStamp(self.file_path)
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

local function openCopy(self, path)
    local o = setmetatable({
        file_path = path, sidecar_dir = self.sidecar_dir, device = self.device,
        data = newData(), by_id = {}, anchored_rev = 0, rev = 0,
    }, EpubStorage)
    o:loadSnapshot()
    if not o.unreadable then o:indexIds() end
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
    return a._k == key and isCopy(a, b)
end

-- Adds a stroke of another copy. When its id stands for another stroke here,
-- it gets a new one. `state` lasts for one copy: `clash` is set once that
-- happened (strokes may then be here under another id), `new_ids` has them.
function EpubStorage:takeStroke(key, s, state)
    if type(s) ~= "table" or type(s.id) ~= "number" or type(s.p) ~= "table" then return end
    local mine = self.by_id[s.id]
    if mine and isSameStroke(mine, s, key) then
        if coordKind(mine) == 0 and coordKind(s) > 0 then self:applyReplace(key, s) end
        return
    end
    if mine then state.clash = true end
    if state.clash then
        for _, o in ipairs(key and self.data.pages[key] or not key and self.data.anchored or EMPTY) do
            if isCopy(o, s) then
                state.new_ids[s.id] = o.id
                return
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

-- Joins another loaded copy into this one: the strokes of both, minus the
-- removed ones of both.
function EpubStorage:mergeStorage(other)
    local ids = {}
    for id in pairs(other.data.gone) do ids[#ids + 1] = id end
    self:applyRemove(ids)
    local state = { new_ids = {} }
    local function each(f)
        for _, key in ipairs(sortedPageKeys(other.data.pages)) do
            for _, s in ipairs(other.data.pages[key]) do f(key, s) end
        end
        for _, s in ipairs(other.data.anchored) do f(nil, s) end
    end
    each(function(key, s)
        local mine = self.by_id[s.id]
        if mine and not isSameStroke(mine, s, key) then state.clash = true end
    end)
    each(function(key, s) self:takeStroke(key, s, state) end)
    self.dirty = true
end

-- Joins the snapshot at `path`. False when it cannot be read or is newer.
function EpubStorage:merge(path)
    if self.read_only then return false end
    local other = openCopy(self, path)
    if other.unreadable or other.newer or other.old_format == 0 then return false end
    self:mergeStorage(other)
    logger.info("BooxPen: merged annotations from " .. path)
    return true
end

-- Our ink as a conflict copy, for a plugin that can merge it into the newer
-- file now in our place
function EpubStorage:putAside()
    local path = string.format("%s/%s.sync-conflict-%s-%.0f.lua", self.sidecar_dir, NAME,
        os.date("%Y%m%d-%H%M%S"), self.device)
    local ok, err = writeFile(path, EpubStorage.serialize(self.data))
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
    -- Whatever it is, ours is no longer on disk
    self.dirty = true
    if other.unreadable then
        os.rename(self.file_path, self.sidecar_dir .. "/" .. NAME .. ".unreadable." .. os.time() .. ".bak")
        return false
    end
    if other.old_format == 0 then return false end
    self.old_format = other.old_format
    self:mergeStorage(other)
    logger.info("BooxPen: merged annotations replaced on disk: " .. self.file_path)
    return true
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
        local content = readFile(self.journal_path)
        local f, err = io.open(self.journal_path, "ab")
        if not f then
            logger.err("BooxPen: cannot open annotation journal " .. self.journal_path .. ": " .. tostring(err))
            self.write_failed = true
            return
        end
        -- Do not continue a line torn by a crash
        if content and content ~= "" and content:sub(-1) ~= "\n" then f:write("\n") end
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

function EpubStorage:close()
    if self.dirty then
        self:compact()
    end
    if self.journal then
        self.journal:close()
        self.journal = nil
    end
end

function EpubStorage:getStrokes(page_num)
    if not page_num then return EMPTY end
    return self.data.pages[tostring(page_num)] or EMPTY
end

function EpubStorage:hasStrokes(page_num)
    return #self:getStrokes(page_num) > 0
end

function EpubStorage:getAnchored()
    return self.data.anchored
end

-- True while the stroke table is part of the document's ink
function EpubStorage:has(stroke)
    return stroke.id ~= nil and self.by_id[stroke.id] == stroke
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
                lines[#lines + 1] = s._k and string.format("S(%q,%s)\n", s._k, serializeStroke(s))
                    or "A(" .. serializeStroke(s) .. ")\n"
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
            lines[#lines + 1] = string.format("U(%s,%s)\n", key and string.format("%q", key) or "nil", serializeStroke(s))
        end
    end
    if #lines > 0 then self:append(table.concat(lines)) end
end

-- Ink per place for an overview: pages { [key] = {count, last_modified} } and
-- anchors { [xpointer] = {count, last_modified} }.
function EpubStorage:summary()
    local function add(t, k, s)
        local e = t[k]
        if not e then
            e = { count = 0, last_modified = 0 }
            t[k] = e
        end
        e.count = e.count + 1
        if s.m and s.m > e.last_modified then e.last_modified = s.m end
    end
    local pages, anchors = {}, {}
    for key, list in pairs(self.data.pages) do
        for _, s in ipairs(list) do add(pages, key, s) end
    end
    for _, s in ipairs(self.data.anchored) do
        if s.a then add(anchors, s.a, s) end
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
        if src.unreadable or src.newer or dst.read_only then return end
        dst:mergeStorage(src)
        if not dst:compact() then return end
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
