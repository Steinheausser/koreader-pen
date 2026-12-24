--[[
Times painting anchored ink in a running reader. Only active with PENBENCH=1;
run by ../bench.sh. PENBENCH_LOOKUP: ms added to every position lookup, to
stand in for a slow device. Works with older versions of the plugin, too.
PENBENCH_INK=1: prints what ink is where instead, to compare two versions.
]]
if not os.getenv("PENBENCH") then return { disabled = true } end

local Event = require("ui/event")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local time = require("ui/time")

local extra = tonumber(os.getenv("PENBENCH_LOOKUP")) or 0
local Bench = WidgetContainer:extend{ name = "penbench" }

local function msSince(t) return time.to_us(time.monotonic() - t) / 1000 end
local function say(...) print("BENCH", string.format(...)) end

local lookups, blocked = 0, {}
-- Times calls of `f` as blocks of our code
local function timed(kind, f)
    return function(...)
        local t = time.monotonic()
        local r = { f(...) }
        local ms = msSince(t)
        local b = blocked[kind] or { n = 0, max = 0, sum = 0 }
        blocked[kind] = b
        b.n, b.max, b.sum = b.n + 1, math.max(b.max, ms), b.sum + ms
        return unpack(r)
    end
end
local function report(what)
    local out = {}
    for _, kind in ipairs({ "paint", "slice" }) do
        local b = blocked[kind]
        if b then out[#out + 1] = ("%s: %d, longest %.1f ms, all %.1f ms"):format(kind, b.n, b.max, b.sum) end
    end
    say("%s: %s; %d lookups", what, table.concat(out, "; "), lookups)
    lookups, blocked = 0, {}
end

function Bench:onReaderReady()
    local doc = self.ui.document
    for _, name in ipairs({ "getPosFromXPointer", "getPageFromXPointer" }) do
        local orig = doc[name]
        doc[name] = function(...)
            lookups = lookups + 1
            local t = time.monotonic()
            while extra > 0 and msSince(t) < extra do end -- luacheck: ignore
            return orig(...)
        end
    end
    local tries = 0
    local function hook()
        local plug = self.ui.boox_pen
        tries = tries + 1
        if not (plug and plug.space) then
            if tries < 100 then return UIManager:nextTick(hook) end
            say("plugin is not running")
            return UIManager:quit()
        end
        -- Not looked up yet by an earlier paint
        plug.space.cache, plug.space.visible_cache, plug.space.job = nil, nil, nil
        local space = plug.space
        local visible, schedule = space.visible, space.schedule
        space.visible = timed("paint", visible)
        if schedule then
            space.schedule = function(delay, f)
                local g = timed("slice", f)
                -- unschedule() is asked for f, which does nothing once closed
                UIManager:scheduleIn(delay, g)
            end
        end
        local co
        local function wait(s)
            UIManager:scheduleIn(s, function()
                local ok, err = coroutine.resume(co)
                if not ok then say("crashed: %s", tostring(err)) UIManager:quit() end
            end)
            coroutine.yield()
        end
        -- Until nothing is left to look up
        local function settle()
            wait(0.2)
            while space.pending and space:pending() do wait(0.1) end
        end
        local function ink(what)
            settle()
            local list = {}
            for i, it in ipairs(space:visible()) do
                list[i] = ("%.0f %.1f %.1f %.4f"):format(it.stroke.id, it.tx.ox, it.tx.oy, it.tx.sx)
            end
            local shown = #list
            local pic = space:pageItems(doc:getCurrentPage(), { zoom = 0.25 })
            if self.ui.view.view_mode ~= "page" then pic = {} end
            for _, it in ipairs(pic) do
                list[#list + 1] = ("pic %.0f %.1f %.1f %.4f"):format(it.stroke.id, it.tx.ox, it.tx.oy, it.tx.sx)
            end
            table.sort(list)
            say("ink %s: %d strokes, %d in picture, %s", what, shown, #pic, require("ffi/sha2").md5(table.concat(list, "\n")))
        end
        local function inkEverywhere()
            for _, mode in ipairs({ "page", "scroll" }) do
                self.ui:handleEvent(Event:new("SetViewMode", mode))
                for step = 1, 2 do
                    for page = 1, 10900, 311 do
                        self.ui:handleEvent(Event:new("GotoPage", page))
                        ink(("%s mode, layout %d, page %d"):format(mode, step, page))
                    end
                    self.ui:handleEvent(Event:new("SetFontSize", doc:getFontSize() + (step == 1 and 4 or -4)))
                end
            end
            UIManager:quit()
        end
        co = coroutine.create(function()
            if os.getenv("PENBENCH_INK") then return inkEverywhere() end
            self.ui:handleEvent(Event:new("GotoPage", 5000))
            settle()
            report("first paint")
            for page = 5001, 5040 do
                self.ui:handleEvent(Event:new("GotoPage", page))
                wait(0.02)
            end
            settle()
            report("40 page turns")
            for page = 200, 10800, 530 do
                self.ui:handleEvent(Event:new("GotoPage", page))
                wait(0.02)
            end
            settle()
            report("20 jumps")
            self.ui:handleEvent(Event:new("SetFontSize", doc:getFontSize() + 3))
            settle()
            report("font size changed")
            local t, longest = time.monotonic(), 0
            if space.resolveAll then
                local done
                repeat
                    local t1 = time.monotonic()
                    done = space:resolveAll(100)
                    longest = math.max(longest, msSince(t1))
                    wait(0.001)
                until done
                local t1 = time.monotonic()
                plug:getInkPages()
                longest = math.max(longest, msSince(t1))
            else
                plug:getInkPages()
                longest = msSince(t)
            end
            say("list of pages: %.1f ms, longest block %.1f ms; %d lookups", msSince(t), longest, lookups)
            say("Lua memory %.1f MB", collectgarbage("count") / 1024)
            UIManager:quit()
        end)
        coroutine.resume(co)
    end
    hook()
end

return Bench
