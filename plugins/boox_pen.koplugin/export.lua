--[[
Export: PNG images of pages with their ink (any book), a copy of a PDF with the
ink as annotations, and a text list of the pages with ink.

Everything is written next to the book, or in KOReader's own folder when that
is not possible, under a temporary name first. Pages are drawn and PDFs written
in a subprocess: the reader stays where it is, the job can be stopped, and
nothing that goes wrong there reaches KOReader.
]]

local Device = require("device")
local UIManager = require("ui/uimanager")
local ffiutil = require("ffi/util")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local util = require("util")
local _ = require("gettext")
local N_ = _.ngettext
local T = ffiutil.template

local Renderer = require("renderer")

local Screen = Device.screen

local Export = {}

-- doc_settings: { name, size, mtime } of the copy written last
local PDF_SETTING = "boox_pen_pdf_copy"
local INDEX_MARK = "Written by the KOReader pen plugin"
-- Widths within this factor share one line width in the PDF
local WIDTH_STEP = 1.12

local function inform(text)
    UIManager:show(require("ui/widget/infomessage"):new{ text = text })
end

-- Files ------------------------------------------------------------------------

local function mode(path) return lfs.attributes(path, "mode") end

local function writable(dir)
    local probe = dir .. "/.boox_pen_probe"
    local f = io.open(probe, "w")
    if not f then return false end
    f:close()
    os.remove(probe)
    return true
end

-- Folder for the results, and the name of the book without its extension
function Export.place(file)
    local dir, name = util.splitFilePathName(file)
    local stem = util.splitFileNameSuffix(name)
    if stem == "" then stem = name end
    -- Room for what is added to it; the limit is 255 bytes
    stem = util.fixUtf8(stem:sub(1, 200), "")
    dir = dir:gsub("/+$", "")
    if dir == "" then dir = file:sub(1, 1) == "/" and "/" or "." end
    if not writable(dir) then
        dir = require("datastorage"):getFullDataDir() .. "/boox_pen_export"
        util.makePath(dir)
    end
    return dir, stem
end

-- First of "<base><ext>", "<base> 2<ext>", ... that is free or may be replaced
local function freeName(make, ours)
    for n = 1, 999 do
        local path = make(n)
        if not mode(path) or ours(path) then return path end
    end
end

function Export.pdfTarget(dir, stem, record)
    return freeName(function(n)
        return ("%s/%s (ink%s).pdf"):format(dir, stem, n > 1 and " " .. n or "")
    end, function(path)
        -- Changed since by another program: not ours to replace any more
        local a = lfs.attributes(path)
        return type(record) == "table" and record.name == path:match("[^/]*$")
            and record.size == a.size and record.mtime == a.modification
    end)
end

local function indexTarget(dir, stem)
    return freeName(function(n)
        return ("%s/%s notes%s.txt"):format(dir, stem, n > 1 and " " .. n or "")
    end, function(path)
        local head = util.readFromFile(path, "rb") or ""
        return head:sub(1, 2000):find(INDEX_MARK, 1, true) ~= nil
    end)
end

-- Page images --------------------------------------------------------------------

-- Page with its ink as it would be on this screen: the whole page for PDFs.
-- Leaves the reader in disorder, so only for a subprocess (see
-- ReaderThumbnail:_getPageImage, which does the work).
function Export.pageImage(plugin, page)
    local ui = plugin.ui
    local service = ui.thumbnail
    assert(service and service._getPageImage, "no page renderer")
    plugin.show_annotations = true
    plugin:invalidateInk()
    if not service.bb_type then service:setupColor() end
    Screen.night_mode = false
    local w, h = Screen:getWidth(), Screen:getHeight()
    if ui.paging and w > h then
        -- Portrait: a page made to fit a landscape screen would be small
        Screen.getWidth = function() return h end
        Screen.getHeight = function() return w end
    end
    -- These are tuned for small thumbnails
    ui.document.setGammaIndex = function() end
    ui.document.setImageScaling = function() end
    return service:_getPageImage(page)
end

local function writeImage(plugin, page, tmp, path)
    local bb = Export.pageImage(plugin, page)
    local bgr = Device.hasBGRFrameBuffer and Device:hasBGRFrameBuffer()
    bb:writePNG(tmp, bgr)
    -- It does not report a full disk
    local f = io.open(tmp, "rb")
    local tail = f and f:seek("end", -12) and f:read("*a") or ""
    if f then f:close() end
    assert(tail:find("IEND", 1, true), "image not written")
    assert(os.rename(tmp, path))
