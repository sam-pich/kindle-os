--[[--
Shared non-blocking LAN + On-Demand Tailscale sync coordinator for KOReader on Kindle.

Runs `/mnt/us/koreader/bin/lan_sync.sh` strictly inside `ffi/util.runInSubProcess`,
polling completion on `UIManager` without ever blocking touch, page turns, or swipes.
Also supports:
  * One-tap Pulse Sync (wake Wi-Fi -> sync time, weather, calendar, inbox, highlights, backup -> disable Wi-Fi)
  * Async bedroom `glow-web` LED control (with optional Pulse Wi-Fi!)
  * Desk Mode sleep screensaver save/restore
]]

if package.loaded["kindle_hubsync_singleton"] then
    return package.loaded["kindle_hubsync_singleton"]
end

local DataStorage = require("datastorage")
local Event = require("ui/event")
local InfoMessage = require("ui/widget/infomessage")
local NetworkMgr = require("ui/network/manager")
local UIManager = require("ui/uimanager")
local ffiutil = require("ffi/util")
local json = require("rapidjson")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local _ = require("gettext")

local SETTINGS_DIR = DataStorage:getSettingsDir()
local AUTH_ENV = SETTINGS_DIR .. "/hub_auth.env"
local DASH_CACHE = SETTINGS_DIR .. "/dashboard_cache.json"
local QUEUE_FILE = SETTINGS_DIR .. "/goodreadssync_queue.jsonl"
local STATUS_OUT = "/tmp/lan_sync_status.json"
local SCRIPT_PATH = "/mnt/us/koreader/bin/lan_sync.sh"
local DESK_IMG = "/tmp/desk_dashboard.png"

local DEFAULT_HUB_URL = "http://192.168.1.50:47770"

local HubSync = {
    child_pid = nil,
    started_at = 0,
    pulse_wifi_owned = false,
    pulse_waiting_wifi = false,
    pending_glow_preset = nil,
    glow_seq = 0,
    last_status = nil,
    retry_count = 0,
    desk_mode_active = false,
    desk_prev_ss = nil,
}

local poll_task
local retry_task
local pulse_timeout_task

local function shellQuote(s)
    return "'" .. tostring(s or ""):gsub("'", "'\\''") .. "'"
end

function HubSync.writeAuthEnv()
    local gr = G_reader_settings:readSetting("goodreadssync", {})
    local server = gr.server
    if not server or server == "" or server:find("192%.168%.1%.93", 1) then
        server = DEFAULT_HUB_URL
        gr.server = server
        G_reader_settings:saveSetting("goodreadssync", gr)
    end
    server = server:gsub("/+$", "")
    local token = gr.token or ""
    local enabled = (gr.enabled ~= false) and "1" or "0"

    local tmp = AUTH_ENV .. ".tmp"
    local f = io.open(tmp, "w")
    if not f then return end
    f:write("HUB_URL=", shellQuote(server), "\n")
    f:write("HUB_TOKEN=", shellQuote(token), "\n")
    f:write("GR_ENABLED=", shellQuote(enabled), "\n")
    f:close()
    os.execute("chmod 600 " .. shellQuote(tmp) .. " && mv -f " .. shellQuote(tmp) .. " " .. shellQuote(AUTH_ENV))
end

function HubSync.isSyncing()
    return HubSync.child_pid ~= nil or HubSync.pulse_waiting_wifi
end

function HubSync.queueCount()
    if lfs.attributes(QUEUE_FILE, "mode") ~= "file" then
        return 0
    end
    local n = 0
    local f = io.open(QUEUE_FILE, "r")
    if f then
        for line in f:lines() do
            if line:match("%S") then n = n + 1 end
        end
        f:close()
    end
    return n
end

local function stripJsonNulls(v)
    if type(v) == "userdata" then
        return nil
    end
    if type(v) == "table" then
        for k, val in pairs(v) do
            v[k] = stripJsonNulls(val)
        end
    end
    return v
