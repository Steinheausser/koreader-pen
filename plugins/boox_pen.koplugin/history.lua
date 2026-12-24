--[[
Undo and redo of ink changes, in memory, for one open document.

A step is { removed = {strokes}, added = {strokes} }. Steps hold the stroke
tables themselves: a stroke put back gets a new id from the storage (removed
ids stay removed, for merging), but it is the same table, so older steps that
mention it stay valid.
]]

local History = {}
History.__index = History

local LIMIT = 100

function History.new(limit)
    return setmetatable({ undo_steps = {}, redo_steps = {}, limit = limit or LIMIT }, History)
end

-- `tag`: consecutive steps with the same tag become one (an eraser pass
-- arrives in pieces).
function History:add(removed, added, tag)
    self.redo_steps = {}
    local steps = self.undo_steps
    local last = steps[#steps]
    if tag and last and last.tag == tag then
        -- What the step itself had added and is gone again never happened
        local temp = {}
        for _, s in ipairs(last.added) do temp[s] = true end
        for _, s in ipairs(removed or {}) do
            if temp[s] then temp[s] = nil else last.removed[#last.removed + 1] = s end
        end
        local kept = {}
        for _, s in ipairs(last.added) do
            if temp[s] then kept[#kept + 1] = s end
        end
        for _, s in ipairs(added or {}) do kept[#kept + 1] = s end
        last.added = kept
        return
    end
    steps[#steps + 1] = { removed = removed or {}, added = added or {}, tag = tag }
    if #steps > self.limit then table.remove(steps, 1) end
end

-- Takes the next step to undo: strokes to remove, strokes to put back; nil
-- when there is none.
function History:undo()
    local step = table.remove(self.undo_steps)
    if not step then return nil end
    step.tag = nil
    table.insert(self.redo_steps, step)
    return step.added, step.removed
end

function History:redo()
    local step = table.remove(self.redo_steps)
    if not step then return nil end
    table.insert(self.undo_steps, step)
    return step.removed, step.added
end

function History:canUndo() return #self.undo_steps > 0 end
function History:canRedo() return #self.redo_steps > 0 end

return History