end

-- PDF ----------------------------------------------------------------------------

-- Strokes in page units -> list of { width =, color =, hl =, strokes = {...} },
-- one per similar width and gray, in drawing order. An Ink annotation has a
-- single width, so a stroke is cut where its width changes; the pieces share
-- their end points and have round ends.
function Export.inkRuns(strokes, weight)
    local runs, by_key = {}, {}
    local function add(s, bucket, pts)
        local hl, color = s.t == "h", s.c or 0
        local key = (hl and "h" or "i") .. color .. "|" .. bucket
        local run = by_key[key]
        if not run then
            run = { width = WIDTH_STEP ^ bucket, color = color, hl = hl, strokes = {} }
            by_key[key] = run
            runs[#runs + 1] = run
        end
        run.strokes[#run.strokes + 1] = pts
    end
    -- Without the limits in px of the screen
    local function width(s, pr) return Renderer.pointWidth(s.t, s.w or 5, pr, weight, 1000) / 1000 end
    for _i, s in ipairs(strokes) do
        local p = s.p
        local cur, cur_bucket
        local px, py, pw = p[1], p[2], width(s, p[3])
        for j = 4, #p - 2, 3 do
            local x, y, w = p[j], p[j + 1], width(s, p[j + 2])
            local last = j + 3 > #p - 2
            local dx, dy = x - px, y - py
            if dx * dx + dy * dy > 0.01 or (last and not cur) then
                -- A dot needs some length to be drawn
                if dx == 0 and dy == 0 then x = x + 0.01 end
                local bucket = math.floor(math.log((pw + w) / 2) / math.log(WIDTH_STEP) + 0.5)
                if bucket ~= cur_bucket then
                    if cur then add(s, cur_bucket, cur) end
                    cur, cur_bucket = { { x = px, y = py } }, bucket
                end
                cur[#cur + 1] = { x = x, y = y }
                px, py, pw = x, y, w
            end
        end
        if cur then add(s, cur_bucket, cur) end
    end
    -- As on screen: highlighter first, then light to dark
    for i, run in ipairs(runs) do run.i = i end
    table.sort(runs, function(a, b)
        if a.hl ~= b.hl then return a.hl end
        if a.color ~= b.color then return a.color > b.color end
        return a.i < b.i
    end)
    return runs
end

local function addInk(doc, pages, weight)
    for _i, e in ipairs(pages) do
        local page = doc:openPage(e.page)
        assert(page.addInkAnnotation, "no ink annotations")
        for _j, run in ipairs(Export.inkRuns(e.strokes, weight)) do
            local c, opacity = run.color, 1
            -- Black at this opacity multiplies the page by gray / 255
            if run.hl then c, opacity = 0, 1 - run.color / 255 end
            page:addInkAnnotation(run.strokes, { r = c, g = c, b = c }, run.width, opacity)
        end
        page:close()
    end
end

-- pages: { { page =, strokes = }, ... }. The ink is appended to a copy, so the
-- rest of the file stays as it is; a damaged PDF has to be written anew.
function Export.writePdf(source, tmp, path, pages, weight)
    local mupdf = require("ffi/mupdf")
    local err = ffiutil.copyFile(source, tmp)
    assert(not err, err)
    assert(lfs.attributes(tmp, "size") == lfs.attributes(source, "size"), "copy incomplete")
    local ok, why = pcall(function()
        local doc = mupdf.openDocument(tmp)
        assert(not doc:needsPassword(), "password")
        addInk(doc, pages, weight)
        doc:writeDocument(tmp)
        doc:close()
    end)
    if not ok then
        if tostring(why):find("password", 1, true) or tostring(why):find("no ink annotations", 1, true) then error(why, 0) end
        logger.warn("BooxPen: PDF cannot be appended to, writing it anew:", why)
        local doc = mupdf.openDocument(source)
        addInk(doc, pages, weight)
        os.remove(tmp)
        doc:writeDocument(tmp)
        doc:close()
    end
    -- What was written must open
    local doc = mupdf.openDocument(tmp)
    local n = doc:getPages()
    doc:close()
    assert(n > 0, "result cannot be read")
    assert(os.rename(tmp, path))
end

-- Jobs ---------------------------------------------------------------------------

local function plain(err)
    err = tostring(err or "")
    if err:find("password", 1, true) then return _("The PDF is protected with a password.") end
    if err:find("no ink annotations", 1, true) or err:find("no page renderer", 1, true) then
        return _("This version of KOReader cannot do that.")
    end
    if err:find("copy incomplete", 1, true) or err:find("not written", 1, true) or err:find("could not write", 1, true)
            or err:find("No space", 1, true) then
        return _("The file could not be written. Is the storage full?")
    end
    return _("Something went wrong. The details are in KOReader's log.")
end

-- Runs jobs = { { text =, tmp =, run = function() } } one after the other, each
-- in a subprocess, with a message that stops them when tapped. Then
-- finish(number done, stopped, error message or nil).
local function runJobs(jobs, finish)
    local Trapper = require("ui/trapper")
    Trapper:wrap(function()
        local done, stopped, problem = 0, false, nil
        for _i, job in ipairs(jobs) do
            if not Trapper:info(job.text .. "\n" .. _("Tap to stop."), false, true) then break end
            local completed, ok, err = Trapper:dismissableRunInSubprocess(function()
                return xpcall(job.run, function(e) return tostring(e) .. "\n" .. debug.traceback() end)
            end, Trapper.current_widget)
            if not completed or not ok then
                os.remove(job.tmp)
                stopped = not completed
                if stopped then
                    -- It may have been in the middle of writing
                    UIManager:scheduleIn(1, function() os.remove(job.tmp) end)
                else
                    logger.warn("BooxPen: export failed:", err or "subprocess died")
                    problem = plain(err)
                end
                break
            end
            job.result = err
            done = done + 1
        end
        Trapper:reset()
        finish(done, stopped, problem)
    end)
end

-- What was written last is not in the storage yet
local function ready(plugin)
    if not plugin.storage then return false end
    plugin:pollStrokes()
    plugin:flushPenUpRefresh(true)
    return true
end

-- entries: as from getInkPages (only `page` is used)
function Export:pages(plugin, entries, callback)
    if not ready(plugin) or #entries == 0 then return end
    local base, stem = Export.place(plugin.ui.document.file)
    local dir = base .. "/" .. stem .. " notes"
    util.makePath(dir)
    if not writable(dir) then
        inform(T(_("The folder %1 cannot be written to."), dir))
        return
    end
    local jobs = {}
    for i, e in ipairs(entries) do
        local path = ("%s/page %03d.png"):format(dir, e.page)
        local tmp = path .. ".part"
        jobs[i] = {
            text = #entries > 1 and T(_("Exporting page %1 of %2…"), i, #entries) or _("Exporting the page…"),
            tmp = tmp,
            run = function() writeImage(plugin, e.page, tmp, path) end,
        }
    end
    runJobs(jobs, function(done, stopped, problem)
        lfs.rmdir(dir) -- only if nothing came of it
        local saved = done > 0 and T(N_("1 page saved in %2", "%1 pages saved in %2", done), done, dir)
        local head = stopped and _("Export stopped.") or problem
        inform(head and (saved and head .. "\n" .. saved or head) or saved)
        if callback then callback(done, dir) end
    end)
end

function Export:currentPage(plugin, callback)
    if not plugin.storage then return end
    self:pages(plugin, { { page = plugin:getCurrentPageNumber() } }, callback)
end

function Export:allPages(plugin, callback)
    if not ready(plugin) then return end
    if not plugin:prepareInkPages(function() self:allPages(plugin, callback) end) then return end
    local pages = plugin:getInkPages()
    if #pages == 0 then
        inform(_("There is no handwriting in this book yet."))
        return
    end
    self:pages(plugin, pages, callback)
end

function Export.isPdf(plugin)
    local file = plugin.ui.document and plugin.ui.document.file
    return file ~= nil and plugin.ui.paging ~= nil and util.getFileNameSuffix(file):lower() == "pdf"
end

function Export:pdfCopy(plugin, callback)
    if not ready(plugin) then return end
    local file, settings = plugin.ui.document.file, plugin.ui.doc_settings
    local entries = plugin:getInkPages()
    if #entries == 0 then
        inform(_("There is no handwriting in this book yet."))
        return
    end
    -- In the subprocess: reading all ink can take long. Returns the pages, and
    -- the number of strokes that are missing in them.
    local function collect()
        local pages, old = {}, 0
        for _i, e in ipairs(entries) do
            local strokes = {}
            for _j, s in ipairs(plugin.storage:getStrokes(e.page)) do
                -- Ink from before it was tied to the page has no place in it yet
                if s.u then strokes[#strokes + 1] = s else old = old + 1 end
            end
            if #strokes > 0 then pages[#pages + 1] = { page = e.page, strokes = strokes } end
        end
        assert(not plugin.storage.damaged, "damaged ink file")
        return pages, old
    end
    local dir, stem = Export.place(file)
    local path = Export.pdfTarget(dir, stem, settings and settings:readSetting(PDF_SETTING))
    local tmp = path .. ".part"
    local weight = plugin.tools.weight
    local job = {
        text = _("Writing a PDF with your ink…"),
        tmp = tmp,
        run = function()
            local pages, old = collect()
            if #pages > 0 then Export.writePdf(file, tmp, path, pages, weight) end
            return { pages = #pages, old = old }
        end,
    }
    runJobs({ job }, function(done, stopped, problem)
        local result = done == 1 and job.result or {}
        local old = result.old or 0
        if done == 1 and result.pages == 0 then
            done = 0
            inform(_("The ink of this book is from an old version. Open its pages once, then export again."))
        elseif done == 1 then
            local a = lfs.attributes(path)
            if settings and a then
                settings:saveSetting(PDF_SETTING, { name = path:match("[^/]*$"), size = a.size, mtime = a.modification })
            end
            local text = T(_("Saved as %1. The book itself is unchanged."), path)
            if old > 0 then
                text = text .. "\n" .. _("Some ink is from an old version and is missing. Open its pages once, then export again.")
            end
            inform(text)
        else
            inform(stopped and _("Export stopped.") or problem)
        end
        if callback then callback(done == 1, path) end
    end)
end

function Export:textIndex(plugin, callback)
    if not ready(plugin) then return end
    if not plugin:prepareInkPages(function() self:textIndex(plugin, callback) end) then return end
    local pages = plugin:getInkPages()
    if #pages == 0 then
        inform(_("There is no handwriting in this book yet."))
        return
    end
    local dir, stem = Export.place(plugin.ui.document.file)
    local path = indexTarget(dir, stem)
    local out = { T(_("Handwritten notes in %1"), stem), INDEX_MARK .. ", " .. os.date("%Y-%m-%d %H:%M"), "" }
    for _i, e in ipairs(pages) do
        local parts = { T(_("Page %1"), e.page) }
        if e.chapter and e.chapter ~= "" then parts[#parts + 1] = e.chapter end
        if e.last_modified then parts[#parts + 1] = os.date("%Y-%m-%d %H:%M", e.last_modified) end
        parts[#parts + 1] = T(N_("1 stroke", "%1 strokes", e.count), e.count)
        out[#out + 1] = table.concat(parts, " | ")
    end
    local text = table.concat(out, "\n") .. "\n"
    local tmp = path .. ".part"
    local ok = util.writeToFile(text, tmp, true) and lfs.attributes(tmp, "size") == #text and os.rename(tmp, path)
    if not ok then os.remove(tmp) end
    inform(ok and T(_("Saved as %1"), path) or _("The file could not be written. Is the storage full?"))
    if callback then callback(ok and true or false, path) end
end

-- Menus --------------------------------------------------------------------------

function Export:actions(plugin)
    return {
        { _("Images of all pages with ink"), function() self:allPages(plugin) end },
        { _("Copy of the PDF with ink"), function() self:pdfCopy(plugin) end, function() return Export.isPdf(plugin) end },
        { _("Text list of the pages"), function() self:textIndex(plugin) end },
    }
end

function Export:showDialog(plugin)
    local dialog
    local rows = {}
    for _i, a in ipairs(self:actions(plugin)) do
        if not a[3] or a[3]() then
            rows[#rows + 1] = { { text = a[1], callback = function()
                UIManager:close(dialog)
                a[2]()
            end } }
        end
    end
    dialog = require("ui/widget/buttondialog"):new{
        title = _("Export handwriting"), title_align = "center", width_factor = 0.72, buttons = rows,
    }
    UIManager:show(dialog)
end

function Export:addToMenu(plugin, items)
    local sub = { { text = _("Image of this page"), callback = function() self:currentPage(plugin) end } }
    for _i, a in ipairs(self:actions(plugin)) do
        sub[#sub + 1] = { text = a[1], enabled_func = a[3], callback = a[2] }
    end
    table.insert(items, { text = _("Export"), sub_item_table = sub })
end

return Export