end

function HubSync.readDashboardCache()
    local f = io.open(DASH_CACHE, "r")
    if not f then return nil end
    local raw = f:read("*a")
    f:close()
    if not raw or raw == "" then return nil end
    local ok, data = pcall(json.decode, raw)
    if ok and type(data) == "table" then
        return stripJsonNulls(data)
    end
    return nil
end

local function finishPulseWifiIfOwned()
    if HubSync.pulse_timeout_Cancel then
        HubSync.pulse_timeout_Cancel()
    end
    HubSync.pulse_waiting_wifi = false
    if HubSync.pulse_wifi_owned then
        HubSync.pulse_wifi_owned = false
        UIManager:scheduleIn(0.6, function()
            if NetworkMgr:isWifiOn() then
                logger.info("hubsync: pulse complete, turning Wi-Fi back off")
                NetworkMgr:disableWifi()
            end
        end)
    end
end

local function readJsonFile(path)
    local f = io.open(path, "r")
    if not f then return nil end
    local raw = f:read("*a")
    f:close()
    if not raw or raw == "" then return nil end
    local ok, parsed = pcall(json.decode, raw)
    return (ok and type(parsed) == "table") and stripJsonNulls(parsed) or nil
end

retry_task = function()
    if NetworkMgr:isWifiOn() and HubSync.queueCount() > 0 then
        HubSync.run("flush")
    end
end

poll_task = function()
    local pid = HubSync.child_pid
    if not pid then return end

    if ffiutil.isSubProcessDone(pid) then
        HubSync.child_pid = nil
        local st = readJsonFile(STATUS_OUT) or { ok = false, ts = os.time() }
        HubSync.last_status = st
        if st.ok then
            HubSync.retry_count = 0
            UIManager:unschedule(retry_task)
            G_reader_settings:saveSetting("hubsync_last_ok", st.ts or os.time())
            if (st.gr_flushed or 0) > 0 then
                G_reader_settings:saveSetting("goodreadssync_last_sent", st.ts or os.time())
            end
            if (st.inbox_pulled or 0) > 0 then
                UIManager:show(InfoMessage:new{
                    text = string.format(_("Pulled %d new item(s) from Hub Inbox!"), st.inbox_pulled),
                    timeout = 3,
                })
            end
        elseif (st.gr_left or 0) > 0 and HubSync.retry_count < 2 and not HubSync.pulse_wifi_owned then
            HubSync.retry_count = HubSync.retry_count + 1
            local backoff = (HubSync.retry_count == 1) and 45 or 180
            UIManager:unschedule(retry_task)
            UIManager:scheduleIn(backoff, retry_task)
        end
        finishPulseWifiIfOwned()
        UIManager:broadcastEvent(Event:new("HubSyncUpdated", st))
        return
    end

    -- Allow up to 45s in case Inbox is downloading a book or Tailscale is waking off-LAN
    if os.time() - HubSync.started_at > 45 then
        logger.warn("hubsync: background worker exceeded 45s, terminating")
        pcall(ffiutil.terminateSubProcess, pid)
        HubSync.child_pid = nil
        finishPulseWifiIfOwned()
        UIManager:broadcastEvent(Event:new("HubSyncUpdated", { ok = false, timeout = true, ts = os.time() }))
        return
    end

    UIManager:scheduleIn(0.3, poll_task)
end

function HubSync.run(mode)
    if HubSync.child_pid then
        return false
    end
    if not NetworkMgr:isWifiOn() then
        return false
    end
    if lfs.attributes(SCRIPT_PATH, "mode") ~= "file" then
        logger.warn("hubsync: missing script", SCRIPT_PATH)
        return false
    end
    HubSync.writeAuthEnv()
    local allowed = { all = true, time = true, flush = true, dashboard = true, knowledge = true, inbox = true, backup = true }
    local safe_mode = allowed[mode] and mode or "all"
    local pid = ffiutil.runInSubProcess(function()
        os.execute("/bin/sh " .. shellQuote(SCRIPT_PATH) .. " " .. safe_mode .. " >/dev/null 2>&1")
    end, false, false)

    if not pid or pid < 0 then
        logger.warn("hubsync: failed to fork background sync")
        finishPulseWifiIfOwned()
        return false
    end

    HubSync.child_pid = pid
    HubSync.started_at = os.time()
    UIManager:broadcastEvent(Event:new("HubSyncStarted", safe_mode))
    UIManager:unschedule(poll_task)
    UIManager:scheduleIn(0.25, poll_task)
    return true
