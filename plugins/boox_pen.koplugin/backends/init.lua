--[[
Picks the pen backend for this device; see "Backend interface" in
PEN_DESIGN.md. Each backends/<name>.lua returns a table with detect(), which
returns the backend object, or nil when the device is not its own.
]]

local logger = require("logger")

local Backends = {}

-- The bench backend only answers when a test asks for it. The vendor ones go
-- before the generic one.
local ORDER = { "bench", "onyx", "x1", "stylus" }

local found -- backend object, false when there is none

function Backends.detect()
    if found ~= nil then return found or nil end
    found = false
    for _, name in ipairs(ORDER) do
        local ok, mod = pcall(require, "backends/" .. name)
        if ok and type(mod) == "table" and type(mod.detect) == "function" then
            local dok, backend = pcall(mod.detect)
            if not dok then
                logger.warn("BooxPen: backend", name, "failed:", backend)
            elseif backend then
                logger.info("BooxPen: using pen backend", name)
                found = backend
                break
            end
        elseif not ok and not tostring(mod):find("not found", 1, true) then
            logger.warn("BooxPen: cannot load backend", name, mod)
        end
    end
    return found or nil
end

return Backends
