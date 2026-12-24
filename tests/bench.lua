--[[
Times the storage of one book with much ink; prints one line of numbers.
Run by bench.sh:  ./luajit <path>/bench.lua <plugin folder> <book> <what>
what: "open" (load, pages, close after one stroke) or "compact" (write it all)
]]
local plugin, doc, what = arg[1], arg[2], arg[3]
require("setupkoenv")
package.path = plugin .. "/?.lua;" .. package.path
local time = require("ui/time")
local logger = require("logger")
logger:setLevel(logger.levels.err)

local Storage = require("epub_storage")
Storage.device = 7

local function lap(f, ...)
    local t = time.monotonic()
    local r = f(...)
    return time.to_us(time.monotonic() - t) / 1000, r
end
local function memory()
    collectgarbage() collectgarbage()
    return collectgarbage("count") / 1024
end

local before = memory()
local load_ms, st = lap(Storage.new, Storage, doc)
local after = memory()
local out = { ("load %.1f ms, +%.1f MB"):format(load_ms, after - before) }

if what == "open" then
    local longest, sum, n = 0, 0, 0
    if st.data.anchored and #st.data.anchored > 0 or st.hasAnchored and st:hasAnchored() then
        local ms, _ = lap(st.summary, st)
        out[#out + 1] = ("summary %.1f ms"):format(ms)
    else
        local first = lap(st.getStrokes, st, 200)
        for page = 201, 300 do
            local ms = lap(st.getStrokes, st, page)
            longest, sum, n = math.max(longest, ms), sum + ms, n + 1
        end
        out[#out + 1] = ("first page %.1f ms, 100 page turns %.2f ms each, at most %.1f"):format(first, sum / n, longest)
    end
    out[#out + 1] = ("then +%.1f MB"):format(memory() - before)
    local s = { w = 5, c = 0, u = 1, _k = "210", p = { 1, 2, 0.5, 3, 4, 0.5 } }
    out[#out + 1] = ("one stroke %.1f ms"):format((lap(st.edit, st, nil, { s })))
    out[#out + 1] = ("close %.1f ms"):format((lap(st.close, st)))
else
    st:edit(nil, { { w = 5, c = 0, u = 1, _k = "1700", p = { 1, 2, 0.5, 3, 4, 0.5 } } })
    out[#out + 1] = ("compact %.1f ms"):format((lap(st.compact, st)))
    st:close()
end
print(table.concat(out, "; "))
os.exit(0)