end

--- Async bedroom LED control (auto-pulses Wi-Fi if offline!)
function HubSync.runGlowNow(preset, wifi_owned_here)
    HubSync.writeAuthEnv()
    local safe_p = tostring(preset or "toggle"):gsub("[^a-z]", "")
    if safe_p == "" then safe_p = "toggle" end
    HubSync.glow_seq = (HubSync.glow_seq or 0) + 1
    local out_path = string.format("/tmp/glow_result_%d_%d.json", os.time(), HubSync.glow_seq)
    os.remove(out_path)
    local pid = ffiutil.runInSubProcess(function()
        os.execute("/bin/sh " .. shellQuote(SCRIPT_PATH) .. " glow " .. shellQuote(safe_p) .. " " .. shellQuote(out_path) .. " >/dev/null 2>&1")
    end, false, false)
    if not pid or pid < 0 then
        if wifi_owned_here then NetworkMgr:disableWifi() end
        return
    end
    local started = os.time()
    local function pollGlow()
        if ffiutil.isSubProcessDone(pid) then
            local res = readJsonFile(out_path)
            os.remove(out_path)
            if res and res.ok then
                UIManager:show(InfoMessage:new{
                    text = _("Room LEDs: ") .. tostring(res.label or safe_p),
                    timeout = 2,
                })
            else
                local detail = (res and type(res.error) == "string" and res.error ~= "")
                    and (" (" .. res.error .. ")")
                    or " (check home-hub)"
                UIManager:show(InfoMessage:new{
                    text = _("Room LEDs unreachable") .. detail .. ".",
                    timeout = 2.5,
                })
            end
            if wifi_owned_here then
                UIManager:scheduleIn(0.5, function()
                    if NetworkMgr:isWifiOn() then NetworkMgr:disableWifi() end
                end)
            end
            return
        end
        if os.time() - started > 12 then
            pcall(ffiutil.terminateSubProcess, pid)
            os.remove(out_path)
            UIManager:show(InfoMessage:new{
                text = _("Room LEDs timed out (check home-hub)."),
                timeout = 2.5,
            })
            if wifi_owned_here then NetworkMgr:disableWifi() end
            return
        end
        UIManager:scheduleIn(0.2, pollGlow)
    end
    UIManager:scheduleIn(0.2, pollGlow)
end

function HubSync.glow(preset)
    if NetworkMgr:isWifiOn() and NetworkMgr:isConnected() then
        HubSync.runGlowNow(preset, false)
        return
    end
    HubSync.pending_glow_preset = preset
    if HubSync.pulse_waiting_wifi then
        return
    end
    HubSync.pulse_wifi_owned = not NetworkMgr:isWifiOn()
    HubSync.pulse_waiting_wifi = true
    UIManager:unschedule(pulse_timeout_task)
    UIManager:scheduleIn(20, pulse_timeout_task)
    UIManager:show(InfoMessage:new{ text = _("Waking Wi-Fi for bedroom lights…"), timeout = 2 })
    if not NetworkMgr:isWifiOn() then
        NetworkMgr:enableWifi()
    end
end

