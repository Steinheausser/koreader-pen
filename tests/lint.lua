-- Loads every given file (syntax) and lists globals KOReader does not have.
-- luajit lint.lua file.lua ...
local util = require("jit.util")
local bit = require("bit")

local known = { G_reader_settings = true, G_defaults = true }
for k in pairs(_G) do known[k] = true end

local function op(f, pc) return bit.band(util.funcbc(f, pc) or 0, 0xff) end
local GGET = op(loadstring("return some_global"), 1)
local GSET = op(loadstring("some_global = 1"), 2)

local bad = 0
local function scan(f, file)
    local info = util.funcinfo(f)
    for pc = 1, info.bytecodes - 1 do
        local ins = util.funcbc(f, pc)
        if not ins then break end
        local o = bit.band(ins, 0xff)
        if o == GGET or o == GSET then
            local name = util.funck(f, -bit.rshift(ins, 16) - 1)
            if o == GSET or not known[name] then
                bad = bad + 1
                print(("%s:%d: %s global %s"):format(file, util.funcinfo(f, pc).currentline,
                    o == GSET and "sets" or "unknown", tostring(name)))
            end
        end
    end
    for i = -1, -info.gcconsts, -1 do
        local k = util.funck(f, i)
        if type(k) == "proto" then scan(k, file) end
    end
end

for _, file in ipairs(arg) do
    local f, err = loadfile(file)
    if f then scan(f, file) else bad = bad + 1; print(err) end
end
print(("lint: %d files, %d problems"):format(#arg, bad))
os.exit(bad == 0 and 0 or 1)
