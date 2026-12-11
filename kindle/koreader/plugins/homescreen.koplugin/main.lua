--[[--
Daily Brief & Command Center plugin for KOReader on Kindle Paperwhite 6.

Features:
  * Page 1: Editorial Daily Brief (Ottawa weather, Google Calendar, Daily Highlight Flashback,
    Reading Streak & Inbox badge, Continue Reading hero card, one-tap Desk Mode sleep).
  * Page 2 (Swipe Left): Command Center (Recent Books shelf, Bedroom Glow LED controls,
    Quick Tools: Book Catalog Search, Articles, Sunday Magazine, OPDS, Vocab Review, Tailscale).
  * Automatic Desk Mode screensaver restore & gentle auto-Pulse Sync on wake when stale.
]]

local Device = require("device")
local Dispatcher = require("dispatcher")
local HomeScreen = require("homewidget")
local HubSync = require("hubsync")
local NetworkMgr = require("ui/network/manager")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local _ = require("gettext")

local defaults = {
    show_on_start = true,
    home_icon = true,
    auto_sync_on_wifi = true,
    auto_pulse_on_wake = true,
    show_quote = true,
}

local Home = WidgetContainer:extend{
    name = "homescreen",
    is_doc_only = false,
}

local show_on_next_filemanager = false
local enter_desk_on_show = false

function Home:onDispatcherRegisterActions()
    Dispatcher:registerAction("homescreen_show", {
        category = "none", event = "ShowHomeScreen", title = _("Daily Brief Home"), general = true,
    })
    Dispatcher:registerAction("homescreen_pulse_sync", {
        category = "none", event = "PulseSyncHub", title = _("Pulse Sync Hub (Time, Inbox, Calendar, Notes)"), general = true,
    })
    Dispatcher:registerAction("homescreen_desk_mode", {
        category = "none", event = "EnterDeskMode", title = _("Desk Dashboard Sleep Mode"), general = true,
    })
end

function Home:init()
    self.settings = G_reader_settings:readSetting("homescreen", {})
    for key, value in pairs(defaults) do
        if self.settings[key] == nil then
            self.settings[key] = value
        end
    end
    self:onDispatcherRegisterActions()
    self.ui.menu:registerToMainMenu(self)
    if self.ui.document then
        return
    end

    local fm = self.ui
    fm:registerPostInitCallback(function()
        if self.settings.home_icon then
            fm.onHome = function()
                self:show()
                return true
            end
        end
        if self.settings.show_on_start or show_on_next_filemanager then
            show_on_next_filemanager = false
            UIManager:nextTick(function()
                if require("apps/filemanager/filemanager").instance == fm then
                    self:show()
                    if enter_desk_on_show then
                        enter_desk_on_show = false
                        UIManager:scheduleIn(0.5, function()
                            if self.widget then self.widget:enterDeskMode() end
                        end)
                    elseif self.settings.auto_sync_on_wifi and NetworkMgr:isWifiOn() then
                        HubSync.run("all")
                    elseif self.settings.auto_pulse_on_wake then
                        HubSync.maybeAutoPulse(2700)
                    end
                end
            end)
        end
    end)
end

function Home:show()
    if self.widget then
        return
    end
    self.widget = HomeScreen:new{
        ui = self.ui,
        settings = self.settings,
        on_close = function() self.widget = nil end,
    }
    UIManager:show(self.widget)
end

function Home:onShowHomeScreen()
    if self.ui.document then
        show_on_next_filemanager = true
        self.ui:onHome()
    else
        self:show()
    end
    return true
end

function Home:onPulseSyncHub()
    HubSync.pulseSync()
    return true
end

function Home:onEnterDeskMode()
    if self.widget then
        self.widget:enterDeskMode()
    elseif self.ui.document then
        show_on_next_filemanager = true
        enter_desk_on_show = true
        self.ui:onHome()
    else
        self:show()
        UIManager:scheduleIn(0.45, function()
            if self.widget then self.widget:enterDeskMode() end
        end)
    end
    return true
end

function Home:onResume()
    -- Restore standard Book Cover screensaver automatically when waking from Desk Mode
    HubSync.restoreFromDeskMode()
    if self.settings and self.settings.auto_pulse_on_wake and not self.ui.document then
        UIManager:scheduleIn(1.5, function()
            HubSync.maybeAutoPulse(2700)
        end)
    end
end

function Home:onCloseWidget()
    if self.widget then
        UIManager:close(self.widget)
    end
end

function Home:saveSettings()
    G_reader_settings:saveSetting("homescreen", self.settings)
end

function Home:addToMainMenu(menu_items)
    menu_items.homescreen = {
        text = _("Daily Brief Home"),
        sorting_hint = self.ui.document and "more_tools" or "filemanager_settings",
        sub_item_table = {
            {
                text = _("Open Daily Brief now"),
                callback = function() self:onShowHomeScreen() end,
            },
            {
                text = _("Desk Dashboard Sleep Mode"),
                callback = function() self:onEnterDeskMode() end,
            },
            {
                text = _("Pulse Sync Hub now"),
                callback = function() HubSync.pulseSync() end,
            },
            {
                text = _("Show Daily Highlight Flashback"),
                checked_func = function() return self.settings.show_quote ~= false end,
                callback = function()
                    self.settings.show_quote = not (self.settings.show_quote ~= false)
                    self:saveSettings()
                end,
            },
            {
                text = _("Auto Pulse Sync on wake (if >45m stale)"),
                checked_func = function() return self.settings.auto_pulse_on_wake ~= false end,
                callback = function()
                    self.settings.auto_pulse_on_wake = not (self.settings.auto_pulse_on_wake ~= false)
                    self:saveSettings()
                end,
            },
            {
                text = _("Show at startup and after closing a book"),
                checked_func = function() return self.settings.show_on_start end,
                callback = function()
                    self.settings.show_on_start = not self.settings.show_on_start
                    self:saveSettings()
                end,
            },
            {
                text = _("Open from file browser Home icon"),
                checked_func = function() return self.settings.home_icon end,
                callback = function()
                    self.settings.home_icon = not self.settings.home_icon
                    self:saveSettings()
                end,
            },
        },
    }
end

return Home