--- Desk Mode Sleep: capture rendered Daily Brief to /tmp/desk_dashboard.png & suspend
function HubSync.enterDeskMode(screen)
    if not screen or not screen.bb then return end
    local ok = pcall(function()
        screen.bb:writeToFile(DESK_IMG, "png")
    end)
    if not ok or lfs.attributes(DESK_IMG, "mode") ~= "file" then
        UIManager:show(InfoMessage:new{ text = _("Desk Mode snapshot failed."), timeout = 2 })
        return
    end
    if not HubSync.desk_mode_active then
        HubSync.desk_prev_ss = {
            type = G_reader_settings:readSetting("screensaver_type"),
            image = G_reader_settings:readSetting("screensaver_image"),
            show_msg = G_reader_settings:readSetting("screensaver_show_message"),
        }
    end
    HubSync.desk_mode_active = true
    G_reader_settings:saveSetting("screensaver_type", "image_file")
    G_reader_settings:saveSetting("screensaver_image", DESK_IMG)
    G_reader_settings:saveSetting("screensaver_show_message", false)
    UIManager:scheduleIn(0.15, function()
        UIManager:suspend()
    end)
end

function HubSync.restoreFromDeskMode()
    if not HubSync.desk_mode_active then return end
    HubSync.desk_mode_active = false
    local prev = HubSync.desk_prev_ss or {}
    G_reader_settings:saveSetting("screensaver_type", prev.type or "cover")
    if prev.image then
        G_reader_settings:saveSetting("screensaver_image", prev.image)
    end
    G_reader_settings:saveSetting("screensaver_show_message", prev.show_msg ~= false)
    HubSync.desk_prev_ss = nil
end

pulse_timeout_task = function()
    if HubSync.pulse_waiting_wifi then
        logger.warn("hubsync: Wi-Fi did not connect within 20s for pulse")
        HubSync.pending_glow_preset = nil
        finishPulseWifiIfOwned()
        UIManager:broadcastEvent(Event:new("HubSyncUpdated", { ok = false, wifi_failed = true, ts = os.time() }))
    end
end

HubSync.pulse_timeout_Cancel = function()
    UIManager:unschedule(pulse_timeout_task)
end

function HubSync.pulseSync()
    if HubSync.isSyncing() then
        return
    end
    if NetworkMgr:isWifiOn() then
        HubSync.pulse_wifi_owned = false
        HubSync.run("all")
        return
    end
    HubSync.pulse_wifi_owned = true
    HubSync.pulse_waiting_wifi = true
    UIManager:broadcastEvent(Event:new("HubSyncStarted", "pulse"))
    UIManager:unschedule(pulse_timeout_task)
    UIManager:scheduleIn(22, pulse_timeout_task)
    NetworkMgr:enableWifi()
end

--- Gentle auto-Pulse on wake if last sync was >45 min ago (and Wi-Fi not already busy)
function HubSync.maybeAutoPulse(stale_secs)
    stale_secs = stale_secs or 2700
    if HubSync.isSyncing() then return end
    local last_ok = G_reader_settings:readSetting("hubsync_last_ok") or 0
    if (os.time() - last_ok) >= stale_secs then
        HubSync.pulseSync()
    end
end

function HubSync.onNetworkConnected()
    UIManager:unschedule(pulse_timeout_task)
    HubSync.pulse_waiting_wifi = false
    HubSync.retry_count = 0
    if HubSync.pending_glow_preset then
        local preset = HubSync.pending_glow_preset
        local owned = HubSync.pulse_wifi_owned
        HubSync.pending_glow_preset = nil
        HubSync.pulse_wifi_owned = false
        UIManager:scheduleIn(0.4, function()
            HubSync.runGlowNow(preset, owned)
        end)
        return
    end
    UIManager:scheduleIn(0.4, function()
        HubSync.run("all")
    end)
end

function HubSync.onSuspend()
    UIManager:unschedule(retry_task)
    UIManager:unschedule(pulse_timeout_task)
    HubSync.pulse_waiting_wifi = false
    HubSync.pulse_wifi_owned = false
    HubSync.pending_glow_preset = nil
end

package.loaded["kindle_hubsync_singleton"] = HubSync
return HubSync
