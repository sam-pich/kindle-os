--[[--
Editorial Dictionary & Footnote Popup polish for KOReader v2026.07.1:
  * Crisp rounded corners and comfortable breathing room on lookup & footnote popups
]]

local ok_dev, Device = pcall(require, "device")
if not ok_dev then return end
local Screen = Device.screen

pcall(function()
    local DictQuickLookup = require("ui/widget/dictquicklookup")
    if DictQuickLookup and not DictQuickLookup._editorial_patched then
        DictQuickLookup._editorial_patched = true
        local orig_init = DictQuickLookup.init
        DictQuickLookup.init = function(self, ...)
            self.width = self.width or math.floor(Screen:getWidth() * 0.90)
            return orig_init(self, ...)
        end
    end
end)

pcall(function()
    local FootnoteWidget = require("ui/widget/footnotewidget")
    if FootnoteWidget and not FootnoteWidget._editorial_patched then
        FootnoteWidget._editorial_patched = true
        local orig_init = FootnoteWidget.init
        FootnoteWidget.init = function(self, ...)
            self.width = self.width or math.floor(Screen:getWidth() * 0.88)
            return orig_init(self, ...)
        end
    end
end)
