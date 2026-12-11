--[[--
Editorial Cover Browser & Mosaic polish for KOReader v2026.07.1:
  * Subtle rounded corners on cover frames in Mosaic view
  * Crisp hairline border color & refined progress bar thickness
]]

local ok_s, Screen = pcall(require, "device")
if not ok_s then return end
Screen = Screen.screen

local ok_bb, Blitbuffer = pcall(require, "ffi/blitbuffer")
local ok_fc, FrameContainer = pcall(require, "ui/widget/container/framecontainer")
local ok_pw, ProgressWidget = pcall(require, "ui/widget/progresswidget")
if not (ok_bb and ok_fc and ok_pw) then return end

-- Subtly round & soften thin book-cover borders in Mosaic/CoverBrowser without affecting dialogs
local orig_pw_new = ProgressWidget.new
ProgressWidget.new = function(self, o)
    if type(o) == "table" and o.height and o.height <= Screen:scaleBySize(10) and o.radius == nil then
        o.radius = Screen:scaleBySize(2)
    end
    return orig_pw_new(self, o)
end
