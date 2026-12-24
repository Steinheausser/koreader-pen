-- Runs tests/ui_spec.lua inside a running reader. Only active with UITEST=<scenario>.
if not os.getenv("UITEST") then return { disabled = true } end

local WidgetContainer = require("ui/widget/container/widgetcontainer")
local Test = WidgetContainer:extend{ name = "uitest" }

function Test:onReaderReady()
    if not Test.started then
        Test.started = true
        dofile(os.getenv("UITEST_SPEC"))(self.ui)
    end
end

return Test
